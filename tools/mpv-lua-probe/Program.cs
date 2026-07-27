using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

// Loads the given Lua scripts in an isolated, windowless libmpv instance and
// reports script load / runtime errors. Nothing is read from or written to the
// user's real MPV configuration: a throwaway config directory is created per
// run and deleted afterwards.

// With --danmaku-live the probe additionally plays a synthetic lavfi source so
// the danmaku render loop actually ticks against a moving playback-time.
var danmakuScenario = args.Contains("--danmaku-live");
var scriptArguments = args.Where(argument => !argument.StartsWith("--", StringComparison.Ordinal)).ToArray();

if (scriptArguments.Length < 1)
{
    Console.Error.WriteLine("Usage: mpv-lua-probe [--danmaku-live] <script.lua> [script.lua ...]");
    return 2;
}

var scriptPaths = scriptArguments.Select(Path.GetFullPath).ToArray();
foreach (var scriptPath in scriptPaths)
{
    if (!File.Exists(scriptPath))
    {
        Console.Error.WriteLine("Script not found.");
        return 2;
    }
}

var sandbox = Path.Combine(
    Path.GetTempPath(),
    "mpv-lua-probe-" + Guid.NewGuid().ToString("N"));
var scriptsDirectory = Path.Combine(sandbox, "scripts");
Directory.CreateDirectory(scriptsDirectory);
Directory.CreateDirectory(Path.Combine(sandbox, "script-opts"));
foreach (var scriptPath in scriptPaths)
{
    File.Copy(scriptPath, Path.Combine(scriptsDirectory, Path.GetFileName(scriptPath)));
}

// A short synthetic live danmaku feed, in the JSONL shape the timeshift helper
// publishes (i/t/m/s/c/x). Times are spread across the synthetic clip so the
// activation window, lane allocation and expiry paths all run.
var danmakuFile = Path.Combine(sandbox, "danmaku.jsonl");
if (danmakuScenario)
{
    var builder = new StringBuilder();
    for (var index = 0; index < 240; index++)
    {
        var time = 0.2 + index * 0.02;
        var mode = index % 17 == 0 ? 5 : index % 23 == 0 ? 4 : index % 31 == 0 ? 6 : 1;
        builder.Append("{\"i\":").Append(index)
            .Append(",\"t\":").Append(time.ToString("0.###", System.Globalization.CultureInfo.InvariantCulture))
            .Append(",\"m\":").Append(mode)
            .Append(",\"s\":").Append(18 + index % 20)
            .Append(",\"c\":").Append(index * 7919 % 0xffffff)
            .Append(",\"x\":\"probe-").Append(index).Append("-弹幕测试\"}")
            .Append('\n');
    }
    File.WriteAllText(danmakuFile, builder.ToString(), new UTF8Encoding(false));
}

var logPath = Path.Combine(sandbox, "probe.log");
var initError = 0;
var danmakuCount = -1;
var danmakuAvailable = -1;
var danmakuEnabled = -1;
var playbackAdvanced = false;
IntPtr handle = IntPtr.Zero;
try
{
    handle = Native.mpv_create();
    if (handle == IntPtr.Zero)
    {
        Console.Error.WriteLine("mpv_create failed; is libmpv-2.dll on PATH?");
        return 2;
    }

    SetOption("config-dir", sandbox);
    SetOption("config", "yes");
    SetOption("load-scripts", "yes");
    SetOption("msg-level", "all=v");
    SetOption("log-file", logPath);
    SetOption("terminal", "no");
    // No output device or window may be initialized by a syntax probe.
    SetOption("force-window", "no");
    SetOption("vo", "null");
    SetOption("ao", "null");
    SetOption("hwdec", "no");
    SetOption("idle", "yes");

    initError = Native.mpv_initialize(handle);
    if (initError < 0)
    {
        Console.Error.WriteLine($"mpv_initialize failed: {initError}");
        return 2;
    }

    if (danmakuScenario)
    {
        RunCommand("loadfile", "av://lavfi:testsrc=size=320x240:rate=30:duration=6", "replace");
    }

    // Scripts load asynchronously; give them a moment plus a few timer ticks so
    // load-time and first-tick errors both surface.
    var attached = false;
    var deadline = Stopwatch.GetTimestamp() + Stopwatch.Frequency * (danmakuScenario ? 8 : 3);
    while (Stopwatch.GetTimestamp() < deadline)
    {
        Native.mpv_wait_event(handle, 0.1);
        if (!danmakuScenario)
        {
            continue;
        }

        var playbackTime = GetProperty("playback-time");
        if (playbackTime is not null && double.TryParse(
                playbackTime,
                System.Globalization.NumberStyles.Float,
                System.Globalization.CultureInfo.InvariantCulture,
                out var seconds))
        {
            if (seconds > 0.5)
            {
                playbackAdvanced = true;
            }
            if (!attached)
            {
                attached = true;
                RunCommand("script-message-to", "bilibili_danmaku", "attach-live-file", danmakuFile);
            }
        }

        danmakuCount = ReadNumericProperty("user-data/bilibili-danmaku/count", danmakuCount);
        danmakuAvailable = ReadNumericProperty("user-data/bilibili-danmaku/available", danmakuAvailable);
        danmakuEnabled = ReadNumericProperty("user-data/bilibili-danmaku/enabled", danmakuEnabled);
    }

    RunCommand("quit", "0");
    Native.mpv_wait_event(handle, 0.5);
}
finally
{
    if (handle != IntPtr.Zero)
    {
        // mpv_terminate_destroy 会同步等核心退出并关闭 log-file 句柄；
        // mpv_destroy 是异步的，新内核（0.41+）下日志文件可能仍被占用，导致读取失败。
        Native.mpv_terminate_destroy(handle);
    }
}

var log = File.Exists(logPath) ? File.ReadAllText(logPath) : string.Empty;
var errorPattern = new Regex(
    @"^.*(?:Lua error|error loading script|script-opts.*error|attempt to (?:call|index|compare|perform)).*$",
    RegexOptions.Multiline | RegexOptions.IgnoreCase);
var errors = errorPattern.Matches(log)
    .Select(match => match.Value.Trim())
    .Where(line => line.Length > 0)
    .Distinct()
    .ToList();

// Assertion scripts announce completion with a "...: PASS" line. Without this
// an async test whose final callback never ran would look identical to success.
var passMarkers = Regex.Matches(log, @"^.*: PASS\s*$", RegexOptions.Multiline)
    .Select(match => match.Value.Trim())
    .Distinct()
    .ToList();

var loaded = scriptPaths
    .Select(Path.GetFileNameWithoutExtension)
    .Select(name => name!.Replace('-', '_'))
    .Where(name => log.Contains($"Loading script", StringComparison.OrdinalIgnoreCase) ||
                   log.Contains(name, StringComparison.OrdinalIgnoreCase))
    .ToList();

try
{
    Directory.Delete(sandbox, recursive: true);
}
catch
{
    // A leftover sandbox in TEMP must not change the probe result.
}

var scenarioOk = !danmakuScenario ||
    (playbackAdvanced && danmakuAvailable == 1 && danmakuEnabled == 1 && danmakuCount > 0);

var result = new
{
    Test = danmakuScenario
        ? "isolated libmpv danmaku render loop probe"
        : "isolated libmpv Lua script load probe",
    Scripts = scriptPaths.Select(Path.GetFileName).ToArray(),
    ScriptsObservedInLog = loaded.Count,
    PassMarkers = passMarkers,
    InitError = initError,
    Scenario = danmakuScenario
        ? new
        {
            PlaybackAdvanced = playbackAdvanced,
            DanmakuEnabled = danmakuEnabled,
            DanmakuAvailable = danmakuAvailable,
            DanmakuCount = danmakuCount,
            Ok = scenarioOk,
        }
        : null,
    ErrorCount = errors.Count,
    Errors = errors,
};
Console.WriteLine(JsonSerializer.Serialize(result, new JsonSerializerOptions { WriteIndented = true }));
return errors.Count == 0 && scenarioOk ? 0 : 1;

string? GetProperty(string name)
{
    var pointer = Native.mpv_get_property_string(handle, name);
    if (pointer == IntPtr.Zero)
    {
        return null;
    }
    try
    {
        return Marshal.PtrToStringUTF8(pointer);
    }
    finally
    {
        Native.mpv_free(pointer);
    }
}

int ReadNumericProperty(string name, int previous)
{
    var value = GetProperty(name);
    return value is not null && int.TryParse(value, out var parsed) ? parsed : previous;
}

void SetOption(string name, string value)
{
    var error = Native.mpv_set_option_string(handle, name, value);
    if (error < 0)
    {
        throw new InvalidOperationException($"mpv option failed: {name} ({error})");
    }
}

void RunCommand(params string[] values)
{
    var pointers = new IntPtr[values.Length + 1];
    try
    {
        for (var index = 0; index < values.Length; index++)
        {
            pointers[index] = Marshal.StringToCoTaskMemUTF8(values[index]);
        }
        pointers[values.Length] = IntPtr.Zero;
        Native.mpv_command(handle, pointers);
    }
    finally
    {
        foreach (var pointer in pointers)
        {
            if (pointer != IntPtr.Zero)
            {
                Marshal.FreeCoTaskMem(pointer);
            }
        }
    }
}

static class Native
{
    [DllImport("libmpv-2.dll", CallingConvention = CallingConvention.Cdecl)]
    public static extern IntPtr mpv_create();

    [DllImport("libmpv-2.dll", CallingConvention = CallingConvention.Cdecl)]
    public static extern int mpv_set_option_string(
        IntPtr handle,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string name,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string value);

    [DllImport("libmpv-2.dll", CallingConvention = CallingConvention.Cdecl)]
    public static extern int mpv_initialize(IntPtr handle);

    [DllImport("libmpv-2.dll", CallingConvention = CallingConvention.Cdecl)]
    public static extern int mpv_command(IntPtr handle, IntPtr[] arguments);

    [DllImport("libmpv-2.dll", CallingConvention = CallingConvention.Cdecl)]
    public static extern IntPtr mpv_wait_event(IntPtr handle, double timeout);

    [DllImport("libmpv-2.dll", CallingConvention = CallingConvention.Cdecl)]
    public static extern IntPtr mpv_get_property_string(
        IntPtr handle,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string name);

    [DllImport("libmpv-2.dll", CallingConvention = CallingConvention.Cdecl)]
    public static extern void mpv_free(IntPtr data);

    [DllImport("libmpv-2.dll", CallingConvention = CallingConvention.Cdecl)]
    public static extern void mpv_terminate_destroy(IntPtr handle);
}

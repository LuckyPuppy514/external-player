using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

const int MpvEventEndFile = 7;
const int MpvEventVideoReconfig = 17;
const int MpvEventPlaybackRestart = 21;

if (args.Length != 3)
{
    Console.Error.WriteLine("Usage: mpv-config-probe <config-dir> <sample> <evidence-dir>");
    return 2;
}

var configDirectory = Path.GetFullPath(args[0]);
var samplePath = Path.GetFullPath(args[1]);
var evidenceDirectory = Path.GetFullPath(args[2]);
Directory.CreateDirectory(evidenceDirectory);
if (!Directory.Exists(configDirectory) || !File.Exists(samplePath))
{
    Console.Error.WriteLine("Probe prerequisites are unavailable.");
    return 2;
}

var rawLogPath = Path.Combine(evidenceDirectory, "mpv-config-probe.raw.log");
var safeLogPath = Path.Combine(evidenceDirectory, "mpv-config-probe.log");
var resultPath = Path.Combine(evidenceDirectory, "mpv-config-probe-result.json");
var sampleHash = Convert.ToHexString(SHA256.HashData(File.ReadAllBytes(samplePath)));
var frameMarkers = 0;
var fileLoaded = false;
var endFile = false;
var initError = 0;
var commandError = 0;
var propertyErrors = new List<string>();

IntPtr handle = IntPtr.Zero;
try
{
    handle = Native.mpv_create();
    if (handle == IntPtr.Zero)
    {
        throw new InvalidOperationException("mpv_create failed");
    }

    SetOption("config-dir", configDirectory);
    SetOption("config", "yes");
    SetOption("load-scripts", "yes");
    SetOption("msg-level", "all=v");
    SetOption("log-file", rawLogPath);

    // Prevent any output device or window from being initialized during the probe.
    SetOption("force-window", "no");
    SetOption("vo", "null");
    SetOption("ao", "null");
    SetOption("hwdec", "no");
    SetOption("idle", "no");
    SetOption("keep-open", "no");
    SetOption("terminal", "no");

    initError = Native.mpv_initialize(handle);
    if (initError < 0)
    {
        throw new InvalidOperationException($"mpv_initialize failed: {initError}");
    }

    SetProperty("force-window", "no");
    SetProperty("vo", "null");
    SetProperty("ao", "null");
    SetProperty("hwdec", "no");
    SetProperty("idle", "no");
    SetProperty("keep-open", "no");

    commandError = RunCommand("loadfile", samplePath, "replace");
    if (commandError < 0)
    {
        throw new InvalidOperationException($"loadfile failed: {commandError}");
    }

    var deadline = Stopwatch.GetTimestamp() + Stopwatch.Frequency * 20;
    while (Stopwatch.GetTimestamp() < deadline)
    {
        var eventPointer = Native.mpv_wait_event(handle, 0.2);
        if (eventPointer == IntPtr.Zero)
        {
            continue;
        }

        var mpvEvent = Marshal.PtrToStructure<MpvEvent>(eventPointer);
        switch (mpvEvent.EventId)
        {
            case 8:
                fileLoaded = true;
                break;
            case MpvEventVideoReconfig:
            case MpvEventPlaybackRestart:
                frameMarkers++;
                break;
            case MpvEventEndFile:
                endFile = true;
                break;
        }

        if (endFile && frameMarkers >= 2)
        {
            break;
        }
    }

    _ = RunCommand("quit", "0");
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

var rawLog = File.Exists(rawLogPath) ? File.ReadAllText(rawLogPath) : string.Empty;
var safeLog = Sanitize(rawLog);
File.WriteAllText(safeLogPath, safeLog, new UTF8Encoding(false));
if (File.Exists(rawLogPath))
{
    File.Delete(rawLogPath);
}

var result = new
{
    Test = "isolated MPV.NET libmpv configured local sample diagnostic",
    ConfigDirectory = configDirectory,
    SampleBytes = new FileInfo(samplePath).Length,
    SampleSHA256 = sampleHash,
    ConfigLogMentionsPortableConfig = safeLog.Contains("portable_config", StringComparison.OrdinalIgnoreCase),
    ModernZLoaded = safeLog.Contains("modernz", StringComparison.OrdinalIgnoreCase),
    FileLoaded = fileLoaded,
    FrameMarkers = frameMarkers,
    EndFileObserved = endFile,
    InitError = initError,
    CommandError = commandError,
    PropertyErrors = propertyErrors,
    ProfileConditionErrors = Regex.Matches(safeLog, "Profile condition error", RegexOptions.IgnoreCase).Count,
    ConfigOptionErrors = Regex.Matches(safeLog, @"setting option .* failed", RegexOptions.IgnoreCase).Count,
    ConfigParsingStopped = safeLog.Contains("too many errors, stopping", StringComparison.OrdinalIgnoreCase),
    ScriptLoadErrors = Regex.Matches(safeLog, @"Lua error|Cannot find main\.\*", RegexOptions.IgnoreCase).Count,
    ModernZCommandErrors = Regex.Matches(safeLog, @"\[modernz\].*Command 'escape-ass' not found", RegexOptions.IgnoreCase).Count,
    SensitiveArgumentsRecorded = false,
    RawLogRemoved = !File.Exists(rawLogPath),
};
File.WriteAllText(resultPath, JsonSerializer.Serialize(result, new JsonSerializerOptions { WriteIndented = true }));
Console.WriteLine(JsonSerializer.Serialize(result));
return fileLoaded && frameMarkers >= 2 ? 0 : 1;

void SetOption(string name, string value)
{
    var error = Native.mpv_set_option_string(handle, name, value);
    if (error < 0)
    {
        throw new InvalidOperationException($"mpv option failed: {name} ({error})");
    }
}

void SetProperty(string name, string value)
{
    var error = Native.mpv_set_property_string(handle, name, value);
    if (error < 0)
    {
        propertyErrors.Add($"{name}:{error}");
    }
}

int RunCommand(params string[] values)
{
    var pointers = new IntPtr[values.Length + 1];
    try
    {
        for (var index = 0; index < values.Length; index++)
        {
            pointers[index] = Marshal.StringToCoTaskMemUTF8(values[index]);
        }
        return Native.mpv_command(handle, pointers);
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

static string Sanitize(string value)
{
    var sanitized = Regex.Replace(value, @"https?://[^\s""']+", "[REDACTED_URL]", RegexOptions.IgnoreCase);
    sanitized = Regex.Replace(
        sanitized,
        @"(?im)(cookie|authorization|token|access_token|http-header-fields|ytdl-raw-options)\s*[:=]\s*[^\r\n]+",
        "$1=[REDACTED]");
    return sanitized;
}

[StructLayout(LayoutKind.Sequential)]
struct MpvEvent
{
    public int EventId;
    public int Error;
    public ulong ReplyUserData;
    public IntPtr Data;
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
    public static extern int mpv_set_property_string(
        IntPtr handle,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string name,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string value);

    [DllImport("libmpv-2.dll", CallingConvention = CallingConvention.Cdecl)]
    public static extern int mpv_command(IntPtr handle, IntPtr[] arguments);

    [DllImport("libmpv-2.dll", CallingConvention = CallingConvention.Cdecl)]
    public static extern IntPtr mpv_wait_event(IntPtr handle, double timeout);

    [DllImport("libmpv-2.dll", CallingConvention = CallingConvention.Cdecl)]
    public static extern void mpv_terminate_destroy(IntPtr handle);
}

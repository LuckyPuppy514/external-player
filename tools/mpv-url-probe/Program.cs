using System.Diagnostics;
using Microsoft.Win32;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

const int MpvEventLogMessage = 2;
const int MpvEventEndFile = 7;
const int MpvEventFileLoaded = 8;
const int MpvEventVideoReconfig = 17;
const int MpvEventAudioReconfig = 18;
const int MpvEventPlaybackRestart = 21;

if (args.Length is < 2 or > 5)
{
    Console.Error.WriteLine("Usage: mpv-url-probe <config-dir> <base64-url> [--try-ytdl-first|--ytdl-scheme|--direct-googlevideo] [--system-proxy] [--trigger-info]");
    return 2;
}

var probeOptions = args.Skip(2).ToHashSet(StringComparer.Ordinal);
if (probeOptions.Any(option => option is not ("--try-ytdl-first" or "--ytdl-scheme" or "--direct-googlevideo" or "--system-proxy" or "--trigger-info")) ||
    probeOptions.Count(option => option is "--try-ytdl-first" or "--ytdl-scheme" or "--direct-googlevideo") > 1)
{
    Console.Error.WriteLine("Probe option is invalid.");
    return 2;
}
var tryYtdlFirstOverride = probeOptions.Contains("--try-ytdl-first");
var ytdlSchemeProbe = probeOptions.Contains("--ytdl-scheme");
var directGooglevideoProbe = probeOptions.Contains("--direct-googlevideo");
var systemProxyOverride = probeOptions.Contains("--system-proxy");
var triggerInfo = probeOptions.Contains("--trigger-info");
var systemProxyKind = "NONE";
string? systemProxy = null;
if (systemProxyOverride)
{
    systemProxy = GetSystemProxy(out systemProxyKind);
    if (string.IsNullOrEmpty(systemProxy))
    {
        Console.Error.WriteLine("A safe system proxy is unavailable.");
        return 2;
    }
}

var configDirectory = Path.GetFullPath(args[0]);
if (!Directory.Exists(configDirectory))
{
    Console.Error.WriteLine("Probe prerequisites are unavailable.");
    return 2;
}

string pageUrl;
try
{
    pageUrl = Encoding.UTF8.GetString(Convert.FromBase64String(args[1]));
}
catch
{
    Console.Error.WriteLine("Probe input is invalid.");
    return 2;
}

if (!Uri.TryCreate(pageUrl, UriKind.Absolute, out var parsedUrl) ||
    (parsedUrl.Scheme != Uri.UriSchemeHttp &&
     parsedUrl.Scheme != Uri.UriSchemeHttps) ||
    (directGooglevideoProbe
        ? !IsGooglevideoHost(parsedUrl.Host)
        : !IsSupportedPageHost(parsedUrl.Host)))
{
    Console.Error.WriteLine("Probe input is outside the YouTube boundary.");
    return 2;
}

var categories = new HashSet<string>(StringComparer.Ordinal);
var safeErrors = new HashSet<string>(StringComparer.Ordinal);
var logPrefixCounts = new Dictionary<string, int>(StringComparer.Ordinal);
var fileLoaded = false;
var videoReconfig = false;
var audioReconfig = false;
var playbackRestart = false;
var endFileObserved = false;
var endFileError = 0;
var ytdlHookObserved = false;
var logErrorCount = 0;
var initError = 0;
var commandError = 0;
var mediaTitleAvailable = false;
var durationAvailable = false;
var metadataTitleAvailable = false;
var infoBindingCommandError = 0;
var escapeAssErrorCount = 0;
var escapeAssErrorPrefixes = new HashSet<string>(StringComparer.Ordinal);

IntPtr handle = IntPtr.Zero;
try
{
    handle = Native.mpv_create();
    if (handle == IntPtr.Zero)
    {
        throw new InvalidOperationException("mpv_create failed");
    }

    SetOption("config-dir", configDirectory);
    SetOption("config", directGooglevideoProbe ? "no" : "yes");
    SetOption("load-scripts", directGooglevideoProbe ? "no" : "yes");
    SetOption("force-window", "no");
    SetOption("vo", "null");
    SetOption("ao", "null");
    SetOption("hwdec", "no");
    SetOption("idle", "no");
    SetOption("keep-open", "no");
    SetOption("terminal", "no");
    if (directGooglevideoProbe)
    {
        SetOption("ytdl", "no");
    }
    if (tryYtdlFirstOverride)
    {
        SetOption("script-opts", "ytdl_hook-try_ytdl_first=yes");
    }
    if (systemProxyOverride)
    {
        SetOption("http-proxy", systemProxy!);
        systemProxy = null;
    }

    var logRequestError = Native.mpv_request_log_messages(handle, "v");
    if (logRequestError < 0)
    {
        throw new InvalidOperationException($"mpv_request_log_messages failed: {logRequestError}");
    }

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

    if (ytdlSchemeProbe)
    {
        pageUrl = $"ytdl://{pageUrl}";
    }
    commandError = RunCommand("loadfile", pageUrl, "replace");
    pageUrl = string.Empty;
    if (commandError < 0)
    {
        throw new InvalidOperationException($"loadfile failed: {commandError}");
    }

    var deadline = Stopwatch.GetTimestamp() + Stopwatch.Frequency * 45;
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
            case MpvEventLogMessage:
                ClassifyLogMessage(mpvEvent.Data);
                break;
            case MpvEventFileLoaded:
                fileLoaded = true;
                break;
            case MpvEventVideoReconfig:
                videoReconfig = true;
                break;
            case MpvEventAudioReconfig:
                audioReconfig = true;
                break;
            case MpvEventPlaybackRestart:
                playbackRestart = true;
                break;
            case MpvEventEndFile:
                endFileObserved = true;
                if (mpvEvent.Data != IntPtr.Zero)
                {
                    endFileError = Marshal.PtrToStructure<MpvEventEndFile>(mpvEvent.Data).Error;
                }
                break;
        }

        if (playbackRestart || (endFileObserved && endFileError != 0))
        {
            break;
        }
    }

    mediaTitleAvailable = HasPropertyValue("media-title");
    durationAvailable = HasPropertyValue("duration");
    metadataTitleAvailable = HasPropertyValue("metadata/by-key/title");
    if (triggerInfo && playbackRestart)
    {
        infoBindingCommandError = RunCommand(
            "script-binding",
            "stats/display-page-1-toggle");
        var infoDeadline = Stopwatch.GetTimestamp() + Stopwatch.Frequency * 2;
        while (Stopwatch.GetTimestamp() < infoDeadline)
        {
            var eventPointer = Native.mpv_wait_event(handle, 0.1);
            if (eventPointer == IntPtr.Zero)
            {
                continue;
            }
            var infoEvent = Marshal.PtrToStructure<MpvEvent>(eventPointer);
            if (infoEvent.EventId == MpvEventLogMessage)
            {
                ClassifyLogMessage(infoEvent.Data);
            }
        }
    }
    _ = RunCommand("quit", "0");
}
catch (Exception exception)
{
    categories.Add("PROBE_RUNTIME_FAILURE");
    safeErrors.Add(exception.GetType().Name);
}
finally
{
    pageUrl = string.Empty;
    systemProxy = null;
    if (handle != IntPtr.Zero)
    {
        Native.mpv_destroy(handle);
    }
}

var result = new
{
    Test = "isolated WebLab libmpv supported page diagnostic",
    ProbeMode = directGooglevideoProbe
        ? "direct-googlevideo"
        : tryYtdlFirstOverride
            ? "youtube-ytdl-first"
            : ytdlSchemeProbe ? "youtube-ytdl-scheme" : "youtube-default",
    TryYtdlFirstOverride = tryYtdlFirstOverride,
    SystemProxyOverride = systemProxyOverride,
    SystemProxyKind = systemProxyKind,
    FileLoaded = fileLoaded,
    VideoReconfig = videoReconfig,
    AudioReconfig = audioReconfig,
    PlaybackRestart = playbackRestart,
    MediaTitleAvailable = mediaTitleAvailable,
    DurationAvailable = durationAvailable,
    MetadataTitleAvailable = metadataTitleAvailable,
    InfoBindingTriggered = triggerInfo && playbackRestart,
    InfoBindingCommandError = infoBindingCommandError,
    EscapeAssErrorCount = escapeAssErrorCount,
    EscapeAssErrorPrefixes = escapeAssErrorPrefixes.Order(StringComparer.Ordinal).ToArray(),
    EndFileObserved = endFileObserved,
    EndFileError = endFileError,
    YtdlHookObserved = ytdlHookObserved,
    LogErrorCount = logErrorCount,
    Categories = categories.Order(StringComparer.Ordinal).ToArray(),
    LogPrefixCounts = logPrefixCounts
        .OrderByDescending(item => item.Value)
        .ThenBy(item => item.Key, StringComparer.Ordinal)
        .Take(20)
        .ToDictionary(item => item.Key, item => item.Value, StringComparer.Ordinal),
    SafeErrors = safeErrors.Order(StringComparer.Ordinal).Take(8).ToArray(),
    InitError = initError,
    CommandError = commandError,
    SensitiveArgumentsRecorded = false,
    RawLogWritten = false,
};
Console.WriteLine(JsonSerializer.Serialize(result));
return playbackRestart ? 0 : 1;

void SetOption(string name, string value)
{
    var error = Native.mpv_set_option_string(handle, name, value);
    if (error < 0)
    {
        throw new InvalidOperationException($"mpv option failed: {name} ({error})");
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

void SetProperty(string name, string value)
{
    var error = Native.mpv_set_property_string(handle, name, value);
    if (error < 0)
    {
        categories.Add("PROPERTY_OVERRIDE_FAILED");
    }
}

bool HasPropertyValue(string name)
{
    var pointer = Native.mpv_get_property_string(handle, name);
    if (pointer == IntPtr.Zero)
    {
        return false;
    }
    try
    {
        return !string.IsNullOrWhiteSpace(Marshal.PtrToStringUTF8(pointer));
    }
    finally
    {
        Native.mpv_free(pointer);
    }
}

void ClassifyLogMessage(IntPtr data)
{
    if (data == IntPtr.Zero)
    {
        return;
    }

    var message = Marshal.PtrToStructure<MpvEventLogMessage>(data);
    var prefix = Utf8(message.Prefix);
    var level = Utf8(message.Level);
    var text = Utf8(message.Text);
    var combined = $"{prefix} {text}";
    var safePrefix = Regex.IsMatch(prefix, @"\A[A-Za-z0-9_.-]{1,64}\z")
        ? prefix
        : "other";
    logPrefixCounts[safePrefix] = logPrefixCounts.GetValueOrDefault(safePrefix) + 1;

    if (prefix.Contains("ytdl", StringComparison.OrdinalIgnoreCase))
    {
        ytdlHookObserved = true;
    }
    if (combined.Contains("escape-ass", StringComparison.OrdinalIgnoreCase) &&
        combined.Contains("not found", StringComparison.OrdinalIgnoreCase))
    {
        escapeAssErrorCount++;
        escapeAssErrorPrefixes.Add(safePrefix);
        categories.Add("ESCAPE_ASS_COMMAND_UNSUPPORTED");
    }
    if (level is "error" or "fatal")
    {
        logErrorCount++;
    }

    AddCategory(combined, "youtube-dl failed", "YTDL_PROCESS_FAILED");
    AddCategory(combined, "Found youtube-dl at", "YTDL_EXECUTABLE_FOUND");
    AddCategory(combined, "Found youtube-dl with path", "YTDL_EXECUTABLE_FOUND");
    AddCategory(combined, "No youtube-dl found", "YTDL_EXECUTABLE_NOT_FOUND");
    AddCategory(combined, "yt-dlp-weblab-wrapper", "YTDL_WRAPPER_OBSERVED");
    AddCategory(combined, "format selection:", "YTDL_FORMAT_SELECTED");
    AddCategory(combined, "youtube-dl succeeded", "YTDL_SUCCEEDED");
    AddCategory(combined, "failed to parse JSON", "YTDL_JSON_PARSE_FAILED");
    AddCategory(combined, "No URL found in JSON data", "YTDL_JSON_HAS_NO_URL");
    AddCategory(combined, "Failed to recognize file format", "FORMAT_UNRECOGNIZED");
    AddCategory(combined, "No video or audio streams selected", "NO_STREAMS_SELECTED");
    AddCategory(combined, "Failed to open", "STREAM_OPEN_FAILED");
    AddCategory(combined, "HTTP error", "HTTP_ERROR");
    AddCategory(combined, "403", "HTTP_403");
    AddCategory(combined, "429", "HTTP_429");
    AddCategory(combined, "TLS", "TLS_ERROR");
    AddCategory(combined, "Lua error", "LUA_ERROR");
    if (combined.Contains("setting option", StringComparison.OrdinalIgnoreCase) &&
        combined.Contains("failed", StringComparison.OrdinalIgnoreCase))
    {
        categories.Add("CONFIG_OPTION_ERROR");
    }
    AddCategory(combined, "too many errors, stopping", "CONFIG_PARSING_STOPPED");
    AddCategory(combined, "module 'scroll-list' not found", "SCROLL_LIST_MODULE_MISSING");
    AddCategory(combined, "Command not found", "COMMAND_NOT_FOUND");
    AddCategory(combined, "EDL", "EDL_OBSERVED");

    if (prefix is "edl" or "demux" or "ffmpeg")
    {
        categories.Add(prefix switch
        {
            "edl" => "EDL_LOG_ACTIVITY",
            "demux" => "DEMUX_LOG_ACTIVITY",
            _ => "FFMPEG_LOG_ACTIVITY",
        });
    }

    if (level is "error" or "fatal")
    {
        var safe = MakeSafeError(combined);
        if (!string.IsNullOrEmpty(safe))
        {
            safeErrors.Add(safe);
        }
    }
}

void AddCategory(string text, string pattern, string category)
{
    if (text.Contains(pattern, StringComparison.OrdinalIgnoreCase))
    {
        categories.Add(category);
    }
}

static string MakeSafeError(string value)
{
    if (Regex.IsMatch(
        value,
        @"(?i)https?|url|cookie|authorization|token|header|ytdl-raw-options|command line|\{.*\}"))
    {
        return string.Empty;
    }

    var safe = Regex.Replace(value, @"[\r\n\t]+", " ").Trim();
    safe = Regex.Replace(safe, @"\s+", " ");
    return safe.Length <= 240 ? safe : safe[..240];
}

static string Utf8(IntPtr pointer) =>
    pointer == IntPtr.Zero ? string.Empty : Marshal.PtrToStringUTF8(pointer) ?? string.Empty;

static bool IsYoutubeHost(string host)
{
    var normalized = host.TrimEnd('.').ToLowerInvariant();
    return normalized == "youtu.be" ||
        normalized == "youtube.com" ||
        normalized.EndsWith(".youtube.com", StringComparison.Ordinal);
}

static bool IsSupportedPageHost(string host)
{
    var normalized = host.TrimEnd('.').ToLowerInvariant();
    return IsYoutubeHost(normalized) ||
        normalized == "bilibili.com" ||
        normalized.EndsWith(".bilibili.com", StringComparison.Ordinal) ||
        normalized == "twitch.tv" ||
        normalized.EndsWith(".twitch.tv", StringComparison.Ordinal);
}

static bool IsGooglevideoHost(string host)
{
    var normalized = host.TrimEnd('.').ToLowerInvariant();
    return normalized == "googlevideo.com" ||
        normalized.EndsWith(".googlevideo.com", StringComparison.Ordinal);
}

static string? GetSystemProxy(out string proxyKind)
{
    proxyKind = "NONE";
    using var key = Registry.CurrentUser.OpenSubKey(
        @"Software\Microsoft\Windows\CurrentVersion\Internet Settings",
        writable: false);
    if (key?.GetValue("ProxyEnable") is not int enabled || enabled != 1 ||
        key.GetValue("ProxyServer") is not string raw ||
        string.IsNullOrWhiteSpace(raw))
    {
        return null;
    }

    string candidate;
    var assumedScheme = "http";
    if (raw.Contains('='))
    {
        var entries = raw.Split(';', StringSplitOptions.RemoveEmptyEntries)
            .Select(entry => entry.Split('=', 2, StringSplitOptions.TrimEntries))
            .Where(parts => parts.Length == 2)
            .ToDictionary(parts => parts[0].ToLowerInvariant(), parts => parts[1]);
        if (entries.TryGetValue("https", out candidate!) ||
            entries.TryGetValue("http", out candidate!))
        {
            assumedScheme = "http";
        }
        else if (entries.TryGetValue("socks", out candidate!) ||
                 entries.TryGetValue("socks5", out candidate!))
        {
            assumedScheme = "socks5";
        }
        else
        {
            return null;
        }
    }
    else
    {
        candidate = raw.Trim();
    }
    raw = string.Empty;

    if (!candidate.Contains("://", StringComparison.Ordinal))
    {
        candidate = $"{assumedScheme}://{candidate}";
    }
    if (!Uri.TryCreate(candidate, UriKind.Absolute, out var proxyUri) ||
        !string.IsNullOrEmpty(proxyUri.UserInfo) ||
        proxyUri.Port <= 0 ||
        proxyUri.Scheme is not ("http" or "https" or "socks4" or "socks5"))
    {
        return null;
    }

    proxyKind = proxyUri.Scheme.ToUpperInvariant();
    return new UriBuilder(proxyUri.Scheme, proxyUri.Host, proxyUri.Port)
        .Uri.AbsoluteUri.TrimEnd('/');
}

[StructLayout(LayoutKind.Sequential)]
struct MpvEvent
{
    public int EventId;
    public int Error;
    public ulong ReplyUserData;
    public IntPtr Data;
}

[StructLayout(LayoutKind.Sequential)]
struct MpvEventLogMessage
{
    public IntPtr Prefix;
    public IntPtr Level;
    public IntPtr Text;
    public int LogLevel;
}

[StructLayout(LayoutKind.Sequential)]
struct MpvEventEndFile
{
    public int Reason;
    public int Error;
    public long PlaylistEntryId;
    public long PlaylistInsertId;
    public int PlaylistInsertNumEntries;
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
    public static extern int mpv_request_log_messages(
        IntPtr handle,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string minLevel);

    [DllImport("libmpv-2.dll", CallingConvention = CallingConvention.Cdecl)]
    public static extern int mpv_initialize(IntPtr handle);

    [DllImport("libmpv-2.dll", CallingConvention = CallingConvention.Cdecl)]
    public static extern int mpv_set_property_string(
        IntPtr handle,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string name,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string value);

    [DllImport("libmpv-2.dll", CallingConvention = CallingConvention.Cdecl)]
    public static extern IntPtr mpv_get_property_string(
        IntPtr handle,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string name);

    [DllImport("libmpv-2.dll", CallingConvention = CallingConvention.Cdecl)]
    public static extern void mpv_free(IntPtr data);

    [DllImport("libmpv-2.dll", CallingConvention = CallingConvention.Cdecl)]
    public static extern int mpv_command(IntPtr handle, IntPtr[] arguments);

    [DllImport("libmpv-2.dll", CallingConvention = CallingConvention.Cdecl)]
    public static extern IntPtr mpv_wait_event(IntPtr handle, double timeout);

    [DllImport("libmpv-2.dll", CallingConvention = CallingConvention.Cdecl)]
    public static extern void mpv_destroy(IntPtr handle);
}

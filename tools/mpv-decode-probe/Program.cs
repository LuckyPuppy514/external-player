// 无窗口解码探针：走真实 ytdl_hook -> WebLab wrapper -> yt-dlp 链路加载一条网页 URL，
// 用 vo=image 把**真实解码帧**导出成 PNG。
//
// 为什么需要它
// ------------
// EVIDENCE-SUMMARY.md 的核心教训是：日志里出现 AO: / VO: 不等于播放成功。
// 光看日志无法区分「画面真的出来了」和「输出链路建立了但画面是卡住的」。
// 本探针直接产出像素——跑完之后**去看那些 PNG**，这是唯一不会骗人的判据。
//
// 它不属于 31 项回归
// ------------------
// 需要联网、需要真实视频 URL、耗时以秒计，因此是**手动诊断工具**，不接进
// test-first-round-runner.mjs。回归只跑离线可复现的检查。
//
// 用法
// ----
//   dotnet build tools/mpv-decode-probe/mpv-decode-probe.csproj -c Release
//   $env:PATH = "D:\Apps\MPV-WebLab;$env:PATH"      # 提供 libmpv-2.dll
//   dotnet tools/mpv-decode-probe/bin/Release/net8.0/mpv-decode-probe.dll `
//       D:\Apps\MPV-WebLab\portable_config `
//       https://www.bilibili.com/video/BVxxxxxxxxxx/ `
//       <证据输出目录> [ytdl-format] [帧数]
//
// YouTube 要带 ytdl:// 前缀（协议处理器就是这么做的）：
//   ytdl://https://www.youtube.com/watch?v=xxxxxxxxxxx
//
// 两个已经踩过的坑，改这个文件前先读
// ----------------------------------
// 1. vo 必须在 mpv_initialize **之后**用属性再设一次。portable_config 里的
//    vo=gpu-next 会盖掉 init 之前设的值，否则会得到「0 帧」的假失败。
// 2. 统计 HTTP 403 时不能用裸的 \b403\b —— libplacebo 会把着色器源码行号
//    打成 "[403] idx = ..."，那不是 HTTP 403。
//
// 探针不写用户的真实配置，不创建播放器窗口。日志会脱敏后落盘，原始日志删除。
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

const int MpvEventEndFile = 7;
const int MpvEventFileLoaded = 8;

if (args.Length < 3) {
    Console.Error.WriteLine(
        "Usage: mpv-decode-probe <config-dir> <page-url> <evidence-dir> [ytdl-format] [frames]");
    return 2;
}

var configDirectory = Path.GetFullPath(args[0]);
var pageUrl = args[1];
var evidenceDirectory = Path.GetFullPath(args[2]);
var ytdlFormat = args.Length > 3 ? args[3] : "";
var frameLimit = args.Length > 4 ? int.Parse(args[4]) : 30;

if (!Directory.Exists(configDirectory)) {
    Console.Error.WriteLine("config directory is unavailable");
    return 2;
}

var imageDirectory = Path.Combine(evidenceDirectory, "frames");
Directory.CreateDirectory(imageDirectory);
foreach (var stale in Directory.GetFiles(imageDirectory, "*.png")) {
    File.Delete(stale);
}
var rawLogPath = Path.Combine(evidenceDirectory, "mpv-decode-probe.raw.log");
if (File.Exists(rawLogPath)) {
    File.Delete(rawLogPath);
}

var fileLoaded = false;
var endFile = false;
string videoCodec = "", videoFormat = "", hwdec = "", dimensions = "";
double lastTimePos = -1;

IntPtr handle = IntPtr.Zero;
try {
    handle = Native.mpv_create();
    if (handle == IntPtr.Zero) {
        throw new InvalidOperationException("mpv_create failed");
    }

    SetOption("config-dir", configDirectory);
    SetOption("config", "yes");
    SetOption("msg-level", "all=v");
    SetOption("log-file", rawLogPath);
    SetOption("terminal", "no");
    SetOption("force-window", "no");
    SetOption("ao", "null");
    SetOption("idle", "no");
    SetOption("keep-open", "no");
    SetOption("frames", frameLimit.ToString());
    SetOption("ytdl", "yes");
    if (!string.IsNullOrEmpty(ytdlFormat)) {
        SetOption("ytdl-format", ytdlFormat);
    }

    var initError = Native.mpv_initialize(handle);
    if (initError < 0) {
        throw new InvalidOperationException($"mpv_initialize failed: {initError}");
    }

    // 坑 1：必须在 init 之后再设一次，否则被 portable_config 的 vo=gpu-next 盖掉
    SetProperty("vo", "image");
    SetProperty("vo-image-format", "png");
    SetProperty("vo-image-outdir", imageDirectory);
    SetProperty("ao", "null");
    SetProperty("force-window", "no");

    if (RunCommand("loadfile", pageUrl, "replace") < 0) {
        throw new InvalidOperationException("loadfile failed");
    }

    var deadline = Stopwatch.GetTimestamp() + Stopwatch.Frequency * 120;
    while (Stopwatch.GetTimestamp() < deadline) {
        var eventPointer = Native.mpv_wait_event(handle, 0.25);
        if (eventPointer == IntPtr.Zero) {
            continue;
        }
        var mpvEvent = Marshal.PtrToStructure<MpvEvent>(eventPointer);
        if (mpvEvent.EventId == MpvEventFileLoaded) {
            fileLoaded = true;
            videoCodec = GetProperty("video-codec");
            videoFormat = GetProperty("video-format");
            hwdec = GetProperty("hwdec-current");
            dimensions = $"{GetProperty("width")}x{GetProperty("height")}";
        }
        if (fileLoaded && double.TryParse(GetProperty("time-pos"), out var parsed)) {
            lastTimePos = parsed;
        }
        if (mpvEvent.EventId == MpvEventEndFile) {
            endFile = true;
            break;
        }
    }
    _ = RunCommand("quit", "0");
} catch (Exception error) {
    Console.Error.WriteLine($"probe error: {error.Message}");
} finally {
    if (handle != IntPtr.Zero) {
        Native.mpv_destroy(handle);
    }
}

var rawLog = File.Exists(rawLogPath) ? File.ReadAllText(rawLogPath) : "";
var safeLog = Sanitize(rawLog);
File.WriteAllText(
    Path.Combine(evidenceDirectory, "mpv-decode-probe.log"), safeLog, new UTF8Encoding(false));
if (File.Exists(rawLogPath)) {
    File.Delete(rawLogPath);
}

var pngFiles = Directory.GetFiles(imageDirectory, "*.png");
// 全黑/全绿的坏帧压缩后极小，用体积粗筛掉它们；但这只是初筛，最终仍应人工看图
var nonTrivialFrames = pngFiles.Count(file => new FileInfo(file).Length > 8 * 1024);

var result = new {
    FileLoaded = fileLoaded,
    EndFileObserved = endFile,
    VideoCodec = videoCodec,
    VideoFormat = videoFormat,
    HwdecCurrent = hwdec,
    Dimensions = dimensions,
    LastTimePos = lastTimePos,
    FramesRendered = pngFiles.Length,
    NonTrivialFrames = nonTrivialFrames,
    Dav1dMessages = Regex.Matches(safeLog, "dav1d", RegexOptions.IgnoreCase).Count,
    DecodeErrors = Regex.Matches(
        safeLog,
        @"Error while decoding|Could not open codec|failed to decode|Failed to initialize",
        RegexOptions.IgnoreCase).Count,
    // 坑 2：只匹配真正的 HTTP 403，不能匹配 libplacebo 着色器源码里的行号 "[403] ..."
    HttpForbidden = Regex.Matches(
        safeLog, @"(?i)(HTTP error 403|403 Forbidden|Server returned 403)").Count,
    YtdlWrapperMissing = Regex.Matches(
        safeLog, "No youtube-dl found with path", RegexOptions.IgnoreCase).Count,
    // 同一个坏选项 mpv 会打两行（"Error parsing option X" + "setting option X failed"），
    // 只数后者，否则数字会翻倍
    ConfigOptionErrors = Regex.Matches(
        safeLog, @"setting option .* failed", RegexOptions.IgnoreCase).Count,
    FramesDirectory = imageDirectory,
};
Console.WriteLine(JsonSerializer.Serialize(result, new JsonSerializerOptions { WriteIndented = true }));

if (!fileLoaded || nonTrivialFrames == 0) {
    return 1;
}
Console.WriteLine();
Console.WriteLine($"渲染出 {nonTrivialFrames} 个非平凡帧 -> {imageDirectory}");
Console.WriteLine("这还不算验证通过：必须真的打开几张 PNG 看画面是否正常。");
return 0;

void SetOption(string name, string value) {
    var error = Native.mpv_set_option_string(handle, name, value);
    if (error < 0) {
        Console.Error.WriteLine($"option rejected: {name} ({error})");
    }
}

void SetProperty(string name, string value) {
    var error = Native.mpv_set_property_string(handle, name, value);
    if (error < 0) {
        Console.Error.WriteLine($"property rejected: {name} ({error})");
    }
}

string GetProperty(string name) {
    var pointer = Native.mpv_get_property_string(handle, name);
    if (pointer == IntPtr.Zero) {
        return "";
    }
    var value = Marshal.PtrToStringUTF8(pointer) ?? "";
    Native.mpv_free(pointer);
    return value;
}

int RunCommand(params string[] values) {
    var pointers = new IntPtr[values.Length + 1];
    try {
        for (var index = 0; index < values.Length; index++) {
            pointers[index] = Marshal.StringToCoTaskMemUTF8(values[index]);
        }
        return Native.mpv_command(handle, pointers);
    } finally {
        foreach (var pointer in pointers) {
            if (pointer != IntPtr.Zero) {
                Marshal.FreeCoTaskMem(pointer);
            }
        }
    }
}

static string Sanitize(string value) {
    var sanitized = Regex.Replace(
        value, @"https?://[^\s""']+", "[REDACTED_URL]", RegexOptions.IgnoreCase);
    sanitized = Regex.Replace(
        sanitized,
        @"(?im)(cookie|authorization|token|access_token|http-header-fields|ytdl-raw-options)\s*[:=]\s*[^\r\n]+",
        "$1=[REDACTED]");
    return sanitized;
}

[StructLayout(LayoutKind.Sequential)]
struct MpvEvent {
    public int EventId;
    public int Error;
    public ulong ReplyUserData;
    public IntPtr Data;
}

static class Native {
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

using System.Diagnostics;
using System.IO.Compression;
using System.Text;
using System.Text.Json;

const int MaximumEncodedPayloadLength = 16 * 1024;
const int MaximumDecodedPayloadLength = 8 * 1024;
var diagnostic = ProtocolSmokeDiagnostic.Arm(AppContext.BaseDirectory);

if (args.Length != 2 || !string.Equals(args[0], "run", StringComparison.Ordinal)) {
    return Reject("arguments", diagnostic);
}

var rejectionStage = "request-format";
try {
    const string schemePrefix = "ush-weblab://";
    var request = args[1];
    var separatorIndex = request.IndexOf('?');
    if (!request.StartsWith(schemePrefix, StringComparison.OrdinalIgnoreCase) ||
        separatorIndex <= schemePrefix.Length ||
        separatorIndex == request.Length - 1) {
        return Reject("request-format", diagnostic);
    }

    var rawAppName = request[schemePrefix.Length..separatorIndex];
    var appName = rawAppName.EndsWith("/", StringComparison.Ordinal)
        ? rawAppName[..^1]
        : rawAppName;
    if (string.IsNullOrEmpty(appName) ||
        appName.Contains('/') ||
        appName.Contains('\\')) {
        return Reject("app-name", diagnostic);
    }
    var rawEncodedPayload = request[(separatorIndex + 1)..];
    if (rawEncodedPayload.Length > MaximumEncodedPayloadLength) {
        return Reject("encoded-payload-size", diagnostic);
    }
    rejectionStage = "payload-decode";
    var encodedPayload = Uri.UnescapeDataString(rawEncodedPayload);
    if (encodedPayload.Length > MaximumEncodedPayloadLength) {
        return Reject("encoded-payload-size", diagnostic);
    }
    var compressedPayload = Convert.FromBase64String(encodedPayload);

    rejectionStage = "payload-decompress";
    string decodedPayload;
    using (var compressedStream = new MemoryStream(compressedPayload))
    using (var gzipStream = new GZipStream(compressedStream, CompressionMode.Decompress))
    using (var reader = new StreamReader(
        gzipStream,
        new UTF8Encoding(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: true))) {
        var decodedBuilder = new StringBuilder();
        var buffer = new char[1024];
        int charactersRead;
        while ((charactersRead = reader.Read(buffer, 0, buffer.Length)) > 0) {
            if (decodedBuilder.Length + charactersRead > MaximumDecodedPayloadLength) {
                return Reject("decoded-payload-size", diagnostic);
            }
            decodedBuilder.Append(buffer, 0, charactersRead);
        }
        decodedPayload = decodedBuilder.ToString();
    }

    if (decodedPayload.Length < 2 ||
        decodedPayload[0] != '"' ||
        decodedPayload[^1] != '"') {
        return Reject("payload-envelope", diagnostic);
    }
    rejectionStage = "url-validation";
    var pageUrl = decodedPayload[1..^1];
    if ((!pageUrl.StartsWith("http://", StringComparison.OrdinalIgnoreCase) &&
         !pageUrl.StartsWith("https://", StringComparison.OrdinalIgnoreCase)) ||
        pageUrl.Any(character =>
            character <= '\u0020' ||
            character == '\u007f' ||
            character == '"') ||
        !Uri.TryCreate(pageUrl, UriKind.Absolute, out var parsedUrl) ||
        (parsedUrl.Scheme != Uri.UriSchemeHttp &&
         parsedUrl.Scheme != Uri.UriSchemeHttps)) {
        return Reject("url-validation", diagnostic);
    }

    rejectionStage = "config";
    var configPath = Path.Combine(AppContext.BaseDirectory, "config.json");
    var config = JsonSerializer.Deserialize<HandlerConfig>(
        File.ReadAllText(configPath),
        new JsonSerializerOptions { PropertyNameCaseInsensitive = true });
    var app = config?.Apps.FirstOrDefault(candidate =>
        string.Equals(candidate.Name, appName, StringComparison.OrdinalIgnoreCase));
    if (app is null || string.IsNullOrWhiteSpace(app.Path)) {
        return Reject("app-selection", diagnostic);
    }

    rejectionStage = "path-isolation";
    var executablePath = Path.GetFullPath(app.Path, AppContext.BaseDirectory);
    var handlerDirectory = Path.TrimEndingDirectorySeparator(AppContext.BaseDirectory);
    var allowedRoot = Directory.GetParent(handlerDirectory)?.FullName;
    if (string.IsNullOrEmpty(allowedRoot)) {
        return Reject("allowed-root", diagnostic);
    }
    var relativeExecutablePath = Path.GetRelativePath(allowedRoot, executablePath);
    if (Path.IsPathRooted(relativeExecutablePath) ||
        string.Equals(relativeExecutablePath, "..", StringComparison.Ordinal) ||
        relativeExecutablePath.StartsWith(
            $"..{Path.DirectorySeparatorChar}",
            StringComparison.Ordinal) ||
        relativeExecutablePath.StartsWith(
            $"..{Path.AltDirectorySeparatorChar}",
            StringComparison.Ordinal)) {
        return Reject("path-isolation", diagnostic);
    }

    rejectionStage = "process-start";
    var startInfo = new ProcessStartInfo {
        FileName = executablePath,
        WorkingDirectory = Path.GetDirectoryName(executablePath) ?? AppContext.BaseDirectory,
        UseShellExecute = false,
    };
    var launchUrl = pageUrl;
    if (IsYoutubeHost(parsedUrl.Host)) {
        startInfo.ArgumentList.Add("--process-instance=multi");
        string? proxyValue;
        if (!string.IsNullOrWhiteSpace(config?.YoutubeProxy)) {
            // 显式配置优先：系统探测在“代理客户端只开局部代理、不写系统代理”的
            // 环境下会返回空，导致 YouTube 裸连挂死。
            proxyValue = NormalizeProxy(config.YoutubeProxy);
            if (proxyValue is null) {
                return Reject("youtube-proxy-config", diagnostic);
            }
        } else {
            proxyValue = ResolveSystemProxy(parsedUrl);
        }
        if (!string.IsNullOrEmpty(proxyValue)) {
            startInfo.ArgumentList.Add($"--http-proxy={proxyValue}");
        }
        launchUrl = $"ytdl://{pageUrl}";
    }
    startInfo.ArgumentList.Add(launchUrl);

    using var process = Process.Start(startInfo);
    if (process is null) {
        return Reject("process-start", diagnostic);
    }

    diagnostic.Write("accepted", "process-started");
    Console.WriteLine("Launch request accepted.");
    return 0;
} catch {
    return Reject(rejectionStage, diagnostic);
}

static int Reject(string stage, ProtocolSmokeDiagnostic diagnostic) {
    diagnostic.Write("rejected", stage);
    Console.Error.WriteLine("Launch request rejected.");
    return 1;
}

static bool IsYoutubeHost(string host) {
    var normalized = host.TrimEnd('.').ToLowerInvariant();
    return normalized == "youtu.be" ||
        normalized == "youtube.com" ||
        normalized.EndsWith(".youtube.com", StringComparison.Ordinal);
}

static string? NormalizeProxy(string value) {
    if (!Uri.TryCreate(value, UriKind.Absolute, out var parsed) ||
        string.IsNullOrEmpty(parsed.Host) ||
        parsed.Port <= 0 ||
        !string.IsNullOrEmpty(parsed.UserInfo) ||
        parsed.Scheme is not ("http" or "https" or "socks4" or "socks5")) {
        return null;
    }
    return new UriBuilder(parsed.Scheme, parsed.Host, parsed.Port)
        .Uri.GetComponents(UriComponents.SchemeAndServer, UriFormat.UriEscaped);
}

static string? ResolveSystemProxy(Uri destination) {
    try {
        var proxy = HttpClient.DefaultProxy;
        if (proxy.IsBypassed(destination)) {
            return null;
        }

        var resolved = proxy.GetProxy(destination);
        if (resolved is null ||
            resolved == destination ||
            !string.IsNullOrEmpty(resolved.UserInfo) ||
            resolved.Port <= 0 ||
            resolved.Scheme is not ("http" or "https" or "socks4" or "socks5")) {
            return null;
        }

        return new UriBuilder(resolved.Scheme, resolved.Host, resolved.Port)
            .Uri.GetComponents(UriComponents.SchemeAndServer, UriFormat.UriEscaped);
    } catch {
        return null;
    }
}

sealed class HandlerConfig {
    public List<AppConfig> Apps { get; init; } = [];
    public string YoutubeProxy { get; init; } = string.Empty;
}

sealed class AppConfig {
    public string Name { get; init; } = string.Empty;
    public string Path { get; init; } = string.Empty;
}

sealed class ProtocolSmokeDiagnostic {
    private readonly string? receiptPath;

    private ProtocolSmokeDiagnostic(string? receiptPath) {
        this.receiptPath = receiptPath;
    }

    public static ProtocolSmokeDiagnostic Arm(string baseDirectory) {
        var armPath = Path.Combine(
            baseDirectory,
            "handler-protocol-smoke.arm");
        if (!File.Exists(armPath)) {
            return new ProtocolSmokeDiagnostic(null);
        }

        try {
            File.Delete(armPath);
            return new ProtocolSmokeDiagnostic(Path.Combine(
                baseDirectory,
                "handler-protocol-smoke-receipt.json"));
        } catch {
            return new ProtocolSmokeDiagnostic(null);
        }
    }

    public void Write(string outcome, string stage) {
        if (receiptPath is null) {
            return;
        }

        try {
            File.WriteAllText(
                receiptPath,
                JsonSerializer.Serialize(new { outcome, stage }),
                new UTF8Encoding(encoderShouldEmitUTF8Identifier: false));
        } catch {
            // Diagnostic failures must not change protocol behavior.
        }
    }
}

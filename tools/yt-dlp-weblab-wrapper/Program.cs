using System.Diagnostics;
using System.Text.Json;

try {
    var baseDirectory = Path.TrimEndingDirectorySeparator(AppContext.BaseDirectory);
    var configPath = Path.Combine(baseDirectory, "config.json");
    var config = JsonSerializer.Deserialize<WrapperConfig>(
        File.ReadAllText(configPath),
        new JsonSerializerOptions { PropertyNameCaseInsensitive = true });
    if (config is null ||
        string.IsNullOrWhiteSpace(config.YtDlpPath) ||
        string.IsNullOrWhiteSpace(config.YoutubeCookiePath) ||
        string.IsNullOrWhiteSpace(config.JavaScriptRuntime) ||
        HasUnsafeCharacters(config.YoutubeCookiePath) ||
        HasUnsafeCharacters(config.JavaScriptRuntime)) {
        return Fail();
    }

    var allowedRoot = Directory.GetParent(baseDirectory)?.FullName;
    if (string.IsNullOrEmpty(allowedRoot)) {
        return Fail();
    }
    var ytDlpPath = Path.GetFullPath(config.YtDlpPath, baseDirectory);
    var relativeYtDlpPath = Path.GetRelativePath(allowedRoot, ytDlpPath);
    if (Path.IsPathRooted(relativeYtDlpPath) ||
        string.Equals(relativeYtDlpPath, "..", StringComparison.Ordinal) ||
        relativeYtDlpPath.StartsWith(
            $"..{Path.DirectorySeparatorChar}",
            StringComparison.Ordinal) ||
        relativeYtDlpPath.StartsWith(
            $"..{Path.AltDirectorySeparatorChar}",
            StringComparison.Ordinal) ||
        !File.Exists(ytDlpPath)) {
        return Fail();
    }

    if (HasUnsafeCharacters(config.BilibiliCookiePath)) {
        return Fail();
    }
    var youtubeCookiePath = Path.GetFullPath(config.YoutubeCookiePath);
    var forwardedArguments = args.ToList();
    if (forwardedArguments.Any(IsBilibiliUrl) &&
        !string.IsNullOrWhiteSpace(config.BilibiliCookiePath)) {
        var bilibiliCookiePath = Path.GetFullPath(config.BilibiliCookiePath);
        if (File.Exists(bilibiliCookiePath)) {
            InsertBeforePayload(forwardedArguments,
                ["--cookies", bilibiliCookiePath]);
        }
    }
    if (forwardedArguments.Any(IsYoutubeUrl)) {
        var additions = new List<string>();
        if (File.Exists(youtubeCookiePath)) {
            additions.Add("--cookies");
            additions.Add(youtubeCookiePath);
        }
        additions.Add("--js-runtimes");
        additions.Add(config.JavaScriptRuntime);

        InsertBeforePayload(forwardedArguments, additions);
    }

    var startInfo = new ProcessStartInfo {
        FileName = ytDlpPath,
        WorkingDirectory = Path.GetDirectoryName(ytDlpPath) ?? allowedRoot,
        UseShellExecute = false,
    };
    foreach (var argument in forwardedArguments) {
        startInfo.ArgumentList.Add(argument);
    }

    using var process = Process.Start(startInfo);
    if (process is null) {
        return Fail();
    }
    process.WaitForExit();
    return process.ExitCode;
} catch {
    return Fail();
}

static void InsertBeforePayload(List<string> arguments, List<string> additions) {
    var insertIndex = arguments.IndexOf("--");
    if (insertIndex < 0) {
        // 跳过紧跟在选项后面的取值（如 --proxy http://127.0.0.1:7897），
        // 否则会把插入点选在选项和它的值之间，拆散该选项。
        for (var index = 0; index < arguments.Count; index++) {
            if (IsHttpUrl(arguments[index]) &&
                (index == 0 ||
                 !arguments[index - 1].StartsWith('-'))) {
                insertIndex = index;
                break;
            }
        }
    }
    if (insertIndex < 0) {
        insertIndex = arguments.Count;
    }
    arguments.InsertRange(insertIndex, additions);
}

static bool IsBilibiliUrl(string value) {
    if (!Uri.TryCreate(value, UriKind.Absolute, out var parsedUrl) ||
        (parsedUrl.Scheme != Uri.UriSchemeHttp &&
         parsedUrl.Scheme != Uri.UriSchemeHttps)) {
        return false;
    }
    var hostname = parsedUrl.Host.ToLowerInvariant();
    return hostname == "bilibili.com" ||
        hostname.EndsWith(".bilibili.com", StringComparison.Ordinal);
}

static bool IsHttpUrl(string value) {
    return Uri.TryCreate(value, UriKind.Absolute, out var parsedUrl) &&
        (parsedUrl.Scheme == Uri.UriSchemeHttp ||
         parsedUrl.Scheme == Uri.UriSchemeHttps);
}

static bool IsYoutubeUrl(string value) {
    if (!Uri.TryCreate(value, UriKind.Absolute, out var parsedUrl) ||
        (parsedUrl.Scheme != Uri.UriSchemeHttp &&
         parsedUrl.Scheme != Uri.UriSchemeHttps)) {
        return false;
    }
    var hostname = parsedUrl.Host.ToLowerInvariant();
    return hostname == "youtu.be" ||
        hostname == "youtube.com" ||
        hostname.EndsWith(".youtube.com", StringComparison.Ordinal);
}

static bool HasUnsafeCharacters(string value) {
    return value.Any(character =>
        character <= '\u001f' || character == '\u007f');
}

static int Fail() {
    Console.Error.WriteLine("WebLab yt-dlp wrapper failed.");
    return 1;
}

sealed class WrapperConfig {
    public string YtDlpPath { get; init; } = string.Empty;
    public string YoutubeCookiePath { get; init; } = string.Empty;
    public string BilibiliCookiePath { get; init; } = string.Empty;
    public string JavaScriptRuntime { get; init; } = string.Empty;
}

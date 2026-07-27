using System.Buffers.Binary;
using System.Text;
using System.Text.Json;

const int MaximumMessageLength = 2 * 1024 * 1024;
const int MaximumCookieTextLength = 1024 * 1024;

try {
    var message = ReadMessage();
    var config = JsonSerializer.Deserialize<HostConfig>(
        File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "config.json")),
        new JsonSerializerOptions { PropertyNameCaseInsensitive = true });
    // site 缺省视为 youtube，与旧版扩展消息保持兼容。
    var site = string.IsNullOrEmpty(message?.Site) ? "youtube" : message!.Site;
    var baseDomain = site switch {
        "youtube" => "youtube.com",
        "bilibili" => "bilibili.com",
        _ => null,
    };
    var configuredPath = site switch {
        "youtube" => config?.OutputPath,
        "bilibili" => config?.BilibiliOutputPath,
        _ => null,
    };
    if (message?.Version != 1 ||
        config is null ||
        baseDomain is null ||
        string.IsNullOrWhiteSpace(configuredPath) ||
        HasUnsafeCharacters(configuredPath) ||
        !IsValidCookieText(message.CookiesText, baseDomain)) {
        WriteResponse(false);
        return 1;
    }

    var outputPath = Path.GetFullPath(configuredPath);
    var outputDirectory = Path.GetDirectoryName(outputPath);
    if (string.IsNullOrEmpty(outputDirectory)) {
        WriteResponse(false);
        return 1;
    }
    Directory.CreateDirectory(outputDirectory);
    var temporaryPath = Path.Combine(
        outputDirectory,
        $".{site}-cookies-{Guid.NewGuid():N}.tmp");
    try {
        File.WriteAllText(
            temporaryPath,
            message.CookiesText,
            new UTF8Encoding(encoderShouldEmitUTF8Identifier: false));
        File.Move(temporaryPath, outputPath, overwrite: true);
    } finally {
        if (File.Exists(temporaryPath)) {
            File.Delete(temporaryPath);
        }
    }

    WriteResponse(true);
    return 0;
} catch {
    WriteResponse(false);
    return 1;
}

static NativeMessage? ReadMessage() {
    using var input = Console.OpenStandardInput();
    var header = new byte[4];
    ReadExactly(input, header);
    var messageLength = BinaryPrimitives.ReadUInt32LittleEndian(header);
    if (messageLength == 0 || messageLength > MaximumMessageLength) {
        return null;
    }
    var payload = new byte[messageLength];
    ReadExactly(input, payload);
    return JsonSerializer.Deserialize<NativeMessage>(
        payload,
        new JsonSerializerOptions { PropertyNameCaseInsensitive = true });
}

static void ReadExactly(Stream input, byte[] buffer) {
    var offset = 0;
    while (offset < buffer.Length) {
        var read = input.Read(buffer, offset, buffer.Length - offset);
        if (read == 0) {
            throw new EndOfStreamException();
        }
        offset += read;
    }
}

static bool IsValidCookieText(string? text, string baseDomain) {
    if (string.IsNullOrEmpty(text) ||
        Encoding.UTF8.GetByteCount(text) > MaximumCookieTextLength ||
        text.Contains('\r') ||
        text.Contains('\0')) {
        return false;
    }
    var lines = text.Split('\n');
    if (lines.Length < 3 ||
        lines[0] != "# Netscape HTTP Cookie File" ||
        lines[1] != "# Generated locally for MPV WebLab. Do not share.") {
        return false;
    }

    for (var index = 2; index < lines.Length; index++) {
        var line = lines[index];
        if (line.Length == 0) {
            continue;
        }
        var fields = line.Split('\t');
        if (fields.Length != 7) {
            return false;
        }
        var domain = fields[0];
        const string httpOnlyPrefix = "#HttpOnly_";
        if (domain.StartsWith(httpOnlyPrefix, StringComparison.Ordinal)) {
            domain = domain[httpOnlyPrefix.Length..];
        } else if (domain.StartsWith('#')) {
            return false;
        }
        var normalizedDomain = domain.TrimStart('.').ToLowerInvariant();
        if (normalizedDomain != baseDomain &&
            !normalizedDomain.EndsWith("." + baseDomain, StringComparison.Ordinal)) {
            return false;
        }
    }
    return true;
}

static bool HasUnsafeCharacters(string value) {
    return value.Any(character =>
        character <= '\u001f' || character == '\u007f');
}

static void WriteResponse(bool ok) {
    try {
        var payload = JsonSerializer.SerializeToUtf8Bytes(new { ok });
        var header = new byte[4];
        BinaryPrimitives.WriteUInt32LittleEndian(header, (uint)payload.Length);
        using var output = Console.OpenStandardOutput();
        output.Write(header);
        output.Write(payload);
        output.Flush();
    } catch {
        // Native response failures must not reveal cookie data.
    }
}

sealed class NativeMessage {
    public int Version { get; init; }
    public string Site { get; init; } = string.Empty;
    public string CookiesText { get; init; } = string.Empty;
}

sealed class HostConfig {
    public string OutputPath { get; init; } = string.Empty;
    public string BilibiliOutputPath { get; init; } = string.Empty;
}

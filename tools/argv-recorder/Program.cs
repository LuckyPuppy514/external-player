using System.Text;
using System.Text.Json;

var recordPath = Environment.GetEnvironmentVariable("MPV_WEBLAB_ARGV_RECORD_PATH");
if (string.IsNullOrWhiteSpace(recordPath)) {
    const string syntheticUrl =
        "https://example.invalid/weblab-protocol-smoke?case=synthetic";
    var armPath = Path.Combine(AppContext.BaseDirectory, "protocol-smoke.arm");
    var receiptPath = Path.Combine(
        AppContext.BaseDirectory,
        "protocol-smoke-receipt.json");
    if (!File.Exists(armPath)) {
        return 2;
    }

    try {
        File.Delete(armPath);
        var exactSyntheticArgument =
            args.Length == 1 &&
            string.Equals(args[0], syntheticUrl, StringComparison.Ordinal);
        File.WriteAllText(
            receiptPath,
            JsonSerializer.Serialize(new {
                argumentCount = args.Length,
                exactSyntheticArgument,
            }),
            new UTF8Encoding(encoderShouldEmitUTF8Identifier: false));
        return exactSyntheticArgument ? 0 : 4;
    } catch {
        return 3;
    }
}

try {
    var fullRecordPath = Path.GetFullPath(recordPath);
    var directory = Path.GetDirectoryName(fullRecordPath);
    if (!string.IsNullOrEmpty(directory)) {
        Directory.CreateDirectory(directory);
    }

    File.WriteAllText(
        fullRecordPath,
        JsonSerializer.Serialize(args),
        new UTF8Encoding(encoderShouldEmitUTF8Identifier: false));
    return 0;
} catch {
    return 3;
}

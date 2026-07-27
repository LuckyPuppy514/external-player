using System.Net;
using System.Text;
using System.Text.Json;

namespace BilibiliLiveTimeshift;

internal static class VodDanmakuExporter
{
    private const string UserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/131.0 Safari/537.36";

    public static bool IsRequest(IReadOnlyList<string> args) =>
        args.Any(argument => argument.Equals("--vod-danmaku-cid", StringComparison.OrdinalIgnoreCase));

    public static async Task<int> RunAsync(string[] args)
    {
        var values = ParseArguments(args);
        if (!long.TryParse(values.GetValueOrDefault("vod-danmaku-cid"), out var cid) || cid <= 0)
            throw new ArgumentException("--vod-danmaku-cid is required");
        if (!int.TryParse(values.GetValueOrDefault("segments"), out var segmentCount)) segmentCount = 1;
        segmentCount = Math.Clamp(segmentCount, 1, 2000);
        var output = values.GetValueOrDefault("output", string.Empty);
        if (string.IsNullOrWhiteSpace(output)) throw new ArgumentException("--output is required");
        output = Path.GetFullPath(output);
        Directory.CreateDirectory(Path.GetDirectoryName(output)!);

        var handler = new SocketsHttpHandler
        {
            AutomaticDecompression = DecompressionMethods.All,
            ConnectTimeout = TimeSpan.FromSeconds(10),
            PooledConnectionLifetime = TimeSpan.FromMinutes(5)
        };
        using var http = new HttpClient(handler) { Timeout = TimeSpan.FromSeconds(20) };
        http.DefaultRequestHeaders.UserAgent.ParseAdd(UserAgent);
        http.DefaultRequestHeaders.Referrer = new Uri("https://www.bilibili.com/");
        var cookie = CookieUtil.ReadNetscapeCookieHeader(values.GetValueOrDefault("cookie-file", string.Empty));
        if (!string.IsNullOrWhiteSpace(cookie)) http.DefaultRequestHeaders.TryAddWithoutValidation("Cookie", cookie);

        var segments = new List<DanmakuEvent>[segmentCount];
        await Parallel.ForEachAsync(
            Enumerable.Range(1, segmentCount),
            new ParallelOptions { MaxDegreeOfParallelism = 6 },
            async (segmentIndex, cancellationToken) =>
            {
                var url = $"https://api.bilibili.com/x/v2/dm/web/seg.so?type=1&oid={cid}&segment_index={segmentIndex}";
                using var response = await http.GetAsync(url, cancellationToken);
                response.EnsureSuccessStatusCode();
                var payload = await response.Content.ReadAsByteArrayAsync(cancellationToken);
                segments[segmentIndex - 1] = BilibiliDanmakuProtobuf.ParseSegment(payload);
            });

        var events = segments
            .Where(segment => segment is not null)
            .SelectMany(segment => segment!)
            .OrderBy(item => item.Time)
            .ThenBy(item => item.Id)
            .ToList();
        var temporary = output + ".tmp";
        await using (var file = new FileStream(temporary, FileMode.Create, FileAccess.Write, FileShare.Read,
            64 * 1024, FileOptions.Asynchronous | FileOptions.SequentialScan))
        await using (var writer = new StreamWriter(file, new UTF8Encoding(false)))
            foreach (var item in events)
                await writer.WriteLineAsync(JsonSerializer.Serialize(item));
        File.Move(temporary, output, overwrite: true);
        Console.WriteLine(JsonSerializer.Serialize(new { cid, segments = segmentCount, count = events.Count, output }));
        return 0;
    }

    private static Dictionary<string, string> ParseArguments(IReadOnlyList<string> args)
    {
        var values = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        for (var index = 0; index < args.Count; index++)
        {
            if (!args[index].StartsWith("--", StringComparison.Ordinal)) continue;
            var key = args[index][2..];
            var value = index + 1 < args.Count && !args[index + 1].StartsWith("--", StringComparison.Ordinal)
                ? args[++index]
                : "true";
            values[key] = value;
        }
        return values;
    }
}

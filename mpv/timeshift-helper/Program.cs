using System.Diagnostics;
using System.Globalization;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace BilibiliLiveTimeshift;

internal static class Program
{
    public static async Task<int> Main(string[] args)
    {
        Console.OutputEncoding = Encoding.UTF8;
        try
        {
            if (VodDanmakuExporter.IsRequest(args)) return await VodDanmakuExporter.RunAsync(args);
            var options = ServiceOptions.Parse(args);
            PrepareHiddenRoot(options.CacheRoot);
            CleanupStaleSessions(options);

            await using var service = new TimeshiftService(options);
            Console.CancelKeyPress += (_, eventArgs) =>
            {
                eventArgs.Cancel = true;
                service.RequestStop(deleteCache: false);
            };
            await service.RunAsync();
            return 0;
        }
        catch (Exception exception)
        {
            Console.Error.WriteLine(exception);
            return 1;
        }
    }

    private static void PrepareHiddenRoot(string path)
    {
        Directory.CreateDirectory(path);
        try
        {
            var attributes = File.GetAttributes(path);
            File.SetAttributes(path, attributes | FileAttributes.Hidden);
        }
        catch
        {
            // The service can still work if the filesystem does not support Hidden.
        }
    }

    private static void CleanupStaleSessions(ServiceOptions options)
    {
        foreach (var directory in Directory.EnumerateDirectories(options.CacheRoot, "session-*"))
        {
            try
            {
                var ownerFile = Path.Combine(directory, "owner.pid");
                var ownerPid = File.Exists(ownerFile)
                    && int.TryParse(File.ReadAllText(ownerFile).Trim(), out var parsed)
                        ? parsed
                        : -1;
                var age = DateTime.UtcNow - Directory.GetLastWriteTimeUtc(directory);
                if (!ProcessUtil.IsRunning(ownerPid) && age >= options.DeleteDelay)
                {
                    Directory.Delete(directory, recursive: true);
                }
            }
            catch
            {
                // A live helper or antivirus may currently own the directory.
            }
        }
    }
}

internal sealed record ServiceOptions(
    long RoomId,
    int InitialQuality,
    string CacheRoot,
    string CookieFile,
    int OwnerPid,
    int Port,
    TimeSpan Retention,
    TimeSpan DeleteDelay)
{
    public static ServiceOptions Parse(string[] args)
    {
        var values = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        for (var index = 0; index < args.Length; index++)
        {
            if (!args[index].StartsWith("--", StringComparison.Ordinal)) continue;
            var key = args[index][2..];
            var value = index + 1 < args.Length && !args[index + 1].StartsWith("--", StringComparison.Ordinal)
                ? args[++index]
                : "true";
            values[key] = value;
        }

        static int IntValue(Dictionary<string, string> source, string key, int fallback) =>
            source.TryGetValue(key, out var value) && int.TryParse(value, out var parsed) ? parsed : fallback;
        static long LongValue(Dictionary<string, string> source, string key, long fallback) =>
            source.TryGetValue(key, out var value) && long.TryParse(value, out var parsed) ? parsed : fallback;

        var roomId = LongValue(values, "room-id", 0);
        var cacheRoot = values.GetValueOrDefault("cache-root", @"E:\.mpv-bilibili-timeshift");
        var ownerPid = IntValue(values, "owner-pid", 0);
        if (roomId <= 0) throw new ArgumentException("--room-id is required");
        if (ownerPid <= 0) throw new ArgumentException("--owner-pid is required");

        return new ServiceOptions(
            RoomId: roomId,
            InitialQuality: IntValue(values, "initial-quality", 10000),
            CacheRoot: Path.GetFullPath(cacheRoot),
            CookieFile: values.GetValueOrDefault("cookie-file", string.Empty),
            OwnerPid: ownerPid,
            Port: IntValue(values, "port", 0),
            Retention: TimeSpan.FromSeconds(IntValue(values, "retention-seconds", 4 * 60 * 60)),
            DeleteDelay: TimeSpan.FromSeconds(IntValue(values, "delete-delay-seconds", 15 * 60)));
    }
}

internal sealed class TimeshiftService : IAsyncDisposable
{
    private const string UserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/131.0 Safari/537.36";
    private const double MinimumReadySeconds = 12;
    private const double LiveEdgeDelaySeconds = 6;
    private readonly ServiceOptions _options;
    private readonly CancellationTokenSource _stop = new();
    private readonly HttpClient _http;
    private readonly object _gate = new();
    private readonly List<CachedSegment> _segments = [];
    private readonly Dictionary<string, string> _maps = new(StringComparer.Ordinal);
    private readonly string _sessionDirectory;
    private readonly string _segmentDirectory;
    private readonly string _controlFile;
    private readonly string _logFile;
    private readonly string _danmakuFile;
    private readonly string _cookieHeader;
    private readonly object _danmakuGate = new();
    private readonly DateTime _danmakuOriginUtc = DateTime.UtcNow;
    private StreamWriter? _danmakuWriter;
    private TcpListener? _listener;
    private Task? _serverTask;
    private Task? _pollTask;
    private Task? _lifecycleTask;
    private Task? _danmakuTask;
    private long _nextLocalSequence;
    private long? _lastUpstreamSequence;
    private int _removedDiscontinuities;
    private int _desiredQuality;
    private int _currentQuality;
    private int _resolvedForQuality = -1;
    private int _lineHint;
    private int _currentLine;
    private string _currentFormat = string.Empty;
    private string _currentCodec = string.Empty;
    private Uri? _upstreamPlaylist;
    private DateTime _resolveAfterUtc = DateTime.MinValue;
    private DateTime _sourceChangedUtc = DateTime.MinValue;
    private DateTime _lastIndexPersistUtc = DateTime.MinValue;
    private double _targetDuration = 2;
    private bool _pendingDiscontinuity;
    private bool _sourceSwitchPending;
    private bool _ready;
    private bool _ownerExited;
    private bool _deleteCacheOnExit;
    private string _lastError = string.Empty;
    private Dictionary<int, string> _availableQualities = [];
    private long _nextDanmakuId;
    private long _danmakuCount;
    private long _danmakuRateSecond = -1;
    private int _danmakuRateCount;

    public TimeshiftService(ServiceOptions options)
    {
        _options = options;
        _desiredQuality = options.InitialQuality;
        var timestamp = DateTime.Now.ToString("yyyyMMdd-HHmmss", CultureInfo.InvariantCulture);
        _sessionDirectory = Path.Combine(options.CacheRoot, $"session-{options.OwnerPid}-{timestamp}");
        _segmentDirectory = Path.Combine(_sessionDirectory, "segments");
        _controlFile = Path.Combine(options.CacheRoot, $"control-{options.OwnerPid}.json");
        _logFile = Path.Combine(_sessionDirectory, "service.log");
        _danmakuFile = Path.Combine(_sessionDirectory, "danmaku.jsonl");
        Directory.CreateDirectory(_segmentDirectory);
        File.WriteAllText(Path.Combine(_sessionDirectory, "owner.pid"), options.OwnerPid.ToString(CultureInfo.InvariantCulture));

        var handler = new SocketsHttpHandler
        {
            AutomaticDecompression = DecompressionMethods.All,
            ConnectTimeout = TimeSpan.FromSeconds(10),
            PooledConnectionLifetime = TimeSpan.FromMinutes(10)
        };
        _http = new HttpClient(handler) { Timeout = TimeSpan.FromSeconds(20) };
        _http.DefaultRequestHeaders.UserAgent.ParseAdd(UserAgent);
        _http.DefaultRequestHeaders.Referrer = new Uri($"https://live.bilibili.com/{options.RoomId}");
        _cookieHeader = CookieUtil.ReadNetscapeCookieHeader(options.CookieFile);
        if (!string.IsNullOrWhiteSpace(_cookieHeader)) _http.DefaultRequestHeaders.TryAddWithoutValidation("Cookie", _cookieHeader);
        var danmakuStream = new FileStream(_danmakuFile, FileMode.Create, FileAccess.Write,
            FileShare.ReadWrite | FileShare.Delete, 64 * 1024, FileOptions.SequentialScan);
        _danmakuWriter = new StreamWriter(danmakuStream, new UTF8Encoding(false)) { AutoFlush = true };
    }

    public async Task RunAsync()
    {
        _listener = new TcpListener(IPAddress.Loopback, _options.Port);
        _listener.Start();
        var port = ((IPEndPoint)_listener.LocalEndpoint).Port;
        WriteControlFile(port);
        Log($"started room={_options.RoomId} owner={_options.OwnerPid} port={port} retain={_options.Retention}");

        _serverTask = ServeAsync(_stop.Token);
        _pollTask = PollUpstreamAsync(_stop.Token);
        _lifecycleTask = MonitorLifecycleAsync(_stop.Token);
        _danmakuTask = PollDanmakuAsync(_stop.Token);

        try
        {
            await Task.WhenAll(_serverTask, _pollTask, _lifecycleTask, _danmakuTask);
        }
        catch (OperationCanceledException) when (_stop.IsCancellationRequested)
        {
        }
        finally
        {
            _listener.Stop();
            TryDeleteOwnControlFile();
            CloseDanmakuWriter();
            if (_deleteCacheOnExit)
            {
                await Task.Delay(250);
                TryDeleteDirectory(_sessionDirectory);
            }
        }
    }

    public void RequestStop(bool deleteCache)
    {
        _deleteCacheOnExit |= deleteCache;
        _stop.Cancel();
        try { _listener?.Stop(); } catch { }
    }

    private async Task PollDanmakuAsync(CancellationToken cancellationToken)
    {
        while (!cancellationToken.IsCancellationRequested)
        {
            if (_ownerExited)
            {
                await Task.Delay(TimeSpan.FromSeconds(1), cancellationToken);
                continue;
            }
            using var sessionStop = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
            var monitor = Task.Run(async () =>
            {
                while (!sessionStop.IsCancellationRequested && !_ownerExited)
                    await Task.Delay(TimeSpan.FromSeconds(1), sessionStop.Token);
                if (_ownerExited) sessionStop.Cancel();
            }, CancellationToken.None);
            try
            {
                var currentCookieHeader = CookieUtil.ReadNetscapeCookieHeader(_options.CookieFile);
                if (string.IsNullOrWhiteSpace(currentCookieHeader)) currentCookieHeader = _cookieHeader;
                var client = new LiveDanmakuClient(_http, _options.RoomId, currentCookieHeader);
                await client.RunSessionAsync(AppendDanmaku, Log, sessionStop.Token);
            }
            catch (OperationCanceledException) when (sessionStop.IsCancellationRequested)
            {
            }
            catch (Exception exception)
            {
                Log("danmaku connection error: " + exception.Message);
            }
            finally
            {
                sessionStop.Cancel();
                try { await monitor; } catch (OperationCanceledException) { }
            }
            if (!cancellationToken.IsCancellationRequested && !_ownerExited)
                await Task.Delay(TimeSpan.FromSeconds(3), cancellationToken);
        }
    }

    private void AppendDanmaku(IReadOnlyList<LiveDanmakuMessage> messages)
    {
        lock (_danmakuGate)
        {
            if (_danmakuWriter is null) return;
            foreach (var message in messages)
            {
                var timeline = Math.Max(0, (message.ReceivedUtc - _danmakuOriginUtc).TotalSeconds);
                var rateSecond = (long)Math.Floor(timeline);
                if (rateSecond != _danmakuRateSecond)
                {
                    _danmakuRateSecond = rateSecond;
                    _danmakuRateCount = 0;
                }
                if (_danmakuRateCount >= 20) continue;
                _danmakuRateCount++;
                var item = new DanmakuEvent(
                    Interlocked.Increment(ref _nextDanmakuId),
                    Math.Round(timeline, 3),
                    message.Mode,
                    message.FontSize,
                    message.Color,
                    message.Text);
                _danmakuWriter.WriteLine(JsonSerializer.Serialize(item));
                Interlocked.Increment(ref _danmakuCount);
            }
        }
    }

    private void CloseDanmakuWriter()
    {
        lock (_danmakuGate)
        {
            _danmakuWriter?.Dispose();
            _danmakuWriter = null;
        }
    }

    private async Task PollUpstreamAsync(CancellationToken cancellationToken)
    {
        while (!cancellationToken.IsCancellationRequested)
        {
            if (_ownerExited)
            {
                await Task.Delay(TimeSpan.FromSeconds(2), cancellationToken);
                continue;
            }

            try
            {
                var requestedQuality = Volatile.Read(ref _desiredQuality);
                if (_upstreamPlaylist is null || _resolvedForQuality != requestedQuality || DateTime.UtcNow >= _resolveAfterUtc)
                {
                    var playInfo = await ResolvePlayInfoAsync(requestedQuality, cancellationToken);
                    var sourceChanged = _upstreamPlaylist is not null
                        && (_currentQuality != playInfo.ActualQuality
                            || _currentFormat != playInfo.Format
                            || _currentCodec != playInfo.Codec
                            || _currentLine != playInfo.LineIndex);
                    var decoderChanged = _upstreamPlaylist is not null
                        && (_currentFormat != playInfo.Format
                            || _currentCodec != playInfo.Codec);
                    _upstreamPlaylist = playInfo.Url;
                    _currentQuality = playInfo.ActualQuality;
                    _resolvedForQuality = requestedQuality;
                    _currentFormat = playInfo.Format;
                    _currentCodec = playInfo.Codec;
                    _currentLine = playInfo.LineIndex;
                    _availableQualities = playInfo.AvailableQualities;
                    _resolveAfterUtc = DateTime.UtcNow.AddMinutes(25);
                    if (sourceChanged)
                    {
                        _pendingDiscontinuity |= decoderChanged;
                        _sourceSwitchPending = true;
                        _sourceChangedUtc = DateTime.UtcNow;
                        Log($"quality source changed requested={requestedQuality} actual={_currentQuality} "
                            + $"{_currentFormat}/{_currentCodec} line={_currentLine} discontinuity={decoderChanged}");
                    }
                }

                var parsed = await FetchPlaylistAsync(_upstreamPlaylist, cancellationToken);
                if (parsed.VariantUrl is not null)
                {
                    _upstreamPlaylist = parsed.VariantUrl;
                    continue;
                }
                _targetDuration = Math.Max(0.5, parsed.TargetDuration);
                await AppendNewSegmentsAsync(parsed, cancellationToken);
                SetError(string.Empty);
                await Task.Delay(TimeSpan.FromSeconds(Math.Clamp(_targetDuration / 2, 0.5, 2)), cancellationToken);
            }
            catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
            {
                break;
            }
            catch (Exception exception)
            {
                SetError(exception.Message);
                Log("poll error: " + exception.Message);
                _lineHint = (_lineHint + 1) % 8;
                Log($"switching CDN line hint to {_lineHint}");
                _resolveAfterUtc = DateTime.MinValue;
                await Task.Delay(TimeSpan.FromSeconds(2), cancellationToken);
            }
        }
    }

    private async Task<PlayInfo> ResolvePlayInfoAsync(int requestedQuality, CancellationToken cancellationToken)
    {
        var api = "https://api.live.bilibili.com/xlive/web-room/v2/index/getRoomPlayInfo"
            + $"?room_id={_options.RoomId}&qn={requestedQuality}&protocol=0,1&format=0,1,2&codec=0,1"
            + "&mask=0&no_playurl=0&platform=web&ptype=8&dolby=5&panorama=1";
        using var response = await _http.GetAsync(api, cancellationToken);
        response.EnsureSuccessStatusCode();
        await using var stream = await response.Content.ReadAsStreamAsync(cancellationToken);
        using var document = await JsonDocument.ParseAsync(stream, cancellationToken: cancellationToken);
        var root = document.RootElement;
        if (root.GetProperty("code").GetInt32() != 0)
            throw new InvalidOperationException(root.TryGetProperty("message", out var message) ? message.GetString() : "Bilibili API error");
        var data = root.GetProperty("data");
        if (data.GetProperty("live_status").GetInt32() != 1) throw new InvalidOperationException("直播间当前未开播");
        var playUrl = data.GetProperty("playurl_info").GetProperty("playurl");

        var qualityNames = new Dictionary<int, string>();
        if (playUrl.TryGetProperty("g_qn_desc", out var descriptions))
        {
            foreach (var description in descriptions.EnumerateArray())
                qualityNames[description.GetProperty("qn").GetInt32()] = description.GetProperty("desc").GetString() ?? string.Empty;
        }

        var candidates = new List<StreamCandidate>();
        var available = new HashSet<int>();
        foreach (var streamNode in playUrl.GetProperty("stream").EnumerateArray())
        {
            var protocol = streamNode.GetProperty("protocol_name").GetString() ?? string.Empty;
            foreach (var formatNode in streamNode.GetProperty("format").EnumerateArray())
            {
                var format = formatNode.GetProperty("format_name").GetString() ?? string.Empty;
                foreach (var codecNode in formatNode.GetProperty("codec").EnumerateArray())
                {
                    var codec = codecNode.GetProperty("codec_name").GetString() ?? string.Empty;
                    var quality = codecNode.GetProperty("current_qn").GetInt32();
                    if (codecNode.TryGetProperty("accept_qn", out var accepted))
                        foreach (var item in accepted.EnumerateArray()) available.Add(item.GetInt32());
                    available.Add(quality);
                    if (!codecNode.TryGetProperty("url_info", out var urlInfos) || urlInfos.GetArrayLength() == 0) continue;
                    var baseUrl = codecNode.GetProperty("base_url").GetString();
                    if (baseUrl is null) continue;
                    var targetLine = _lineHint % urlInfos.GetArrayLength();
                    for (var lineIndex = 0; lineIndex < urlInfos.GetArrayLength(); lineIndex++)
                    {
                        var urlInfo = urlInfos[lineIndex];
                        var host = urlInfo.GetProperty("host").GetString();
                        var extra = urlInfo.GetProperty("extra").GetString();
                        if (host is null) continue;
                        var score = quality == requestedQuality ? 10000 : quality / 100.0;
                        if (protocol == "http_hls") score += 1000;
                        if (format == "ts") score += 500;
                        if (codec == "avc") score += 200;
                        if (lineIndex == targetLine) score += 50;
                        score -= lineIndex;
                        candidates.Add(new StreamCandidate(
                            new Uri(host + baseUrl + extra), quality, protocol, format, codec, lineIndex, score));
                    }
                }
            }
        }

        var selected = candidates
            .Where(candidate => candidate.Protocol == "http_hls")
            .OrderByDescending(candidate => candidate.Score)
            .FirstOrDefault() ?? throw new InvalidOperationException("没有取得可用 HLS 直播流");
        var availableNames = available.ToDictionary(
            quality => quality,
            quality => qualityNames.GetValueOrDefault(quality, quality.ToString(CultureInfo.InvariantCulture)));
        return new PlayInfo(
            selected.Url, selected.Quality, selected.Format, selected.Codec, selected.LineIndex, availableNames);
    }

    private async Task<ParsedPlaylist> FetchPlaylistAsync(Uri url, CancellationToken cancellationToken)
    {
        using var response = await _http.GetAsync(url, cancellationToken);
        response.EnsureSuccessStatusCode();
        var content = await response.Content.ReadAsStringAsync(cancellationToken);
        return PlaylistParser.Parse(url, content);
    }

    private async Task AppendNewSegmentsAsync(ParsedPlaylist playlist, CancellationToken cancellationToken)
    {
        if (playlist.Segments.Count == 0) return;
        List<SourceSegment> additions;
        if (_lastUpstreamSequence is null)
        {
            additions = playlist.Segments.TakeLast(Math.Min(3, playlist.Segments.Count)).ToList();
        }
        else
        {
            additions = playlist.Segments.Where(segment => segment.Sequence > _lastUpstreamSequence.Value).ToList();
            if (additions.Count == 0 && _sourceSwitchPending
                && DateTime.UtcNow - _sourceChangedUtc > TimeSpan.FromSeconds(12))
            {
                var latest = playlist.Segments[^1];
                _lastUpstreamSequence = latest.Sequence - 1;
                additions = [latest];
            }
        }

        var insertedDiscontinuity = false;
        foreach (var source in additions)
        {
            cancellationToken.ThrowIfCancellationRequested();
            string? mapFile = null;
            if (source.MapUrl is not null) mapFile = await EnsureMapAsync(source.MapUrl, cancellationToken);

            var localSequence = _nextLocalSequence++;
            var addedUtc = DateTime.UtcNow;
            var extension = Path.GetExtension(source.Url.AbsolutePath);
            if (string.IsNullOrWhiteSpace(extension) || extension.Length > 8) extension = ".bin";
            var localStamp = addedUtc.ToLocalTime().ToString("yyyy-MM-dd_HH-mm-ss", CultureInfo.InvariantCulture);
            var fileName = $"{localStamp}_{localSequence:D6}{extension}";
            var path = Path.Combine(_segmentDirectory, fileName);
            await DownloadFileAsync(source.Url, path, cancellationToken);

            var cached = new CachedSegment(
                LocalSequence: localSequence,
                UpstreamSequence: source.Sequence,
                Duration: source.Duration > 0 ? source.Duration : _targetDuration,
                FileName: fileName,
                MapFileName: mapFile,
                Discontinuity: _pendingDiscontinuity || source.Discontinuity,
                Quality: _currentQuality,
                AddedUtc: addedUtc);
            insertedDiscontinuity |= cached.Discontinuity;
            _pendingDiscontinuity = false;
            lock (_gate)
            {
                _segments.Add(cached);
                _ready = _segments.Sum(segment => segment.Duration) >= MinimumReadySeconds;
            }
            _lastUpstreamSequence = source.Sequence;
        }
        if (additions.Count > 0) _sourceSwitchPending = false;

        TrimCache();
        PersistIndex(force: insertedDiscontinuity);
    }

    private async Task<string> EnsureMapAsync(Uri mapUrl, CancellationToken cancellationToken)
    {
        var key = mapUrl.AbsoluteUri;
        lock (_gate)
            if (_maps.TryGetValue(key, out var existing)) return existing;

        var fileName = $"map-{Math.Abs(StringComparer.Ordinal.GetHashCode(key)):X8}.m4s";
        await DownloadFileAsync(mapUrl, Path.Combine(_segmentDirectory, fileName), cancellationToken);
        lock (_gate) _maps[key] = fileName;
        return fileName;
    }

    private async Task DownloadFileAsync(Uri url, string destination, CancellationToken cancellationToken)
    {
        var temporary = destination + ".part";
        using var response = await _http.GetAsync(url, HttpCompletionOption.ResponseHeadersRead, cancellationToken);
        response.EnsureSuccessStatusCode();
        await using (var input = await response.Content.ReadAsStreamAsync(cancellationToken))
        await using (var output = new FileStream(temporary, FileMode.Create, FileAccess.Write, FileShare.Read, 1024 * 128, true))
            await input.CopyToAsync(output, cancellationToken);
        File.Move(temporary, destination, overwrite: true);
    }

    private void TrimCache()
    {
        List<CachedSegment> removed = [];
        lock (_gate)
        {
            var duration = _segments.Sum(segment => segment.Duration);
            while (_segments.Count > 3 && duration > _options.Retention.TotalSeconds)
            {
                var item = _segments[0];
                _segments.RemoveAt(0);
                duration -= item.Duration;
                if (item.Discontinuity) _removedDiscontinuities++;
                removed.Add(item);
            }
        }

        foreach (var item in removed) TryDelete(Path.Combine(_segmentDirectory, item.FileName));
        var referencedMaps = new HashSet<string>(
            SnapshotSegments().Where(segment => segment.MapFileName is not null).Select(segment => segment.MapFileName!),
            StringComparer.OrdinalIgnoreCase);
        foreach (var map in Directory.EnumerateFiles(_segmentDirectory, "map-*.m4s"))
            if (!referencedMaps.Contains(Path.GetFileName(map))) TryDelete(map);
    }

    private async Task ServeAsync(CancellationToken cancellationToken)
    {
        while (!cancellationToken.IsCancellationRequested)
        {
            TcpClient client;
            try
            {
                client = await _listener!.AcceptTcpClientAsync(cancellationToken);
            }
            catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
            {
                break;
            }
            catch (ObjectDisposedException) when (cancellationToken.IsCancellationRequested)
            {
                break;
            }
            _ = Task.Run(() => HandleClientAsync(client, cancellationToken), cancellationToken);
        }
    }

    private async Task HandleClientAsync(TcpClient client, CancellationToken cancellationToken)
    {
        using (client)
        {
            client.NoDelay = true;
            await using var network = client.GetStream();
            using var reader = new StreamReader(network, Encoding.ASCII, false, 8192, leaveOpen: true);
            var requestLine = await reader.ReadLineAsync(cancellationToken);
            if (string.IsNullOrWhiteSpace(requestLine)) return;
            var parts = requestLine.Split(' ', 3);
            if (parts.Length < 2 || !parts[0].Equals("GET", StringComparison.OrdinalIgnoreCase))
            {
                await WriteTextAsync(network, 405, "Method Not Allowed", "text/plain", "GET only", cancellationToken);
                return;
            }

            var headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            while (true)
            {
                var line = await reader.ReadLineAsync(cancellationToken);
                if (string.IsNullOrEmpty(line)) break;
                var colon = line.IndexOf(':');
                if (colon > 0) headers[line[..colon].Trim()] = line[(colon + 1)..].Trim();
            }

            var target = new Uri("http://127.0.0.1" + parts[1]);
            var path = target.AbsolutePath;
            if (path is "/" or "/health")
            {
                await WriteTextAsync(network, 200, "OK", "text/plain; charset=utf-8", "ok", cancellationToken);
            }
            else if (path == "/live.m3u8")
            {
                var manifest = BuildManifest();
                await WriteTextAsync(network, manifest is null ? 503 : 200, manifest is null ? "Not Ready" : "OK",
                    "application/vnd.apple.mpegurl", manifest ?? "#EXTM3U\n", cancellationToken,
                    extraHeaders: ["Cache-Control: no-store"]);
            }
            else if (path == "/api/status")
            {
                await WriteJsonAsync(network, BuildStatus(), cancellationToken);
            }
            else if (path == "/api/quality")
            {
                var query = ParseQuery(target.Query);
                if (!query.TryGetValue("qn", out var qnValue) || !int.TryParse(qnValue, out var qn) || qn <= 0)
                {
                    await WriteTextAsync(network, 400, "Bad Request", "text/plain", "missing qn", cancellationToken);
                }
                else
                {
                    Volatile.Write(ref _desiredQuality, qn);
                    _resolveAfterUtc = DateTime.MinValue;
                    await WriteJsonAsync(network, new { accepted = true, requested_quality = qn }, cancellationToken);
                }
            }
            else if (path == "/api/detach")
            {
                _ownerExited = true;
                Log("MPV detached from this timeshift session; upstream fetching paused");
                await WriteJsonAsync(network, new { detached = true }, cancellationToken);
            }
            else if (path.StartsWith("/segments/", StringComparison.Ordinal))
            {
                var fileName = Path.GetFileName(Uri.UnescapeDataString(path));
                var filePath = Path.Combine(_segmentDirectory, fileName);
                if (!File.Exists(filePath))
                    await WriteTextAsync(network, 404, "Not Found", "text/plain", "not found", cancellationToken);
                else
                    await WriteFileAsync(network, filePath, headers.GetValueOrDefault("Range"), cancellationToken);
            }
            else
            {
                await WriteTextAsync(network, 404, "Not Found", "text/plain", "not found", cancellationToken);
            }
        }
    }

    private string? BuildManifest()
    {
        var segments = SnapshotSegments();
        if (segments.Count == 0) return null;
        int removedDiscontinuities;
        lock (_gate) removedDiscontinuities = _removedDiscontinuities;
        var target = Math.Max(1, (int)Math.Ceiling(segments.Max(segment => segment.Duration)));
        var builder = new StringBuilder();
        builder.AppendLine("#EXTM3U");
        builder.AppendLine("#EXT-X-VERSION:7");
        builder.AppendLine($"#EXT-X-TARGETDURATION:{target}");
        builder.AppendLine($"#EXT-X-MEDIA-SEQUENCE:{segments[0].LocalSequence}");
        builder.AppendLine($"#EXT-X-DISCONTINUITY-SEQUENCE:{removedDiscontinuities}");
        builder.AppendLine("#EXT-X-PLAYLIST-TYPE:EVENT");
        builder.AppendLine("#EXT-X-INDEPENDENT-SEGMENTS");
        builder.AppendLine($"#EXT-X-START:TIME-OFFSET=-{LiveEdgeDelaySeconds.ToString("0.0", CultureInfo.InvariantCulture)},PRECISE=NO");
        string? lastMap = null;
        foreach (var segment in segments)
        {
            if (segment.Discontinuity) builder.AppendLine("#EXT-X-DISCONTINUITY");
            if (segment.MapFileName is not null && segment.MapFileName != lastMap)
            {
                builder.AppendLine($"#EXT-X-MAP:URI=\"segments/{Uri.EscapeDataString(segment.MapFileName)}\"");
                lastMap = segment.MapFileName;
            }
            builder.AppendLine($"#EXTINF:{segment.Duration.ToString("0.###", CultureInfo.InvariantCulture)},");
            builder.AppendLine($"segments/{Uri.EscapeDataString(segment.FileName)}");
        }
        return builder.ToString();
    }

    private object BuildStatus()
    {
        var segments = SnapshotSegments();
        return new
        {
            ready = _ready,
            room_id = _options.RoomId,
            requested_quality = Volatile.Read(ref _desiredQuality),
            resolved_for_quality = _resolvedForQuality,
            current_quality = _currentQuality,
            last_segment_quality = segments.Count > 0 ? segments[^1].Quality : 0,
            format = _currentFormat,
            codec = _currentCodec,
            line = _currentLine,
            cached_seconds = segments.Sum(segment => segment.Duration),
            segment_count = segments.Count,
            retention_seconds = _options.Retention.TotalSeconds,
            delete_delay_seconds = _options.DeleteDelay.TotalSeconds,
            owner_exited = _ownerExited,
            cache_directory = _sessionDirectory,
            available_qualities = _availableQualities,
            danmaku_count = Interlocked.Read(ref _danmakuCount),
            danmaku_file = _danmakuFile,
            error = _lastError
        };
    }

    private async Task MonitorLifecycleAsync(CancellationToken cancellationToken)
    {
        DateTime? noMpvSince = null;
        while (!cancellationToken.IsCancellationRequested)
        {
            if (!_ownerExited && !ProcessUtil.IsRunning(_options.OwnerPid))
            {
                _ownerExited = true;
                Log("owner MPVNET exited; upstream fetching paused");
            }

            if (_ownerExited)
            {
                if (ProcessUtil.AnyMpvnetRunning())
                {
                    noMpvSince = null;
                }
                else
                {
                    noMpvSince ??= DateTime.UtcNow;
                    if (DateTime.UtcNow - noMpvSince >= _options.DeleteDelay)
                    {
                        Log("all MPVNET processes absent for delete delay; removing cache");
                        _deleteCacheOnExit = true;
                        RequestStop(deleteCache: true);
                        break;
                    }
                }
            }
            await Task.Delay(TimeSpan.FromSeconds(5), cancellationToken);
        }
    }

    private void WriteControlFile(int port)
    {
        var payload = JsonSerializer.Serialize(new
        {
            pid = Environment.ProcessId,
            owner_pid = _options.OwnerPid,
            room_id = _options.RoomId,
            port,
            playlist_url = $"http://127.0.0.1:{port}/live.m3u8",
            status_url = $"http://127.0.0.1:{port}/api/status",
            session_directory = _sessionDirectory,
            danmaku_file = _danmakuFile
        });
        var temporary = _controlFile + ".tmp";
        File.WriteAllText(temporary, payload, new UTF8Encoding(false));
        File.Move(temporary, _controlFile, overwrite: true);
    }

    private void TryDeleteOwnControlFile()
    {
        try
        {
            if (!File.Exists(_controlFile)) return;
            using var document = JsonDocument.Parse(File.ReadAllText(_controlFile));
            if (document.RootElement.TryGetProperty("pid", out var pid)
                && pid.GetInt32() == Environment.ProcessId)
                File.Delete(_controlFile);
        }
        catch
        {
        }
    }

    private void PersistIndex(bool force = false)
    {
        var now = DateTime.UtcNow;
        if (!force && now - _lastIndexPersistUtc < TimeSpan.FromSeconds(15)) return;
        try
        {
            var payload = JsonSerializer.Serialize(new
            {
                room_id = _options.RoomId,
                current_quality = _currentQuality,
                desired_quality = Volatile.Read(ref _desiredQuality),
                created_utc = DateTime.UtcNow,
                segments = SnapshotSegments()
            });
            var target = Path.Combine(_sessionDirectory, "index.json");
            var temporary = target + ".tmp";
            File.WriteAllText(temporary, payload, new UTF8Encoding(false));
            File.Move(temporary, target, overwrite: true);
            _lastIndexPersistUtc = now;
        }
        catch (Exception exception)
        {
            Log("index write error: " + exception.Message);
        }
    }

    private List<CachedSegment> SnapshotSegments()
    {
        lock (_gate) return [.. _segments];
    }

    private void SetError(string value)
    {
        lock (_gate) _lastError = value;
    }

    private void Log(string message)
    {
        try
        {
            File.AppendAllText(_logFile,
                $"{DateTime.Now:yyyy-MM-dd HH:mm:ss.fff} {message}{Environment.NewLine}",
                new UTF8Encoding(false));
        }
        catch
        {
        }
    }

    private static Dictionary<string, string> ParseQuery(string query)
    {
        var result = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        foreach (var item in query.TrimStart('?').Split('&', StringSplitOptions.RemoveEmptyEntries))
        {
            var pair = item.Split('=', 2);
            result[Uri.UnescapeDataString(pair[0])] = pair.Length > 1 ? Uri.UnescapeDataString(pair[1]) : string.Empty;
        }
        return result;
    }

    private static async Task WriteJsonAsync(Stream stream, object value, CancellationToken cancellationToken)
    {
        var json = JsonSerializer.Serialize(value);
        await WriteTextAsync(stream, 200, "OK", "application/json; charset=utf-8", json, cancellationToken,
            extraHeaders: ["Cache-Control: no-store", "Access-Control-Allow-Origin: *"]);
    }

    private static async Task WriteTextAsync(Stream stream, int status, string reason, string contentType,
        string content, CancellationToken cancellationToken, IReadOnlyList<string>? extraHeaders = null)
    {
        var body = Encoding.UTF8.GetBytes(content);
        var headers = new StringBuilder()
            .Append($"HTTP/1.1 {status} {reason}\r\n")
            .Append($"Content-Type: {contentType}\r\n")
            .Append($"Content-Length: {body.Length}\r\n")
            .Append("Connection: close\r\n");
        if (extraHeaders is not null) foreach (var header in extraHeaders) headers.Append(header).Append("\r\n");
        headers.Append("\r\n");
        await stream.WriteAsync(Encoding.ASCII.GetBytes(headers.ToString()), cancellationToken);
        await stream.WriteAsync(body, cancellationToken);
    }

    private static async Task WriteFileAsync(Stream stream, string path, string? rangeHeader, CancellationToken cancellationToken)
    {
        await using var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete,
            1024 * 128, FileOptions.Asynchronous | FileOptions.SequentialScan);
        var length = file.Length;
        long start = 0;
        long end = length - 1;
        var partial = false;
        if (!string.IsNullOrWhiteSpace(rangeHeader))
        {
            var match = Regex.Match(rangeHeader, @"bytes=(\d*)-(\d*)", RegexOptions.IgnoreCase);
            if (match.Success)
            {
                if (long.TryParse(match.Groups[1].Value, out var parsedStart)) start = parsedStart;
                if (long.TryParse(match.Groups[2].Value, out var parsedEnd)) end = parsedEnd;
                end = Math.Min(end, length - 1);
                partial = start <= end && start < length;
            }
        }
        if (!partial) { start = 0; end = length - 1; }
        var count = end - start + 1;
        var extension = Path.GetExtension(path).ToLowerInvariant();
        var contentType = extension == ".ts" ? "video/mp2t" : "video/iso.segment";
        var header = new StringBuilder()
            .Append(partial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n")
            .Append($"Content-Type: {contentType}\r\n")
            .Append($"Content-Length: {count}\r\n")
            .Append("Accept-Ranges: bytes\r\n")
            .Append("Cache-Control: public, max-age=31536000, immutable\r\n");
        if (partial) header.Append($"Content-Range: bytes {start}-{end}/{length}\r\n");
        header.Append("Connection: close\r\n\r\n");
        await stream.WriteAsync(Encoding.ASCII.GetBytes(header.ToString()), cancellationToken);
        file.Position = start;
        var buffer = new byte[1024 * 128];
        var remaining = count;
        while (remaining > 0)
        {
            var read = await file.ReadAsync(buffer.AsMemory(0, (int)Math.Min(buffer.Length, remaining)), cancellationToken);
            if (read <= 0) break;
            await stream.WriteAsync(buffer.AsMemory(0, read), cancellationToken);
            remaining -= read;
        }
    }

    private static void TryDelete(string path)
    {
        try { if (File.Exists(path)) File.Delete(path); } catch { }
    }

    private static void TryDeleteDirectory(string path)
    {
        try { if (Directory.Exists(path)) Directory.Delete(path, recursive: true); } catch { }
    }

    public ValueTask DisposeAsync()
    {
        RequestStop(deleteCache: false);
        CloseDanmakuWriter();
        _http.Dispose();
        _stop.Dispose();
        return ValueTask.CompletedTask;
    }
}

internal static class PlaylistParser
{
    private static readonly Regex AttributeUri = new("URI=\"(?<uri>[^\"]+)\"", RegexOptions.Compiled);

    public static ParsedPlaylist Parse(Uri baseUrl, string content)
    {
        var lines = content.Replace("\r", string.Empty).Split('\n');
        for (var index = 0; index < lines.Length; index++)
        {
            if (!lines[index].StartsWith("#EXT-X-STREAM-INF", StringComparison.Ordinal)) continue;
            for (var next = index + 1; next < lines.Length; next++)
                if (!string.IsNullOrWhiteSpace(lines[next]) && !lines[next].StartsWith('#'))
                    return new ParsedPlaylist(0, 2, new Uri(baseUrl, lines[next].Trim()), []);
        }

        long mediaSequence = 0;
        double targetDuration = 2;
        double pendingDuration = 0;
        var pendingDiscontinuity = false;
        Uri? currentMap = null;
        var segmentIndex = 0;
        var segments = new List<SourceSegment>();
        foreach (var rawLine in lines)
        {
            var line = rawLine.Trim();
            if (line.Length == 0) continue;
            if (line.StartsWith("#EXT-X-MEDIA-SEQUENCE:", StringComparison.Ordinal))
            {
                long.TryParse(line[(line.IndexOf(':') + 1)..], NumberStyles.Integer, CultureInfo.InvariantCulture, out mediaSequence);
            }
            else if (line.StartsWith("#EXT-X-TARGETDURATION:", StringComparison.Ordinal))
            {
                double.TryParse(line[(line.IndexOf(':') + 1)..], NumberStyles.Float, CultureInfo.InvariantCulture, out targetDuration);
            }
            else if (line.StartsWith("#EXT-X-MAP:", StringComparison.Ordinal))
            {
                var match = AttributeUri.Match(line);
                if (match.Success) currentMap = new Uri(baseUrl, match.Groups["uri"].Value);
            }
            else if (line.StartsWith("#EXT-X-DISCONTINUITY", StringComparison.Ordinal))
            {
                pendingDiscontinuity = true;
            }
            else if (line.StartsWith("#EXTINF:", StringComparison.Ordinal))
            {
                var value = line[(line.IndexOf(':') + 1)..].Split(',', 2)[0];
                double.TryParse(value, NumberStyles.Float, CultureInfo.InvariantCulture, out pendingDuration);
            }
            else if (!line.StartsWith('#'))
            {
                segments.Add(new SourceSegment(
                    Sequence: mediaSequence + segmentIndex++,
                    Duration: pendingDuration > 0 ? pendingDuration : targetDuration,
                    Url: new Uri(baseUrl, line),
                    MapUrl: currentMap,
                    Discontinuity: pendingDiscontinuity));
                pendingDuration = 0;
                pendingDiscontinuity = false;
            }
        }
        return new ParsedPlaylist(mediaSequence, targetDuration, null, segments);
    }
}

internal static class CookieUtil
{
    public static string ReadNetscapeCookieHeader(string path)
    {
        if (string.IsNullOrWhiteSpace(path) || !File.Exists(path)) return string.Empty;
        try
        {
            var cookies = new List<string>();
            foreach (var line in File.ReadLines(path))
            {
                if (string.IsNullOrWhiteSpace(line) || line.StartsWith('#')) continue;
                var fields = line.Split('\t');
                if (fields.Length >= 7 && fields[0].Contains("bilibili", StringComparison.OrdinalIgnoreCase))
                    cookies.Add(fields[5] + "=" + fields[6]);
            }
            return string.Join("; ", cookies);
        }
        catch
        {
            return string.Empty;
        }
    }
}

internal static class ProcessUtil
{
    public static bool IsRunning(int pid)
    {
        if (pid <= 0) return false;
        try
        {
            using var process = Process.GetProcessById(pid);
            return !process.HasExited;
        }
        catch
        {
            return false;
        }
    }

    public static bool AnyMpvnetRunning()
    {
        try
        {
            var processes = Process.GetProcessesByName("mpvnet");
            try { return processes.Any(process => !process.HasExited); }
            finally { foreach (var process in processes) process.Dispose(); }
        }
        catch
        {
            return false;
        }
    }
}

internal sealed record StreamCandidate(
    Uri Url, int Quality, string Protocol, string Format, string Codec, int LineIndex, double Score);
internal sealed record PlayInfo(
    Uri Url, int ActualQuality, string Format, string Codec, int LineIndex, Dictionary<int, string> AvailableQualities);
internal sealed record SourceSegment(long Sequence, double Duration, Uri Url, Uri? MapUrl, bool Discontinuity);
internal sealed record ParsedPlaylist(long MediaSequence, double TargetDuration, Uri? VariantUrl, List<SourceSegment> Segments);
internal sealed record CachedSegment(
    long LocalSequence,
    long UpstreamSequence,
    double Duration,
    string FileName,
    string? MapFileName,
    bool Discontinuity,
    int Quality,
    DateTime AddedUtc);

using System.Buffers.Binary;
using System.IO.Compression;
using System.Net.WebSockets;
using System.Text;
using System.Text.Json;

namespace BilibiliLiveTimeshift;

internal sealed class LiveDanmakuClient
{
    private readonly HttpClient _http;
    private readonly long _roomId;
    private readonly string _cookieHeader;
    private readonly long _uid;
    private readonly string _buvid;
    private int _nextEndpointIndex;

    public LiveDanmakuClient(HttpClient http, long roomId, string cookieHeader)
    {
        _http = http;
        _roomId = roomId;
        _cookieHeader = cookieHeader;
        _uid = long.TryParse(CookieValue("DedeUserID"), out var uid) ? uid : 0;
        _buvid = CookieValue("buvid3");
        if (string.IsNullOrWhiteSpace(_buvid)) _buvid = CookieValue("buvid4");
    }

    public async Task RunSessionAsync(Action<IReadOnlyList<LiveDanmakuMessage>> onMessages,
        Action<string>? onStatus, CancellationToken cancellationToken)
    {
        var resolved = await ResolveEndpointsAsync(cancellationToken);
        var failures = new List<string>();
        foreach (var endpoint in resolved.Endpoints)
        {
            try
            {
                await RunEndpointAsync(endpoint, resolved.Token, onMessages, onStatus, cancellationToken);
                return;
            }
            catch (OperationCanceledException) when (!cancellationToken.IsCancellationRequested)
            {
                var failure = $"{endpoint.Authority}: connection timed out";
                failures.Add(failure);
                onStatus?.Invoke($"danmaku endpoint failed endpoint={endpoint.Authority} error=connection timed out");
            }
            catch (Exception exception) when (exception is not OperationCanceledException)
            {
                var detail = DescribeException(exception);
                failures.Add($"{endpoint.Authority}: {detail}");
                onStatus?.Invoke($"danmaku endpoint failed endpoint={endpoint.Authority} error={detail}");
            }
        }

        cancellationToken.ThrowIfCancellationRequested();
        throw new IOException("All Bilibili danmaku WebSockets failed: " + string.Join(" | ", failures));
    }

    private async Task RunEndpointAsync(Uri endpoint, string token,
        Action<IReadOnlyList<LiveDanmakuMessage>> onMessages, Action<string>? onStatus,
        CancellationToken cancellationToken)
    {
        using var socket = new ClientWebSocket();
        using var heartbeatStop = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        Task? heartbeatTask = null;
        socket.Options.KeepAliveInterval = TimeSpan.FromSeconds(20);
        socket.Options.SetRequestHeader("User-Agent", "Mozilla/5.0 (Windows NT 10.0; Win64; x64) Chrome/131.0");
        socket.Options.SetRequestHeader("Origin", "https://live.bilibili.com");
        if (!string.IsNullOrWhiteSpace(_cookieHeader)) socket.Options.SetRequestHeader("Cookie", _cookieHeader);
        try
        {
            using var connectStop = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
            connectStop.CancelAfter(TimeSpan.FromSeconds(6));
            await socket.ConnectAsync(endpoint, connectStop.Token);
            onStatus?.Invoke($"danmaku connected endpoint={endpoint.Authority}");
            var authentication = JsonSerializer.SerializeToUtf8Bytes(new
            {
                uid = _uid,
                roomid = _roomId,
                protover = 3,
                buvid = _buvid,
                platform = "web",
                type = 2,
                key = token
            });
            await socket.SendAsync(BuildPacket(7, authentication), WebSocketMessageType.Binary, true, cancellationToken);
            heartbeatTask = SendHeartbeatsAsync(socket, heartbeatStop.Token);
            var receiveBuffer = new byte[64 * 1024];
            var authenticated = false;
            var trafficLogged = false;
            while (!cancellationToken.IsCancellationRequested && socket.State == WebSocketState.Open)
            {
                using var message = new MemoryStream();
                WebSocketReceiveResult result;
                do
                {
                    result = await socket.ReceiveAsync(receiveBuffer, cancellationToken);
                    if (result.MessageType == WebSocketMessageType.Close) return;
                    message.Write(receiveBuffer, 0, result.Count);
                }
                while (!result.EndOfMessage);

                var parsed = new List<LiveDanmakuMessage>();
                int? authenticationCode = null;
                var commandPackets = 0;
                ParsePackets(message.ToArray(), parsed, ref authenticationCode, ref commandPackets);
                if (authenticationCode.HasValue)
                {
                    if (authenticationCode.Value != 0)
                        throw new InvalidOperationException($"Bilibili danmaku authentication failed with code {authenticationCode.Value}");
                    if (!authenticated)
                    {
                        authenticated = true;
                        onStatus?.Invoke($"danmaku authenticated endpoint={endpoint.Authority}");
                    }
                }
                if (commandPackets > 0 && !trafficLogged)
                {
                    trafficLogged = true;
                    onStatus?.Invoke($"danmaku traffic received commands={commandPackets} messages={parsed.Count}");
                }
                if (parsed.Count > 0) onMessages(parsed);
            }
        }
        finally
        {
            heartbeatStop.Cancel();
            try
            {
                if (socket.State == WebSocketState.Open)
                    await socket.CloseAsync(WebSocketCloseStatus.NormalClosure, "stopping", CancellationToken.None);
            }
            catch
            {
            }
            if (heartbeatTask is not null)
                try { await heartbeatTask; } catch { }
        }
    }

    private async Task<(IReadOnlyList<Uri> Endpoints, string Token)> ResolveEndpointsAsync(
        CancellationToken cancellationToken)
    {
        var url = $"https://api.live.bilibili.com/xlive/web-room/v1/index/getDanmuInfo?id={_roomId}&type=0";
        using var response = await _http.GetAsync(url, cancellationToken);
        response.EnsureSuccessStatusCode();
        using var document = JsonDocument.Parse(await response.Content.ReadAsStreamAsync(cancellationToken));
        var root = document.RootElement;
        if (root.GetProperty("code").GetInt32() != 0)
            return await ResolveLegacyEndpointAsync(cancellationToken);
        var data = root.GetProperty("data");
        var token = data.GetProperty("token").GetString() ?? throw new InvalidOperationException("Missing danmaku token");
        var hosts = data.GetProperty("host_list").EnumerateArray().ToList();
        if (hosts.Count == 0) return await ResolveLegacyEndpointAsync(cancellationToken);
        return (OrderEndpoints(hosts.Select(host => EndpointUri(host, "host"))), token);
    }

    private async Task<(IReadOnlyList<Uri> Endpoints, string Token)> ResolveLegacyEndpointAsync(
        CancellationToken cancellationToken)
    {
        var url = $"https://api.live.bilibili.com/room/v1/Danmu/getConf?room_id={_roomId}&platform=pc&player=web";
        using var response = await _http.GetAsync(url, cancellationToken);
        response.EnsureSuccessStatusCode();
        using var document = JsonDocument.Parse(await response.Content.ReadAsStreamAsync(cancellationToken));
        var root = document.RootElement;
        if (root.GetProperty("code").GetInt32() != 0)
            throw new InvalidOperationException(root.TryGetProperty("message", out var message)
                ? message.GetString()
                : "Bilibili legacy danmaku API error");
        var data = root.GetProperty("data");
        var token = data.GetProperty("token").GetString() ?? throw new InvalidOperationException("Missing legacy danmaku token");
        var hosts = data.GetProperty("host_server_list").EnumerateArray().ToList();
        return (OrderEndpoints(hosts.Select(host => EndpointUri(host, "host"))), token);
    }

    private IReadOnlyList<Uri> OrderEndpoints(IEnumerable<Uri> candidates)
    {
        var fallback = new Uri("wss://broadcastlv.chat.bilibili.com:443/sub");
        var regional = candidates
            .GroupBy(uri => uri.Authority, StringComparer.OrdinalIgnoreCase)
            .Select(group => group.First())
            .Where(uri => !uri.Authority.Equals(fallback.Authority, StringComparison.OrdinalIgnoreCase))
            .ToList();
        var endpoints = new List<Uri> { fallback };
        if (regional.Count == 0) return endpoints;

        var start = _nextEndpointIndex % regional.Count;
        _nextEndpointIndex = (start + 1) % regional.Count;
        for (var offset = 0; offset < regional.Count; offset++)
            endpoints.Add(regional[(start + offset) % regional.Count]);
        return endpoints;
    }

    private static string DescribeException(Exception exception)
    {
        var messages = new List<string>();
        for (var current = exception; current is not null; current = current.InnerException)
        {
            if (!string.IsNullOrWhiteSpace(current.Message)
                && !messages.Contains(current.Message, StringComparer.Ordinal))
                messages.Add(current.Message);
        }
        return messages.Count > 0 ? string.Join(" -> ", messages) : exception.GetType().Name;
    }

    private static Uri EndpointUri(JsonElement host, string propertyName)
    {
        var hostName = host.TryGetProperty(propertyName, out var hostElement)
            ? hostElement.GetString()
            : null;
        if (string.IsNullOrWhiteSpace(hostName)) hostName = "broadcastlv.chat.bilibili.com";
        var port = host.TryGetProperty("wss_port", out var portElement) && portElement.TryGetInt32(out var parsedPort)
            ? parsedPort
            : 443;
        return new Uri($"wss://{hostName}:{port}/sub");
    }

    private string CookieValue(string name)
    {
        foreach (var segment in _cookieHeader.Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
        {
            var separator = segment.IndexOf('=');
            if (separator <= 0) continue;
            if (segment[..separator].Trim().Equals(name, StringComparison.OrdinalIgnoreCase))
                return segment[(separator + 1)..].Trim();
        }
        return string.Empty;
    }

    private static async Task SendHeartbeatsAsync(ClientWebSocket socket, CancellationToken cancellationToken)
    {
        var heartbeat = Encoding.UTF8.GetBytes("[object Object]");
        while (!cancellationToken.IsCancellationRequested && socket.State == WebSocketState.Open)
        {
            if (socket.State == WebSocketState.Open)
                await socket.SendAsync(BuildPacket(2, heartbeat), WebSocketMessageType.Binary, true, cancellationToken);
            await Task.Delay(TimeSpan.FromSeconds(25), cancellationToken);
        }
    }

    private static byte[] BuildPacket(int operation, ReadOnlySpan<byte> body)
    {
        var packet = new byte[16 + body.Length];
        BinaryPrimitives.WriteInt32BigEndian(packet.AsSpan(0, 4), packet.Length);
        BinaryPrimitives.WriteInt16BigEndian(packet.AsSpan(4, 2), 16);
        BinaryPrimitives.WriteInt16BigEndian(packet.AsSpan(6, 2), 1);
        BinaryPrimitives.WriteInt32BigEndian(packet.AsSpan(8, 4), operation);
        BinaryPrimitives.WriteInt32BigEndian(packet.AsSpan(12, 4), 1);
        body.CopyTo(packet.AsSpan(16));
        return packet;
    }

    private static void ParsePackets(ReadOnlySpan<byte> data, List<LiveDanmakuMessage> output,
        ref int? authenticationCode, ref int commandPackets)
    {
        var offset = 0;
        while (offset + 16 <= data.Length)
        {
            var packetLength = BinaryPrimitives.ReadInt32BigEndian(data.Slice(offset, 4));
            var headerLength = BinaryPrimitives.ReadInt16BigEndian(data.Slice(offset + 4, 2));
            var version = BinaryPrimitives.ReadInt16BigEndian(data.Slice(offset + 6, 2));
            var operation = BinaryPrimitives.ReadInt32BigEndian(data.Slice(offset + 8, 4));
            if (packetLength < headerLength || headerLength < 16 || offset + packetLength > data.Length) break;
            var body = data.Slice(offset + headerLength, packetLength - headerLength);
            if (version is 2 or 3)
            {
                var decompressed = Decompress(body, version);
                ParsePackets(decompressed, output, ref authenticationCode, ref commandPackets);
            }
            else if (operation == 5)
            {
                commandPackets++;
                var message = ParseMessage(body);
                if (message is not null) output.Add(message);
            }
            else if (operation == 8)
            {
                authenticationCode = ParseAuthenticationCode(body);
            }
            offset += packetLength;
        }
    }

    private static int? ParseAuthenticationCode(ReadOnlySpan<byte> payload)
    {
        while (payload.Length > 0 && payload[^1] == 0) payload = payload[..^1];
        try
        {
            using var document = JsonDocument.Parse(payload.ToArray());
            return document.RootElement.TryGetProperty("code", out var code) && code.TryGetInt32(out var value)
                ? value
                : null;
        }
        catch (JsonException)
        {
            return null;
        }
    }

    private static byte[] Decompress(ReadOnlySpan<byte> compressed, int version)
    {
        using var input = new MemoryStream(compressed.ToArray());
        using Stream decoder = version == 3
            ? new BrotliStream(input, CompressionMode.Decompress)
            : new ZLibStream(input, CompressionMode.Decompress);
        using var output = new MemoryStream();
        decoder.CopyTo(output);
        return output.ToArray();
    }

    private static LiveDanmakuMessage? ParseMessage(ReadOnlySpan<byte> payload)
    {
        while (payload.Length > 0 && payload[^1] == 0) payload = payload[..^1];
        try
        {
            using var document = JsonDocument.Parse(payload.ToArray());
            var root = document.RootElement;
            var command = root.TryGetProperty("cmd", out var commandElement) ? commandElement.GetString() : null;
            if (command is null || !command.StartsWith("DANMU_MSG", StringComparison.Ordinal)) return null;
            var info = root.GetProperty("info");
            if (info.GetArrayLength() < 2) return null;
            var metadata = info[0];
            var text = info[1].GetString();
            if (string.IsNullOrWhiteSpace(text) || metadata.GetArrayLength() < 4) return null;
            return new LiveDanmakuMessage(
                DateTime.UtcNow,
                metadata[1].GetInt32(),
                metadata[2].GetInt32(),
                metadata[3].GetUInt32(),
                text);
        }
        catch (Exception exception) when (exception is JsonException
            or InvalidOperationException
            or FormatException
            or IndexOutOfRangeException)
        {
            return null;
        }
    }
}

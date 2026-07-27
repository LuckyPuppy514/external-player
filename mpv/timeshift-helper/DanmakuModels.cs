using System.Text.Json.Serialization;

namespace BilibiliLiveTimeshift;

internal sealed record DanmakuEvent(
    [property: JsonPropertyName("i")] long Id,
    [property: JsonPropertyName("t")] double Time,
    [property: JsonPropertyName("m")] int Mode,
    [property: JsonPropertyName("s")] int FontSize,
    [property: JsonPropertyName("c")] uint Color,
    [property: JsonPropertyName("x")] string Text);

internal sealed record LiveDanmakuMessage(
    DateTime ReceivedUtc,
    int Mode,
    int FontSize,
    uint Color,
    string Text);

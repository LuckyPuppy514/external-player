using System.Text;

namespace BilibiliLiveTimeshift;

internal ref struct ProtobufReader
{
    private readonly ReadOnlySpan<byte> _data;
    private int _position;

    public ProtobufReader(ReadOnlySpan<byte> data)
    {
        _data = data;
        _position = 0;
    }

    public bool TryReadTag(out int fieldNumber, out int wireType)
    {
        if (_position >= _data.Length)
        {
            fieldNumber = 0;
            wireType = 0;
            return false;
        }
        var tag = ReadVarint();
        fieldNumber = checked((int)(tag >> 3));
        wireType = (int)(tag & 7);
        if (fieldNumber <= 0) throw new InvalidDataException("Invalid protobuf field number");
        return true;
    }

    public ulong ReadVarint()
    {
        ulong value = 0;
        for (var shift = 0; shift < 64; shift += 7)
        {
            if (_position >= _data.Length) throw new EndOfStreamException("Truncated protobuf varint");
            var current = _data[_position++];
            value |= (ulong)(current & 0x7f) << shift;
            if ((current & 0x80) == 0) return value;
        }
        throw new InvalidDataException("Protobuf varint is too long");
    }

    public ReadOnlySpan<byte> ReadLengthDelimited()
    {
        var length = checked((int)ReadVarint());
        if (length < 0 || _position + length > _data.Length)
            throw new EndOfStreamException("Truncated protobuf field");
        var value = _data.Slice(_position, length);
        _position += length;
        return value;
    }

    public string ReadString() => Encoding.UTF8.GetString(ReadLengthDelimited());

    public void SkipField(int wireType)
    {
        switch (wireType)
        {
            case 0:
                ReadVarint();
                break;
            case 1:
                SkipBytes(8);
                break;
            case 2:
                ReadLengthDelimited();
                break;
            case 5:
                SkipBytes(4);
                break;
            default:
                throw new InvalidDataException($"Unsupported protobuf wire type {wireType}");
        }
    }

    private void SkipBytes(int count)
    {
        if (_position + count > _data.Length) throw new EndOfStreamException("Truncated protobuf field");
        _position += count;
    }
}

internal static class BilibiliDanmakuProtobuf
{
    public static List<DanmakuEvent> ParseSegment(ReadOnlySpan<byte> data)
    {
        var events = new List<DanmakuEvent>();
        var reply = new ProtobufReader(data);
        while (reply.TryReadTag(out var field, out var wire))
        {
            if (field == 1 && wire == 2)
            {
                var parsed = ParseElement(reply.ReadLengthDelimited());
                if (parsed is not null) events.Add(parsed);
            }
            else
            {
                reply.SkipField(wire);
            }
        }
        return events;
    }

    private static DanmakuEvent? ParseElement(ReadOnlySpan<byte> data)
    {
        long id = 0;
        var progress = 0;
        var mode = 1;
        var fontSize = 25;
        uint color = 0xffffff;
        var text = string.Empty;
        var element = new ProtobufReader(data);
        while (element.TryReadTag(out var field, out var wire))
        {
            if (wire == 0)
            {
                var value = element.ReadVarint();
                switch (field)
                {
                    case 1: id = unchecked((long)value); break;
                    case 2: progress = checked((int)value); break;
                    case 3: mode = checked((int)value); break;
                    case 4: fontSize = checked((int)value); break;
                    case 5: color = unchecked((uint)value); break;
                }
            }
            else if (field == 7 && wire == 2)
            {
                text = element.ReadString();
            }
            else
            {
                element.SkipField(wire);
            }
        }
        if (string.IsNullOrWhiteSpace(text) || mode is < 1 or > 6) return null;
        return new DanmakuEvent(id, progress / 1000.0, mode, fontSize, color, text);
    }
}

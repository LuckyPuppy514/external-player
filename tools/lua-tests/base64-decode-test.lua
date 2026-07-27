-- bilibili-vod-quality.lua 的 base64_url_decode 由「展开成 0/1 位串再逐 8 位还原」
-- 改成「查表 + 算术逐字节产出」。这里在真实 Lua 里跑新旧两版，逐字节比对。
-- 由 tools/mpv-lua-probe 在隔离的 libmpv 实例中加载；失败时 error() 会被探针捕获。

local ALPHABET = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'

-- ---- 旧实现（改动前逐字复制） ----
local function old_decode(value)
    local alphabet = ALPHABET
    local data = tostring(value or ''):gsub('-', '+'):gsub('_', '/')
    local padding = #data % 4
    if padding > 0 then data = data .. string.rep('=', 4 - padding) end
    data = data:gsub('[^' .. alphabet .. '=]', '')
    local bits = data:gsub('.', function(character)
        if character == '=' then return '' end
        local index = alphabet:find(character, 1, true)
        if not index then return '' end
        local value_number = index - 1
        local result = ''
        for bit = 6, 1, -1 do
            local high = value_number % (2 ^ bit)
            local low = value_number % (2 ^ (bit - 1))
            result = result .. (high - low > 0 and '1' or '0')
        end
        return result
    end)
    return (bits:gsub('%d%d%d?%d?%d?%d?%d?%d?', function(byte)
        if #byte ~= 8 then return '' end
        local value_number = 0
        for bit = 1, 8 do
            if byte:sub(bit, bit) == '1' then
                value_number = value_number + 2 ^ (8 - bit)
            end
        end
        return string.char(value_number)
    end))
end

-- ---- 新实现（改动后逐字复制） ----
local BASE64_VALUES = {}
for index = 1, #ALPHABET do
    BASE64_VALUES[ALPHABET:byte(index)] = index - 1
end
BASE64_VALUES[string.byte('-')] = BASE64_VALUES[string.byte('+')]
BASE64_VALUES[string.byte('_')] = BASE64_VALUES[string.byte('/')]

local function new_decode(value)
    local data = tostring(value or '')
    local parts = {}
    local part_count = 0
    local accumulator = 0
    local bits = 0
    local first, second
    for index = 1, #data do
        local code = BASE64_VALUES[data:byte(index)]
        if code then
            accumulator = accumulator * 64 + code
            bits = bits + 6
            if bits >= 8 then
                bits = bits - 8
                local divisor = 2 ^ bits
                local byte = math.floor(accumulator / divisor)
                accumulator = accumulator - byte * divisor
                if first == nil then
                    first = byte
                elseif second == nil then
                    second = byte
                else
                    part_count = part_count + 1
                    parts[part_count] = string.char(first, second, byte)
                    first, second = nil, nil
                end
            end
        end
    end
    if first ~= nil then
        part_count = part_count + 1
        parts[part_count] = second ~= nil
            and string.char(first, second)
            or string.char(first)
    end
    return table.concat(parts)
end

-- ---- 编码器：只为造测试输入 ----
local function encode_base64_url(raw)
    local out = {}
    local count = 0
    local index = 1
    while index <= #raw do
        local b1 = raw:byte(index) or 0
        local b2 = raw:byte(index + 1)
        local b3 = raw:byte(index + 2)
        local block = b1 * 65536 + (b2 or 0) * 256 + (b3 or 0)
        local c1 = math.floor(block / 262144) % 64
        local c2 = math.floor(block / 4096) % 64
        local c3 = math.floor(block / 64) % 64
        local c4 = block % 64
        local chunk = ALPHABET:sub(c1 + 1, c1 + 1) .. ALPHABET:sub(c2 + 1, c2 + 1)
        if b2 then chunk = chunk .. ALPHABET:sub(c3 + 1, c3 + 1) end
        if b3 then chunk = chunk .. ALPHABET:sub(c4 + 1, c4 + 1) end
        count = count + 1
        out[count] = chunk
        index = index + 3
    end
    return (table.concat(out):gsub('%+', '-'):gsub('/', '_'))
end

local failures = {}
local function compare(label, encoded)
    local expected = old_decode(encoded)
    local actual = new_decode(encoded)
    if expected ~= actual then
        failures[#failures + 1] = label ..
            ': length ' .. #expected .. ' vs ' .. #actual
    end
end

-- 空串、非法字符、不完整块
compare('empty', '')
compare('single char', 'A')
compare('two chars', 'QQ')
compare('four chars', 'QUJD')
compare('garbage', '!!! not base64 !!!')
compare('padded', 'QUJD====')

-- 覆盖全部长度余数，含 0x00 字节
for length = 0, 96 do
    local bytes = {}
    for index = 1, length do
        bytes[index] = string.char(index % 3 == 0 and 0 or (index * 37 + length * 11) % 256)
    end
    compare('length ' .. length, encode_base64_url(table.concat(bytes)))
end

-- 全零和全 0xFF
compare('all zero', encode_base64_url(string.rep('\0', 97)))
compare('all ff', encode_base64_url(string.rep('\255', 97)))

-- 接近真实清单体积的 JSON 载荷
local manifest = '{"v":1,"p":"https://example.invalid/video","a":"https://example.invalid/a.m4s","q":['
local entries = {}
for index = 1, 24 do
    entries[index] = '{"q":' .. (80 - index) .. ',"c":7,"w":1920,"h":1080,"f":"30000/1001","u":"https://example.invalid/'
        .. string.rep('u', 240) .. '"}'
end
manifest = manifest .. table.concat(entries, ',') .. ']}'
compare('manifest payload', encode_base64_url(manifest))

-- 解码结果必须能还原出原始 JSON
local round_trip = new_decode(encode_base64_url(manifest))
if round_trip ~= manifest then
    failures[#failures + 1] = 'manifest round trip mismatch'
end

if #failures > 0 then
    error('base64 decode mismatch: ' .. table.concat(failures, '; ', 1, math.min(#failures, 5)))
end

print('base64 decode equivalence: PASS')

-- WebLab 画质菜单：仿 B 站画质选单，适用于 ytdl:// 与 http(s) 网络视频。
-- 原理：切换 ytdl-format 高度上限后保留进度重载。点播恢复进度；直播直接重载。
-- 依赖 mpv >= 0.39（mp.input.select 与 loadfile 四参形式），WebLab 内核为 0.41。
local mp = require 'mp'
local input_ok, input = pcall(require, 'mp.input')

local ladder = {
    { label = '自动',        fmt = 'bestvideo+bestaudio/best' },
    { label = '2160P 4K',    h = 2160 },
    { label = '1440P 2K',    h = 1440 },
    { label = '1080P 高清',  h = 1080 },
    { label = '720P 准高清', h = 720 },
    { label = '480P 标清',   h = 480 },
    { label = '360P 流畅',   h = 360 },
}

local function format_for(item)
    if not item.h then
        return item.fmt
    end
    return string.format(
        'bestvideo[height<=%d]+bestaudio/best[height<=%d]/best',
        item.h, item.h)
end

local function index_from_format(fmt)
    if type(fmt) ~= 'string' or fmt == '' then return 1 end
    local h = fmt:match('height<=(%d+)')
    if not h then return 1 end
    for i, item in ipairs(ladder) do
        if item.h == tonumber(h) then return i end
    end
    return 1
end

-- ytdl-format 可能被 persist-properties 恢复，启动时反推当前档位。
local current_index = index_from_format(mp.get_property('ytdl-format'))

local function publish_label()
    mp.set_property('user-data/weblab-quality/label', ladder[current_index].label)
end
publish_label()

local function is_network()
    local path = mp.get_property('path') or ''
    return path:find('^ytdl://') ~= nil or path:find('^https?://') ~= nil
end

local function apply(index)
    if index == current_index then return end
    current_index = index
    publish_label()
    mp.set_property('ytdl-format', format_for(ladder[index]))
    local path = mp.get_property('path')
    if not path or not is_network() then return end
    local pos = mp.get_property_number('time-pos')
    local seekable = mp.get_property_native('duration') ~= nil
    local options = ''
    if pos and seekable then
        options = string.format('start=+%.3f', math.max(pos - 0.5, 0))
    end
    -- mpv >= 0.38 的 loadfile 第 3 参是插入位置，选项在第 4 参。
    mp.commandv('loadfile', path, 'replace', '-1', options)
    mp.osd_message('画质：' .. ladder[index].label, 2)
end

local function open_menu()
    if not is_network() then
        mp.osd_message('画质切换仅对网络视频有效', 2)
        return
    end
    if not (input_ok and input.select) then
        -- 无 input.select 时退化为循环切换
        apply(current_index % #ladder + 1)
        return
    end
    local items = {}
    for i, item in ipairs(ladder) do
        items[i] = (i == current_index and '● ' or '\u{2003} ') .. item.label
    end
    input.select({
        prompt = '选择画质：',
        items = items,
        default_item = current_index,
        submit = apply,
    })
end

mp.register_script_message('weblab-quality-menu', open_menu)
mp.add_key_binding('Q', 'weblab-quality-menu-key', open_menu)

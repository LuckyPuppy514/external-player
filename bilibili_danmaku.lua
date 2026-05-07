-- bilibili_danmaku.lua
-- MPV Lua plugin for Bilibili danmaku rendering.
-- Install: copy to mpv scripts directory

-- ==================== 可调参数 ====================
local CFG = {
    font_name  = "Microsoft YaHei",
    font_min   = 32,         -- 最小字号
    font_scale = 1.4,        -- 字号缩放倍数
    outline    = 1,          -- 描边粗细 (ASS Outline, 1=细 3=粗)
    bold       = -1,         -- 粗体 (-1=默认  0=正常  1=粗体)

    -- 滚动弹幕
    scroll_tracks   = 12,    -- 轨道数
    scroll_spacing  = 36,    -- 轨间距 (px)
    scroll_base_y   = 10,    -- 起始 Y 坐标
    scroll_speed    = 220,   -- 滚动速度 (px/s, 越大越快)

    -- 置顶弹幕
    top_slots    = 12,       -- 槽位数
    top_spacing  = 28,       -- 槽间距 (px)
    top_base_y   = 30,       -- 起始 Y 坐标
    top_duration = 4,        -- 持续时间 (秒)

    -- 置底弹幕
    bot_slots    = 12,       -- 槽位数
    bot_spacing  = 28,       -- 槽间距 (px)
    bot_base_y   = 1050,     -- 起始 Y 坐标
    bot_duration = 4,        -- 持续时间 (秒)

    playres_x = 1920,
    playres_y = 1080,
}
-- ===================================================

local mp = require("mp")
local utils = require("mp.utils")
local msg = require("mp.msg")

local opts = { cid = "", cookie = "" }

local raw = mp.get_property("script-opts") or mp.get_property("options/script-opts") or ""
for part in raw:gmatch("[^,]+") do
    local k, v = part:match("([^=]+)=(.*)")
    if k == "cid" then opts.cid = v end
    if k == "cookie" then opts.cookie = v end
end

local function ass_time(sec)
    local h = math.floor(sec / 3600)
    local m = math.floor((sec % 3600) / 60)
    local s = sec % 60
    return string.format("%d:%02d:%05.2f", h, m, s)
end

local function ass_color(dec)
    local r = dec % 256
    local g = math.floor(dec / 256) % 256
    local b = math.floor(dec / 65536) % 256
    return string.format("&H%02X%02X%02X&", b, g, r)
end

local function ass_escape(text)
    text = text:gsub("\\", "\\\\")
    text = text:gsub("\n", "\\N")
    text = text:gsub("[{}]", "")
    return text
end

local function xml_to_ass(xml)
    local px = CFG.playres_x
    local py = CFG.playres_y
    local t = {
        "[Script Info]",
        "Title: Bilibili Danmaku",
        "ScriptType: v4.00+",
        "PlayResX: " .. px,
        "PlayResY: " .. py,
        "WrapStyle: 2", "",
        "[V4+ Styles]",
        "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding",
        string.format("Style: Danmaku,%s,36,&H00FFFFFF,&H000000FF,&H00000000,&H80000000,%d,0,0,0,100,100,1,0,1,%d,0,2,0,0,0,0",
            CFG.font_name, CFG.bold, CFG.outline),
        "", "[Events]",
        "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text",
    }

    local scroll_tracks = {}
    for i = 1, CFG.scroll_tracks do scroll_tracks[i] = 0 end
    local top_pos = {}
    local bot_pos = {}

    for p, text in xml:gmatch('<d p="([^"]+)"[^>]*>([^<]*)</d>') do
        local parts = {}
        for v in (p .. ","):gmatch("([^,]*),") do parts[#parts+1] = v end
        if #parts >= 4 and text ~= "" then
            local time = tonumber(parts[1]) or 0
            local dt = tonumber(parts[2]) or 1
            local fs = math.floor((tonumber(parts[3]) or 25) * CFG.font_scale)
            if fs < CFG.font_min then fs = CFG.font_min end
            local color = tonumber(parts[4]) or 16777215
            if dt < 7 then
                local effect = ""
                local endt

                if dt <= 3 then
                    local txt_w = #text * fs * 0.5
                    local dur = (px + 400 + txt_w) / CFG.scroll_speed
                    endt = time + dur
                    -- 从顶部向下找首个空闲轨道
                    local best = nil
                    for i = 1, CFG.scroll_tracks do
                        if scroll_tracks[i] <= time then
                            best = i
                            break
                        end
                    end
                    -- 全部占用则选最早结束的（通常靠顶部）
                    if not best then
                        best = 1
                        for i = 2, CFG.scroll_tracks do
                            if scroll_tracks[i] < scroll_tracks[best] then best = i end
                        end
                    end
                    scroll_tracks[best] = endt
                    local y = CFG.scroll_base_y + best * CFG.scroll_spacing
                    effect = string.format("{\\move(%d,%d,-400,%d)}", px, y, y)

                elseif dt == 4 then
                    endt = time + CFG.bot_duration
                    for i = #bot_pos, 1, -1 do
                        if bot_pos[i].end_t <= time then table.remove(bot_pos, i) end
                    end
                    local used = {}
                    for _, bp in ipairs(bot_pos) do used[bp.y] = true end
                    local y = CFG.bot_base_y
                    for slot = 1, CFG.bot_slots do
                        y = CFG.bot_base_y - (slot - 1) * CFG.bot_spacing
                        if not used[y] then break end
                    end
                    table.insert(bot_pos, {y = y, end_t = endt})
                    effect = string.format("{\\an2\\pos(%d,%d)}", px / 2, y)

                elseif dt == 5 then
                    endt = time + CFG.top_duration
                    for i = #top_pos, 1, -1 do
                        if top_pos[i].end_t <= time then table.remove(top_pos, i) end
                    end
                    local used = {}
                    for _, tp in ipairs(top_pos) do used[tp.y] = true end
                    local y = CFG.top_base_y
                    for slot = 1, CFG.top_slots do
                        y = CFG.top_base_y + (slot - 1) * CFG.top_spacing
                        if not used[y] then break end
                    end
                    table.insert(top_pos, {y = y, end_t = endt})
                    effect = string.format("{\\an8\\pos(%d,%d)}", px / 2, y)
                end

                if effect ~= "" then
                    local esc = ass_escape(text)
                    local fc = ass_color(color)
                    local ft = string.format("{\\fn%s\\fs%d\\c%s}", CFG.font_name, fs, fc)
                    t[#t+1] = string.format("Dialogue: 0,%s,%s,Danmaku,,0,0,0,,%s%s%s",
                        ass_time(time), ass_time(endt), effect, ft, esc)
                end
            end
        end
    end
    return table.concat(t, "\n") .. "\n"
end

local function fetch_danmaku_xml(cid, cookie)
    local url = "https://api.bilibili.com/x/v1/dm/list.so?oid=" .. cid
    local args = {"curl", "-s", "-L", "--compressed", "--max-time", "15",
                   "-H", "Referer: https://www.bilibili.com",
                   "-H", "User-Agent: Mozilla/5.0"}
    if cookie ~= "" then
        args[#args+1] = "-H"
        args[#args+1] = "Cookie: " .. cookie
    end
    args[#args+1] = url

    msg.info("Fetching danmaku (cid=" .. cid .. ")")
    local res = utils.subprocess({args = args, cancellable = false, capture_stdout = true})
    if res.status == 0 and res.stdout and #res.stdout > 50 then
        return res.stdout
    end
    msg.error("Failed to fetch danmaku")
    return nil
end

local function load_danmaku()
    if opts.cid == "" then return end

    local xml = fetch_danmaku_xml(opts.cid, opts.cookie)
    if not xml then return end

    local ass = xml_to_ass(xml)

    local tmpfile = os.tmpname()
    local f, err = io.open(tmpfile, "w")
    if not f then
        msg.error("Cannot create temp file: " .. (err or "unknown"))
        return
    end
    f:write(ass)
    f:close()

    mp.commandv("sub-add", tmpfile, "select")

    local _, count = ass:gsub("\n", "")
    msg.info(string.format("Danmaku loaded: %d lines", count))
end

mp.register_event("file-loaded", load_danmaku)

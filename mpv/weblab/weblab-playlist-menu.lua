-- WebLab 播放列表菜单 — 支持 B 站合集 / 分P / 稍后再看
-- 触发：script-message weblab-playlist-menu → MPV playlist + B 站扩展
-- 非 B 站视频退化为普通 playlist 选单（复用 select/select-playlist）
--
-- B 站 multipart：yt-dlp 已将所有分P populate 到 MPV playlist，
-- 本菜单直接展示 playlist 内容，高亮当前播放项。
-- B 站合集 / 稍后再看：需要 yt-dlp --cookies 调用，展示在子菜单中。
local mp   = require 'mp'
local assd = require 'mp.assdraw'
local input_ok, input = pcall(require, 'mp.input')

-- ── ASS 颜色（BGR，不含 &H 前缀）───────────────────────────────
local C_BG_BOX   = '1A1A1A'
local C_HEADER   = '888888'
local C_NORMAL   = 'FFFFFF'
local C_ACTIVE   = '37C7EC'
local C_OFF      = 'AAAAAA'
local C_ACCENT   = '37C7EC'
local C_LIVE     = 'FF5C5C'

local function hex_to_ass(hex)
    hex = hex:gsub('^#', '')
    return hex:sub(5,6) .. hex:sub(3,4) .. hex:sub(1,2)
end

-- 字符宽度（LuaJIT 兼容）
local function text_display_width(s)
    local w = 0
    local i = 1
    while i <= #s do
        local b = s:byte(i)
        if b < 0x80 then w = w + 0.58; i = i + 1
        elseif b < 0xC0 then i = i + 1
        elseif b < 0xE0 then w = w + 0.7; i = i + 2
        elseif b < 0xF0 then w = w + 1.0; i = i + 3
        else w = w + 1.0; i = i + 4 end
    end
    return w
end

local menu = {
    open      = false,
    items     = {},
    rows      = {},
    panel     = {x1=0, y1=0, x2=0, y2=0},
    hovered   = 0,
    overlay   = nil,
    armed     = false,
    mouse_obs = false,
    -- B站扩展数据
    bilibili_playlist = nil,  -- {type, entries: [{title, url}]}
    loading  = false,
}

local draw
local close_overlay
local close_menu
local on_mouse_move
local on_click
local refresh_and_show
local fetch_bilibili_parts
local fetch_bilibili_watchlater

local function is_bilibili()
    local path = mp.get_property('path') or ''
    return path:find('bilibili%.com') ~= nil
end

-- ── 剪裁过长的标题 ──────────────────────────────────────────
local function trim_title(t, max)
    if not t or t == '' then return '(无标题)' end
    if #t <= max then return t end
    return t:sub(1, max - 2) .. '…'
end

-- ── 构建条目列表 ─────────────────────────────────────────────
local function build_items()
    local items = {}
    local path = mp.get_property('path') or ''
    local current_pos = (mp.get_property_native('playlist-pos') or 0) + 1
    local playlist = mp.get_property_native('playlist') or {}
    local count = mp.get_property_native('playlist-count') or 0

    if count > 0 then
        for i, entry in ipairs(playlist) do
            if i > 50 then break end  -- 最多显示 50 条
            local t = entry.title or entry.filename or '(无标题)'
            local lbl = string.format('%2d. %s', i, trim_title(t, 48))
            items[#items + 1] = {
                label     = lbl,
                is_active = (i == current_pos),
                action    = function()
                    mp.commandv('set', 'playlist-pos', tostring(i - 1))
                end,
            }
        end
    else
        local t = mp.get_property('media-title') or path or '(无)'
        items[#items + 1] = {
            label     = '1. ' .. trim_title(t, 50),
            is_active = true,
            action    = function() end,
        }
    end

    -- B 站扩展菜单项
    if is_bilibili() then
        items[#items + 1] = {
            label     = '─ B站扩展 ─',
            is_active = false,
            is_header = true,
            action    = function() end,
        }
        items[#items + 1] = {
            label     = '加载分P/合集列表',
            is_active = false,
            action    = function()
                fetch_bilibili_parts()
            end,
        }
        items[#items + 1] = {
            label     = '加载稍后再看',
            is_active = false,
            action    = function()
                fetch_bilibili_watchlater()
            end,
        }
    end

    return items
end

-- ── 获取分P/合集列表 ──────────────────────────────────────
fetch_bilibili_parts = function()
    menu.loading = true
    close_overlay()
    mp.osd_message('正在获取 B 站分P列表…', 10)
    local path = mp.get_property('path') or ''
    local url = path:gsub('^ytdl://', '')
    url = url:gsub('%?p=%d+', ''):gsub('&p=%d+', '')

    local cookies = 'C:\\Users\\Administrator\\Downloads\\MPV-WebLab\\bilibili-cookies.txt'
    local args = {
        'yt-dlp',
        '--flat-playlist',
        '-J',
    }
    if mp.get_property_bool('file-local-options/http-proxy') or mp.get_property('http-proxy') then
        local proxy = mp.get_property('http-proxy') or ''
        if proxy ~= '' then args[#args+1] = '--proxy'; args[#args+1] = proxy end
    end
    local cf = io.open(cookies, 'r')
    if cf then
        cf:close()
        args[#args+1] = '--cookies'
        args[#args+1] = cookies
    end
    args[#args+1] = url

    mp.command_native_async({
        name = 'subprocess',
        args = args,
        capture_stdout = true,
        capture_stderr = true,
    }, function(success, result)
        menu.loading = false
        if not success or result.status ~= 0 then
            mp.osd_message('获取分P列表失败: ' .. (result.stderr or '未知错误'), 3)
            return
        end
        local ok, data = pcall(function()
            local u = require('mp.utils')
            return u.parse_json(result.stdout)
        end)
        if not ok or not data then
            mp.osd_message('解析 B 站分P数据失败', 3)
            return
        end
        local entries = data.entries or (data._type == 'playlist' and data.entries) or {}
        if #entries == 0 then
            mp.osd_message('未找到分P/合集条目', 3)
            return
        end
        menu.bilibili_playlist = {
            type = 'multi-part',
            entries = {},
        }
        for _, e in ipairs(entries) do
            if e.url or e.webpage_url or e.id then
                table.insert(menu.bilibili_playlist.entries, {
                    title = e.title or '(无标题)',
                    url   = e.url or e.webpage_url or ('https://www.bilibili.com/video/' .. e.id),
                })
            end
        end
        refresh_and_show()
    end)
end

-- ── 获取稍后再看 ──────────────────────────────────────────
fetch_bilibili_watchlater = function()
    menu.loading = true
    close_overlay()
    mp.osd_message('正在获取 B 站稍后再看列表…', 10)
    local cookies = 'C:\\Users\\Administrator\\Downloads\\MPV-WebLab\\bilibili-cookies.txt'
    local cf = io.open(cookies, 'r')
    if not cf then
        mp.osd_message('未找到 B 站 cookies，请先登录 B 站', 3)
        menu.loading = false
        return
    end
    cf:close()

    local args = {
        'yt-dlp',
        '--flat-playlist',
        '-J',
        '--cookies', cookies,
        'https://www.bilibili.com/watchlater/',
    }
    local proxy = mp.get_property('http-proxy') or ''
    if proxy ~= '' then args[#args+1] = '--proxy'; args[#args+1] = proxy end

    mp.command_native_async({
        name = 'subprocess',
        args = args,
        capture_stdout = true,
        capture_stderr = true,
    }, function(success, result)
        menu.loading = false
        if not success or result.status ~= 0 then
            mp.osd_message('获取稍后再看失败: 请确认已登录 B 站', 3)
            return
        end
        local utils_ok, utils = pcall(require, 'mp.utils')
        local parse_json = utils_ok and utils.parse_json or nil
        if not parse_json then
            mp.osd_message('缺少 utils.parse_json', 3); return
        end
        local ok, data = pcall(function() return parse_json(result.stdout) end)
        if not ok or not data then
            mp.osd_message('解析稍后再看数据失败', 3); return
        end
        local entries = data.entries or (data._type == 'playlist' and data.entries) or {}
        if #entries == 0 then
            mp.osd_message('稍后再看列表为空', 3); return
        end
        menu.bilibili_playlist = {
            type = 'watch-later',
            entries = {},
        }
        for _, e in ipairs(entries) do
            local u = e.url or e.webpage_url or e.original_url or ''
            if u ~= '' then
                table.insert(menu.bilibili_playlist.entries, {
                    title = e.title or '(无标题)',
                    url   = u,
                })
            end
        end
        refresh_and_show()
    end)
end

refresh_and_show = function()
    menu.items   = build_items()
    menu.hovered = 0
    -- Append B站 playlist entries if available
    if menu.bilibili_playlist and #menu.bilibili_playlist.entries > 0 then
        menu.items[#menu.items + 1] = {
            label     = '─ ' .. (menu.bilibili_playlist.type == 'watch-later' and '稍后再看' or '分P/合集') .. ' ─',
            is_active = false,
            is_header = true,
            action    = function() end,
        }
        local current_url = (mp.get_property('path') or ''):gsub('^ytdl://', '')
        for i, e in ipairs(menu.bilibili_playlist.entries) do
            menu.items[#menu.items + 1] = {
                label     = string.format('%2d. %s', i, trim_title(e.title, 48)),
                is_active = (e.url == current_url),
                action    = (function(url)
                    return function()
                        mp.commandv('loadfile', 'ytdl://' .. url, 'replace')
                    end
                end)(e.url),
            }
        end
    end
    menu.open = true
    draw()
    if not menu.mouse_obs then
        menu.mouse_obs = mp.observe_property('mouse-pos', 'native', on_mouse_move)
    end
    mp.add_timeout(0.08, function()
        if not menu.open then return end
        menu.armed = true
        mp.add_forced_key_binding('MBTN_LEFT',  'weblab-pl-click',  on_click, { complex = false, repeatable = false })
        mp.add_forced_key_binding('ESC',         'weblab-pl-esc',    close_menu, { complex = false, repeatable = false })
        mp.add_forced_key_binding('MBTN_RIGHT',  'weblab-pl-rclick', close_menu, { complex = false, repeatable = false })
    end)
end

-- ── 面板绘制（复用 subtitle menu 的样式）─────────────────
draw = function()
    if not menu.open then return end
    local ow = mp.get_property_number('osd-width')  or 1280
    local oh = mp.get_property_number('osd-height') or 720

    local item_h    = math.max(26, math.floor(oh * 0.042))
    local fs        = math.max(14, math.floor(item_h * 0.54))
    local header_h  = math.max(20, math.floor(item_h * 0.7))
    local pad_x     = math.floor(item_h * 0.55)
    local radius    = math.max(6,  math.floor(item_h * 0.28))
    local accent_w  = 3
    local margin_l  = math.floor(ow * 0.065)
    local margin_b  = math.floor(oh * 0.112)

    local max_chars = 0
    for _, it in ipairs(menu.items) do
        local w = text_display_width(it.label)
        if w > max_chars then max_chars = w end
    end
    local panel_w = math.max(
        math.floor(ow * 0.22),
        math.floor(max_chars * fs * 0.62) + pad_x * 2 + accent_w + 6
    )

    local n       = #menu.items
    local panel_h = header_h + n * item_h + 6
    if n > 20 then panel_h = header_h + 20 * item_h + 6 end  -- 高度上限
    local px1     = margin_l
    local px2     = px1 + panel_w
    local py2     = oh - margin_b
    local py1     = py2 - panel_h

    menu.panel = { x1=px1, y1=py1, x2=px2, y2=py2 }

    menu.rows = {}
    local shown = math.min(n, 20)
    for i = 1, shown do
        local ry1 = py1 + header_h + (i-1) * item_h
        menu.rows[i] = { x1=px1, y1=ry1, x2=px2, y2=ry1 + item_h }
    end

    local ass = assd.ass_new()

    -- 面板背景
    ass:new_event()
    ass:an(7); ass:pos(0, 0)
    ass:append(string.format(
        '{\\blur0\\bord0\\1c&H%s&\\1a&H20&\\3a&HFF&}', hex_to_ass(C_BG_BOX)))
    ass:draw_start()
    ass:round_rect_cw(px1, py1, px2, py2, radius)
    ass:draw_stop()

    -- 标题 "播放列表"
    local hdr_y = py1 + math.floor(header_h * 0.7)
    ass:new_event(); ass:an(1); ass:pos(px1 + pad_x, hdr_y)
    ass:append(string.format(
        '{\\blur0\\bord0\\1c&H%s&\\fs%d\\q2}', hex_to_ass(C_HEADER), math.floor(fs * 0.8)))
    ass:append('播放列表')

    -- 条目行
    for i = 1, shown do
        local it = menu.items[i]
        local ry1, ry2 = menu.rows[i].y1, menu.rows[i].y2
        local cy = math.floor((ry1 + ry2) / 2)

        if i == menu.hovered and not it.is_header then
            ass:new_event(); ass:an(7); ass:pos(0, 0)
            ass:append(string.format(
                '{\\blur0\\bord0\\1c&H%s&\\1a&HD0&\\3a&HFF&}', hex_to_ass('FFFFFF')))
            ass:draw_start()
            ass:rect_cw(px1 + radius, ry1, px2 - radius, ry2)
            ass:draw_stop()
        end

        local text_color
        if it.is_header then
            text_color = '888888'
        elseif it.is_active then
            text_color = C_ACTIVE
        else
            text_color = C_NORMAL
        end

        if it.is_active and not it.is_header then
            ass:new_event(); ass:an(7); ass:pos(0, 0)
            ass:append(string.format(
                '{\\blur0\\bord0\\1c&H%s&\\1a&H00&}', hex_to_ass(C_ACCENT)))
            ass:draw_start()
            ass:rect_cw(px1 + 1, ry1 + 2, px1 + 1 + accent_w, ry2 - 2)
            ass:draw_stop()
        end

        local tx = px1 + pad_x + accent_w + 4
        if it.is_header then tx = px1 + pad_x end
        ass:new_event(); ass:an(4); ass:pos(tx, cy)
        ass:append(string.format(
            '{\\blur0\\bord0\\1c&H%s&\\fs%d\\q2}', hex_to_ass(text_color), fs))
        ass:append(it.label)
    end

    -- 加载指示
    if menu.loading then
        ass:new_event(); ass:an(1); ass:pos(px1 + pad_x, py2 - item_h)
        ass:append(string.format(
            '{\\blur0\\bord0\\1c&H%s&\\fs%d\\q2}', hex_to_ass(C_ACTIVE), fs))
        ass:append('加载中…')
    end

    if not menu.overlay then
        menu.overlay = mp.create_osd_overlay('ass-events')
        menu.overlay.z = 999
    end
    menu.overlay.res_x = ow
    menu.overlay.res_y = oh
    menu.overlay.data  = ass.text
    menu.overlay:update()
end

close_overlay = function()
    if menu.overlay then menu.overlay:remove() end
end

close_menu = function()
    if not menu.open then return end
    menu.open    = false
    menu.armed   = false
    menu.hovered = 0
    close_overlay()
    if menu.mouse_obs then
        mp.unobserve_property(menu.mouse_obs)
        menu.mouse_obs = false
    end
    mp.remove_key_binding('weblab-pl-click')
    mp.remove_key_binding('weblab-pl-esc')
    mp.remove_key_binding('weblab-pl-rclick')
end

on_mouse_move = function(_, pos)
    if not menu.open or not pos then return end
    local mx, my = pos.x, pos.y
    local new_h = 0
    for i, r in ipairs(menu.rows) do
        if mx >= r.x1 and mx <= r.x2 and my >= r.y1 and my <= r.y2 then
            new_h = i; break
        end
    end
    if new_h ~= menu.hovered then
        menu.hovered = new_h
        draw()
    end
end

on_click = function()
    if not menu.open or not menu.armed then return end
    local pos = mp.get_property_native('mouse-pos')
    local mx, my = pos and pos.x or -1, pos and pos.y or -1
    local p = menu.panel
    if mx < p.x1 or mx > p.x2 or my < p.y1 or my > p.y2 then
        close_menu(); return
    end
    for i, r in ipairs(menu.rows) do
        if mx >= r.x1 and mx <= r.x2 and my >= r.y1 and my <= r.y2 then
            local action = menu.items[i] and menu.items[i].action
            close_menu()
            if action then action() end
            return
        end
    end
    close_menu()
end

-- ── 打开面板（入口）─────────────────────────────────────────
local function open_menu()
    if menu.open then close_menu(); return end
    menu.bilibili_playlist = nil
    menu.loading = false
    menu.items   = build_items()
    menu.hovered = 0
    menu.open    = true
    menu.armed   = false

    draw()
    if not menu.mouse_obs then
        menu.mouse_obs = mp.observe_property('mouse-pos', 'native', on_mouse_move)
    end
    mp.add_timeout(0.08, function()
        if not menu.open then return end
        menu.armed = true
        mp.add_forced_key_binding('MBTN_LEFT',  'weblab-pl-click',  on_click, { complex = false, repeatable = false })
        mp.add_forced_key_binding('ESC',         'weblab-pl-esc',    close_menu, { complex = false, repeatable = false })
        mp.add_forced_key_binding('MBTN_RIGHT',  'weblab-pl-rclick', close_menu, { complex = false, repeatable = false })
    end)
end

-- ── 公共接口 ────────────────────────────────────────────
mp.register_script_message('weblab-playlist-menu', open_menu)
mp.add_key_binding('P', 'weblab-playlist-menu-key', open_menu)
mp.register_event('start-file', function()
    close_menu()
    menu.bilibili_playlist = nil
end)
mp.register_event('end-file', close_menu)

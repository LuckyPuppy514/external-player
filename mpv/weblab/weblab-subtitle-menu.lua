-- WebLab 字幕菜单 — B 站风格深色圆角面板
-- 替换 mpv.net 的内置 show-subtitle-tracks 菜单，提供可读语言名
-- 与 weblab-quality-menu.lua 同目录；部署到 portable_config/scripts/
--
-- 触发：left-click 字幕按钮 → script-message weblab-subtitle-menu
-- 右键/滚轮依然走原有 cycle sub / cycle sub down，不受影响。
local mp   = require 'mp'
local assd = require 'mp.assdraw'

-- ── 语言代码 → 可读中文名映射 ─────────────────────────────────────
local LANG_NAMES = {
    zh       = '中文',
    ['zh-cn']= '中文（简体）', ['zh-hans']= '中文（简体）',
    ['zh-tw']= '中文（繁體）', ['zh-hant']= '中文（繁體）',
    ['zh-hk']= '中文（粤）',
    en       = 'English', ['en-us']= 'English', ['en-gb']= 'English (UK)',
    ja       = '日本語',  ['ja-jp']= '日本語',
    ko       = '한국어',
    fr       = 'Français',
    de       = 'Deutsch',
    es       = 'Español',
    pt       = 'Português',  ['pt-br']= 'Português (BR)',
    it       = 'Italiano',
    ru       = 'Русский',
    ar       = 'العربية',
    th       = 'ภาษาไทย',
    vi       = 'Tiếng Việt',
    id       = 'Bahasa Indonesia',
    nl       = 'Nederlands',
    pl       = 'Polski',
    tr       = 'Türkçe',
    sv       = 'Svenska',
}

-- ASS 颜色（BGR，不含 &H 前缀）
local C_BG_BOX   = '1A1A1A'   -- 面板背景
local C_HEADER   = '888888'   -- "字幕" 标题灰色
local C_NORMAL   = 'FFFFFF'   -- 普通条目白色
local C_ACTIVE   = '37C7EC'   -- 当前选中蓝色（B站蓝）
local C_HOVER    = 'DDEEFF'   -- 悬停浅蓝白
local C_ACCENT   = '37C7EC'   -- 左侧高亮竖条
local C_OFF      = 'AAAAAA'   -- 关闭字幕灰

local function hex_to_ass(hex)
    -- '#RRGGBB' 或 'RRGGBB' → ASS BGR
    hex = hex:gsub('^#', '')
    return hex:sub(5,6) .. hex:sub(3,4) .. hex:sub(1,2)
end

-- ── 字符宽度估算（Lua 5.1 / LuaJIT 兼容，无位运算符）────────────
local function text_display_width(s)
    local w = 0
    local i = 1
    while i <= #s do
        local b = s:byte(i)
        if b < 0x80 then
            -- ASCII 半角
            w = w + 0.58
            i = i + 1
        elseif b < 0xC0 then
            -- UTF-8 续字节，跳过
            i = i + 1
        elseif b < 0xE0 then
            -- 2 字节序列（Latin 扩展等）半角
            w = w + 0.7
            i = i + 2
        elseif b < 0xF0 then
            -- 3 字节序列：CJK、阿拉伯文等，全角
            w = w + 1.0
            i = i + 3
        else
            -- 4 字节序列（少见）全角
            w = w + 1.0
            i = i + 4
        end
    end
    return w
end

-- ── 轨道过滤与语言名解析 ──────────────────────────────────────────
local SKIP_KEYWORDS = { 'danmaku', 'live_chat', 'live chat', 'barrage' }

local function is_danmaku(lang, title)
    local s = ((lang or '') .. ' ' .. (title or '')):lower()
    for _, kw in ipairs(SKIP_KEYWORDS) do
        if s:find(kw, 1, true) then return true end
    end
    return false
end

local function lang_label(lang, title)
    if not lang or lang == '' then lang = nil end
    -- yt-dlp B 站：ai-zh, ai-en, ai-ja …
    local ai = false
    local code = lang
    if code then
        code = code:lower()
        if code:sub(1, 3) == 'ai-' then
            ai   = true
            code = code:sub(4)
        elseif code == 'ai' then
            ai   = true
            code = nil
        end
    end
    -- 尝试从 title 推断语言（当 lang 为空时）
    if not code and title then
        local tl = title:lower()
        for k in pairs(LANG_NAMES) do
            if tl:find(k, 1, true) then code = k; break end
        end
    end
    local name = (code and LANG_NAMES[code]) or code or title or '未知语言'
    if ai then name = name .. '（AI）' end
    return name
end

-- ── 面板状态 ────────────────────────────────────────────────────────
local menu = {
    open      = false,
    items     = {},     -- {label, action, is_active}
    rows      = {},     -- {y1, y2, x1, x2} per item (screen coords)
    panel     = {x1=0, y1=0, x2=0, y2=0},
    hovered   = 0,      -- index into items, 0 = none
    overlay   = nil,
    armed     = false,  -- true after deferred 注册，防止开菜单的那次点击立刻关菜单
    mouse_obs = false,
}

-- ── 构建条目列表 ─────────────────────────────────────────────────
local function build_items()
    local items = {}
    local current_sid = mp.get_property_native('sid')       -- number or false/nil
    local sub_vis     = mp.get_property_native('sub-visibility')

    -- 关闭字幕
    local off_active = (current_sid == false or current_sid == nil
                        or not sub_vis)
    items[#items+1] = {
        label     = '关闭字幕',
        is_active = off_active,
        action    = function()
            mp.set_property('sub-visibility', 'no')
        end,
    }

    local tracks = mp.get_property_native('track-list') or {}
    for _, t in ipairs(tracks) do
        if t.type == 'sub' then
            local lang  = t.lang  or ''
            local title = t.title or ''
            if not is_danmaku(lang, title) then
                local lbl = lang_label(lang, title)
                items[#items+1] = {
                    label     = lbl,
                    is_active = (not off_active) and (t.id == current_sid),
                    action    = function()
                        mp.set_property('sid', tostring(t.id))
                        mp.set_property('sub-visibility', 'yes')
                    end,
                }
            end
        end
    end
    return items
end

-- ── 绘制面板 ─────────────────────────────────────────────────────
local function draw()
    if not menu.open then return end
    local ow = mp.get_property_number('osd-width')  or 1280
    local oh = mp.get_property_number('osd-height') or 720

    -- 尺寸常数（相对屏高）
    local item_h    = math.max(28, math.floor(oh * 0.048))
    local fs        = math.max(16, math.floor(item_h * 0.56))
    local header_h  = math.max(22, math.floor(item_h * 0.72))
    local pad_x     = math.floor(item_h * 0.65)
    local radius    = math.max(6,  math.floor(item_h * 0.28))
    local accent_w  = 3
    local margin_l  = math.floor(ow * 0.065)   -- 左边缘，对齐字幕按钮位置
    local margin_b  = math.floor(oh * 0.112)   -- 高于底部控制栏

    -- 计算面板宽度（按最长标签）
    local max_chars = 0
    for _, it in ipairs(menu.items) do
        local w = text_display_width(it.label)
        if w > max_chars then max_chars = w end
    end
    local panel_w = math.max(
        math.floor(ow * 0.15),
        math.floor(max_chars * fs * 0.62) + pad_x * 2 + accent_w + 6
    )

    local n       = #menu.items
    local panel_h = header_h + n * item_h + 4
    local px1     = margin_l
    local px2     = px1 + panel_w
    local py2     = oh - margin_b
    local py1     = py2 - panel_h

    menu.panel = { x1=px1, y1=py1, x2=px2, y2=py2 }

    -- 计算每行命中区域
    menu.rows = {}
    for i = 1, n do
        local ry1 = py1 + header_h + (i-1) * item_h
        local ry2 = ry1 + item_h
        menu.rows[i] = { x1=px1, y1=ry1, x2=px2, y2=ry2 }
    end

    -- ── 画 ASS ─────────────────────────────────────────────────
    local ass = assd.ass_new()

    -- 面板背景
    ass:new_event()
    ass:an(7)
    ass:pos(0, 0)
    ass:append(string.format(
        '{\\blur0\\bord0\\1c&H%s&\\1a&H20&\\3a&HFF&}',
        hex_to_ass(C_BG_BOX)))
    ass:draw_start()
    ass:round_rect_cw(px1, py1, px2, py2, radius)
    ass:draw_stop()

    -- 标题行 "字幕"
    local hdr_y = py1 + math.floor(header_h * 0.72)
    ass:new_event()
    ass:an(1)
    ass:pos(px1 + pad_x, hdr_y)
    ass:append(string.format(
        '{\\blur0\\bord0\\1c&H%s&\\fs%d\\q2}',
        hex_to_ass(C_HEADER), math.floor(fs * 0.82)))
    ass:append('字幕')

    -- 条目行
    for i, it in ipairs(menu.items) do
        local ry1 = menu.rows[i].y1
        local ry2 = menu.rows[i].y2
        local cy  = math.floor((ry1 + ry2) / 2)

        -- 悬停背景
        if i == menu.hovered then
            ass:new_event()
            ass:an(7)
            ass:pos(0, 0)
            ass:append(string.format(
                '{\\blur0\\bord0\\1c&H%s&\\1a&HD0&\\3a&HFF&}',
                hex_to_ass('FFFFFF')))
            ass:draw_start()
            ass:rect_cw(px1 + radius, ry1, px2 - radius, ry2)
            ass:draw_stop()
        end

        -- 当前选中：左竖条 + 蓝色文字
        local text_color
        if it.is_active then
            text_color = C_ACTIVE
            ass:new_event()
            ass:an(7)
            ass:pos(0, 0)
            ass:append(string.format(
                '{\\blur0\\bord0\\1c&H%s&\\1a&H00&}',
                hex_to_ass(C_ACCENT)))
            ass:draw_start()
            ass:rect_cw(px1 + 1, ry1 + 3, px1 + 1 + accent_w, ry2 - 3)
            ass:draw_stop()
        elseif it.label == '关闭字幕' then
            text_color = C_OFF
        else
            text_color = C_NORMAL
        end

        -- 文字
        local tx = px1 + pad_x + accent_w + 4
        ass:new_event()
        ass:an(4)
        ass:pos(tx, cy)
        ass:append(string.format(
            '{\\blur0\\bord0\\1c&H%s&\\fs%d\\q2}',
            hex_to_ass(text_color), fs))
        ass:append(it.label)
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

-- ── 关闭面板 ─────────────────────────────────────────────────────
local function close_menu()
    if not menu.open then return end
    menu.open    = false
    menu.armed   = false
    menu.hovered = 0
    if menu.overlay then
        menu.overlay:remove()
    end
    if menu.mouse_obs then
        mp.unobserve_property(menu.mouse_obs)
        menu.mouse_obs = false
    end
    mp.remove_key_binding('weblab-sub-click')
    mp.remove_key_binding('weblab-sub-esc')
    mp.remove_key_binding('weblab-sub-rclick')
end

-- ── 鼠标移动：更新悬停高亮 ────────────────────────────────────────
local function on_mouse_move(_, pos)
    if not menu.open or not pos then return end
    local mx, my = pos.x, pos.y
    local new_h  = 0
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

-- ── 点击处理 ─────────────────────────────────────────────────────
local function on_click()
    if not menu.open  then return end
    if not menu.armed then return end   -- 吸收开菜单那次点击
    local pos = mp.get_property_native('mouse-pos')
    local mx  = pos and pos.x or -1
    local my  = pos and pos.y or -1
    -- 面板外 → 关菜单
    local p = menu.panel
    if mx < p.x1 or mx > p.x2 or my < p.y1 or my > p.y2 then
        close_menu(); return
    end
    -- 命中行 → 执行并关菜单
    for i, r in ipairs(menu.rows) do
        if mx >= r.x1 and mx <= r.x2 and my >= r.y1 and my <= r.y2 then
            local action = menu.items[i] and menu.items[i].action
            close_menu()
            if action then action() end
            return
        end
    end
    -- 命中面板其他区域（如标题行）→ 仅关菜单
    close_menu()
end

-- ── 打开面板 ─────────────────────────────────────────────────────
local function open_menu()
    if menu.open then close_menu(); return end

    menu.items   = build_items()
    menu.hovered = 0
    menu.open    = true
    menu.armed   = false

    draw()

    -- 鼠标移动监听
    if not menu.mouse_obs then
        menu.mouse_obs = mp.observe_property('mouse-pos', 'native', on_mouse_move)
    end

    -- 延迟 80ms 注册点击绑定：让开菜单的那次 mouse-up 先走掉
    mp.add_timeout(0.08, function()
        if not menu.open then return end
        menu.armed = true
        mp.add_forced_key_binding('MBTN_LEFT',  'weblab-sub-click',
            on_click, { complex = false, repeatable = false })
        mp.add_forced_key_binding('ESC',         'weblab-sub-esc',
            close_menu, { complex = false, repeatable = false })
        mp.add_forced_key_binding('MBTN_RIGHT',  'weblab-sub-rclick',
            close_menu, { complex = false, repeatable = false })
    end)
end

-- ── 公共接口 ──────────────────────────────────────────────────────
mp.register_script_message('weblab-subtitle-menu', open_menu)
mp.add_key_binding('S', 'weblab-subtitle-menu-key', open_menu)

-- 换片时自动关菜单
mp.register_event('start-file', close_menu)
mp.register_event('end-file',   close_menu)

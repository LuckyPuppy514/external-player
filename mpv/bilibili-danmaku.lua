local mp = require 'mp'
local msg = require 'mp.msg'
local options = require 'mp.options'
local utils = require 'mp.utils'

local opts = {
    enabled = true,
    key = 'D',
    font = 'Microsoft YaHei UI',
    font_size = 36,
    opacity = 0.92,
    outline = 2.0,
    scroll_duration = 10.0,
    fixed_duration = 4.0,
    display_area = 0.68,
    top_margin = 36,
    bottom_margin = 150,
    max_active = 36,
    fps = 0,
}
options.read_options(opts, 'bilibili_danmaku')

local WIDTH = 1920
local HEIGHT = 1080
local LIVE_FILE_PROPERTY = 'user-data/bilibili-live-quality/danmaku-file'
local ENABLED_PROPERTY = 'user-data/bilibili-danmaku/enabled'
local AVAILABLE_PROPERTY = 'user-data/bilibili-danmaku/available'
local KIND_PROPERTY = 'user-data/bilibili-danmaku/kind'
local COUNT_PROPERTY = 'user-data/bilibili-danmaku/count'
local MAX_ACTIVE_PROPERTY = 'user-data/bilibili-danmaku/max-active'
local MAX_ACTIVE_PRESETS = { 12, 24, 36, 48, 72 }

local overlay = mp.create_osd_overlay('ass-events')
overlay.res_x = WIDTH
overlay.res_y = HEIGHT

local function script_directory()
    local directory = mp.get_script_directory and mp.get_script_directory() or nil
    if directory and directory ~= '' then return directory end
    local source = tostring(debug.getinfo(1, 'S').source or '')
    if source:sub(1, 1) == '@' then source = source:sub(2) end
    return select(1, utils.split_path(source))
end

local function absolute_config_path(relative)
    local expanded = mp.command_native({ 'expand-path', '~~/' .. relative })
    if tostring(expanded):match('^%a:[/\\]') or tostring(expanded):match('^[/\\][/\\]') then
        return expanded
    end
    return utils.join_path(utils.join_path(script_directory(), '..'), relative)
end

local state_path = absolute_config_path('script-opts/bilibili_danmaku_state.json')
local cache_directory = absolute_config_path('cache/bilibili-danmaku')
local helper_path = absolute_config_path('bilibili-live-timeshift/bilibili-live-timeshift.exe')
local cookie_path = absolute_config_path('bilibili-cookies.txt')

local state = {
    enabled = opts.enabled,
    available = false,
    kind = '',
    messages = {},
    cursor = 1,
    active = {},
    lanes = {},
    top_lanes = {},
    bottom_lanes = {},
    generation = 0,
    fetch_running = false,
    notify_on_load = false,
    live_path = '',
    live_offset = 0,
    live_last_read = 0,
    pending_enable = false,
    enable_retry_timer = nil,
    live_last_sync = 0,
    last_time = nil,
    media_anchor = nil,
    clock_anchor = nil,
    last_media_sample = nil,
    was_paused = nil,
    state_write_timer = nil,
    overlay_visible = false,
    max_active = math.max(1, math.min(200, math.floor(tonumber(opts.max_active) or 36))),
}

local function read_json_file(path)
    local file = io.open(path, 'rb')
    if not file then return nil end
    local contents = file:read('*a')
    file:close()
    return utils.parse_json(contents)
end

local persisted = read_json_file(state_path)
if type(persisted) == 'table' and type(persisted.enabled) == 'boolean' then
    state.enabled = persisted.enabled
end
if type(persisted) == 'table' and tonumber(persisted.max_active) then
    state.max_active = math.max(1, math.min(200, math.floor(tonumber(persisted.max_active))))
end

local function write_enabled_state()
    state.state_write_timer = nil
    local file, open_error = io.open(state_path, 'wb')
    if not file then
        msg.error('Failed to save danmaku state: ' .. tostring(open_error))
        return
    end
    file:write(string.format(
        '{"enabled":%s,"max_active":%d}',
        state.enabled and 'true' or 'false', state.max_active))
    file:close()
end

local function schedule_state_write()
    if state.state_write_timer then state.state_write_timer:kill() end
    state.state_write_timer = mp.add_timeout(0.2, write_enabled_state)
end

-- 渲染定时器按需启停：定时器在脚本尾部创建，这里先占位。
local sync_render_timer

local function publish_state()
    mp.set_property_number(ENABLED_PROPERTY, state.enabled and 1 or 0)
    mp.set_property_number(AVAILABLE_PROPERTY, state.available and 1 or 0)
    mp.set_property(KIND_PROPERTY, state.kind)
    mp.set_property_number(COUNT_PROPERTY, #state.messages)
    mp.set_property_number(MAX_ACTIVE_PROPERTY, state.max_active)
    if sync_render_timer then sync_render_timer() end
end

local function clear_overlay()
    if not state.overlay_visible then return end
    overlay:remove()
    state.overlay_visible = false
end

local function reset_playback_cursor(time)
    time = tonumber(time) or 0
    state.active = {}
    state.lanes = {}
    state.top_lanes = {}
    state.bottom_lanes = {}
    local low = 1
    local high = #state.messages + 1
    local target = math.max(0, time - 0.35)
    while low < high do
        local middle = math.floor((low + high) / 2)
        if middle <= #state.messages and state.messages[middle].t < target then
            low = middle + 1
        else
            high = middle
        end
    end
    state.cursor = low
    state.last_time = time
    state.media_anchor = time
    state.clock_anchor = mp.get_time()
    state.last_media_sample = time
    state.was_paused = mp.get_property_native('pause') == true
    clear_overlay()
end

local function reset_media()
    if state.enable_retry_timer then
        state.enable_retry_timer:kill()
        state.enable_retry_timer = nil
    end
    state.pending_enable = false
    state.generation = state.generation + 1
    state.available = false
    state.kind = ''
    state.messages = {}
    state.cursor = 1
    state.active = {}
    state.lanes = {}
    state.top_lanes = {}
    state.bottom_lanes = {}
    state.fetch_running = false
    state.notify_on_load = false
    state.live_path = ''
    state.live_offset = 0
    state.live_last_read = 0
    state.live_last_sync = 0
    state.last_time = nil
    state.media_anchor = nil
    state.clock_anchor = nil
    state.last_media_sample = nil
    state.was_paused = nil
    publish_state()
    clear_overlay()
end

local function normalize_message(parsed)
    if type(parsed) ~= 'table' or type(parsed.x) ~= 'string' or parsed.x == '' then return nil end
    local time = tonumber(parsed.t)
    if not time or time < 0 then return nil end
    local mode = tonumber(parsed.m) or 1
    if mode < 1 or mode > 6 then return nil end
    return {
        i = tonumber(parsed.i) or 0,
        t = time,
        m = mode,
        s = tonumber(parsed.s) or 25,
        c = tonumber(parsed.c) or 0xffffff,
        x = parsed.x,
    }
end

local function append_json_line(line)
    local parsed = utils.parse_json(line)
    local item = normalize_message(parsed)
    if item then state.messages[#state.messages + 1] = item end
end

local function load_json_lines(path)
    local file = io.open(path, 'rb')
    if not file then return false end
    for line in file:lines() do append_json_line(line) end
    file:close()
    table.sort(state.messages, function(left, right)
        if left.t == right.t then return left.i < right.i end
        return left.t < right.t
    end)
    return true
end

local function read_live_updates()
    if state.live_path == '' then return end
    local now = mp.get_time()
    if now - state.live_last_read < 0.1 then return end
    state.live_last_read = now
    local file = io.open(state.live_path, 'rb')
    if not file then return end
    local previous_count = #state.messages
    local size = file:seek('end') or 0
    if size < state.live_offset then state.live_offset = 0 end
    file:seek('set', state.live_offset)
    while true do
        local line = file:read('*l')
        if not line then break end
        append_json_line(line)
        state.live_offset = file:seek() or state.live_offset
    end
    file:close()
    if #state.messages ~= previous_count then
        mp.set_property_number(COUNT_PROPERTY, #state.messages)
    end
end

local function attach_live_file(path)
    path = tostring(path or '')
    if path == '' or not utils.file_info(path) then return false end
    state.kind = 'live'
    state.available = true
    state.live_path = path
    state.live_offset = 0
    read_live_updates()
    reset_playback_cursor(mp.get_property_number('playback-time', 0) or 0)
    publish_state()
    return true
end

local function sync_live_file(path)
    if path == nil then
        local now = mp.get_time()
        if now - state.live_last_sync < 0.1 then return false end
        state.live_last_sync = now
        path = mp.get_property(LIVE_FILE_PROPERTY, '')
    end
    path = tostring(path or '')
    if path == '' or path == state.live_path or not utils.file_info(path) then return false end
    state.messages = {}
    state.active = {}
    state.cursor = 1
    return attach_live_file(path)
end

local function current_vod_cid()
    local cid = mp.get_opt and mp.get_opt('cid') or nil
    if not cid or not tostring(cid):match('^%d+$') then return nil end
    return tostring(cid)
end

local function mark_current_source(live_path)
    live_path = tostring(live_path or mp.get_property(LIVE_FILE_PROPERTY, '') or '')
    if live_path ~= '' and utils.file_info(live_path) then
        state.kind = 'live'
        state.available = true
        publish_state()
        return 'live'
    end
    if current_vod_cid() then
        state.kind = 'vod'
        state.available = true
        publish_state()
        return 'vod'
    end
    return nil
end

local function fetch_vod(notify_when_ready)
    if not state.enabled or state.live_path ~= '' then return end
    if state.fetch_running then
        state.notify_on_load = state.notify_on_load or notify_when_ready == true
        return
    end
    local cid = current_vod_cid()
    if not cid then return end
    if not utils.file_info(helper_path) then
        msg.warn('Danmaku helper not found: ' .. tostring(helper_path))
        if notify_when_ready and state.enabled then
            mp.osd_message('B站弹幕组件缺失', 3)
        end
        return
    end
    local duration = mp.get_property_number('duration', 0) or 0
    local segments = math.max(1, math.ceil(duration / 360))
    local output = utils.join_path(cache_directory, tostring(cid) .. '.jsonl')
    local generation = state.generation
    local args = {
        helper_path,
        '--vod-danmaku-cid', tostring(cid),
        '--segments', tostring(segments),
        '--output', output,
    }
    if utils.file_info(cookie_path) then
        args[#args + 1] = '--cookie-file'
        args[#args + 1] = cookie_path
    end
    state.fetch_running = true
    state.notify_on_load = notify_when_ready == true
    mp.command_native_async({
        name = 'subprocess',
        playback_only = false,
        capture_stdout = true,
        capture_stderr = true,
        args = args,
    }, function(success, result, error)
        if generation ~= state.generation then return end
        state.fetch_running = false
        local show_loaded_notice = state.notify_on_load
        state.notify_on_load = false
        if not success or not result or result.status ~= 0 then
            msg.error('Failed to fetch Bilibili danmaku: ' .. tostring((result and result.stderr) or error))
            if state.enabled then mp.osd_message('B站弹幕获取失败', 3) end
            return
        end
        state.messages = {}
        if not load_json_lines(output) then return end
        state.kind = 'vod'
        state.available = #state.messages > 0
        reset_playback_cursor(mp.get_property_number('playback-time', 0) or 0)
        publish_state()
        if state.available and state.enabled and show_loaded_notice then
            mp.osd_message('已加载 ' .. tostring(#state.messages) .. ' 条B站弹幕', 3)
        end
    end)
end

local function codepoint_count(value)
    local _, continuation = tostring(value):gsub('[\128-\191]', '')
    return math.max(1, #tostring(value) - continuation)
end

local function ass_escape(value)
    return tostring(value or '')
        :gsub('\\', '＼')
        :gsub('{', '｛')
        :gsub('}', '｝')
        :gsub('[\r\n]+', ' ')
end

local function ass_color(rgb)
    local value = math.max(0, math.min(0xffffff, tonumber(rgb) or 0xffffff))
    local red = math.floor(value / 0x10000) % 0x100
    local green = math.floor(value / 0x100) % 0x100
    local blue = value % 0x100
    return string.format('%02X%02X%02X', blue, green, red)
end

local function event_font_size(item)
    local scale = math.max(0.8, math.min(1.35, (item.s or 25) / 25))
    return math.floor((tonumber(opts.font_size) or 36) * scale + 0.5)
end

local function event_style(item, font_size)
    local alpha = math.floor((1 - math.max(0.05, math.min(1, opts.opacity))) * 255 + 0.5)
    return string.format(
        '\\fn%s\\fs%d\\bord%.1f\\shad0\\alpha&H%02X&\\1c&H%s&',
        ass_escape(opts.font), font_size, tonumber(opts.outline), alpha, ass_color(item.c))
end

local function choose_lane(item, duration, text_width, font_size)
    local line_height = math.max(20, math.floor(font_size * 1.22))
    local usable_height = math.max(line_height, HEIGHT * math.max(0.2, math.min(0.9, opts.display_area)) - opts.top_margin)
    local lane_count = math.max(1, math.floor(usable_height / line_height))
    local lane_table = state.lanes
    if item.m == 5 then lane_table = state.top_lanes end
    if item.m == 4 then lane_table = state.bottom_lanes end
    local selected = nil
    for lane = 1, lane_count do
        if (lane_table[lane] or 0) <= item.t then
            selected = lane
            break
        end
    end
    if not selected then return nil end
    if item.m == 4 or item.m == 5 then
        lane_table[selected] = item.t + duration
    else
        local gap = duration * math.min(0.45, (text_width + 80) / (WIDTH + text_width))
        lane_table[selected] = item.t + math.max(0.55, gap)
    end
    local y
    if item.m == 4 then
        y = HEIGHT - opts.bottom_margin - (selected - 1) * line_height
    else
        y = opts.top_margin + (selected - 1) * line_height
    end
    return selected, y
end

local function activate_messages(time)
    while state.cursor <= #state.messages do
        local item = state.messages[state.cursor]
        if item.t > time + 0.08 then break end
        state.cursor = state.cursor + 1
        if item.t >= time - 0.45 and #state.active < state.max_active then
            local duration = (item.m == 4 or item.m == 5)
                and tonumber(opts.fixed_duration)
                or tonumber(opts.scroll_duration)
            local font_size = event_font_size(item)
            local text_width = math.max(font_size, codepoint_count(item.x) * font_size)
            local lane, y = choose_lane(item, duration, text_width, font_size)
            if lane then
                state.active[#state.active + 1] = {
                    item = item,
                    start = item.t,
                    finish = item.t + duration,
                    duration = duration,
                    width = text_width,
                    y = y,
                    font_size = font_size,
                    tags = event_style(item, font_size),
                    text = ass_escape(item.x),
                }
            end
        end
    end
end

-- render 每帧最多跑 144 次，缓冲区复用、active 原地压缩，避免每帧新建两张表。
local render_lines = {}

local function render(time)
    if not state.enabled or not state.available then
        clear_overlay()
        return
    end
    local active_list = state.active
    local line_count = 0
    local kept = 0
    for index = 1, #active_list do
        local active = active_list[index]
        if time < active.finish and time >= active.start - 0.1 then
            local item = active.item
            local tags = active.tags
            if item.m == 4 then
                tags = tags .. string.format('\\an2\\pos(%d,%d)', WIDTH / 2, active.y)
            elseif item.m == 5 then
                tags = tags .. string.format('\\an8\\pos(%d,%d)', WIDTH / 2, active.y)
            else
                local progress = math.max(0, math.min(1, (time - active.start) / active.duration))
                local x
                if item.m == 6 then
                    x = -active.width + progress * (WIDTH + active.width)
                else
                    x = WIDTH - progress * (WIDTH + active.width)
                end
                tags = tags .. string.format('\\an7\\pos(%d,%d)', math.floor(x + 0.5), active.y)
            end
            line_count = line_count + 1
            render_lines[line_count] = '{' .. tags .. '}' .. active.text
            kept = kept + 1
            active_list[kept] = active
        end
    end
    for index = #active_list, kept + 1, -1 do
        active_list[index] = nil
    end
    if line_count == 0 then
        clear_overlay()
        return
    end
    overlay.data = table.concat(render_lines, '\n', 1, line_count)
    overlay:update()
    state.overlay_visible = true
end

local function smooth_playback_time(media_time)
    local now = mp.get_time()
    local paused = mp.get_property_native('pause') == true
    local speed = mp.get_property_number('speed', 1) or 1
    local anchor_missing = state.media_anchor == nil or state.clock_anchor == nil
    local pause_changed = state.was_paused ~= nil and state.was_paused ~= paused

    if anchor_missing or paused or pause_changed then
        state.media_anchor = media_time
        state.clock_anchor = now
    else
        local predicted = state.media_anchor + (now - state.clock_anchor) * speed
        local error = media_time - predicted
        local sample_changed = state.last_media_sample == nil
            or math.abs(media_time - state.last_media_sample) > 0.0001
        if math.abs(error) > 0.5 then
            state.media_anchor = media_time
            state.clock_anchor = now
        elseif sample_changed then
            state.media_anchor = predicted + error * 0.25
            state.clock_anchor = now
        end
    end

    state.last_media_sample = media_time
    state.was_paused = paused
    if paused then return media_time end
    return state.media_anchor + (now - state.clock_anchor) * speed
end

local function tick()
    if not state.enabled then
        clear_overlay()
        return
    end
    local media_time = mp.get_property_number('playback-time')
    if not media_time then
        clear_overlay()
        return
    end
    if state.last_time
        and (media_time < state.last_time - 0.5 or media_time > state.last_time + 1.0) then
        reset_playback_cursor(media_time)
    end
    state.last_time = media_time
    local time = smooth_playback_time(media_time)
    activate_messages(time)
    render(time)
end

local function stop_enable_retry()
    if state.enable_retry_timer then
        state.enable_retry_timer:kill()
        state.enable_retry_timer = nil
    end
    state.pending_enable = false
end

local function enable_from_source(source, had_loaded_vod)
    stop_enable_retry()
    state.enabled = true
    publish_state()
    schedule_state_write()
    mp.osd_message('弹幕已开启', 2)

    if source == 'live' then
        local live_path = mp.get_property(LIVE_FILE_PROPERTY, '')
        if not sync_live_file(live_path) then
            read_live_updates()
            reset_playback_cursor(mp.get_property_number('playback-time', 0) or 0)
            publish_state()
        end
    elseif had_loaded_vod then
        reset_playback_cursor(mp.get_property_number('playback-time', 0) or 0)
    else
        fetch_vod(true)
    end
end

local function try_enable(had_loaded_vod)
    local source = mark_current_source()
    if not source then return false end
    enable_from_source(source, had_loaded_vod)
    return true
end

local function toggle()
    if state.enabled then
        stop_enable_retry()
        state.enabled = false
        state.notify_on_load = false
        publish_state()
        schedule_state_write()
        clear_overlay()
        mp.osd_message('弹幕已关闭', 2)
        return
    end

    if state.pending_enable then
        stop_enable_retry()
        mp.osd_message('已取消开启弹幕', 2)
        return
    end

    local had_loaded_vod = state.kind == 'vod' and #state.messages > 0
    if try_enable(had_loaded_vod) then return end

    state.pending_enable = true
    mp.osd_message('正在等待弹幕来源…', 2)
    mp.commandv('script-message-to', 'bilibili_live_quality', 'republish-danmaku-file')
    local attempts = 0
    state.enable_retry_timer = mp.add_periodic_timer(0.1, function()
        attempts = attempts + 1
        if try_enable(had_loaded_vod) then return end
        if attempts >= 30 then
            stop_enable_retry()
            mp.osd_message('当前内容没有可用弹幕', 3)
        end
    end)
end

local function cycle_max_active(direction)
    direction = tonumber(direction) or 1
    local next_value
    if direction >= 0 then
        for _, value in ipairs(MAX_ACTIVE_PRESETS) do
            if value > state.max_active then
                next_value = value
                break
            end
        end
        next_value = next_value or MAX_ACTIVE_PRESETS[1]
    else
        for index = #MAX_ACTIVE_PRESETS, 1, -1 do
            if MAX_ACTIVE_PRESETS[index] < state.max_active then
                next_value = MAX_ACTIVE_PRESETS[index]
                break
            end
        end
        next_value = next_value or MAX_ACTIVE_PRESETS[#MAX_ACTIVE_PRESETS]
    end
    state.max_active = next_value
    publish_state()
    schedule_state_write()
    mp.osd_message('弹幕数量上限：' .. tostring(state.max_active), 2)
end

local function set_max_active(value)
    local parsed = tonumber(value)
    if not parsed then return end
    state.max_active = math.max(1, math.min(200, math.floor(parsed)))
    publish_state()
    schedule_state_write()
    mp.osd_message('弹幕数量上限：' .. tostring(state.max_active), 2)
end

mp.add_key_binding(opts.key, 'toggle', toggle)
mp.register_script_message('toggle', toggle)
mp.register_script_message('cycle-max-active', cycle_max_active)
mp.register_script_message('set-max-active', set_max_active)
mp.register_script_message('attach-live-file', function(path)
    if state.enabled then
        sync_live_file(path)
    else
        mark_current_source(path)
    end
end)

mp.observe_property(LIVE_FILE_PROPERTY, 'string', function(_, value)
    if state.enabled then
        sync_live_file(value)
    else
        mark_current_source(value)
    end
end)

mp.register_event('file-loaded', function()
    reset_media()
    local live_path = mp.get_property(LIVE_FILE_PROPERTY, '')
    local source = mark_current_source(live_path)
    if not state.enabled then return end
    if source == 'live' then
        sync_live_file(live_path)
    elseif source == 'vod' then
        mp.add_timeout(0.2, function() fetch_vod(false) end)
    end
end)

mp.register_event('seek', function()
    reset_playback_cursor(mp.get_property_number('playback-time', 0) or 0)
end)

mp.register_event('shutdown', function()
    stop_enable_retry()
    if state.state_write_timer then state.state_write_timer:kill() end
    write_enabled_state()
end)

publish_state()

local function poll_live()
    if not state.enabled then
        local now = mp.get_time()
        if now - state.live_last_sync >= 0.5 then
            state.live_last_sync = now
            mark_current_source()
        end
        return
    end
    sync_live_file()
    read_live_updates()
end

local function resolved_render_fps(display_fps)
    local configured = tonumber(opts.fps) or 0
    if configured > 0 then return math.max(15, math.min(144, configured)) end
    local display = tonumber(display_fps) or mp.get_property_number('display-fps', 60) or 60
    if display < 30 then display = 60 end
    local divisor = math.max(1, math.ceil(display / 90))
    return math.max(30, math.min(144, display / divisor))
end

local render_timer = mp.add_periodic_timer(1 / resolved_render_fps(), tick)

-- 关闭弹幕或当前内容没有弹幕源时，没有任何东西可画。让 30~144Hz 的渲染
-- 定时器继续空转只是白白占用 CPU，这里随状态启停。
sync_render_timer = function()
    local should_render = state.enabled and state.available
    if should_render then
        if not render_timer:is_enabled() then render_timer:resume() end
    elseif render_timer:is_enabled() then
        render_timer:kill()
        clear_overlay()
    end
end
sync_render_timer()

mp.add_periodic_timer(0.1, poll_live)

if (tonumber(opts.fps) or 0) <= 0 then
    mp.observe_property('display-fps', 'number', function(_, value)
        render_timer.timeout = 1 / resolved_render_fps(value)
    end)
end

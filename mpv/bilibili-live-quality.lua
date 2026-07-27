local mp = require 'mp'
local msg = require 'mp.msg'
local options = require 'mp.options'
local utils = require 'mp.utils'

local opts = {
    curl_path = 'curl.exe',
    cookie_file = '',
    preferred_line = 0,
    menu_timeout = 15,
    initial_quality = '10000',
    auto_open = false,
    timeshift_enabled = true,
    timeshift_helper = '',
    timeshift_cache_root = 'E:\\.mpv-bilibili-timeshift',
    timeshift_retention_seconds = 14400,
    timeshift_delete_delay_seconds = 900,
    timeshift_start_timeout = 30,
    timeshift_keyboard_edge_guard_seconds = 2,
    timeshift_keyboard_seek_seconds = 10,
    room_id = '',
}
options.read_options(opts, 'bilibili_live_quality')

local QUALITY_NAMES = {
    ['30000'] = '杜比',
    ['20000'] = '4K',
    ['15000'] = '2K',
    ['10000'] = '原画',
    ['400'] = '蓝光',
    ['250'] = '超清',
    ['150'] = '高清',
    ['80'] = '流畅',
}

local USER_AGENT = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/131.0 Safari/537.36'
local API_BASE = 'https://api.live.bilibili.com/xlive/web-room/v2/index/getRoomPlayInfo?'
local TIME_OFFSET_PROPERTY = 'user-data/bilibili-live-quality/time-offset'
local ACTIVE_PROPERTY = 'user-data/bilibili-live-quality/active'
local TIMESHIFT_ACTIVE_PROPERTY = 'user-data/bilibili-live-quality/timeshift-active'
local DANMAKU_FILE_PROPERTY = 'user-data/bilibili-live-quality/danmaku-file'
local CURRENT_QUALITY_PROPERTY = 'user-data/bilibili-live-quality/current-quality'
local OPTIONS_PROPERTY = 'user-data/bilibili-live-quality/options'
local TIMESHIFT_RIGHT_BINDING = 'bilibili-live-timeshift-safe-right'
local TIMESHIFT_CTRL_RIGHT_BINDING = 'bilibili-live-timeshift-safe-ctrl-right'

local function publish_danmaku_file(path)
    path = tostring(path or '')
    mp.set_property(DANMAKU_FILE_PROPERTY, path)
    if path ~= '' then
        mp.commandv('script-message-to', 'bilibili_danmaku', 'attach-live-file', path)
    end
end

local overlay = mp.create_osd_overlay('ass-events')
overlay.res_x = 1280
overlay.res_y = 720

local state = {
    room_id = nil,
    start_file_room_id = nil,
    current_quality = nil,
    qualities = {},
    selected = 1,
    menu_open = false,
    fetching = false,
    options_fetching = false,
    menu_timer = nil,
    pending_quality = nil,
    pending_time_offset = nil,
    pending_message = nil,
    restore_pause = nil,
    auto_opened = false,
    timeshift_starting = false,
    timeshift_loading = false,
    timeshift_active = false,
    timeshift_port = nil,
    timeshift_control_file = nil,
    timeshift_start_timer = nil,
    timeshift_request_busy = false,
    timeshift_wait_notified = false,
    keep_open_before_timeshift = nil,
    idle_before_timeshift = nil,
    danmaku_last_path = '',
    startup_room_pending = tostring(opts.room_id or ''):match('^%d+$') ~= nil,
}

local function safe_timeshift_forward(seconds)
    seconds = math.max(0, tonumber(seconds) or 0)
    if not state.timeshift_active then
        mp.commandv('seek', seconds, 'relative')
        return
    end

    local duration = mp.get_property_number('duration', 0) or 0
    local current = mp.get_property_number('playback-time', 0) or 0
    if duration <= 0 then
        mp.commandv('seek', seconds, 'relative')
        return
    end

    local guard = math.max(0, tonumber(opts.timeshift_keyboard_edge_guard_seconds) or 2)
    local safe_edge = math.max(0, duration - guard)
    local target = math.min(current + seconds, safe_edge)
    if target <= current + 0.05 and current <= safe_edge + 0.05 then
        mp.osd_message('已到直播安全边缘', 1)
        return
    end
    if target < current - 0.05 then
        mp.osd_message('已退回直播安全边缘', 1)
    end
    mp.commandv('seek', target, 'absolute+keyframes')
end

local function publish_current_quality()
    mp.set_property(CURRENT_QUALITY_PROPERTY, tostring(state.current_quality or ''))
end

local function enable_timeshift_seek_bindings()
    local seek_seconds = math.max(1, tonumber(opts.timeshift_keyboard_seek_seconds) or 10)
    mp.add_forced_key_binding('RIGHT', TIMESHIFT_RIGHT_BINDING, function()
        safe_timeshift_forward(seek_seconds)
    end, { repeatable = true })
    mp.add_forced_key_binding('CTRL+RIGHT', TIMESHIFT_CTRL_RIGHT_BINDING, function()
        safe_timeshift_forward(1)
    end, { repeatable = true })
end

local function disable_timeshift_seek_bindings()
    mp.remove_key_binding(TIMESHIFT_RIGHT_BINDING)
    mp.remove_key_binding(TIMESHIFT_CTRL_RIGHT_BINDING)
end

local MENU_BINDINGS = {
    'bilibili-live-quality-up',
    'bilibili-live-quality-wheel-up',
    'bilibili-live-quality-down',
    'bilibili-live-quality-wheel-down',
    'bilibili-live-quality-select',
    'bilibili-live-quality-click',
    'bilibili-live-quality-close',
    'bilibili-live-quality-right-click',
}

local open_menu
local close_menu

local function ass_escape(value)
    return tostring(value or '')
        :gsub('\\', '＼')
        :gsub('{', '\\{')
        :gsub('}', '\\}')
end

local function quality_name(playurl, quality)
    quality = tostring(quality or '')
    for _, item in ipairs(playurl.g_qn_desc or {}) do
        if tostring(item.qn) == quality then
            return item.desc or QUALITY_NAMES[quality] or quality
        end
    end
    return QUALITY_NAMES[quality] or quality
end

local function find_room_id(value)
    value = tostring(value or '')
    return value:match('roomid=(%d+)')
        or value:match('blanc/(%d+)')
        or value:match('live%.bilibili%.com/(%d+)')
end

local function detect_room_id()
    local path = mp.get_property('path', '')
    local room_id = find_room_id(path)
        or find_room_id(mp.get_property('stream-open-filename', ''))
        or find_room_id(mp.get_property('http-header-fields', ''))
    if not room_id and state.startup_room_pending then
        room_id = tostring(opts.room_id):match('^(%d+)$')
    end
    return room_id
end

local function detect_quality()
    local values = {
        mp.get_property('path', ''),
        mp.get_property('stream-open-filename', ''),
    }
    for _, value in ipairs(values) do
        local quality = tostring(value):match('[?&]qn=(%d+)')
        if quality then return quality end
    end
    return nil
end

local function cookie_file()
    if opts.cookie_file and opts.cookie_file ~= '' then
        return opts.cookie_file
    end
    return mp.find_config_file('bilibili-cookies.txt')
end

local function path_join(parent, child)
    local separator = package.config:sub(1, 1)
    if parent:sub(-1) == separator then return parent .. child end
    return parent .. separator .. child
end

local function timeshift_helper_path()
    if opts.timeshift_helper and opts.timeshift_helper ~= '' then
        return opts.timeshift_helper
    end
    return mp.find_config_file('bilibili-live-timeshift/bilibili-live-timeshift.exe')
end

local function is_timeshift_url(value)
    return tostring(value or ''):match('^http://127%.0%.0%.1:%d+/live%.m3u8') ~= nil
end

local function read_json_file(path)
    local file = io.open(path, 'rb')
    if not file then return nil end
    local content = file:read('*a')
    file:close()
    if not content or content == '' then return nil end
    return utils.parse_json(content)
end

local function launch_detached(args)
    if type(utils.subprocess_detached) == 'function' then
        local ok, result = pcall(utils.subprocess_detached, { args = args })
        if ok then return true end
        return false, result
    end
    local ok, result = pcall(mp.command_native, {
        name = 'subprocess',
        playback_only = false,
        detach = true,
        args = args,
    })
    if ok then return true end
    return false, result
end

local function request_local_json(port, path, callback)
    if not port then
        callback('本地时移服务尚未启动')
        return
    end
    local url = 'http://127.0.0.1:' .. tostring(port) .. path
    mp.command_native_async({
        name = 'subprocess',
        playback_only = false,
        capture_stdout = true,
        capture_stderr = true,
        args = {
            opts.curl_path,
            '--silent',
            '--show-error',
            '--max-time', '3',
            url,
        },
    }, function(success, result, error)
        if not success or not result or result.status ~= 0 or result.stdout == '' then
            callback((result and result.stderr) or error or 'local request failed')
            return
        end
        local response, parse_error = utils.parse_json(result.stdout)
        if not response then
            callback('本地时移响应无法解析：' .. tostring(parse_error or 'invalid JSON'))
            return
        end
        callback(nil, response)
    end)
end

local function stop_timeshift_start_timer()
    if state.timeshift_start_timer then
        state.timeshift_start_timer:kill()
        state.timeshift_start_timer = nil
    end
    state.timeshift_request_busy = false
end

local function hold_open_for_timeshift()
    if state.keep_open_before_timeshift == nil then
        state.keep_open_before_timeshift = mp.get_property('keep-open', 'no')
    end
    if state.idle_before_timeshift == nil then
        state.idle_before_timeshift = mp.get_property('idle', 'no')
    end
    mp.set_property('keep-open', 'yes')
    mp.set_property('idle', 'yes')
end

local function restore_keep_open_after_timeshift()
    if state.keep_open_before_timeshift ~= nil then
        mp.set_property('keep-open', state.keep_open_before_timeshift)
        state.keep_open_before_timeshift = nil
    end
    if state.idle_before_timeshift ~= nil then
        mp.set_property('idle', state.idle_before_timeshift)
        state.idle_before_timeshift = nil
    end
end

local function detach_timeshift()
    local port = state.timeshift_port
    stop_timeshift_start_timer()
    state.timeshift_starting = false
    state.timeshift_loading = false
    state.timeshift_active = false
    state.timeshift_port = nil
    state.timeshift_control_file = nil
    state.timeshift_wait_notified = false
    restore_keep_open_after_timeshift()
    state.danmaku_last_path = ''
    state.options_fetching = false
    mp.set_property(CURRENT_QUALITY_PROPERTY, '')
    mp.set_property(OPTIONS_PROPERTY, '')
    mp.set_property_number(TIMESHIFT_ACTIVE_PROPERTY, 0)
    disable_timeshift_seek_bindings()
    publish_danmaku_file('')
    if port then
        request_local_json(port, '/api/detach', function(error)
            if error then msg.warn('detach timeshift failed: ' .. tostring(error)) end
        end)
    end
end

local function refresh_danmaku_file()
    local control_file = state.timeshift_control_file
    if not control_file or control_file == '' then return false end
    local control = read_json_file(control_file)
    local path = control and tostring(control.danmaku_file or '') or ''
    if path == '' then return false end
    state.danmaku_last_path = path
    publish_danmaku_file(path)
    return true
end

mp.register_script_message('republish-danmaku-file', function()
    refresh_danmaku_file()
end)

local function start_timeshift()
    if not opts.timeshift_enabled or state.timeshift_starting or state.timeshift_active then return end
    if not state.room_id then
        restore_keep_open_after_timeshift()
        return
    end
    local helper = timeshift_helper_path()
    if not helper or not utils.file_info(helper) then
        restore_keep_open_after_timeshift()
        msg.warn('timeshift helper not found: ' .. tostring(helper))
        mp.osd_message('未找到本地时移辅助程序，继续使用直链模式', 4)
        return
    end

    local owner_pid = mp.get_property_number('pid', 0) or 0
    if owner_pid <= 0 then
        restore_keep_open_after_timeshift()
        msg.error('can not get MPV process id')
        return
    end
    local cache_root = tostring(opts.timeshift_cache_root or 'E:\\.mpv-bilibili-timeshift')
    local control_file = path_join(cache_root, 'control-' .. tostring(owner_pid) .. '.json')
    os.remove(control_file)
    local args = {
        helper,
        '--room-id', tostring(state.room_id),
        '--initial-quality', tostring(state.current_quality or opts.initial_quality),
        '--cache-root', cache_root,
        '--owner-pid', tostring(owner_pid),
        '--port', '0',
        '--retention-seconds', tostring(opts.timeshift_retention_seconds),
        '--delete-delay-seconds', tostring(opts.timeshift_delete_delay_seconds),
    }
    local cookies = cookie_file()
    if cookies and cookies ~= '' then
        args[#args + 1] = '--cookie-file'
        args[#args + 1] = cookies
    end

    local launched, launch_error = launch_detached(args)
    if not launched then
        restore_keep_open_after_timeshift()
        msg.error('start timeshift helper failed: ' .. tostring(launch_error))
        mp.osd_message('本地时移服务启动失败，继续使用直链模式', 4)
        return
    end

    state.timeshift_starting = true
    state.timeshift_control_file = control_file
    state.timeshift_wait_notified = false
    state.danmaku_last_path = ''
    publish_danmaku_file('')
    local deadline = mp.get_time() + (tonumber(opts.timeshift_start_timeout) or 30)
    mp.osd_message('正在准备 4 小时直播时移缓存…', 3)
    state.timeshift_start_timer = mp.add_periodic_timer(1.0, function()
        if mp.get_time() >= deadline then
            if not state.timeshift_wait_notified then
                state.timeshift_wait_notified = true
                msg.warn('timeshift helper is still preparing; continuing background polling')
                mp.osd_message('直播线路响应较慢，继续后台准备时移…', 4)
            end
            deadline = mp.get_time() + (tonumber(opts.timeshift_start_timeout) or 30)
        end
        local control = read_json_file(control_file)
        if control and control.danmaku_file then
            state.danmaku_last_path = tostring(control.danmaku_file)
            publish_danmaku_file(control.danmaku_file)
        end
        local port = control and tonumber(control.port)
        if not port or state.timeshift_request_busy then return end
        state.timeshift_request_busy = true
        request_local_json(port, '/api/status', function(error, status)
            state.timeshift_request_busy = false
            if error then return end
            if status and status.ready then
                stop_timeshift_start_timer()
                state.timeshift_starting = false
                state.timeshift_wait_notified = false
                state.timeshift_port = port
                state.current_quality = tostring(status.current_quality or state.current_quality)
                publish_current_quality()
                local current_time = mp.get_property_number('playback-time', 0) or 0
                local current_offset = mp.get_property_number(TIME_OFFSET_PROPERTY, 0) or 0
                state.pending_time_offset = math.max(0, current_offset) + math.max(0, current_time)
                state.timeshift_loading = true
                state.restore_pause = mp.get_property_native('pause')
                mp.osd_message('4 小时时移已就绪', 2)
                mp.commandv('loadfile', tostring(control.playlist_url), 'replace')
            elseif status and status.error and status.error ~= '' then
                msg.warn('timeshift is preparing: ' .. tostring(status.error))
            end
        end)
    end)
end

local function api_url(room_id, quality)
    return API_BASE
        .. 'room_id=' .. tostring(room_id)
        .. '&qn=' .. tostring(quality)
        .. '&protocol=0,1'
        .. '&format=0,1,2'
        .. '&codec=0,1'
        .. '&mask=0'
        .. '&no_playurl=0'
        .. '&platform=web'
        .. '&ptype=8'
        .. '&dolby=5'
        .. '&panorama=1'
end

local function request_play_info(quality, callback)
    local args = {
        opts.curl_path,
        '--silent',
        '--show-error',
        '--location',
        '--user-agent', USER_AGENT,
        '--referer', 'https://live.bilibili.com/' .. tostring(state.room_id),
    }
    local cookies = cookie_file()
    if cookies and cookies ~= '' then
        args[#args + 1] = '--cookie'
        args[#args + 1] = cookies
    end
    args[#args + 1] = api_url(state.room_id, quality)

    mp.command_native_async({
        name = 'subprocess',
        playback_only = false,
        capture_stdout = true,
        capture_stderr = true,
        args = args,
    }, function(success, result, error)
        if not success or not result or result.status ~= 0 or result.stdout == '' then
            local reason = (result and result.stderr) or error or 'curl failed'
            callback('请求直播信息失败：' .. tostring(reason):gsub('^%s*(.-)%s*$', '%1'))
            return
        end

        local response, parse_error = utils.parse_json(result.stdout)
        if not response then
            callback('直播接口返回无法解析：' .. tostring(parse_error or 'invalid JSON'))
            return
        end
        if tonumber(response.code) ~= 0 then
            callback(response.message or ('Bilibili API error: ' .. tostring(response.code)))
            return
        end
        if tonumber(response.data and response.data.live_status) ~= 1 then
            callback('直播间当前未开播')
            return
        end

        local playurl = response.data
            and response.data.playurl_info
            and response.data.playurl_info.playurl
        if not playurl or not playurl.stream or #playurl.stream == 0 then
            callback('没有取得可用直播流，可能需要登录或会员权限')
            return
        end
        callback(nil, playurl)
    end)
end

local function available_qualities(playurl)
    local found = {}
    local labels = {}

    local function add(value, label)
        value = tostring(value or '')
        if value == '' then return end
        found[value] = true
        labels[value] = label or labels[value]
    end

    for _, item in ipairs(playurl.g_qn_desc or {}) do
        labels[tostring(item.qn)] = item.desc
    end
    for _, stream in ipairs(playurl.stream or {}) do
        for _, format in ipairs(stream.format or {}) do
            for _, codec in ipairs(format.codec or {}) do
                add(codec.current_qn)
                for _, quality in ipairs(codec.accept_qn or {}) do
                    add(quality)
                end
            end
        end
    end

    local result = {}
    for value in pairs(found) do
        result[#result + 1] = {
            value = value,
            label = labels[value] or QUALITY_NAMES[value] or value,
        }
    end
    table.sort(result, function(a, b)
        return (tonumber(a.value) or 0) > (tonumber(b.value) or 0)
    end)
    return result
end

local function publish_quality_options(qualities)
    local payload = {}
    for _, item in ipairs(qualities or {}) do
        payload[#payload + 1] = {
            value = tostring(item.value),
            label = tostring(item.label),
        }
    end
    mp.set_property(OPTIONS_PROPERTY, utils.format_json(payload) or '')
end

local function refresh_quality_options()
    if state.options_fetching or not state.room_id then return end
    local room_id = tostring(state.room_id)
    state.options_fetching = true
    request_play_info(state.current_quality or opts.initial_quality, function(error, playurl)
        state.options_fetching = false
        if error or tostring(state.room_id or '') ~= room_id then return end
        state.qualities = available_qualities(playurl)
        publish_quality_options(state.qualities)
    end)
end

local function select_stream(playurl, requested_quality)
    local candidates = {}
    local preferred_line = tonumber(opts.preferred_line) or 0

    for _, stream in ipairs(playurl.stream or {}) do
        for _, format in ipairs(stream.format or {}) do
            for _, codec in ipairs(format.codec or {}) do
                local infos = codec.url_info or {}
                local info = infos[preferred_line + 1] or infos[1]
                if info and info.host and codec.base_url then
                    local quality = tostring(codec.current_qn or '')
                    local score = (tonumber(quality) or 0) * 10
                    if quality == tostring(requested_quality) then score = score + 1000000 end
                    if stream.protocol_name == 'http_hls' then score = score + 100 end
                    if format.format_name == 'fmp4' then score = score + 50 end
                    if codec.codec_name == 'avc' then score = score + 20 end
                    candidates[#candidates + 1] = {
                        url = info.host .. codec.base_url .. (info.extra or ''),
                        quality = quality,
                        protocol = stream.protocol_name or '',
                        format = format.format_name or '',
                        codec = codec.codec_name or '',
                        score = score,
                    }
                end
            end
        end
    end

    table.sort(candidates, function(a, b) return a.score > b.score end)
    return candidates[1]
end

local function render_menu(message)
    if not state.menu_open then return end

    local lines = {
        '{\\an7\\pos(40,40)\\fnMicrosoft YaHei UI\\fs24\\bord2\\shad0\\1c&HFFFFFF&}',
        'B站直播画质  房间 ' .. ass_escape(state.room_id),
        '{\\fs17\\1c&HCCCCCC&}↑↓/滚轮选择  Enter/左键确认  Esc/右键关闭{\\fs24\\1c&HFFFFFF&}',
    }
    if message then
        lines[#lines + 1] = '{\\1c&H00D7FF&}' .. ass_escape(message) .. '{\\1c&HFFFFFF&}'
    else
        for index, item in ipairs(state.qualities) do
            local cursor = index == state.selected and '▶ ' or '   '
            local current = tostring(item.value) == tostring(state.current_quality) and '  ● 当前' or ''
            if index == state.selected then
                lines[#lines + 1] = '{\\1c&H00D7FF&\\b1}' .. cursor
                    .. ass_escape(item.label) .. '  [' .. ass_escape(item.value) .. ']'
                    .. ass_escape(current) .. '{\\b0\\1c&HFFFFFF&}'
            else
                lines[#lines + 1] = cursor .. ass_escape(item.label)
                    .. '  [' .. ass_escape(item.value) .. ']' .. ass_escape(current)
            end
        end
    end

    overlay.data = table.concat(lines, '\\N')
    overlay:update()
end

local function stop_menu_timer()
    if state.menu_timer then
        state.menu_timer:kill()
        state.menu_timer = nil
    end
end

local function reset_menu_timer()
    stop_menu_timer()
    local timeout = tonumber(opts.menu_timeout) or 0
    if timeout > 0 then
        state.menu_timer = mp.add_timeout(timeout, function()
            close_menu()
        end)
    end
end

local function remove_menu_bindings()
    for _, name in ipairs(MENU_BINDINGS) do
        mp.remove_key_binding(name)
    end
end

close_menu = function()
    state.menu_open = false
    stop_menu_timer()
    remove_menu_bindings()
    overlay:remove()
end

local function move_selection(step)
    if #state.qualities == 0 then return end
    state.selected = ((state.selected - 1 + step) % #state.qualities) + 1
    render_menu()
    reset_menu_timer()
end

local function switch_timeshift(selected)
    local port = state.timeshift_port
    if not port then return false end
    state.fetching = true
    mp.osd_message('正在切换到 ' .. tostring(selected.label) .. '…', 3)
    request_local_json(port, '/api/quality?qn=' .. tostring(selected.value), function(error)
        if error then
            state.fetching = false
            msg.error('timeshift quality switch failed: ' .. tostring(error))
            mp.osd_message('本地画质切换失败：' .. tostring(error), 4)
            return
        end

        local deadline = mp.get_time() + 20
        local request_busy = false
        local timer
        timer = mp.add_periodic_timer(1.0, function()
            if mp.get_time() >= deadline then
                timer:kill()
                state.fetching = false
                mp.osd_message('画质切换等待超时，直播仍会继续播放', 4)
                return
            end
            if request_busy then return end
            request_busy = true
            request_local_json(port, '/api/status', function(status_error, status)
                request_busy = false
                if status_error or not status then return end
                local requested = tostring(status.resolved_for_quality or '')
                local actual = tostring(status.current_quality or '')
                local latest = tostring(status.last_segment_quality or '')
                if requested ~= tostring(selected.value) or actual == '' or latest ~= actual then return end

                timer:kill()
                state.fetching = false
                state.current_quality = actual
                publish_current_quality()
                local actual_label = QUALITY_NAMES[actual] or actual
                local detail
                if actual ~= tostring(selected.value) then
                    detail = '所选画质不可用，已回退到 ' .. actual_label
                else
                    detail = '已切换到 ' .. actual_label
                end
                detail = detail .. ' · 本地 4 小时时移'
                msg.info(detail)
                mp.osd_message(detail, 4)
            end)
        end)
    end)
    return true
end

local function switch_selected()
    local selected = state.qualities[state.selected]
    if not selected or state.fetching then return end

    close_menu()
    if state.timeshift_active and switch_timeshift(selected) then return end
    state.fetching = true
    mp.osd_message('正在切换到 ' .. tostring(selected.label) .. '…', 3)
    request_play_info(selected.value, function(error, playurl)
        state.fetching = false
        if error then
            msg.error(error)
            mp.osd_message(error, 4)
            return
        end

        local stream = select_stream(playurl, selected.value)
        if not stream then
            mp.osd_message('没有找到可用直播流', 4)
            return
        end

        local actual_label = quality_name(playurl, stream.quality)
        local detail = actual_label .. ' · ' .. stream.protocol .. '/' .. stream.format .. '/' .. stream.codec
        if tostring(stream.quality) ~= tostring(selected.value) then
            detail = '所选画质不可用，已回退到 ' .. detail
        else
            detail = '已切换到 ' .. detail
        end

        local current_time = mp.get_property_number('playback-time', 0) or 0
        local current_offset = mp.get_property_number(TIME_OFFSET_PROPERTY, 0) or 0
        state.pending_quality = stream.quality
        state.pending_time_offset = math.max(0, current_offset) + math.max(0, current_time)
        state.pending_message = detail
        state.restore_pause = mp.get_property_native('pause')
        msg.info(detail)
        mp.commandv('loadfile', stream.url, 'replace')
    end)
end

local function select_quality(value)
    value = tostring(value or '')
    if state.fetching then
        mp.osd_message('正在处理上一次画质切换', 2)
        return
    end
    for index, item in ipairs(state.qualities) do
        if tostring(item.value) == value then
            state.selected = index
            switch_selected()
            return
        end
    end
    refresh_quality_options()
    mp.osd_message('正在刷新直播画质列表…', 2)
end

local function add_menu_bindings()
    mp.add_forced_key_binding('UP', MENU_BINDINGS[1], function() move_selection(-1) end, { repeatable = true })
    mp.add_forced_key_binding('WHEEL_UP', MENU_BINDINGS[2], function() move_selection(-1) end)
    mp.add_forced_key_binding('DOWN', MENU_BINDINGS[3], function() move_selection(1) end, { repeatable = true })
    mp.add_forced_key_binding('WHEEL_DOWN', MENU_BINDINGS[4], function() move_selection(1) end)
    mp.add_forced_key_binding('ENTER', MENU_BINDINGS[5], switch_selected)
    mp.add_forced_key_binding('MBTN_LEFT', MENU_BINDINGS[6], switch_selected)
    mp.add_forced_key_binding('ESC', MENU_BINDINGS[7], close_menu)
    mp.add_forced_key_binding('MBTN_RIGHT', MENU_BINDINGS[8], close_menu)
end

open_menu = function()
    if state.menu_open then
        close_menu()
        return
    end
    if not state.room_id then
        mp.osd_message('当前播放内容不是可识别的 B站直播', 3)
        return
    end
    if state.fetching then
        mp.osd_message('正在获取直播画质…', 2)
        return
    end

    state.menu_open = true
    state.fetching = true
    add_menu_bindings()
    render_menu('正在获取可用画质…')
    request_play_info(state.current_quality or opts.initial_quality, function(error, playurl)
        state.fetching = false
        if not state.menu_open then return end
        if error then
            close_menu()
            msg.error(error)
            mp.osd_message(error, 4)
            return
        end

        state.qualities = available_qualities(playurl)
        publish_quality_options(state.qualities)
        if #state.qualities == 0 then
            close_menu()
            mp.osd_message('直播接口没有返回画质列表', 4)
            return
        end

        state.selected = 1
        for index, item in ipairs(state.qualities) do
            if tostring(item.value) == tostring(state.current_quality) then
                state.selected = index
                break
            end
        end
        render_menu()
        reset_menu_timer()
        msg.info('loaded ' .. tostring(#state.qualities) .. ' live quality options for room ' .. tostring(state.room_id))
    end)
end

local function enable_live_binding()
    mp.add_forced_key_binding('F', 'bilibili-live-quality-toggle', open_menu)
end

local function disable_live_binding()
    mp.remove_key_binding('bilibili-live-quality-toggle')
end

mp.register_event('start-file', function()
    close_menu()
    state.start_file_room_id = detect_room_id()
    state.startup_room_pending = false
    if state.start_file_room_id then
        state.room_id = state.start_file_room_id
        state.current_quality = detect_quality()
            or state.current_quality
            or tostring(opts.initial_quality)
        publish_current_quality()
        mp.set_property_number(ACTIVE_PROPERTY, 1)
        enable_live_binding()
        mp.add_timeout(0.1, refresh_quality_options)
        if opts.timeshift_enabled
            and not state.timeshift_starting
            and not state.timeshift_active then
            hold_open_for_timeshift()
            mp.add_timeout(0.2, start_timeshift)
        end
    end
end)

mp.register_event('file-loaded', function()
    local pending_quality = state.pending_quality
    local pending_time_offset = state.pending_time_offset
    local previous_room_id = state.room_id
    local current_path = mp.get_property('path', '')
    local local_timeshift = is_timeshift_url(current_path)
    local preserve_room = pending_quality
        or state.timeshift_loading
        or (local_timeshift and previous_room_id)
    state.room_id = detect_room_id()
        or state.start_file_room_id
        or (preserve_room and previous_room_id)
    if not state.room_id then
        detach_timeshift()
        state.current_quality = nil
        state.start_file_room_id = nil
        state.pending_quality = nil
        state.pending_time_offset = nil
        mp.set_property_number(TIME_OFFSET_PROPERTY, 0)
        mp.set_property_number(ACTIVE_PROPERTY, 0)
        mp.set_property_number(TIMESHIFT_ACTIVE_PROPERTY, 0)
        publish_danmaku_file('')
        disable_timeshift_seek_bindings()
        disable_live_binding()
        return
    end

    local same_room = previous_room_id
        and tostring(previous_room_id) == tostring(state.room_id)
    if local_timeshift then
        state.timeshift_loading = false
        state.timeshift_active = true
        restore_keep_open_after_timeshift()
        refresh_danmaku_file()
    end
    mp.set_property_number(ACTIVE_PROPERTY, 1)
    mp.set_property_number(TIMESHIFT_ACTIVE_PROPERTY, local_timeshift and 1 or 0)
    if local_timeshift then
        enable_timeshift_seek_bindings()
    else
        disable_timeshift_seek_bindings()
    end
    if pending_quality then
        mp.set_property_number(TIME_OFFSET_PROPERTY, pending_time_offset or 0)
    elseif pending_time_offset ~= nil then
        mp.set_property_number(TIME_OFFSET_PROPERTY, pending_time_offset)
    elseif not same_room then
        mp.set_property_number(TIME_OFFSET_PROPERTY, 0)
        publish_danmaku_file('')
    end

    state.current_quality = pending_quality
        or detect_quality()
        or state.current_quality
        or tostring(opts.initial_quality)
    publish_current_quality()
    state.pending_quality = nil
    state.pending_time_offset = nil
    enable_live_binding()

    if state.restore_pause ~= nil then
        local restore_pause = state.restore_pause
        state.restore_pause = nil
        mp.add_timeout(0, function()
            mp.set_property_native('pause', restore_pause)
        end)
    end
    if state.pending_message then
        mp.osd_message(state.pending_message, 4)
        state.pending_message = nil
    end
    if opts.timeshift_enabled
        and not local_timeshift
        and not state.timeshift_starting
        and not state.timeshift_active then
        hold_open_for_timeshift()
        mp.add_timeout(0.2, start_timeshift)
    end
    if opts.auto_open and not state.auto_opened then
        state.auto_opened = true
        mp.add_timeout(0.3, open_menu)
    end
end)

mp.add_key_binding(nil, 'toggle', open_menu)
mp.register_script_message('toggle', open_menu)
mp.register_script_message('select', select_quality)
mp.register_script_message('request-options', refresh_quality_options)

mp.add_periodic_timer(1.0, function()
    if state.timeshift_starting or state.timeshift_loading or state.timeshift_active then
        refresh_danmaku_file()
    end
end)

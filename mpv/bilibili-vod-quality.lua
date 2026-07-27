local mp = require 'mp'
local msg = require 'mp.msg'
local options = require 'mp.options'
local utils = require 'mp.utils'

local opts = {
    manifest = '',
    curl_path = 'curl.exe',
    menu_timeout = 15,
    auto_open = false,
    ytdl_format = 'bestvideo[vcodec^=avc1]+bestaudio/bestvideo[vcodec^=h264]+bestaudio/bestvideo[vcodec!^=av01]+bestaudio/best',
}
options.read_options(opts, 'bilibili_vod_quality')

local MANIFEST_VERSION = 1
local ACTIVE_PROPERTY = 'user-data/bilibili-vod-quality/active'
local CURRENT_QUALITY_PROPERTY = 'user-data/bilibili-vod-quality/current-quality'
local CURRENT_CODEC_PROPERTY = 'user-data/bilibili-vod-quality/current-codec'
local OPTIONS_PROPERTY = 'user-data/bilibili-vod-quality/options'
local QUALITY_NAMES = {
    ['127'] = '8K 超高清',
    ['126'] = '杜比视界',
    ['125'] = 'HDR 真彩',
    ['120'] = '4K 超清',
    ['116'] = '1080P 60帧',
    ['112'] = '1080P 高码率',
    ['80'] = '1080P 高清',
    ['74'] = '720P 60帧',
    ['64'] = '720P 高清',
    ['32'] = '480P 清晰',
    ['16'] = '360P 流畅',
    ['6'] = '240P 极速',
    ['5'] = '144P 极速',
}
local CODEC_NAMES = {
    ['7'] = 'AVC',
    ['12'] = 'HEVC',
    ['13'] = 'AV1',
}
local CODEC_FALLBACK = { '7' }
local MENU_BINDINGS = {
    'bilibili-vod-quality-up',
    'bilibili-vod-quality-wheel-up',
    'bilibili-vod-quality-down',
    'bilibili-vod-quality-wheel-down',
    'bilibili-vod-quality-select',
    'bilibili-vod-quality-click',
    'bilibili-vod-quality-close',
    'bilibili-vod-quality-right-click',
}

local overlay = mp.create_osd_overlay('ass-events')
overlay.res_x = 1280
overlay.res_y = 720

local BASE64_ALPHABET = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
local BASE64_VALUES = {}
for index = 1, #BASE64_ALPHABET do
    BASE64_VALUES[BASE64_ALPHABET:byte(index)] = index - 1
end
BASE64_VALUES[string.byte('-')] = BASE64_VALUES[string.byte('+')]
BASE64_VALUES[string.byte('_')] = BASE64_VALUES[string.byte('/')]

-- 清单可能有几十 KB。旧实现把整个 payload 展开成 '0'/'1' 位串再逐 8 位还原，
-- 会在脚本加载阶段阻塞 mpv 启动；这里改成查表 + 算术，逐字节直接产出。
local function base64_url_decode(value)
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
                -- 每凑满 3 字节输出一次，避免逐字节建串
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

local function is_http_url(value)
    return type(value) == 'string' and value:match('^https?://') ~= nil
end

local function playlist_url(key)
    key = tostring(key or '')
    if key:match('^BV[%w]+$') or key:match('^BV[%w]+%?p=%d+$') then
        return 'https://www.bilibili.com/video/' .. key
    end
    if key:match('^ep%d+$') then
        return 'https://www.bilibili.com/bangumi/play/' .. key
    end
    return nil
end

local function parse_manifest(encoded)
    if not encoded or encoded == '' then return nil end
    local ok, decoded = pcall(base64_url_decode, encoded)
    if not ok or not decoded or decoded == '' then
        return nil, '清单 Base64 解码失败'
    end
    local manifest, parse_error = utils.parse_json(decoded)
    if type(manifest) ~= 'table' then
        return nil, '清单 JSON 无效：' .. tostring(parse_error or 'unknown error')
    end
    if tonumber(manifest.v) ~= MANIFEST_VERSION then
        return nil, '不支持的清单版本：' .. tostring(manifest.v)
    end
    if not is_http_url(manifest.p) or not is_http_url(manifest.a) or type(manifest.q) ~= 'table' then
        return nil, '清单缺少网页、音频或画质数据'
    end

    local valid_streams = {}
    for _, stream in ipairs(manifest.q) do
        if type(stream) == 'table'
            and stream.q ~= nil
            and stream.c ~= nil
            and is_http_url(stream.u) then
            valid_streams[#valid_streams + 1] = {
                q = tostring(stream.q),
                c = tostring(stream.c),
                w = tonumber(stream.w) or 0,
                h = tonumber(stream.h) or 0,
                f = tostring(stream.f or ''),
                u = stream.u,
            }
        end
    end
    if #valid_streams == 0 then return nil, '清单没有可用视频流' end
    manifest.q = valid_streams
    manifest.pc = tostring(manifest.pc or '')
    manifest.k = tostring(manifest.k or '')
    manifest.cid = tostring(manifest.cid or '')
    manifest.s = type(manifest.s) == 'table' and manifest.s or {}
    manifest.s.q = tostring(manifest.s.q or valid_streams[1].q)
    manifest.s.c = tostring(manifest.s.c or valid_streams[1].c)
    manifest.n = type(manifest.n) == 'table' and manifest.n or {}
    local playlist = {}
    for _, item in ipairs(type(manifest.l) == 'table' and manifest.l or {}) do
        if type(item) == 'table' then
            local key = tostring(item[1] or '')
            local url = playlist_url(key)
            if url then
                playlist[#playlist + 1] = {
                    k = key,
                    u = url,
                    t = tostring(item[2] or ''),
                }
            end
        end
    end
    manifest.l = playlist
    if type(manifest.sub) == 'table' and is_http_url(manifest.sub.u) then
        manifest.sub = {
            u = manifest.sub.u,
            l = tostring(manifest.sub.l or ''),
            n = tostring(manifest.sub.n or 'Bilibili subtitle'),
        }
    else
        manifest.sub = nil
    end
    return manifest
end

local manifest, manifest_error = parse_manifest(opts.manifest)
if manifest_error then msg.warn(manifest_error) end

local state = {
    active = false,
    binding_enabled = false,
    current_stream = nil,
    next_stream = nil,
    requested_quality = manifest and manifest.s.q or nil,
    failed_codecs = {},
    pending_seek = nil,
    pending_pause = nil,
    pending_message = nil,
    last_time = 0,
    last_pause = false,
    bypass_once = false,
    fallback_loading = false,
    reload_scheduled = false,
    qualities = {},
    selected = 1,
    menu_open = false,
    menu_timer = nil,
    playlist_injected = false,
    subtitle_generation = 0,
    keep_open_before_reload = nil,
    idle_before_reload = nil,
    manifest_source = tostring(opts.manifest or ''),
}

local subtitle_cache_directory = mp.command_native({ 'expand-path', '~~/cache/bilibili-subtitles' })

local open_menu
local close_menu

local function runtime_manifest_option()
    local raw = mp.get_property('options/script-opts', '')
    if raw == '' then raw = mp.get_property('script-opts', '') end
    for entry in tostring(raw):gmatch('[^,]+') do
        local key, value = entry:match('^%s*([^=]+)=(.*)$')
        if key == 'bilibili_vod_quality-manifest' then return value end
    end
    if raw ~= '' then return '' end
    return tostring(opts.manifest or '')
end

local function refresh_runtime_manifest()
    local encoded = runtime_manifest_option()
    if encoded == state.manifest_source then return end

    local refreshed, refresh_error = parse_manifest(encoded)
    if refresh_error then msg.warn(refresh_error) end
    manifest = refreshed
    state.manifest_source = encoded
    state.current_stream = nil
    state.next_stream = nil
    state.requested_quality = manifest and manifest.s.q or nil
    state.failed_codecs = {}
    state.playlist_injected = false
    state.subtitle_generation = state.subtitle_generation + 1
    if manifest then
        msg.info('Refreshed runtime Bilibili VOD manifest: key=' .. manifest.k
            .. ' streams=' .. tostring(#manifest.q))
    end
end

local function hold_open_for_reload()
    if state.keep_open_before_reload == nil then
        state.keep_open_before_reload = mp.get_property('keep-open', 'no')
    end
    if state.idle_before_reload == nil then
        state.idle_before_reload = mp.get_property('idle', 'no')
    end
    mp.set_property('keep-open', 'yes')
    mp.set_property('idle', 'yes')
end

local function restore_keep_open_after_reload()
    if state.keep_open_before_reload ~= nil then
        mp.set_property('keep-open', state.keep_open_before_reload)
        state.keep_open_before_reload = nil
    end
    if state.idle_before_reload ~= nil then
        mp.set_property('idle', state.idle_before_reload)
        state.idle_before_reload = nil
    end
end

local function ass_escape(value)
    return tostring(value or '')
        :gsub('\\', '＼')
        :gsub('{', '\\{')
        :gsub('}', '\\}')
end

local function normalized_page(value)
    return tostring(value or '')
        :gsub('#.*$', '')
        :gsub('/%?$', '/')
        :gsub('%?$', '')
end

local function matches_manifest(path)
    if not manifest then return false end
    if normalized_page(path) == normalized_page(manifest.p) then return true end
    if manifest.k:match('^BV') and tostring(path):find(manifest.k, 1, true) then return true end
    if manifest.k:match('^ep%d+$') and tostring(path):find('/' .. manifest.k, 1, true) then return true end
    return false
end

local function is_bilibili_vod_page(path)
    path = tostring(path or '')
    return path:match('^https?://[^/]*bilibili%.com/video/') ~= nil
        or path:match('^https?://[^/]*bilibili%.com/bangumi/play/') ~= nil
end

local function configure_ytdl_fallback(path)
    -- mpv 0.35's ytdl hook reads the global property during on_load_fail.
    -- file-local-options alone is too late for that older hook, so set both.
    mp.set_property('ytdl-format', opts.ytdl_format)
    mp.set_property('file-local-options/ytdl', 'yes')
    mp.set_property('file-local-options/ytdl-format', opts.ytdl_format)
    mp.set_property('file-local-options/audio-file', '')
    mp.set_property('stream-open-filename', path)
end

local function url_deadline(url)
    local value = tostring(url or ''):match('[?&]deadline=(%d+)')
        or tostring(url or ''):match('[?&]expires=(%d+)')
    return tonumber(value)
end

local function stream_expired(stream)
    local now = os.time() + 30
    local video_deadline = url_deadline(stream and stream.u)
    local audio_deadline = url_deadline(manifest and manifest.a)
    return (video_deadline and video_deadline <= now)
        or (audio_deadline and audio_deadline <= now)
end

-- 优先级是常量，预先算好；codec_rank 会被 table.sort 的比较器反复调用，
-- 原来的每次调用都重建一张表并线性扫描。
local CODEC_RANKS = {}
do
    local next_rank = 1
    for _, codec in ipairs(CODEC_FALLBACK) do
        codec = tostring(codec or '')
        if codec ~= '' and CODEC_RANKS[codec] == nil then
            CODEC_RANKS[codec] = next_rank
            next_rank = next_rank + 1
        end
    end
end

local function codec_rank(codec)
    return CODEC_RANKS[tostring(codec)] or 100
end

local function streams_for_quality(quality)
    local streams = {}
    for _, stream in ipairs(manifest and manifest.q or {}) do
        if tostring(stream.q) == tostring(quality)
            and codec_rank(stream.c) < 100
            and not state.failed_codecs[tostring(stream.c)] then
            streams[#streams + 1] = stream
        end
    end
    table.sort(streams, function(left, right)
        return codec_rank(left.c) < codec_rank(right.c)
    end)
    return streams
end

local function choose_stream(quality)
    local streams = streams_for_quality(quality)
    return streams[1]
end

local function fps_number(value)
    local number = tonumber(value)
    if number then return number end
    local numerator, denominator = tostring(value or ''):match('^(%d+)%s*/%s*(%d+)$')
    if numerator and denominator and tonumber(denominator) ~= 0 then
        return tonumber(numerator) / tonumber(denominator)
    end
    return nil
end

local function quality_name(quality, stream)
    local name = manifest and manifest.n and manifest.n[tostring(quality)]
    if not name or name == '' then name = QUALITY_NAMES[tostring(quality)] end
    if not name or name == '' then
        name = stream and stream.h > 0 and (tostring(stream.h) .. 'P') or tostring(quality)
    end
    return name
end

local function stream_label(stream)
    local parts = { quality_name(stream.q, stream) }
    local codec = CODEC_NAMES[tostring(stream.c)] or ('Codec ' .. tostring(stream.c))
    parts[#parts + 1] = codec
    local fps = fps_number(stream.f)
    if fps and fps > 0 then parts[#parts + 1] = tostring(math.floor(fps + 0.5)) .. 'fps' end
    return table.concat(parts, ' · ')
end

local function set_active(active)
    state.active = active
    mp.set_property_number(ACTIVE_PROPERTY, active and 1 or 0)
    if not active then
        mp.set_property(CURRENT_QUALITY_PROPERTY, '')
        mp.set_property(CURRENT_CODEC_PROPERTY, '')
        mp.set_property(OPTIONS_PROPERTY, '')
    end
end

local function enable_binding()
    if state.binding_enabled then return end
    mp.add_forced_key_binding('F', 'bilibili-vod-quality-toggle', function()
        open_menu()
    end)
    state.binding_enabled = true
end

local function disable_binding()
    if not state.binding_enabled then return end
    mp.remove_key_binding('bilibili-vod-quality-toggle')
    state.binding_enabled = false
end

local function stop_menu_timer()
    if state.menu_timer then
        state.menu_timer:kill()
        state.menu_timer = nil
    end
end

local function remove_menu_bindings()
    for _, name in ipairs(MENU_BINDINGS) do mp.remove_key_binding(name) end
end

close_menu = function()
    state.menu_open = false
    stop_menu_timer()
    remove_menu_bindings()
    overlay:remove()
end

local function reset_menu_timer()
    stop_menu_timer()
    local timeout = tonumber(opts.menu_timeout) or 0
    if timeout > 0 then state.menu_timer = mp.add_timeout(timeout, close_menu) end
end

local function build_quality_list()
    local seen = {}
    local qualities = {}
    for _, stream in ipairs(manifest and manifest.q or {}) do
        local quality = tostring(stream.q)
        if not seen[quality] then
            seen[quality] = true
            local selected_stream = choose_stream(quality)
            if selected_stream then
                qualities[#qualities + 1] = {
                    value = quality,
                    stream = selected_stream,
                    label = stream_label(selected_stream),
                }
            end
        end
    end
    table.sort(qualities, function(left, right)
        return (tonumber(left.value) or 0) > (tonumber(right.value) or 0)
    end)
    return qualities
end

local function publish_quality_options()
    local payload = {}
    for _, item in ipairs(build_quality_list()) do
        payload[#payload + 1] = {
            value = tostring(item.value),
            label = tostring(item.label),
        }
    end
    mp.set_property(OPTIONS_PROPERTY, utils.format_json(payload) or '')
end

local function render_menu(message)
    if not state.menu_open then return end
    local lines = {
        '{\\an7\\pos(40,40)\\fnMicrosoft YaHei UI\\fs24\\bord2\\shad0\\1c&HFFFFFF&}',
        'B站点播画质  ' .. ass_escape(manifest and manifest.k or ''),
        '{\\fs17\\1c&HCCCCCC&}↑↓/滚轮选择  Enter/左键确认  Esc/右键关闭{\\fs24\\1c&HFFFFFF&}',
    }
    if message then
        lines[#lines + 1] = '{\\1c&H00D7FF&}' .. ass_escape(message) .. '{\\1c&HFFFFFF&}'
    else
        for index, item in ipairs(state.qualities) do
            local cursor = index == state.selected and '▶ ' or '   '
            local current = tostring(item.value) == tostring(state.current_stream and state.current_stream.q)
                and '  ● 当前' or ''
            local line = cursor .. ass_escape(item.label) .. ass_escape(current)
            if index == state.selected then
                line = '{\\1c&H00D7FF&\\b1}' .. line .. '{\\b0\\1c&HFFFFFF&}'
            end
            lines[#lines + 1] = line
        end
    end
    overlay.data = table.concat(lines, '\\N')
    overlay:update()
end

local function move_selection(step)
    if #state.qualities == 0 then return end
    state.selected = ((state.selected - 1 + step) % #state.qualities) + 1
    render_menu()
    reset_menu_timer()
end

local function reload_current(message)
    state.pending_message = message
    state.reload_scheduled = true
    state.playlist_injected = false
    hold_open_for_reload()
    if manifest and manifest.p then
        mp.commandv('loadfile', manifest.p, 'replace')
    else
        mp.command('playlist-play-index current')
    end
end

local function append_playlist_item(item)
    local title = tostring(item.t or ''):gsub(',', '，')
    if title == '' then
        mp.commandv('loadfile', item.u, 'append')
        return
    end

    local options_value = 'force-media-title=' .. title
    -- mpv-version 形如 "mpv 0.35.0" / "mpv v0.38.0-xxx"，不能按行首锚定匹配，
    -- 否则永远解析失败并退回旧版 loadfile 参数形式。
    local version = mp.get_property('mpv-version', '')
    local major, minor = version:match('(%d+)%.(%d+)')
    local uses_index_argument = (tonumber(major) or 0) > 0 or (tonumber(minor) or 0) >= 38
    if uses_index_argument then
        mp.commandv('loadfile', item.u, 'append', '-1', options_value)
    else
        mp.commandv('loadfile', item.u, 'append', options_value)
    end
end

local function append_manifest_playlist()
    if state.playlist_injected then return end
    state.playlist_injected = true
    local playlist = manifest and manifest.l or {}
    if #playlist <= 1 or mp.get_property_number('playlist-count', 1) > 1 then return end

    local current_index = 1
    for index, item in ipairs(playlist) do
        if tostring(item.k) == tostring(manifest.k) then
            current_index = index
            break
        end
    end

    for offset = 1, #playlist - 1 do
        local index = ((current_index - 1 + offset) % #playlist) + 1
        local item = playlist[index]
        append_playlist_item(item)
    end
end

local function ensure_subtitle_cache_directory()
    if utils.file_info(subtitle_cache_directory) then return true end
    local command = 'if not exist "' .. subtitle_cache_directory
        .. '" mkdir "' .. subtitle_cache_directory .. '"'
    local result = utils.subprocess({
        args = { 'cmd.exe', '/d', '/c', command },
        cancellable = false,
    })
    return result and result.status == 0 and utils.file_info(subtitle_cache_directory) ~= nil
end

local function srt_timestamp(value)
    local milliseconds = math.max(0, math.floor((tonumber(value) or 0) * 1000 + 0.5))
    local hours = math.floor(milliseconds / 3600000)
    milliseconds = milliseconds % 3600000
    local minutes = math.floor(milliseconds / 60000)
    milliseconds = milliseconds % 60000
    local seconds = math.floor(milliseconds / 1000)
    milliseconds = milliseconds % 1000
    return string.format('%02d:%02d:%02d,%03d', hours, minutes, seconds, milliseconds)
end

local function write_bilibili_srt(path, document)
    local body = type(document) == 'table' and document.body or nil
    if type(body) ~= 'table' then return false, 'subtitle JSON has no body' end
    local file, open_error = io.open(path, 'wb')
    if not file then return false, open_error end
    local written = 0
    for _, item in ipairs(body) do
        local start_time = tonumber(item.from)
        local end_time = tonumber(item.to)
        local content = tostring(item.content or ''):gsub('\r', '')
        if start_time and end_time and end_time > start_time and content ~= '' then
            written = written + 1
            file:write(tostring(written), '\n')
            file:write(srt_timestamp(start_time), ' --> ', srt_timestamp(end_time), '\n')
            file:write(content, '\n\n')
        end
    end
    file:close()
    if written == 0 then
        os.remove(path)
        return false, 'subtitle JSON has no cues'
    end
    return true
end

local function add_local_subtitle(path, subtitle)
    local ok, add_error = pcall(
        mp.commandv, 'sub-add', path, 'select', subtitle.n, subtitle.l)
    if not ok then msg.error('Failed to add local Bilibili subtitle: ' .. tostring(add_error)) end
end

local function load_manifest_subtitle()
    local subtitle = manifest and manifest.sub or nil
    if not subtitle then return end
    state.subtitle_generation = state.subtitle_generation + 1
    local generation = state.subtitle_generation
    local language = tostring(subtitle.l or ''):gsub('[^%w%-_]', '_')
    local filename = tostring(manifest.cid or 'unknown') .. '-' .. language .. '.srt'
    local output = utils.join_path(subtitle_cache_directory, filename)
    if utils.file_info(output) then
        add_local_subtitle(output, subtitle)
        return
    end

    mp.command_native_async({
        name = 'subprocess',
        playback_only = false,
        capture_stdout = true,
        capture_stderr = true,
        args = {
            opts.curl_path,
            '--silent',
            '--show-error',
            '--location',
            subtitle.u,
        },
    }, function(success, result, error)
        if generation ~= state.subtitle_generation then return end
        if not success or not result or result.status ~= 0 or result.stdout == '' then
            msg.warn('Failed to fetch Bilibili subtitle: '
                .. tostring((result and result.stderr) or error or 'curl failed'))
            return
        end
        local document, parse_error = utils.parse_json(result.stdout)
        if type(document) ~= 'table' then
            msg.warn('Failed to parse Bilibili subtitle: ' .. tostring(parse_error))
            return
        end
        if not ensure_subtitle_cache_directory() then
            msg.warn('Failed to create Bilibili subtitle cache directory')
            return
        end
        local written, write_error = write_bilibili_srt(output, document)
        if not written then
            msg.warn('Failed to write Bilibili subtitle: ' .. tostring(write_error))
            return
        end
        if generation == state.subtitle_generation then add_local_subtitle(output, subtitle) end
    end)
end

local function restore_pending_playback()
    local seek_to = state.pending_seek
    local restore_pause = state.pending_pause
    local message = state.pending_message
    state.pending_seek = nil
    state.pending_pause = nil
    state.pending_message = nil
    mp.add_timeout(0.05, function()
        if seek_to and seek_to > 0 then mp.commandv('seek', tostring(seek_to), 'absolute+exact') end
        if restore_pause ~= nil then mp.set_property_native('pause', restore_pause) end
        if message then mp.osd_message(message, 4) end
    end)
end

local function switch_selected()
    local selected = state.qualities[state.selected]
    if not selected then return end
    close_menu()
    local stream = choose_stream(selected.value)
    if not stream then
        mp.osd_message('所选画质没有可用编码', 4)
        return
    end
    if stream_expired(stream) then
        mp.osd_message('B站画质链接已过期，请从网页重新打开视频', 5)
        return
    end
    if state.current_stream
        and tostring(state.current_stream.q) == tostring(stream.q)
        and tostring(state.current_stream.c) == tostring(stream.c) then
        mp.osd_message('当前已经是 ' .. stream_label(stream), 3)
        return
    end

    state.requested_quality = tostring(selected.value)
    state.failed_codecs = {}
    state.pending_seek = mp.get_property_number('time-pos', state.last_time) or state.last_time
    state.pending_pause = mp.get_property_native('pause')
    reload_current('已切换到 ' .. stream_label(stream))
end

local function select_quality(value)
    value = tostring(value or '')
    state.qualities = build_quality_list()
    for index, item in ipairs(state.qualities) do
        if tostring(item.value) == value then
            state.selected = index
            switch_selected()
            return
        end
    end
    mp.osd_message('所选画质当前不可用', 3)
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
    if not state.active or not manifest then
        mp.osd_message('当前播放内容没有 B站无感画质清单', 3)
        return
    end
    state.qualities = build_quality_list()
    if #state.qualities == 0 then
        mp.osd_message('B站画质清单为空', 4)
        return
    end
    state.selected = 1
    for index, item in ipairs(state.qualities) do
        if state.current_stream and tostring(item.value) == tostring(state.current_stream.q) then
            state.selected = index
            break
        end
    end
    state.menu_open = true
    add_menu_bindings()
    render_menu()
    reset_menu_timer()
end

mp.add_hook('on_load', 8, function()
    refresh_runtime_manifest()
    close_menu()
    local path = mp.get_property('path', '')
    if state.bypass_once then
        state.bypass_once = false
        state.next_stream = nil
        state.fallback_loading = true
        set_active(false)
        disable_binding()
        configure_ytdl_fallback(path)
        return
    end
    if not matches_manifest(path) then
        state.next_stream = nil
        set_active(false)
        disable_binding()
        if is_bilibili_vod_page(path) then
            mp.set_property('ytdl-format', opts.ytdl_format)
            mp.set_property('file-local-options/ytdl-format', opts.ytdl_format)
            msg.info('Using AVC-compatible yt-dlp format for Bilibili VOD page')
        end
        return
    end

    local stream = choose_stream(state.requested_quality or manifest.s.q)
    if not stream then
        msg.error('No Bilibili VOD stream for quality ' .. tostring(state.requested_quality))
        state.fallback_loading = true
        hold_open_for_reload()
        set_active(false)
        disable_binding()
        configure_ytdl_fallback(path)
        return
    end
    if stream_expired(stream) then
        msg.warn('Bilibili VOD manifest expired; falling back to yt-dlp')
        mp.osd_message('B站无感画质链接已过期，正在回退到 yt-dlp', 4)
        state.fallback_loading = true
        hold_open_for_reload()
        set_active(false)
        disable_binding()
        configure_ytdl_fallback(path)
        return
    end

    state.next_stream = stream
    state.reload_scheduled = false
    hold_open_for_reload()
    set_active(true)
    publish_quality_options()
    enable_binding()
    mp.set_property('file-local-options/ytdl', 'no')
    mp.set_property('file-local-options/audio-file', manifest.a)
    mp.set_property('stream-open-filename', stream.u)
    msg.info('Using browser DASH stream: quality=' .. stream.q .. ' codec=' .. stream.c)
end)

mp.register_event('file-loaded', function()
    if state.fallback_loading then
        state.fallback_loading = false
        restore_keep_open_after_reload()
        restore_pending_playback()
        append_manifest_playlist()
        load_manifest_subtitle()
        return
    end
    if not state.active or not state.next_stream then return end
    state.current_stream = state.next_stream
    state.next_stream = nil
    state.reload_scheduled = false
    restore_keep_open_after_reload()
    mp.set_property(CURRENT_QUALITY_PROPERTY, state.current_stream.q)
    mp.set_property(CURRENT_CODEC_PROPERTY, state.current_stream.c)

    restore_pending_playback()
    append_manifest_playlist()
    load_manifest_subtitle()

    if opts.auto_open then mp.add_timeout(0.2, open_menu) end
end)

mp.register_event('end-file', function(event)
    if state.fallback_loading then
        state.fallback_loading = false
        restore_keep_open_after_reload()
        return
    end
    if not state.active or tostring(event.reason or '') ~= 'error' then return end
    local failed_stream = state.next_stream or state.current_stream
    if not failed_stream or state.reload_scheduled then return end
    state.failed_codecs[tostring(failed_stream.c)] = true
    local fallback = choose_stream(state.requested_quality or failed_stream.q)
    if fallback and not stream_expired(fallback) then
        state.pending_seek = state.last_time
        state.pending_pause = state.last_pause
        reload_current('当前编码加载失败，已回退到 ' .. stream_label(fallback))
        return
    end

    state.bypass_once = true
    state.pending_seek = state.last_time
    state.pending_pause = state.last_pause
    reload_current('浏览器 DASH 流不可用，已回退到 yt-dlp')
end)

mp.observe_property('time-pos', 'number', function(_, value)
    if value then state.last_time = value end
end)
mp.observe_property('pause', 'bool', function(_, value)
    if value ~= nil then state.last_pause = value end
end)

mp.add_key_binding(nil, 'toggle', open_menu)
mp.register_script_message('toggle', open_menu)
mp.register_script_message('select', select_quality)
mp.register_script_message('request-options', function()
    if state.active then publish_quality_options() end
end)

-- WebLab 下载菜单 — 视频选画质；直播选画质 + 录制时长
-- 触发：script-message weblab-download-menu
-- 复用 ModernZ 的 yt-dlp 下载骨架（exec / download_path）
--
-- VOD：弹出画质阶梯 → 选后直接下载
-- 直播：弹出画质阶梯 → 弹出时长阶梯（5/10/15/30/60 分钟/不限）→ 下载
local mp = require 'mp'
local input_ok, input = pcall(require, 'mp.input')

local QUALITY_LADDER = {
    { label = '最高画质',           fmt = 'bestvideo+bestaudio/best' },
    { label = '2160P 4K',           h = 2160 },
    { label = '1440P 2K',           h = 1440 },
    { label = '1080P 高清',         h = 1080 },
    { label = '720P 准高清',        h = 720 },
    { label = '480P 标清',          h = 480 },
    { label = '360P 流畅',          h = 360 },
    { label = '仅音频 (m4a)',       audio_only = true },
}

local LIVE_DURATIONS = {
    { label = '5 分钟',   sec = 300 },
    { label = '10 分钟',  sec = 600 },
    { label = '15 分钟',  sec = 900 },
    { label = '30 分钟',  sec = 1800 },
    { label = '1 小时',   sec = 3600 },
    { label = '不限制（直到手动停止）', sec = 0 },
}

local function format_for(item)
    if item.audio_only then
        return 'bestaudio/bestaudio/best'
    elseif not item.h then
        return item.fmt
    end
    return string.format(
        'bestvideo[height<=%d]+bestaudio/best[height<=%d]/best',
        item.h, item.h)
end

local function is_live()
    -- yt-dlp 的直播通常没有 duration，而且 path 中含 live 相关内容
    local dur = mp.get_property_number('duration')
    if dur then return false end
    local path = mp.get_property('path') or ''
    if path:find('live') or path:find('Live') then return true end
    -- 无 duration 且网络视频 → 很可能是直播
    return path:find('^ytdl://') ~= nil or path:find('^https?://') ~= nil
end

local function get_url()
    local path = mp.get_property('path') or ''
    path = path:gsub('^ytdl://https?://', 'https://'):gsub('^ytdl://', 'https://')
    return path
end

-- ── 步骤 1：选画质 ───────────────────────────────────────
local function step_quality(quality_index, cb)
    if not input_ok or not input.select then
        -- 退化：直接用最高画质
        cb(nil, QUALITY_LADDER[1])
        return
    end
    local items = {}
    for i, item in ipairs(QUALITY_LADDER) do
        items[i] = item.label
    end
    input.select({
        prompt = '选择下载画质：',
        items = items,
        default_item = 1,
        submit = function(i)
            cb(nil, QUALITY_LADDER[i])
        end,
    })
end

-- ── 步骤 2：直播 → 选录制时长 ───────────────────────────
local function step_duration(cb)
    if not input_ok or not input.select then
        cb(nil, LIVE_DURATIONS[4])  -- 30 分钟默认
        return
    end
    local items = {}
    for i, d in ipairs(LIVE_DURATIONS) do
        items[i] = d.label
    end
    input.select({
        prompt = '选择录制时长：',
        items = items,
        default_item = 4,
        submit = function(i)
            cb(nil, LIVE_DURATIONS[i])
        end,
    })
end

-- ── 执行下载 ──────────────────────────────────────────
local function do_download(quality_item, duration_item)
    local url = get_url()
    if url == '' then
        mp.osd_message('无法识别视频 URL', 3)
        return
    end

    local download_path = mp.get_property('user-data/modernz/download_path') or '~~desktop/mpv'
    local localpath = mp.command_native({'expand-path', download_path})

    local fmt = format_for(quality_item)
    local args = {
        'yt-dlp',
        '--add-metadata',
        '-f', fmt,
        '-o', '%(title)s.%(ext)s',
        '-P', localpath,
    }

    -- B 站 cookies
    if url:find('bilibili%.com') then
        local ck = 'C:\\Users\\Administrator\\Downloads\\MPV-WebLab\\bilibili-cookies.txt'
        local cf = io.open(ck, 'r')
        if cf then cf:close(); args[#args+1] = '--cookies'; args[#args+1] = ck end
    end

    -- 代理
    local proxy = mp.get_property('http-proxy') or ''
    if proxy ~= '' then args[#args+1] = '--proxy'; args[#args+1] = proxy end

    -- 直播：嵌入字幕 + 时长限制
    local live = is_live()
    if live and duration_item and duration_item.sec > 0 then
        args[#args+1] = '--live-from-start'
        -- 用外部 ffmpeg 方式限制时长：追加 --download-sections
        -- 简单方案：通过 --postprocessor-args 让 ffmpeg 截断
        -- 更可靠：用 yt-dlp 的 --max-filesize 近似或外部 timer
        -- 当前用 download-sections（需要 yt-dlp ≥ 2023）
        args[#args+1] = '--download-sections'
        args[#args+1] = string.format('*0:00-%d', duration_item.sec)
    elseif live then
        args[#args+1] = '--live-from-start'
    end

    args[#args+1] = url

    local desc = quality_item.label
    if live and duration_item then
        desc = desc .. ' / ' .. duration_item.label
    end
    mp.osd_message('开始下载: ' .. desc, 3)

    mp.command_native_async({
        name = 'subprocess',
        args = args,
        capture_stdout = true,
        capture_stderr = true,
    }, function(success, result)
        if success and result.status == 0 then
            mp.osd_message('下载完成 → ' .. localpath, 5)
        else
            local err = result and result.stderr or '未知错误'
            if type(err) == 'string' and #err > 120 then err = err:sub(1, 120) .. '…' end
            mp.osd_message('下载失败: ' .. tostring(err), 5)
        end
    end)
end

-- ── 入口 ────────────────────────────────────────────────
local function open_menu()
    local url = get_url()
    if url == '' then
        mp.osd_message('下载仅对网络视频有效', 2)
        return
    end

    local live = is_live()

    step_quality(1, function(_, quality_item)
        if not quality_item then return end
        if live then
            step_duration(function(_, duration_item)
                if not duration_item then return end
                do_download(quality_item, duration_item)
            end)
        else
            do_download(quality_item, nil)
        end
    end)
end

mp.register_script_message('weblab-download-menu', open_menu)
mp.add_key_binding('D', 'weblab-download-menu-key', open_menu)

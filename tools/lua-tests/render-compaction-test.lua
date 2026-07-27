-- bilibili-danmaku.lua 的 render() 由「过滤到新表」改成「原地压缩 + 复用缓冲」。
-- 这里对同一批随机输入分别跑新旧两种写法，逐项比对，确保行为完全一致。
-- 由 tools/mpv-lua-probe 在隔离的 libmpv 实例中加载；失败时 error() 会被探针捕获。

local function old_filter(active_list, keep)
    local lines = {}
    local remaining = {}
    for _, active in ipairs(active_list) do
        if keep(active) then
            lines[#lines + 1] = 'L' .. tostring(active.id)
            remaining[#remaining + 1] = active
        end
    end
    return lines, remaining
end

local render_lines = {}

local function new_filter(active_list, keep)
    local line_count = 0
    local kept = 0
    for index = 1, #active_list do
        local active = active_list[index]
        if keep(active) then
            line_count = line_count + 1
            render_lines[line_count] = 'L' .. tostring(active.id)
            kept = kept + 1
            active_list[kept] = active
        end
    end
    for index = #active_list, kept + 1, -1 do
        active_list[index] = nil
    end
    return line_count, active_list
end

local seed = 20260726
local function next_random(limit)
    -- 固定种子的线性同余，避免依赖 math.random 的实现差异
    seed = (seed * 1103515245 + 12345) % 2147483648
    return seed % limit
end

local failures = {}
local function check(condition, message)
    if not condition then failures[#failures + 1] = message end
end

for case = 1, 400 do
    local size = next_random(40)
    local source = {}
    for index = 1, size do
        source[index] = { id = index, alive = next_random(3) > 0 }
    end
    local function keep(active) return active.alive end

    -- 两个独立副本，避免原地压缩污染对照组
    local for_old, for_new = {}, {}
    for index = 1, size do
        for_old[index] = source[index]
        for_new[index] = source[index]
    end

    local old_lines, old_remaining = old_filter(for_old, keep)
    local new_count, new_remaining = new_filter(for_new, keep)

    check(#old_lines == new_count,
        'case ' .. case .. ': line count ' .. #old_lines .. ' vs ' .. new_count)
    check(#old_remaining == #new_remaining,
        'case ' .. case .. ': remaining length ' .. #old_remaining .. ' vs ' .. #new_remaining)
    for index = 1, #old_lines do
        check(old_lines[index] == render_lines[index],
            'case ' .. case .. ': line ' .. index .. ' mismatch')
    end
    for index = 1, #old_remaining do
        check(old_remaining[index] == new_remaining[index],
            'case ' .. case .. ': remaining ' .. index .. ' identity mismatch')
    end
    -- 压缩后不得留下尾部残留
    check(new_remaining[#new_remaining + 1] == nil,
        'case ' .. case .. ': stale tail entry after compaction')
end

-- 全部保留 / 全部丢弃 / 空表 三个边界
for _, spec in ipairs({ { 0, true }, { 12, true }, { 12, false } }) do
    local size, alive = spec[1], spec[2]
    local for_old, for_new = {}, {}
    for index = 1, size do
        local entry = { id = index, alive = alive }
        for_old[index] = entry
        for_new[index] = entry
    end
    local function keep(active) return active.alive end
    local old_lines, old_remaining = old_filter(for_old, keep)
    local new_count, new_remaining = new_filter(for_new, keep)
    check(#old_lines == new_count, 'edge size=' .. size .. ' alive=' .. tostring(alive) .. ': count')
    check(#old_remaining == #new_remaining, 'edge size=' .. size .. ' alive=' .. tostring(alive) .. ': remaining')
end

if #failures > 0 then
    error('render compaction mismatch: ' .. table.concat(failures, '; ', 1, math.min(#failures, 5)))
end

print('render compaction equivalence: PASS')

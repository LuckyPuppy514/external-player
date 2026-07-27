-- bilibili-danmaku.lua 现在会在弹幕关闭 / 无弹幕源时 kill() 渲染定时器，
-- 有源时再 resume()。这依赖 mpv 周期定时器 kill 之后仍能按原周期恢复。
-- 如果该语义不成立，弹幕会在重新开启后永远不再渲染，而且不会报任何错误。
-- 由 tools/mpv-lua-probe 在隔离的 libmpv 实例中加载。

local mp = require 'mp'

local PERIOD = 0.05
local ticks = 0
local timer = mp.add_periodic_timer(PERIOD, function() ticks = ticks + 1 end)

local failures = {}
local function check(condition, message)
    if not condition then failures[#failures + 1] = message end
end

check(timer:is_enabled(), 'periodic timer should start enabled')

-- 第一阶段：确认定时器本来在跑
mp.add_timeout(0.3, function()
    local before_kill = ticks
    check(before_kill > 0, 'timer did not fire before kill (got ' .. before_kill .. ')')

    timer:kill()
    check(not timer:is_enabled(), 'timer should report disabled after kill')

    -- 第二阶段：kill 之后必须完全停住
    mp.add_timeout(0.3, function()
        check(ticks == before_kill,
            'timer kept firing after kill (' .. before_kill .. ' -> ' .. ticks .. ')')

        timer:resume()
        check(timer:is_enabled(), 'timer should report enabled after resume')
        local after_resume = ticks

        -- 第三阶段：resume 之后必须按原周期恢复
        mp.add_timeout(0.4, function()
            local resumed_ticks = ticks - after_resume
            check(resumed_ticks > 0,
                'timer did not fire after resume — kill/resume is not usable for gating')
            -- 0.4s / 0.05s ≈ 8 次，放宽到 3 次以容忍调度抖动
            check(resumed_ticks >= 3,
                'timer fired only ' .. resumed_ticks .. ' times in 0.4s after resume; ' ..
                'period was not restored')
            timer:kill()

            if #failures > 0 then
                error('periodic timer resume contract broken: ' .. table.concat(failures, '; '))
            end
            print('periodic timer kill/resume contract: PASS')
        end)
    end)
end)

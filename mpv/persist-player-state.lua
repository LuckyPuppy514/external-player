local mp = require 'mp'
local msg = require 'mp.msg'
local utils = require 'mp.utils'

local state_path = mp.command_native({
    'expand-path',
    '~~/script-opts/persist_player_state.json',
})
if not tostring(state_path):match('^%a:[/\\]')
    and not tostring(state_path):match('^[/\\][/\\]') then
    local script_directory = mp.get_script_directory and mp.get_script_directory() or nil
    if not script_directory or script_directory == '' then
        local script_source = tostring(debug.getinfo(1, 'S').source or '')
        if script_source:sub(1, 1) == '@' then script_source = script_source:sub(2) end
        script_directory = select(1, utils.split_path(script_source))
    end
    local config_root = utils.join_path(script_directory, '..')
    state_path = utils.join_path(config_root, 'script-opts/persist_player_state.json')
end
local property_names = {
    'loop-file',
    'loop-playlist',
}
local current = {}
local restoring = true
local write_timer = nil

local function read_state()
    local file = io.open(state_path, 'rb')
    if not file then return {} end
    local contents = file:read('*a')
    file:close()
    local parsed, parse_error = utils.parse_json(contents)
    if type(parsed) ~= 'table' then
        msg.warn('Could not parse persisted player state: ' .. tostring(parse_error))
        return {}
    end
    return parsed
end

local function write_state()
    write_timer = nil
    local encoded = utils.format_json(current)
    local file, open_error = io.open(state_path, 'wb')
    if not file then
        msg.error('Could not save player state: ' .. tostring(open_error))
        return
    end
    file:write(encoded)
    file:close()
end

local function schedule_write()
    if write_timer then write_timer:kill() end
    write_timer = mp.add_timeout(0.2, write_state)
end

local saved = read_state()
for _, property in ipairs(property_names) do
    local value = saved[property]
    if value == 'no' or value == 'inf' then
        current[property] = value
        mp.set_property(property, value)
    else
        current[property] = mp.get_property(property, 'no')
    end
end

for _, property in ipairs(property_names) do
    local property_name = property
    mp.observe_property(property_name, 'string', function(_, value)
        if value == nil or (value ~= 'no' and value ~= 'inf') then return end
        if current[property_name] == value then return end
        current[property_name] = value
        if not restoring then schedule_write() end
    end)
end

mp.add_timeout(0, function()
    restoring = false
end)

mp.register_event('shutdown', function()
    if write_timer then write_timer:kill() end
    write_state()
end)

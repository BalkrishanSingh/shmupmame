local exports = {
    name = 'loadmessageblocker',
    version = '0.0.1',
    description = 'Load message blocker plugin',
    license = 'BSD-3-Clause',
    author = { name = 'ArcadeLua' }
}

local loadMessageBlocker = exports

local messageBlocker = require "loadmessageblocker/message_blocker"

local function setup()
    local version = emu.app_version()
    
    local requiredVersion = "0.254"
    
    if version >= requiredVersion then
        loadMessageBlocker.postLoadNotifier = emu.add_machine_post_load_notifier(messageBlocker.onPostLoad)
    else
        print("Load message blocker plugin requires MAME version " .. requiredVersion .. " or higher.")
    end
end

function loadMessageBlocker.startplugin()
    setup()
end

return exports
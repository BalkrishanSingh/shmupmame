local M = {}

local blockMessageNextFrame = false

function M.blockLoadMessage()
    if blockMessageNextFrame then
        manager.machine:popmessage()
        blockMessageNextFrame = false
    end
end

function M.onPostLoad()
    blockMessageNextFrame = true
    M.frameNotifier = emu.add_machine_frame_notifier(M.blockLoadMessage)
end

return M
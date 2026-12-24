-- license:BSD-3-Clause
-- The AppKit launcher opts in for one child process. Never edit game rotation,
-- controller mappings, or the bundled autofire plugin on disk.
local plugin = {}

local function align_menu()
	local target = manager.machine.render.ui_target
	-- Video Options applies the inverse of the user's rotation to the UI.
	-- The identity transform lets the target rotate both layers together.
	if target and target.ui_container and target.ui_container.orientation ~= 0 then
		target.ui_container.orientation = 0
	end
end

-- Only installed when the player opts in. Leave per-game files (including
-- an empty list) alone and borrow the stock button's port and timing.
local function add_hotkey(home, sequence)
	local settings = require('autofire/autofire_save')
	local load, save = settings.load_settings, settings.save_settings
	local initial

	-- Ignore runtime fields such as the running autofire counter.
	local function bindings(buttons)
		local result = {}
		for i, b in ipairs(buttons) do
			result[i] = table.concat({b.port, b.mask, b.type, b.key_cfg, b.on_frames, b.off_frames}, '\0')
		end
		return table.concat(result, '\n')
	end

	function settings:load_settings()
		local buttons = load(self)
		local base = buttons[1]
		local filename = home .. '/autofire/' .. emu.romname() .. '.cfg'
		if not lfs.attributes(filename) and #buttons == 1 and base.button and base.key_cfg ~= sequence then
			local key = manager.machine.input:seq_from_tokens(sequence)
			if key.empty or key.is_default or not key.is_valid then
				emu.print_error('Invalid autofire_extra in macos.ini, keeping stock controls')
			else
				buttons[2] = {
					port = base.port, mask = base.mask, type = base.type, button = base.button,
					on_frames = base.on_frames, off_frames = base.off_frames,
					key = key, key_cfg = sequence, counter = 0
				}
			end
		end
		initial = bindings(buttons)
		return buttons
	end

	function settings:save_settings(buttons)
		-- An unchanged global binding must never get pinned to one game.
		if bindings(buttons) == initial then return end
		-- Removing just the extra button leaves a deliberate Shift-only
		-- override. The stock saver would otherwise discard that choice.
		local default = self.default_json
		if default then self.default_json = 'null' end
		save(self, buttons)
		self.default_json = default
	end
end

function plugin.startplugin()
	local home = manager.options.entries.homepath:value():match('([^;]+)')
	local file = io.open(home .. '/ini/macos.ini', 'r')
	if not file then return end
	local options = {}
	for line in file:lines() do
		local key, value = line:gsub('#.*', ''):match('^%s*([%w_]+)%s+(.-)%s*$')
		if key then options[key] = value end
	end
	file:close()
	if options.rotate_menus == '1' then emu.register_frame_done(align_menu) end
	if options.autofire_extra and options.autofire_extra ~= '' then
		add_hotkey(home, options.autofire_extra)
	end
end

return plugin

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

local function use_hotkey(home, sequence)
	-- Decorate only the settings boundary. The stock plugin finds the correct
	-- port and mask, runs its own frame counter and handles the in-game menu.
	local settings = require('autofire/autofire_save')
	local load, save = settings.load_settings, settings.save_settings
	local inherited
	function settings:load_settings()
		inherited = nil
		local buttons = load(self)
		-- Keep explicit Shift overrides even when the global key temporarily
		-- returns to Shift. No serialized button list can match JSON null.
		-- Leave nil alone for games without a default button.
		if self.default_json then self.default_json = 'null' end
		local filename = home .. '/autofire/' .. emu.romname() .. '.cfg'
		if lfs.attributes(filename) or #buttons ~= 1 then return buttons end

		local button = buttons[1]
		if button.key_cfg == 'KEYCODE_LSHIFT' and button.button then
			local input = manager.machine.input
			local key = input:seq_from_tokens(sequence)
			if key.empty or key.is_default or not key.is_valid then
				emu.print_error('Invalid autofire_key in macos.ini, using Left Shift')
			else
				button.key = key
				-- A disconnected controller serializes as UNKNOWN. Retain its real token.
				button.key_cfg = sequence
			end
			inherited = {}
			for _, key in ipairs({'port', 'mask', 'type', 'key_cfg', 'on_frames', 'off_frames'}) do
				inherited[key] = button[key]
			end
			emu.print_verbose('Launcher autofire: ' .. button.key_cfg .. ' on ' .. button.port)
		end
		return buttons
	end

	function settings:save_settings(buttons)
		-- Inheriting must not create a per-game file that pins today's default.
		if inherited and #buttons == 1 then
			for key, value in pairs(inherited) do
				if buttons[1][key] ~= value then return save(self, buttons) end
			end
			return
		end
		return save(self, buttons)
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
	if options.autofire_key and options.autofire_key ~= '' then
		use_hotkey(home, options.autofire_key)
	end
end

return plugin

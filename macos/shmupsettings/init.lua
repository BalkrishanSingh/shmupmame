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

-- Keep the stock per-game format. Only edits that retain an inherited
-- extra need a marker, so unmodified games never acquire a settings file.
local function binding(b)
	return table.concat({b.port, b.mask, b.type, b.key_cfg, b.on_frames, b.off_frames}, '\0')
end

local function bindings(buttons)
	local result = {}
	for i, b in ipairs(buttons) do result[i] = binding(b) end
	return table.concat(result, '\n')
end

local function inherits_extra(path)
	local file = io.open(path, 'r')
	if not file then return not lfs.attributes(path) end
	local rows = require('json').parse(file:read('a'))
	file:close()
	return rows and rows[1] and rows[1].macos_inherit_extra == true
end

-- Record the inheritance flag alongside the first binding. Stock Autofire
-- ignores unknown fields. Do not persist the controller token itself.
local function save_override(path, buttons, extra, inherit)
	local rows = {}
	for _, b in ipairs(buttons) do
		if b ~= extra then
			rows[#rows + 1] = {
				port = b.port, mask = b.mask, key = b.key_cfg,
				type = manager.machine.ioport:input_type_to_token(b.type),
				on_frames = b.on_frames, off_frames = b.off_frames
			}
		end
	end
	if inherit then rows[1].macos_inherit_extra = true end
	local data = require('json').stringify(rows, {indent = true})
	local dir = path:match('^(.+)/')
	if not lfs.attributes(dir) then lfs.mkdir(dir) end
	local tmp = path .. '.tmp'
	local file, err = io.open(tmp, 'w')
	if file then
		local written, write_error = file:write(data)
		local closed, close_error = file:close()
		if written and closed then
			local moved
			moved, err = os.rename(tmp, path)
			if moved then return end
		else
			err = write_error or close_error
		end
		os.remove(tmp)
	end
	emu.print_error('Error saving ' .. path .. ': ' .. tostring(err))
end

local function configure_autofire(home, sequence)
	local settings = require('autofire/autofire_save')
	local load, save = settings.load_settings, settings.save_settings
	local path, initial, base, extra, original, inherited

	function settings:load_settings()
		local buttons = load(self)
		path = home .. '/autofire/' .. emu.romname() .. '.cfg'
		base, extra, original = buttons[1], nil, nil
		inherited = base and self.default_json and inherits_extra(path)
		if inherited and sequence and sequence ~= '' then
			for _, button in ipairs(buttons) do
				if sequence == button.key_cfg then
					initial = bindings(buttons)
					return buttons
				end
			end
			-- Even if the player remaps Shift, use the stock port and timing.
			local stock = require('json').parse(self.default_json)[1]
			local port = manager.machine.ioport.ports[stock.port]
			local field = port:field(stock.mask)
			local key = manager.machine.input:seq_from_tokens(sequence)
			if key.empty or key.is_default or not key.is_valid then
				emu.print_error('Invalid autofire_extra in macos.ini, keeping stock controls')
			else
				extra = {
					port = stock.port, mask = stock.mask, type = field.type, button = field,
					on_frames = stock.on_frames, off_frames = stock.off_frames,
					key = key, key_cfg = sequence, counter = 0
				}
				original = binding(extra)
				buttons[#buttons + 1] = extra
			end
		end
		initial = bindings(buttons)
		return buttons
	end

	function settings:save_settings(buttons)
		-- Keep explicit Shift-only overrides even while the extra is disabled.
		if bindings(buttons) == initial then return end
		if inherited and buttons[1] == base then
			for _, b in ipairs(buttons) do
				if b == extra and binding(b) == original then
					return save_override(path, buttons, extra, true)
				end
			end
			if not extra and lfs.attributes(path) then
				return save_override(path, buttons, nil, true)
			end
		end
		-- Removing or deliberately editing the extra creates a full override.
		-- Keep a Shift-only choice even though the stock saver drops defaults.
		if extra and #buttons == 1 then
			return save_override(path, buttons, nil, false)
		end
		save(self, buttons)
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
	configure_autofire(home, options.autofire_extra)
end

return plugin

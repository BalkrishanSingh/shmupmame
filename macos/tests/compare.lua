-- license:BSD-3-Clause
-- File output is local to the temporary working directory. Capture the
-- emulated screen, before any OSD scaling, shaders, menu or rotation.
local m = manager.machine
local screen = m.screens:at(1)
local cpu = m.devices[':maincpu']
local registers = {}
for name in pairs(cpu.state) do registers[#registers + 1] = name end
table.sort(registers)
assert(cpu.state.PC and #registers > 1)

-- Read only ordinary work RAM. Avoid device registers and their side effects.
local program = cpu.spaces.program
local start, size = nil, 0
for _, entry in pairs(program.map.entries) do
	if entry.read.handlertype == 'ram' and entry.write.handlertype == 'ram'
			and (not entry.share or entry.share == 'mainram' or entry.share == 'sram') then
		local bytes = entry.address_end - entry.address_start + 1
		if bytes > size then start, size = entry.address_start, bytes end
	end
end
assert(start and size % 2 == 0 and size <= 0x40000, 'Expected a 68000 work RAM region')
-- Keep traces small even for long runs. Compute each checksum afresh
-- so a single divergent frame doesn't obscure later matches.
local zlib = require('zlib')
local function checksum(bytes, expected)
	assert(#bytes == expected)
	return string.format(' %08x%08x', zlib.crc32()(bytes), zlib.adler32()(bytes))
end
local trace = assert(io.open('trace.txt', 'w'))
trace:write(screen.width, ' ', screen.height, ' ', start, ' ', size, ' ', table.concat(registers, ' '), '\n')
local active = not lfs.attributes('control')
if lfs.attributes('ini/macos.ini') then
	local target = m.render.ui_target
	assert(target.orientation == 6 and target.ui_container.orientation == 0, 'Expected TATE menu')
end
local limit = assert(tonumber(TEST_FRAMES))
-- Let even DoDonPachi finish its long cold-boot warning before inserting
-- credit. Both branches start a game. Only the active run moves and fires.
local inputs = {
	COIN1 = {1800, 1812}, START1 = {1850, 1862},
	P1_BUTTON1 = {FIRST_ACTION, 2990, 30, 20},
	P1_JOYSTICK_LEFT = {2400, 2430}, P1_JOYSTICK_RIGHT = {2570, 2620}
}
for _, port in pairs(m.ioport.ports) do
	for _, field in pairs(port.fields) do
		local key = m.ioport:input_type_to_token(field.type, field.player)
		if inputs[key] then inputs[key].field = field end
	end
end
for key, pulse in pairs(inputs) do assert(pulse.field, key) end

local frame = 0
-- Keep the subscription live until the machine exits.
comparison = emu.add_machine_frame_notifier(function()
	frame = frame + 1
	if frame > limit then return end
	for key, pulse in pairs(inputs) do
		if active or key == 'COIN1' or key == 'START1' then
			if frame >= pulse[1] and frame < pulse[2] then
				if not pulse[3] or (frame - pulse[1]) % pulse[3] < pulse[4] then
					pulse.field:set_value(1)
				else
					pulse.field:clear_value()
				end
			elseif frame == pulse[2] then
				pulse.field:clear_value()
			end
		end
	end
	trace:write(screen:frame_number())
	for _, key in ipairs(registers) do
		trace:write(string.format(' %x', cpu.state[key].value))
	end
	local ram = program:read_range(start, start + size - 1, 16, 2)
	local pixels = screen:pixels()
	trace:write(checksum(ram, size), checksum(pixels, screen.width * screen.height * 4), '\n')
	if frame == limit then
		assert(trace:close())
		m:exit()
	end
end)

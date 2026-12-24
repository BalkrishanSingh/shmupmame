#!/bin/bash
# Pass a built app and optionally a ROM directory containing batsugunsp.zip.
set -euo pipefail
contents="$(cd "$1/Contents" && pwd)"
tests="$(cd "$(dirname "$0")" && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
clang -fobjc-arc -Wall -Wextra -Werror -framework Cocoa -framework UniformTypeIdentifiers \
	"$tests/LauncherTests.m" -o "$scratch/test"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$tests/../Info.plist")"
for key in CFBundleVersion CFBundleShortVersionString; do
	test "$(/usr/libexec/PlistBuddy -c "Print :$key" "$contents/Info.plist")" = "$version"
done
test -s "$contents/Resources/launcher-plugins/shmupsettings/init.lua"
test -s "$contents/Resources/launcher-plugins/shmupsettings/plugin.json"
"$scratch/test" "$contents/Resources" "$scratch/data"
if [[ $# -lt 2 ]]; then exit 0; fi
roms="$(cd "$2" && pwd)"
cd "$scratch"
export SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy
mkdir cfg autofire
cp -R "$contents/Resources/ini" .
# Exercise a custom plugin list in mame.ini, alongside the launcher helper.
echo >> ini/mame.ini
echo 'plugin dummy' >> ini/mame.ini
cat > probe.lua <<'LUA'
local target = manager.machine.render.ui_target
print(string.format('Rotation %d UI %d', target.orientation, target.ui_container.orientation))
local loader = require('autofire/autofire_save')
-- Inspect the real button list when the plugin stops. Loading a second
-- copy would replace the snapshot used to detect edits.
local save = loader.save_settings
function loader:save_settings(buttons)
	local rows = {}
	for i, button in ipairs(buttons) do
		assert(button.button and button.off_frames == 2)
		assert(button.port == buttons[1].port)
		if os.getenv('SHMUP_TEST_EDIT') == 'check_remap' then
			assert(button.mask == (i == 1 and 32 or 16))
		else
			assert(button.mask == buttons[1].mask)
		end
		rows[i] = button.key_cfg .. (button.on_frames == 2 and '' or ':' .. button.on_frames)
	end
	print('Buttons [' .. table.concat(rows, ',') .. ']')
	local edit = os.getenv('SHMUP_TEST_EDIT')
	if edit == 'remove' then table.remove(buttons, 2) end
	if edit == 'timing' then buttons[1].on_frames = 3 end
	if edit == 'remap' then
		local b = buttons[1]
		local field = manager.machine.ioport.ports[b.port]:field(32)
		assert(field and field.type == manager.machine.ioport:token_to_input_type('P1_BUTTON2'))
		b.mask, b.type, b.button = 32, field.type, field
	end
	if edit == 'extra' then buttons[2].on_frames = 4 end
	save(self, buttons)
end
LUA
run_game() {
	local game="$1" rotation="$2" expected="$3" keys="$4"
	export SHMUP_TEST_EDIT="${5:-}"
	printf '<mameconfig version="10"><system name="%s"><video><target index="0" rotate="%s"/></video></system></mameconfig>\n' \
		"$game" "$rotation" > "cfg/$game.cfg"
	"$contents/MacOS/shmupmame-bin" "$game" -homepath . -inipath ini -rompath "$roms" \
		-ctrlrpath "$contents/Resources/ctrlr" -pluginspath "$contents/Resources/plugins;$contents/Resources/launcher-plugins" \
		-video none -sound none -window -skip_gameinfo -nothrottle \
		-seconds_to_run 2 -autoboot_script probe.lua -autoboot_delay 0 -verbose >log 2>&1 || { cat log; exit 1; }
	grep -Fq "Starting plugin dummy" log || { cat log; exit 1; }
	grep -F "Rotation $expected" log || { cat log; exit 1; }
	grep -F "Buttons [$keys]" log || { cat log; exit 1; }
	if [[ "$rotation" != 0 ]]; then grep -q "rotate=\"$rotation\"" "cfg/$game.cfg"; fi
	if grep -Ei 'lua error|error running|error loading' log; then exit 1; fi
}
r2=JOYCODE_1_SLIDER2_NEG_SWITCH
# A fresh installation gets the unmodified upstream default.
run_game batsugunsp 270 '6 UI 0' KEYCODE_LSHIFT
test ! -e autofire/batsugunsp.cfg
echo "autofire_extra $r2 # local second button" >> ini/macos.ini
run_game batsugunsp 90 '5 UI 0' "KEYCODE_LSHIFT,$r2"
run_game batsugunsp 0 '0 UI 0' "KEYCODE_LSHIFT,$r2"
test ! -e autofire/batsugunsp.cfg
echo '[]' > autofire/batsugunsp.cfg
echo 'rotate_menus 0' >> ini/macos.ini
run_game batsugunsp 270 '6 UI 5' ''
grep -Fq '[]' autofire/batsugunsp.cfg
echo 'rotate_menus 1' >> ini/macos.ini
# A saved game can disable the extra button or already bind the trigger.
for key in KEYCODE_LSHIFT "$r2"; do
	printf '[{"port":":IN1","type":"P1_BUTTON1","mask":16,"key":"%s","on_frames":2,"off_frames":2}]' "$key" > saved.cfg
	cp saved.cfg autofire/batsugunsp.cfg
	run_game batsugunsp 270 '6 UI 0' "$key"
	cmp saved.cfg autofire/batsugunsp.cfg
done
if [[ -f "$roms/progearj.zip" ]]; then
	run_game progearj 0 '0 UI 0' "KEYCODE_LSHIFT,$r2"
fi
# Remove only the extra button. Playing once without a global setting
# must not delete the saved Shift-only override.
rm autofire/batsugunsp.cfg
run_game batsugunsp 0 '0 UI 0' "KEYCODE_LSHIFT,$r2" remove
cp "$contents/Resources/ini/macos.ini" ini/
run_game batsugunsp 0 '0 UI 0' KEYCODE_LSHIFT
test -f autofire/batsugunsp.cfg
echo "autofire_extra $r2" >> ini/macos.ini
run_game batsugunsp 0 '0 UI 0' KEYCODE_LSHIFT
# An edit to Shift must not freeze an inherited trigger.
rm autofire/batsugunsp.cfg
run_game batsugunsp 0 '0 UI 0' "KEYCODE_LSHIFT,$r2" timing
if grep -Fq "$r2" autofire/batsugunsp.cfg; then exit 1; fi
cp "$contents/Resources/ini/macos.ini" ini/
run_game batsugunsp 0 '0 UI 0' 'KEYCODE_LSHIFT:3'
echo 'autofire_extra KEYCODE_RSHIFT' >> ini/macos.ini
run_game batsugunsp 0 '0 UI 0' 'KEYCODE_LSHIFT:3,KEYCODE_RSHIFT' extra
# An edit to the extra itself deliberately makes it game-specific.
echo "autofire_extra $r2" >> ini/macos.ini
run_game batsugunsp 0 '0 UI 0' 'KEYCODE_LSHIFT:3,KEYCODE_RSHIFT:4'
# A remap of the keyboard row must not move the inherited trigger.
rm autofire/batsugunsp.cfg
run_game batsugunsp 0 '0 UI 0' "KEYCODE_LSHIFT,$r2" remap
run_game batsugunsp 0 '0 UI 0' "KEYCODE_LSHIFT,$r2" check_remap
echo 'Rotation and autofire checks passed'

#!/bin/bash
# Pass a built app and optionally a ROM directory containing batsugunsp.zip.
set -euo pipefail
contents="$(cd "$1/Contents" && pwd)"
tests="$(cd "$(dirname "$0")" && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
clang -fobjc-arc -Wall -Wextra -Werror -framework Cocoa -framework UniformTypeIdentifiers \
	"$tests/LauncherTests.m" -o "$scratch/test"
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
LUA
run_game() {
	local game="$1" rotation="$2" expected="$3"
	printf '<mameconfig version="10"><system name="%s"><video><target index="0" rotate="%s"/></video></system></mameconfig>\n' \
		"$game" "$rotation" > "cfg/$game.cfg"
	"$contents/MacOS/shmupmame-bin" "$game" -homepath . -inipath ini -rompath "$roms" \
		-ctrlrpath "$contents/Resources/ctrlr" -pluginspath "$contents/Resources/plugins;$contents/Resources/launcher-plugins" \
		-video none -sound none -window -skip_gameinfo -nothrottle \
		-seconds_to_run 2 -autoboot_script probe.lua -autoboot_delay 0 -verbose >log 2>&1 || { cat log; exit 1; }
	grep -Fq "Starting plugin dummy" log || { cat log; exit 1; }
	grep -F "Rotation $expected" log || { cat log; exit 1; }
	if [[ "$rotation" != 0 ]]; then grep -q "rotate=\"$rotation\"" "cfg/$game.cfg"; fi
	if grep -Ei 'lua error|error running|error loading' log; then exit 1; fi
}
r2=JOYCODE_1_SLIDER2_NEG_SWITCH
run_game batsugunsp 270 '6 UI 0'
grep -F "Launcher autofire: KEYCODE_LSHIFT OR $r2" log
test ! -e autofire/batsugunsp.cfg
run_game batsugunsp 90 '5 UI 0'
run_game batsugunsp 0 '0 UI 0'
echo '[]' > autofire/batsugunsp.cfg
echo 'rotate_menus 0' >> ini/macos.ini
run_game batsugunsp 270 '6 UI 5'
if grep -F 'Launcher autofire:' log; then exit 1; fi
grep -Fq '[]' autofire/batsugunsp.cfg
# Left Shift is normally discarded as redundant by the stock saver. It is
# an explicit per-game override when the launcher default is R2.
echo '[{"port":":IN1","type":"P1_BUTTON1","mask":16,"key":"KEYCODE_LSHIFT","on_frames":2,"off_frames":2}]' > autofire/batsugunsp.cfg
for key in "$r2" KEYCODE_LSHIFT "$r2"; do
	printf 'rotate_menus 1\nautofire_key %s # per-launch default\n' "$key" > ini/macos.ini
	run_game batsugunsp 270 '6 UI 0'
	if grep -F 'Launcher autofire:' log; then exit 1; fi
	grep -q 'KEYCODE_LSHIFT' autofire/batsugunsp.cfg
done
if [[ -f "$roms/progearj.zip" ]]; then
	run_game progearj 0 '0 UI 0'
	grep -F "Launcher autofire: $r2" log
fi
echo 'Rotation and autofire checks passed'

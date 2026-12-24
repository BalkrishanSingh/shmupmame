<img src="AppIcon.png" width="96" alt="ShmupMAME">

# ShmupMAME 6.0.1 for macOS (arm64)

Thin native Apple Silicon UI/UX wrapper over upstream **ShmupMAME 6.0.1** (MAME 0.289, Dec 2026). The macOS build uses the 6.0.1 source overlay, including its fix for the Psikyo SH-2 sprite buffer bypass. A macOS helper rotates the menu and supports an optional extra autofire button. The bundled upstream plugins and controller files stay intact.

## Minimal changes from upstream ShmupMAME 6.0.1
- **`macos/`**: native dark-mode AppKit library window (`ShmupMAME.m`), `Info.plist`, `AppIcon.icns`, and `build.sh`.
- **`src/osd/` (`#ifdef SDLMAME_MACOSX` only)**: Retina HiDPI (`SDL_WINDOW_ALLOW_HIGHDPI` + `SDL_GetWindowSizeInPixels()`), pixel-coord mouse scaling (`uses_pixel_coords()`), `SDL_HINT_MOUSE_FOCUS_CLICKTHROUGH`, and in-place macOS Space fullscreen toggling.
- **`ini/ui.ini`**: `menu_pause 1`, compact dark Tab menu (`font_rows 34`, opaque background `ff14171f`, slightly translucent text/hover overlays).
- **`.github/workflows/`**: `build-macos.yml` (ARM64 DMG build + release) and `watch-upstream.yml` (weekly check of `mamedev/mame`, no auto-merge).
- **No Loop 2 stub zips needed**: ShmupMAME launches all 19 Loop 2 hacks directly from their parent ROM archives, and the macOS launcher detects them automatically via `cloneof`/`romof`.

## User data & portable mode
- Default data directory: `~/Library/Application Support/ShmupMAME/`
  - Use **Add ROMs…** or drag ROM archives/folders onto the window; external folders or archives default to linking their folder in `ini/mame.ini` without copying, with an explicit copy option.
  - Optional local previews: add your own PNGs under `snap/<shortname>.png` or `snap/<shortname>/0000.png`.
  - `Favorites` starts empty in the native launcher (since `Loop 2` has its own dedicated tab).
  - To edit `ini/mame.ini` directly (e.g. `glsl_shader_mame0 none`), pick **`Custom (mame.ini)`** in the sidebar.
- **Portable mode:** create an empty `portable.txt` next to `ShmupMAME 6.0.1.app` to store data in that folder instead.
- **CLI mode:** passing arguments runs `shmupmame-bin` directly while preserving bundled resource paths:
  ```sh
  "./ShmupMAME 6.0.1.app/Contents/MacOS/ShmupMAME" ddonpach -window
  ```

## Controls tip on macOS
- ShmupMAME defaults (`ctrlr/shmupmame.cfg`) bind P1 buttons to **`Z / X / C / V / A / S / D`** with **`Left Shift`** free for autofire. Prefer `Z/X/C` over the legacy `LCtrl`/`LAlt`/`Space` aliases on macOS, since `Ctrl+Arrows` and `Ctrl+Space` collide with Mission Control and input-source switching.
- In-game shortcuts: **`Esc`** quit, **`Tab`** menu (pauses game), **`F5`** pause, **`~`** OSD sliders (run-ahead / sprite buffer bypass / shader tuning).
- Launcher shortcuts: **`Return`** play, **`⌘D`** favorite, **`⌘F`** search, **`⌘1–⌘5`** tabs, **`⌘O`** add ROMs, **`⌘R`** refresh, **`⌘.`** stop running game.

## Building & packaging locally
```sh
# Full source build + app bundle + DMG
./macos/build.sh --build --dmg

# Repackage an already-compiled shmupmame-bin (fast)
./macos/build.sh --bin /path/to/shmupmame-bin --sdl-framework /path/to/SDL2.framework --dmg
```

## Launcher defaults

**Left Shift** is the stock Player 1 Button 1 autofire key. The upstream Autofire plugin must be enabled. It chooses the correct input port and keeps its usual two frames on, two frames off. A saved `autofire/<shortname>.cfg` takes priority, including an empty list that disables autofire for one game.

**TATE menus** follow the rotation selected under **Tab → Video Options → Screen → Rotate**. The helper leaves the saved game rotation alone.

For other controllers or a stationary display, open **Open Data Folder → ini → macos.ini**. The launcher copies this file only if missing and reads it on each game launch. Set `rotate_menus 0` to keep menus upright. To add a second autofire button, add a line like `autofire_extra JOYCODE_1_SLIDER2_NEG_SWITCH` using the input token for your controller. This adds a separate entry under **Tab → Plugin Options → Autofire** for games without saved bindings. Remove the line to return to stock behavior. The combined `autofire_key` setting from the 6.0 preview is ignored. These defaults apply to GUI launches only.

## CRT shaders

**Renderer & Shader** groups CRT effects first. **CRT Aperture** and **CRT Easymode** are OpenGL adaptations of EasyMode’s GPL shaders from [libretro/slang-shaders](https://github.com/libretro/slang-shaders/tree/master/crt/shaders). They use the original preset parameters and account for rotation and letterboxing. **CRT Geom** and **CRT Geom Deluxe** use the bundled Metal chains. Your existing selection is preserved.

## Verification

Run `macos/tests/check.sh "build/macos/ShmupMAME 6.0.1.app"` for the same launcher and packaging tests as CI. Set `SHMUP_TEST_UI=1` in a graphical session to exercise the sidebar. Pass a ROM directory as a second argument for isolated headless tests with Batsugun Special and optionally Progear Japan.

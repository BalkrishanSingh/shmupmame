# ShmupMAME 6.0 for macOS (arm64)

Thin native Apple Silicon UI/UX wrapper over upstream **ShmupMAME 6.0** (MAME 0.289, Dec 2026). All core emulation, run-ahead, sprite buffer bypasses, plugins, controller configs, and Loop 2 hacks stay pure upstream ShmupMAME.

## Minimal changes from upstream ShmupMAME 6.0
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
- **Portable mode:** create an empty `portable.txt` next to `ShmupMAME 6.0.app` to store data in that folder instead.
- **CLI mode:** passing arguments runs `shmupmame-bin` directly while preserving bundled resource paths:
  ```sh
  "./ShmupMAME 6.0.app/Contents/MacOS/ShmupMAME" ddonpach -window
  ```

## Controls tip on macOS
- ShmupMAME defaults (`ctrlr/shmupmame.cfg`) bind P1 buttons to **`Z / X / C / V / A / S / D`** with **`Left Shift`** free for 15 Hz autofire. Prefer `Z/X/C` over the legacy `LCtrl`/`LAlt`/`Space` aliases on macOS, since `Ctrl+Arrows` and `Ctrl+Space` collide with Mission Control and input-source switching.
- In-game shortcuts: **`Esc`** quit, **`Tab`** menu (pauses game), **`F5`** pause, **`~`** OSD sliders (run-ahead / sprite buffer bypass / shader tuning).
- Launcher shortcuts: **`Return`** play, **`⌘D`** favorite, **`⌘F`** search, **`⌘1–⌘5`** tabs, **`⌘O`** add ROMs, **`⌘R`** refresh, **`⌘.`** stop running game.

## Building & packaging locally
```sh
# Full source build + app bundle + DMG
./macos/build.sh --build --dmg

# Repackage an already-compiled shmupmame-bin (fast)
./macos/build.sh --bin /path/to/shmupmame-bin --sdl-framework /path/to/SDL2.framework --dmg
```

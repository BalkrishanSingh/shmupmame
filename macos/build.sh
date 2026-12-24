#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${ROOT_DIR}/macos/Info.plist")"
APP_NAME="ShmupMAME ${APP_VERSION}.app"
OUT_DIR="${ROOT_DIR}/build/macos"
MAME_BIN=""
SDL_FRAMEWORK=""
DO_BUILD=0
DO_DMG=0
HOST_ARCH="$(uname -m)"
JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
SDL_VERSION="2.32.10"

usage() {
	cat <<'EOF'
Usage: macos/build.sh [options]

Options:
  --build                   Compile shmupmame-bin from source before bundling
  --bin <path>              Use a prebuilt shmupmame-bin instead of compiling
  --sdl-framework <path>    Path to SDL2.framework (auto-detected if omitted)
  --out <dir>               Output directory (default: build/macos)
  --dmg                     Also build a compressed UDZO .dmg
  --jobs <n>                Parallel make jobs (default: CPU count)
  -h, --help                Show this help
EOF
}

require_value() {
	if [[ $# -lt 2 || -z "$2" ]]; then
		echo "Error: $1 requires a value." >&2
		usage >&2
		exit 1
	fi
}

while [[ $# -gt 0 ]]; do
	case "$1" in
		--build) DO_BUILD=1; shift ;;
		--bin) require_value "$@"; MAME_BIN="$2"; shift 2 ;;
		--sdl-framework) require_value "$@"; SDL_FRAMEWORK="$2"; shift 2 ;;
		--out) require_value "$@"; OUT_DIR="$2"; shift 2 ;;
		--dmg) DO_DMG=1; shift ;;
		--jobs) require_value "$@"; JOBS="$2"; shift 2 ;;
		-h|--help) usage; exit 0 ;;
		*) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
	esac
done

find_sdl_framework() {
	local candidates=(
		"${SDL_FRAMEWORK}"
		"${HOME}/Library/Frameworks/SDL2.framework"
		"/Library/Frameworks/SDL2.framework"
	)
	for c in "${candidates[@]}"; do
		if [[ -n "${c}" && -d "${c}" ]]; then
			echo "${c}"
			return 0
		fi
	done
	return 1
}

if ! SDL_FRAMEWORK="$(find_sdl_framework)"; then
	echo "Error: SDL2.framework not found. Pass --sdl-framework <path> or install SDL2 ${SDL_VERSION} into ~/Library/Frameworks." >&2
	exit 1
fi
SDL_PARENT="$(cd "$(dirname "${SDL_FRAMEWORK}")" && pwd)"

if [[ "${DO_BUILD}" -eq 1 ]]; then
	if [[ "${SDL_PARENT}" == *" "* ]]; then
		echo "Error: SDL_FRAMEWORK_PATH cannot contain spaces (MAME's sdl.lua passes it unquoted): ${SDL_PARENT}" >&2
		exit 1
	fi
	echo "==> Building shmupmame-bin (jobs=${JOBS}, SDL=${SDL_FRAMEWORK})"
	CC_OVERRIDE=""
	CXX_OVERRIDE=""
	if command -v ccache >/dev/null 2>&1; then
		CC_OVERRIDE="ccache clang"
		CXX_OVERRIDE="ccache clang++"
	fi
	MACOSX_DEPLOYMENT_TARGET=13.0 make -C "${ROOT_DIR}" -j"${JOBS}" \
		SUBTARGET=shmupmame \
		SOURCEFILTER=shmupmame.flt \
		OSD=sdl \
		SDL_FRAMEWORK_PATH="${SDL_PARENT}" \
		LDOPTS="-Wl,-rpath,@executable_path/../Frameworks" \
		NOWERROR=1 \
		IGNORE_GIT=1 \
		STRIP_SYMBOLS=1 \
		USE_QTDEBUG=0 \
		${CC_OVERRIDE:+OVERRIDE_CC="${CC_OVERRIDE}"} \
		${CXX_OVERRIDE:+OVERRIDE_CXX="${CXX_OVERRIDE}"}
	MAME_BIN="${ROOT_DIR}/shmupmame"
fi

if [[ -z "${MAME_BIN}" ]]; then
	if [[ -x "${ROOT_DIR}/shmupmame" ]]; then
		MAME_BIN="${ROOT_DIR}/shmupmame"
	else
		echo "Error: No shmupmame binary specified. Pass --build or --bin <path>." >&2
		exit 1
	fi
fi

if [[ ! -x "${MAME_BIN}" ]]; then
	echo "Error: Binary not found or not executable: ${MAME_BIN}" >&2
	exit 1
fi

BIN_ARCH_LIST="$(lipo -archs "${MAME_BIN}" 2>/dev/null || echo "${HOST_ARCH}")"
read -r -a BIN_ARCHES <<< "${BIN_ARCH_LIST}"
ARCH_FLAGS=()
for a in "${BIN_ARCHES[@]}"; do
	ARCH_FLAGS+=(-arch "$a")
done
if [[ "${#BIN_ARCHES[@]}" -gt 1 ]]; then
	BIN_ARCH="universal"
else
	BIN_ARCH="${BIN_ARCHES[0]}"
fi
DMG_NAME="ShmupMAME-${APP_VERSION}-macOS-${BIN_ARCH}.dmg"

echo "==> Packaging ${APP_NAME} (${BIN_ARCH}) into ${OUT_DIR}"
mkdir -p "${OUT_DIR}"
APP_DIR="${OUT_DIR}/${APP_NAME}"
CONTENTS="${APP_DIR}/Contents"
MACOS_DIR="${CONTENTS}/MacOS"
FRAMEWORKS="${CONTENTS}/Frameworks"
RESOURCES="${CONTENTS}/Resources"

rm -rf "${APP_DIR}"
mkdir -p "${MACOS_DIR}" "${FRAMEWORKS}" "${RESOURCES}"

# Compile native AppKit library browser & launcher matching the emulator arch
echo "==> Compiling macos/ShmupMAME.m (${ARCH_FLAGS[*]})"
clang -fobjc-arc -O2 -Wall -Wextra \
	"${ARCH_FLAGS[@]}" \
	-mmacosx-version-min=13.0 \
	-framework Cocoa \
	-framework UniformTypeIdentifiers \
	"${ROOT_DIR}/macos/ShmupMAME.m" \
	-o "${MACOS_DIR}/ShmupMAME"

# Copy emulator binary and SDL2.framework
cp "${MAME_BIN}" "${MACOS_DIR}/shmupmame-bin"
chmod +x "${MACOS_DIR}/ShmupMAME" "${MACOS_DIR}/shmupmame-bin"
ditto "${SDL_FRAMEWORK}" "${FRAMEWORKS}/SDL2.framework"

# Strip any build-machine rpaths so dyld always loads the bundled SDL2.framework first
BUNDLE_RPATH="@executable_path/../Frameworks"
while IFS= read -r rp; do
	if [[ -n "${rp}" && "${rp}" != "${BUNDLE_RPATH}" ]]; then
		install_name_tool -delete_rpath "${rp}" "${MACOS_DIR}/shmupmame-bin" 2>/dev/null || true
	fi
done < <(otool -l "${MACOS_DIR}/shmupmame-bin" | sed -n '/cmd LC_RPATH/{n;n;s/^[[:space:]]*path \(.*\) (offset [0-9]*)$/\1/p;}')

if ! otool -l "${MACOS_DIR}/shmupmame-bin" | sed -n '/cmd LC_RPATH/{n;n;s/^[[:space:]]*path \(.*\) (offset [0-9]*)$/\1/p;}' | grep -Fqx "${BUNDLE_RPATH}"; then
	install_name_tool -add_rpath "${BUNDLE_RPATH}" "${MACOS_DIR}/shmupmame-bin"
fi

# Bundle metadata and icon
cp "${ROOT_DIR}/macos/Info.plist" "${CONTENTS}/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleVersion string ${APP_VERSION}" "${CONTENTS}/Info.plist"
if [[ -f "${ROOT_DIR}/macos/AppIcon.icns" ]]; then
	cp "${ROOT_DIR}/macos/AppIcon.icns" "${RESOURCES}/AppIcon.icns"
fi

# Bundle immutable defaults and assets (user data lives in ~/Library/Application Support/ShmupMAME)
mkdir -p "${RESOURCES}/ini" "${RESOURCES}/ctrlr" "${RESOURCES}/glsl"
cp "${ROOT_DIR}/ini/mame.ini" "${ROOT_DIR}/ini/plugin.ini" "${ROOT_DIR}/ini/ui.ini" "${ROOT_DIR}/macos/macos.ini" "${RESOURCES}/ini/"
cp "${ROOT_DIR}/ctrlr/shmupmame.cfg" "${RESOURCES}/ctrlr/"
cp "${ROOT_DIR}/glsl/"*.vsh "${ROOT_DIR}/glsl/"*.fsh "${RESOURCES}/glsl/"
for shader in "${ROOT_DIR}"/macos/glsl/*_rgb32_dir.fsh; do
	cp "$shader" "${RESOURCES}/glsl/"
	cp "${ROOT_DIR}/macos/glsl/crt.vsh" "${RESOURCES}/glsl/$(basename "$shader" _rgb32_dir.fsh).vsh"
done
cp "${ROOT_DIR}/docs/legal/GPL-2.0" "${RESOURCES}/"
for doc in "${ROOT_DIR}"/readme_shmupmame_*.txt "${ROOT_DIR}/disabling_crt_effect.txt"; do
	[[ -f "${doc}" ]] && cp "${doc}" "${RESOURCES}/"
done

# Bundle plugins
ditto "${ROOT_DIR}/plugins" "${RESOURCES}/plugins"
ditto "${ROOT_DIR}/macos/shmupsettings" "${RESOURCES}/launcher-plugins/shmupsettings"

# Bundle full BGFX directory (validation checks shaders across backends) + CRT/mask artwork PNGs
mkdir -p "${RESOURCES}/artwork/bgfx"
ditto "${ROOT_DIR}/bgfx" "${RESOURCES}/bgfx"
if [[ -d "${ROOT_DIR}/artwork" ]]; then
	cp "${ROOT_DIR}/artwork/"*.png "${RESOURCES}/artwork/" 2>/dev/null || true
fi
if [[ -d "${ROOT_DIR}/artwork/bgfx" ]]; then
	ditto "${ROOT_DIR}/artwork/bgfx" "${RESOURCES}/artwork/bgfx"
fi

# Strip any stray .DS_Store files before signing
find "${APP_DIR}" -name ".DS_Store" -delete

# Ad-hoc sign inside-out and verify
echo "==> Ad-hoc signing ${APP_NAME}"
codesign --force --sign - --timestamp=none "${FRAMEWORKS}/SDL2.framework"
codesign --force --sign - --timestamp=none -i "org.shmupmame.shmupmame6.bin" "${MACOS_DIR}/shmupmame-bin"
codesign --force --sign - --timestamp=none "${MACOS_DIR}/ShmupMAME"
codesign --force --sign - --timestamp=none "${APP_DIR}"
codesign --verify --deep --strict --verbose=2 "${APP_DIR}"

echo "==> Bundle size: $(du -sh "${APP_DIR}" | cut -f1)"

if [[ "${DO_DMG}" -eq 1 ]]; then
	DMG_STAGE="${OUT_DIR}/dmg-stage"
	DMG_PATH="${OUT_DIR}/${DMG_NAME}"
	rm -rf "${DMG_STAGE}" "${DMG_PATH}"
	mkdir -p "${DMG_STAGE}"
	ditto "${APP_DIR}" "${DMG_STAGE}/${APP_NAME}"
	ln -s /Applications "${DMG_STAGE}/Applications"
	echo "==> Creating ${DMG_PATH}"
	# A runner can briefly hold the staging volume open after hdiutil copies it.
	for attempt in 1 2 3; do
		if message="$(LC_ALL=C hdiutil create \
			-volname "ShmupMAME ${APP_VERSION}" \
			-srcfolder "${DMG_STAGE}" \
			-ov -format UDZO -imagekey zlib-level=9 \
			"${DMG_PATH}" 2>&1)"; then
			break
		fi
		echo "$message" >&2
		if [[ "$message" != *"Resource busy"* || "$attempt" -eq 3 ]]; then
			exit 1
		fi
		echo "==> Retrying DMG creation in $((attempt * 5)) seconds"
		sleep "$((attempt * 5))"
	done
	hdiutil verify "${DMG_PATH}" >/dev/null
	rm -rf "${DMG_STAGE}"
	echo "==> DMG ready: ${DMG_PATH} ($(du -sh "${DMG_PATH}" | cut -f1))"
fi

#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
#===============================================================================
# Build the resident WS63 application.
# Use the application's Kconfig and local config, leaving the SDK source intact.
#
#   ./build.sh [command]
#
#   build        check config, then incremental build (default)
#   clean        check config, then clean (-c) build
#   check        only check the project config against Kconfig
#   menuconfig   open menuconfig on the project config
#
# Env: FBB_SDK_DIR (SDK src), FBB_CONFIG, FBB_BUILD_ROOT_PATH.
#===============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
export VIRTUAL_ENV="$ROOT_DIR/.venv"
export PATH="$VIRTUAL_ENV/bin:$PATH"
PROJECT_PYTHON="$VIRTUAL_ENV/bin/python"
if [ ! -x "$PROJECT_PYTHON" ]; then
	echo 'error: missing project .venv; see README.md' >&2
	exit 1
fi
FBB_SDK_DIR="${FBB_SDK_DIR:-$ROOT_DIR/dependencies/sdk/ws63-1.10.108-e5358b13/src}"
PROJECT_DIR="$ROOT_DIR/platforms/ws63/firmware/nearlink"

usage() {
	sed -n '/^#   \.\/build\.sh/,/^# Env:/p' "$0" | sed 's/^# \{0,1\}//'
	exit 1
}

[[ $# -le 1 ]] || usage
if [ ! -x "$FBB_SDK_DIR/build.py" ]; then
	echo "error: SDK not found at $FBB_SDK_DIR (set FBB_SDK_DIR to the SDK src directory)" >&2
	exit 1
fi
FBB_SDK_DIR="$(cd "$FBB_SDK_DIR" && pwd -P)"
export FBB_SDK_DIR

# Read [project] chip / target from fbb-project.toml.
toml_get() {
	sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\"\([^\"]*\)\".*/\1/p" \
		"$PROJECT_DIR/fbb-project.toml" | head -n 1
}
TARGET="$(toml_get target)"
CONFIG="$(realpath -m -- "${FBB_CONFIG:-$PROJECT_DIR/${TARGET//-/_}.config}")"

export PYTHONDONTWRITEBYTECODE=1
export FBB_PROJECT_DIR="$PROJECT_DIR"
FBB_BUILD_ROOT_PATH="$(realpath -m -- "${FBB_BUILD_ROOT_PATH:-$ROOT_DIR/build/ws63/nearlink}")"
export FBB_BUILD_ROOT_PATH
export FBB_PROJECT_TARGET="$TARGET"
export FBB_KCONFIG_CONFIG="$CONFIG"
export FBB_COMPONENTS_KCONFIG="$PROJECT_DIR"

echo "project: $PROJECT_DIR ($TARGET)"

if [ ! -f "$CONFIG" ]; then
	echo "error: project config missing: $CONFIG" >&2
	exit 1
fi

# Report CONFIG_ lines that Kconfig drops: unknown names (typos) and values
# that do not survive dependency/choice/range rules. Any mismatch fails the check.
check_config() {
	(
		cd "$FBB_SDK_DIR" && "$PROJECT_PYTHON" - "$CONFIG" <<'EOF'
import re, sys
from kconfiglib import Kconfig, BOOL, TRISTATE, expr_str, expr_value

path = sys.argv[1]
kconf = Kconfig("config.in", warn=False)
kconf.load_config(path)

problems = 0
for lineno, line in enumerate(open(path, encoding="utf-8"), 1):
    m = re.match(r"CONFIG_([A-Za-z0-9_]+)=(.*)$", line.strip())
    if not m:
        continue
    name, want = m.group(1), m.group(2)
    sym = kconf.syms.get(name)
    if sym is None or not sym.nodes:
        print(f"  line {lineno}: CONFIG_{name} is not defined in any Kconfig (typo?)")
        problems += 1
        continue
    if sym.orig_type not in (BOOL, TRISTATE) and want.startswith('"'):
        want = want[1:-1]
    got = sym.str_value
    if got != want:
        if expr_value(sym.direct_dep):
            why = "invalid value, out of range, or another choice member wins"
        else:
            why = "unmet dependency: " + expr_str(sym.direct_dep)
        print(f"  line {lineno}: CONFIG_{name}={m.group(2)} becomes '{got or 'n'}'  ({why})")
        problems += 1

if problems:
    print(f"config check: {problems} line(s) will not take effect as written")
    sys.exit(1)
else:
    print("config check: OK")
EOF
	)
}

# The upstream build writes intermediary libraries and efuse.csv below the SDK.
# Use a private reflink/copy so the source SDK stays intact and builds cannot
# interfere with one another. Refresh it each time to include SDK edits.
prepare_sdk_copy() {
	local stage old
	local work_root="${FBB_SDK_WORK_ROOT:-$ROOT_DIR/build/ws63}"
	mkdir -p "$work_root" "$FBB_BUILD_ROOT_PATH"
	work_root="$(cd "$work_root" && pwd -P)"
	exec 9>"$work_root/.sdk.lock"
	flock -x 9
	stage="$(mktemp -d "$work_root/.sdk-stage.XXXXXXXX")"
	cp -a --reflink=auto "$FBB_SDK_DIR/." "$stage/"
	# Carry the existing SWD pin setup into the disposable SDK copy only.
	# Reject a different SDK implementation rather than overwriting it.
	"$PROJECT_PYTHON" - "$stage/bootloader/flashboot_ws63/startup/main.c" \
		"$PROJECT_DIR/flashboot/main.c" <<'PYCODE'
from pathlib import Path
import sys
base, overlay = map(Path, sys.argv[1:])
patch = (b'\n    /* Enable SWD: GPIO_13 = SWDIO, GPIO_14 = SWCLK. */\n'
         b'    uapi_pin_init();\n    uapi_pin_set_mode(GPIO_13, PIN_MODE_4);\n'
         b'    uapi_pin_set_mode(GPIO_14, PIN_MODE_4);\n')
data = overlay.read_bytes()
if data.count(patch) != 1 or data.replace(patch, b'', 1) != base.read_bytes():
    raise SystemExit('flashboot overlay does not match this SDK; refusing to overwrite it')
base.write_bytes(data)
PYCODE
	old="$work_root/sdk-shared"
	if [ -e "$old" ]; then rm -rf -- "$old"; fi
	mv -- "$stage" "$old"
	FBB_SDK_DIR="$old"
}

cmd="${1:-build}"
case "$cmd" in
check|build|clean)
	check_config
	if [[ "$cmd" == check ]]; then
		exit 0
	fi
	args=("$TARGET")
	if [[ "$cmd" == clean ]]; then
		args=(-c "$TARGET")
	fi
	prepare_sdk_copy
	(cd "$FBB_SDK_DIR" && "$PROJECT_PYTHON" ./build.py "${args[@]}")
	# Package with the same validated SDK copy that produced the binaries.
	"$PROJECT_PYTHON" "$SCRIPT_DIR/package-app.py" \
		"$FBB_BUILD_ROOT_PATH" "$FBB_BUILD_ROOT_PATH/package"
	;;
menuconfig)
	prepare_sdk_copy
	cd "$FBB_SDK_DIR"
	"$PROJECT_PYTHON" ./build.py "$TARGET" menuconfig
	;;
*)
	usage
	;;
esac

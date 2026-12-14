#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# The working directory must be mounted at the same path inside the container.
set -euo pipefail
runtime=${SLE_CONTAINER_RUNTIME:-podman}
container=${SLE_VIVADO_CONTAINER:-vivado}
bin=${SLE_VIVADO_BIN:-/opt/Xilinx/2025.2/Vivado/bin}
tool=${1:-}
case $tool in
xvlog | xelab | xsim) shift ;;
*) echo 'usage: vivado_sim.sh {xvlog|xelab|xsim} [args...]' >&2; exit 2 ;;
esac
if [[ $("$runtime" inspect --format '{{.State.Running}}' "$container") != true ]]; then
    "$runtime" start "$container"
fi
invoke() {
    "$runtime" exec --user="$(id -un)" --workdir="$PWD" "$container" "$bin/$tool" "$@"
}
if [[ $tool == xsim ]]; then
    # XSim can report a fatal assertion while returning zero.
    invoke "$@" 2>&1 | awk '{ print } /^[[:space:]]*(Fatal:|ERROR:)/ { failed=1 } END { exit failed+0 }'
else
    invoke "$@"
fi

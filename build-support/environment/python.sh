#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# Run host-side project Python from the repository virtual environment.
set -eu
project_root=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
VIRTUAL_ENV="$project_root/.venv"
export VIRTUAL_ENV
PATH="$VIRTUAL_ENV/bin:$PATH"
export PATH
if [ ! -x "$VIRTUAL_ENV/bin/python" ]; then
	echo 'Missing project .venv; see README.md.' >&2
	exit 1
fi
exec "$VIRTUAL_ENV/bin/python" "$@"

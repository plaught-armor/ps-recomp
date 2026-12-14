#!/bin/bash
# tools/gate/gate.sh BASE BRANCH [GAMES...] [options]: build two git refs and gate BRANCH
# against BASE in one run. See tools/gate/gate.py --help for the phases and options.
command -v python3 > /dev/null || { echo "gate.sh: needs python3" >&2; exit 2; }
exec python3 -I "$(dirname "$(readlink -f "$0")")/gate.py" "$@"

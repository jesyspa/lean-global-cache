#!/usr/bin/env bash
# Entry point of the benchmark harness; see README.md in this directory.
exec python3 -I "$(dirname "${BASH_SOURCE[0]}")/bench.py" "$@"

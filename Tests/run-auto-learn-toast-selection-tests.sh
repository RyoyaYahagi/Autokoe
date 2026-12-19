#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
python3 "$ROOT/Tests/run-auto-learn-toast-selection-tests.py" "$@"

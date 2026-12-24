#!/usr/bin/env bash
# Offline tests (no game files, no network).
set -euo pipefail
cd "$(dirname "$0")/.."
python3 -m unittest discover -s tests -v
bash -n ci/*.sh ios/*.sh ios/dev/*.sh

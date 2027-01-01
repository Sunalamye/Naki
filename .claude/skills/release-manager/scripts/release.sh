#!/bin/bash
set -euo pipefail
umask 077
cd "$(dirname "$0")/../../../.."
export PYTHONDONTWRITEBYTECODE=1
exec python3.13 -B scripts/release.py "$@"

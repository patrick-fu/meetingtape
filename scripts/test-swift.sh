#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

echo "Running Swift tests serially to avoid shared audio and timing resource contention."
exec swift test --no-parallel "$@"

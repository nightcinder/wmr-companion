#!/usr/bin/env bash
# Reads the exit codes mobsf_jadx.sh recorded, one per line, and fails unless
# every decompile finished: 0, or 3 (some methods not decompiled).
set -euo pipefail
codes="$(cat)"
echo "JADX exit codes: ${codes//$'\n'/ }"
if [ -z "$codes" ] || grep -qvxE '0|3' <<<"$codes"; then
  echo "::error::JADX did not finish a decompile; the findings are incomplete."
  exit 1
fi

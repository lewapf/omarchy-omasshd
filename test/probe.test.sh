#!/usr/bin/env bash
# Smoke and config-parsing tests for probe.sh (no Python, no root).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROBE="$SCRIPT_DIR/../probe.sh"
DISCONNECT="$SCRIPT_DIR/../disconnect.sh"

# 1. Bash syntax check
bash -n "$PROBE"
bash -n "$DISCONNECT"

# 2. Live run emits META header and valid TSV columns
out="$("$PROBE")"
IFS= read -r first_line <<< "$out"
if [[ ! "$first_line" =~ ^META$'\t'[01]$'\t'[0-9,]+$ ]]; then
  echo "FAIL: unexpected META line: $first_line" >&2
  exit 1
fi

# 3. Custom sshd_config Port and ListenAddress parsing
tmp_cfg="$(mktemp)"
trap 'rm -f "$tmp_cfg"' EXIT
cat > "$tmp_cfg" <<'EOF'
# Commented Port 9999
Port 2222
ListenAddress 0.0.0.0:2200
ListenAddress [::]:2201
Port 2222
EOF

custom_out="$(OMASSHD_SSHD_CONFIG_FILES="$tmp_cfg" "$PROBE")"
IFS= read -r custom_meta <<< "$custom_out"
ports_field="$(printf '%s\n' "$custom_meta" | cut -f3)"
if [[ "$ports_field" != "2222,2200,2201" ]]; then
  echo "FAIL: expected ports 2222,2200,2201, got: $ports_field" >&2
  exit 1
fi

echo "probe.test.sh passed"

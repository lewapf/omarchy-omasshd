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

# 4. Every SESSION record carries 11 columns and output is bounded
session_lines="$(printf '%s\n' "$out" | grep -c '^SESSION' || true)"
if (( session_lines > 64 )); then
  echo "FAIL: probe emitted $session_lines sessions (max 64)" >&2
  exit 1
fi
while IFS= read -r rec; do
  [[ "$rec" == SESSION* ]] || continue
  cols="$(awk -F'\t' '{print NF}' <<< "$rec")"
  if [[ "$cols" != "11" ]]; then
    echo "FAIL: SESSION record has $cols columns: $rec" >&2
    exit 1
  fi
done <<< "$out"

# 5. disconnect.sh never signals a process that is not the confirmed session's
#    worker, even when name and UID match (stale/reused PID).
fake_dir="$(mktemp -d)"
trap 'rm -f "$tmp_cfg"; rm -rf "$fake_dir"; [[ -n "${fake_pid:-}" ]] && kill "$fake_pid" 2>/dev/null || true' EXIT
cp "$(command -v sleep)" "$fake_dir/sshd-session"
"$fake_dir/sshd-session" 30 &
fake_pid=$!
sleep 0.1
fake_ino="$(getino "$fake_pid" 2>/dev/null || echo 1)"

# Wrong pidfs inode (simulated PID reuse) -> untouched.
bash "$DISCONNECT" "tcp-none" "$fake_pid" "$(( fake_ino + 1 ))" || true
# Right inode, but not inside session-<id>.scope -> untouched.
bash "$DISCONNECT" "tcp-none" "$fake_pid" "$fake_ino" || true
bash "$DISCONNECT" "999999" "$fake_pid" "$fake_ino" 2>/dev/null || true
if ! kill -0 "$fake_pid" 2>/dev/null; then
  echo "FAIL: disconnect.sh signalled a process outside the confirmed session" >&2
  exit 1
fi

# 6. util-linux kill refuses PID:inode once the inode no longer matches,
#    which is what makes the final signal race-free.
if type -P getino >/dev/null && "$(type -P kill)" --version 2>/dev/null | grep -q pidfdino; then
  if "$(type -P kill)" -s 0 -- "$fake_pid:$(( fake_ino + 1 ))" 2>/dev/null; then
    echo "FAIL: kill accepted a mismatched PID:inode" >&2
    exit 1
  fi
fi

echo "probe.test.sh passed"

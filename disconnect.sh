#!/usr/bin/env bash
# Omasshd — terminate a single incoming SSH session safely.
# Usage: disconnect.sh <session_id> [worker_pid]
#
# Prefers sending SIGTERM to the current user's own sshd-session worker PID
# (verified via /proc/<pid>/comm and UID ownership, no root required).
# Falls back to `loginctl terminate-session` if needed (e.g. another user).

set -u

session_id="${1:-}"
worker_pid="${2:-0}"
my_uid="$(id -u)"

# 1. Try user-owned sshd worker PID directly (zero root, instant disconnect).
if [[ "$worker_pid" =~ ^[0-9]+$ ]] && (( worker_pid > 1 )); then
  proc_dir="/proc/$worker_pid"
  if [[ -r "$proc_dir/comm" && -r "$proc_dir/status" ]]; then
    read -r proc_comm < "$proc_dir/comm"
    proc_uid=""
    while IFS=$'\t' read -r k v; do
      if [[ "$k" == "Uid:" ]]; then
        read -r proc_uid _ <<< "$v"
        break
      fi
    done < "$proc_dir/status"

    if [[ "$proc_uid" == "$my_uid" ]] && [[ "$proc_comm" == "sshd-session" || "$proc_comm" == "sshd" ]]; then
      if kill -TERM "$worker_pid" 2>/dev/null; then
        # Wait briefly for clean exit, escalate to SIGKILL only if still same process.
        for _ in 1 2 3 4 5; do
          [[ -d "$proc_dir" ]] || exit 0
          sleep 0.15
        done
        if [[ -r "$proc_dir/comm" ]]; then
          read -r still_comm < "$proc_dir/comm"
          if [[ "$still_comm" == "sshd-session" || "$still_comm" == "sshd" ]]; then
            kill -KILL "$worker_pid" 2>/dev/null || true
          fi
        fi
        exit 0
      fi
    fi
  fi
fi

# 2. Fallback: systemd-logind session termination (only for valid logind session IDs).
if [[ "$session_id" =~ ^[A-Za-z0-9._-]+$ ]] && [[ "$session_id" != tcp-* ]]; then
  exec loginctl terminate-session "$session_id"
fi

exit 1

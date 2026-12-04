#!/usr/bin/env bash
# Omasshd — terminate a single incoming SSH session safely.
# Usage: disconnect.sh <session_id> [worker_pid] [worker_starttime]
#
# Prefers sending SIGTERM to the current user's own sshd-session worker PID
# (no root required). The PID is only signalled while it still provably
# belongs to the confirmed session: same UID, sshd process name, the exact
# kernel start time recorded by the probe (guards against PID reuse), and
# membership in that logind session's cgroup scope. Identity is re-checked
# immediately before every signal, including the SIGKILL escalation.
# Falls back to `loginctl terminate-session <id>`, which is session-scoped.

set -u

session_id="${1:-}"
worker_pid="${2:-0}"
worker_start="${3:-}"
my_uid="$(id -u)"

valid_session_id() {
  [[ "$session_id" =~ ^[A-Za-z0-9._-]+$ ]] && [[ "$session_id" != tcp-* ]]
}

# Kernel start time (clock ticks since boot, field 22 of /proc/<pid>/stat).
proc_starttime() {
  local stat rest
  local -a fields
  read -r stat < "/proc/$1/stat" 2>/dev/null || return 1
  rest="${stat##*) }"
  read -ra fields <<< "$rest"
  [[ "${fields[19]:-}" =~ ^[0-9]+$ ]] || return 1
  printf '%s' "${fields[19]}"
}

# True only if <pid> is still the exact worker of the confirmed session.
worker_matches_session() {
  local pid="$1" proc_dir="/proc/$1" comm uid="" k v line start in_scope=0
  [[ -r "$proc_dir/comm" && -r "$proc_dir/status" && -r "$proc_dir/cgroup" ]] || return 1

  read -r comm < "$proc_dir/comm" || return 1
  [[ "$comm" == "sshd-session" || "$comm" == "sshd" ]] || return 1

  while IFS=$'\t' read -r k v; do
    if [[ "$k" == "Uid:" ]]; then
      read -r uid _ <<< "$v"
      break
    fi
  done < "$proc_dir/status"
  [[ "$uid" == "$my_uid" ]] || return 1

  start="$(proc_starttime "$pid")" || return 1
  [[ "$start" == "$worker_start" ]] || return 1

  while IFS= read -r line; do
    if [[ "$line" == */session-"$session_id".scope || "$line" == */session-"$session_id".scope/* ]]; then
      in_scope=1
      break
    fi
  done < "$proc_dir/cgroup"
  (( in_scope == 1 ))
}

# 1. Signal the verified, session-bound worker PID directly.
if valid_session_id \
  && [[ "$worker_pid" =~ ^[0-9]+$ ]] && (( worker_pid > 1 )) \
  && [[ "$worker_start" =~ ^[0-9]+$ ]] \
  && worker_matches_session "$worker_pid"; then
  if kill -TERM "$worker_pid" 2>/dev/null; then
    for _ in 1 2 3 4 5; do
      worker_matches_session "$worker_pid" || exit 0
      sleep 0.15
    done
    # Escalate only if the very same session worker is still alive.
    if worker_matches_session "$worker_pid"; then
      kill -KILL "$worker_pid" 2>/dev/null || true
    fi
    exit 0
  fi
fi

# 2. Fallback: systemd-logind termination of exactly this session.
if valid_session_id; then
  exec loginctl terminate-session "$session_id"
fi

exit 1

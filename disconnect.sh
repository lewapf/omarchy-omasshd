#!/usr/bin/env bash
# Omasshd — terminate a single incoming SSH session safely.
# Usage: disconnect.sh <session_id> [worker_pid] [worker_pidfs_inode]
#
# Prefers signalling the current user's own sshd-session worker (no root).
# The worker is addressed as PID:pidfs-inode and signalled with util-linux
# kill(1), which opens a pidfd, checks the inode and sends the signal
# through that pidfd (pidfd_send_signal). A pidfs inode is never reused, so
# if the worker exits and its PID is recycled between the checks and the
# signal, the kernel refuses to deliver it: no numeric PID is ever signalled.
#
# Before each signal the helper also confirms that this exact process is
# still the confirmed session's worker: same UID, sshd process name, and
# membership in that logind session's session-<id>.scope cgroup.
#
# If race-free signalling is unavailable (util-linux < 2.41 or kernel < 6.9)
# or any check fails, it falls back to `loginctl terminate-session <id>`,
# which is scoped to the selected session.

set -u

session_id="${1:-}"
worker_pid="${2:-0}"
worker_ino="${3:-}"
my_uid="$(id -u)"

valid_session_id() {
  [[ "$session_id" =~ ^[A-Za-z0-9._-]+$ ]] && [[ "$session_id" != tcp-* ]]
}

# util-linux kill (not the bash builtin) and getino are required for
# PID:inode addressing.
ul_kill="$(type -P kill || true)"
ul_getino="$(type -P getino || true)"

race_free_available() {
  [[ -n "$ul_kill" && -n "$ul_getino" ]] || return 1
  "$ul_kill" --version 2>/dev/null | grep -q 'pidfdino' || return 1
}

current_ino() {
  "$ul_getino" "$worker_pid" 2>/dev/null
}

# True only if PID still refers to the exact process recorded by the probe
# and that process is still the confirmed session's worker.
worker_matches_session() {
  local proc_dir="/proc/$worker_pid" comm uid="" k v line in_scope=0

  [[ "$(current_ino)" == "$worker_ino" ]] || return 1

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

  while IFS= read -r line; do
    if [[ "$line" == */session-"$session_id".scope || "$line" == */session-"$session_id".scope/* ]]; then
      in_scope=1
      break
    fi
  done < "$proc_dir/cgroup"
  (( in_scope == 1 )) || return 1

  # Same process throughout the reads above (a live PID cannot be reused).
  [[ "$(current_ino)" == "$worker_ino" ]]
}

# Delivered via pidfd; the kernel rejects it if PID no longer has this inode.
signal_worker() {
  "$ul_kill" -s "$1" -- "$worker_pid:$worker_ino" 2>/dev/null
}

worker_alive() {
  signal_worker 0
}

# 1. Race-free signal to the verified, session-bound worker.
if valid_session_id \
  && [[ "$worker_pid" =~ ^[0-9]+$ ]] && (( worker_pid > 1 )) \
  && [[ "$worker_ino" =~ ^[0-9]+$ ]] && [[ "$worker_ino" != 0 ]] \
  && race_free_available \
  && worker_matches_session; then
  if signal_worker TERM; then
    for _ in 1 2 3 4 5; do
      worker_alive || exit 0
      sleep 0.15
    done
    # Escalate only to the same process, still inside the same session.
    if worker_matches_session; then
      signal_worker KILL || true
    fi
    exit 0
  fi
fi

# 2. Fallback: systemd-logind termination of exactly this session.
if valid_session_id; then
  exec loginctl terminate-session "$session_id"
fi

exit 1

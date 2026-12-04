#!/usr/bin/env bash
# Omasshd — probe active incoming SSH sessions in pure Bash (no Python, no root).
# Emits tab-separated records:
#   META    <sshdRunning:0|1>  <ports_csv>
#   SESSION <id> <user> <peer> <kind> <ageSec> <source> <connections> <localPort> <workerPid> <workerStart>
#
# Collection is bounded before anything is buffered or emitted, so a large
# process or socket table cannot make background refreshes expensive.

set -u

MAX_SESSIONS=64        # total SESSION records emitted (matches Model.MAX_SESSIONS)
MAX_PROC_LINES=512     # sshd / sftp-server processes inspected
MAX_SOCKET_LINES=1024  # established sockets inspected
MAX_TCP_PEERS=64       # distinct peers tracked from sockets
MAX_LOGIND_LINES=256   # logind sessions inspected

add_port_unique() {
  local p="$1"
  [[ "$p" =~ ^[0-9]+$ ]] || return 0
  (( p >= 1 && p <= 65535 )) || return 0
  local existing
  for existing in "${discovered_ports[@]}"; do
    [[ "$existing" == "$p" ]] && return 0
  done
  discovered_ports+=("$p")
}

discover_ssh_ports() {
  discovered_ports=()
  local config_list=()
  if [[ -n "${OMASSHD_SSHD_CONFIG_FILES:-}" ]]; then
    IFS=: read -ra config_list <<< "$OMASSHD_SSHD_CONFIG_FILES"
  else
    config_list=(/etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf)
  fi

  local f line
  for f in "${config_list[@]}"; do
    [[ -r "$f" ]] || continue
    while IFS= read -r line; do
      line="${line%%#*}"
      if [[ "$line" =~ ^[[:space:]]*[Pp][Oo][Rr][Tt][[:space:]]+([0-9]+)[[:space:]]*$ ]]; then
        add_port_unique "${BASH_REMATCH[1]}"
      elif [[ "$line" =~ ^[[:space:]]*[Ll][Ii][Ss][Tt][Ee][Nn][Aa][Dd][Dd][Rr][Ee][Ss][Ss][[:space:]]+(\[[^]]+\]|[^[:space:]:]+):([0-9]+)[[:space:]]*$ ]]; then
        add_port_unique "${BASH_REMATCH[2]}"
      fi
    done < "$f"
  done

  if (( ${#discovered_ports[@]} == 0 )); then
    discovered_ports=(22)
  fi
  local IFS=,
  printf '%s' "${discovered_ports[*]}"
}

detect_sshd_running() {
  if pgrep -x sshd >/dev/null 2>&1; then
    printf '1'
    return
  fi
  # Also detect socket-activated sshd listening on configured SSH port(s).
  local line local_ep local_port
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    read -r _ _ _ local_ep _ <<< "$line"
    [[ -n "$local_ep" ]] || continue
    local_port="${local_ep##*:}"
    if [[ "$local_port" =~ ^[0-9]+$ && -n "${port_lookup[$local_port]:-}" ]]; then
      printf '1'
      return
    fi
  done < <(ss -tnlH 2>/dev/null | head -n "$MAX_SOCKET_LINES" || true)
  printf '0'
}

strip_ipv6_mapped() {
  local ip="$1"
  ip="${ip#\[}"
  ip="${ip%\]}"
  ip="${ip%%\%*}"
  ip="${ip#::ffff:}"
  printf '%s' "$ip"
}

sanitize_field() {
  local s="${1//$'\t'/ }"
  s="${s//$'\r'/ }"
  s="${s//$'\n'/ }"
  printf '%s' "${s:0:96}"
}

# Kernel start time (clock ticks since boot, field 22 of /proc/<pid>/stat).
# Lets disconnect.sh detect PID reuse before signalling.
proc_starttime() {
  local stat rest
  local -a fields
  read -r stat < "/proc/$1/stat" 2>/dev/null || return 1
  rest="${stat##*) }"
  read -ra fields <<< "$rest"
  [[ "${fields[19]:-}" =~ ^[0-9]+$ ]] || return 1
  printf '%s' "${fields[19]}"
}

ports_csv="$(discover_ssh_ports)"

declare -A port_lookup=()
IFS=, read -ra port_arr <<< "$ports_csv"
for p in "${port_arr[@]}"; do
  port_lookup["$p"]=1
done

sshd_running="$(detect_sshd_running)"

# Monotonic seconds since boot for zero-fork session duration math.
uptime_sec=0
if [[ -r /proc/uptime ]]; then
  read -r up_raw _ < /proc/uptime
  uptime_sec="${up_raw%%.*}"
  [[ "$uptime_sec" =~ ^[0-9]+$ ]] || uptime_sec=0
fi

# Inspect only sshd / sftp-server processes (avoids scanning every system PID).
my_uid="$(id -u)"
declare -A proc_etimes=()
declare -A proc_ppid=()
declare -A proc_kind=()
declare -A proc_worker_pid=()
declare -A sftp_parent=()

while IFS= read -r line; do
  [[ -n "$line" ]] || continue
  read -r pid ppid uid etimes comm args <<< "$line"
  [[ "$pid" =~ ^[0-9]+$ ]] || continue
  proc_etimes["$pid"]="$etimes"
  proc_ppid["$pid"]="$ppid"
  if [[ "$comm" == "sftp-server" || "$args" == *sftp-server* ]]; then
    sftp_parent["$ppid"]=1
  else
    if [[ "$uid" == "$my_uid" ]] && [[ "$comm" == "sshd-session" || "$comm" == "sshd" ]]; then
      proc_worker_pid["$ppid"]="$pid"
    fi
    if [[ "$args" =~ @([^[:space:]]+) ]]; then
      proc_kind["$ppid"]="${BASH_REMATCH[1]}"
    fi
  fi
done < <(ps -C sshd,sshd-session,sftp-server -o pid=,ppid=,uid=,etimes=,comm=,args= 2>/dev/null | head -n "$MAX_PROC_LINES" || true)

# Propagate sftp-server detection up to the session leader PID.
for child_pid in "${!sftp_parent[@]}"; do
  leader_pid="${proc_ppid[$child_pid]:-}"
  if [[ -n "$leader_pid" ]]; then
    proc_kind["$leader_pid"]="sftp"
  fi
  proc_kind["$child_pid"]="sftp"
done

# Collect established TCP connections targeting our sshd port(s).
declare -A tcp_count_by_peer=()
declare -A tcp_port_by_peer=()
declare -A tcp_peerport_by_peer=()

while IFS= read -r line; do
  [[ -n "$line" ]] || continue
  read -r _ _ local_ep peer_ep _ <<< "$line"
  [[ -n "$local_ep" && -n "$peer_ep" ]] || continue

  local_port="${local_ep##*:}"
  [[ "$local_port" =~ ^[0-9]+$ ]] || continue
  [[ -n "${port_lookup[$local_port]:-}" ]] || continue

  peer_port="${peer_ep##*:}"
  peer_host="${peer_ep%:*}"
  peer_ip="$(strip_ipv6_mapped "$peer_host")"
  [[ -n "$peer_ip" ]] || continue
  if [[ -z "${tcp_count_by_peer[$peer_ip]:-}" ]] && (( ${#tcp_count_by_peer[@]} >= MAX_TCP_PEERS )); then
    continue
  fi

  tcp_count_by_peer["$peer_ip"]=$(( ${tcp_count_by_peer[$peer_ip]:-0} + 1 ))
  tcp_port_by_peer["$peer_ip"]="$local_port"
  if [[ -z "${tcp_peerport_by_peer[$peer_ip]:-}" ]]; then
    tcp_peerport_by_peer["$peer_ip"]="$peer_port"
  fi
done < <(ss -tnH state established 2>/dev/null | head -n "$MAX_SOCKET_LINES" || true)

printf 'META\t%s\t%s\n' "$sshd_running" "$ports_csv"

# Read active/online remote sshd (and Tailscale SSH) sessions from systemd-logind.
# Skip local seated sessions (seat != "-") and user-manager sessions to avoid
# unnecessary loginctl show-session forks when idle.
emitted=0
while IFS= read -r line; do
  (( emitted < MAX_SESSIONS )) || break
  [[ -n "$line" ]] || continue
  read -r sid _ _ seat _ class _ <<< "$line"
  [[ "$sid" =~ ^[A-Za-z0-9._-]+$ ]] || continue
  [[ "$seat" == "-" ]] || continue
  [[ "$class" != "manager" && "$class" != "manager-early" ]] || continue

  s_id="$sid"
  s_user=""
  s_remote=""
  s_peer=""
  s_service=""
  s_state=""
  s_type=""
  s_tty=""
  s_leader=0
  s_ts_mono=0

  while IFS='=' read -r k v; do
    case "$k" in
      Id) s_id="$v" ;;
      Name) s_user="$v" ;;
      Remote) s_remote="$v" ;;
      RemoteHost) s_peer="$v" ;;
      Service) s_service="$v" ;;
      State) s_state="$v" ;;
      Type) s_type="$v" ;;
      TTY) s_tty="$v" ;;
      Leader) [[ "$v" =~ ^[0-9]+$ ]] && s_leader="$v" ;;
      TimestampMonotonic) [[ "$v" =~ ^[0-9]+$ ]] && s_ts_mono="$v" ;;
    esac
  done < <(loginctl show-session "$sid" \
    -p Id -p Name -p Remote -p RemoteHost -p Service -p State \
    -p Type -p TTY -p Leader -p TimestampMonotonic 2>/dev/null || true)

  [[ "${s_remote,,}" == "yes" ]] || continue
  [[ "${s_service,,}" == sshd* || "${s_service,,}" == tailscale* ]] || continue
  [[ "${s_state,,}" == "active" || "${s_state,,}" == "online" ]] || continue

  s_peer="$(strip_ipv6_mapped "$s_peer")"
  [[ -n "$s_peer" ]] || continue

  age_sec=0
  if (( s_ts_mono > 0 && uptime_sec > 0 )); then
    start_sec=$(( s_ts_mono / 1000000 ))
    if (( uptime_sec >= start_sec )); then
      age_sec=$(( uptime_sec - start_sec ))
    fi
  fi
  if (( age_sec <= 0 )) && [[ -n "${proc_etimes[$s_leader]:-}" ]]; then
    age_sec="${proc_etimes[$s_leader]}"
  fi

  kind="$s_tty"
  [[ -z "$kind" ]] && kind="${proc_kind[$s_leader]:-}"
  if [[ "${s_service,,}" == tailscale* && -z "$kind" ]]; then
    kind="tailscale"
  fi
  [[ -z "$kind" ]] && kind="$s_type"

  local_port=0
  if (( ${tcp_count_by_peer[$s_peer]:-0} > 0 )); then
    tcp_count_by_peer["$s_peer"]=$(( tcp_count_by_peer[$s_peer] - 1 ))
    local_port="${tcp_port_by_peer[$s_peer]:-0}"
  fi

  worker_pid="${proc_worker_pid[$s_leader]:-0}"
  worker_start=0
  if (( worker_pid > 1 )); then
    worker_start="$(proc_starttime "$worker_pid")" || { worker_pid=0; worker_start=0; }
  fi

  printf 'SESSION\t%s\t%s\t%s\t%s\t%s\tlogind\t1\t%s\t%s\t%s\n' \
    "$(sanitize_field "$s_id")" \
    "$(sanitize_field "$s_user")" \
    "$(sanitize_field "$s_peer")" \
    "$(sanitize_field "$kind")" \
    "$age_sec" \
    "$local_port" \
    "$worker_pid" \
    "$worker_start"
  emitted=$(( emitted + 1 ))
done < <(loginctl list-sessions --no-legend 2>/dev/null | head -n "$MAX_LOGIND_LINES" || true)

# Any leftover established SSH sockets (e.g. `ssh -N` port forwards without PAM).
for peer_ip in "${!tcp_count_by_peer[@]}"; do
  (( emitted < MAX_SESSIONS )) || break
  rem="${tcp_count_by_peer[$peer_ip]}"
  (( rem > 0 )) || continue
  lport="${tcp_port_by_peer[$peer_ip]:-22}"
  pport="${tcp_peerport_by_peer[$peer_ip]:-0}"
  printf 'SESSION\t%s\t\t%s\ttunnel\t0\tsocket\t%s\t%s\t0\t0\n' \
    "$(sanitize_field "tcp-${peer_ip}-${pport}")" \
    "$(sanitize_field "$peer_ip")" \
    "$rem" \
    "$lport"
  emitted=$(( emitted + 1 ))
done

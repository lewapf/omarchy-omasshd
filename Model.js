.pragma library

var MAX_SESSIONS = 64
var MAX_TEXT_LEN = 96

// Neutralize markup-shaped characters before handing dynamic text to
// Omarchy-owned sinks whose Text format cannot be pinned to PlainText
// (for example WidgetButton.tooltipText or desktop notifications).
function safePlainText(value, limit) {
  var maxLen = (typeof limit === "number" && limit > 0) ? limit : MAX_TEXT_LEN
  var text = String(value === null || value === undefined ? "" : value)
  text = text.replace(/[\r\n\t]+/g, " ").replace(/[\x00-\x1f\x7f]/g, "")
  text = text.replace(/[<>]/g, "")
  text = text.replace(/&/g, "and")
  text = text.replace(/^\s+|\s+$/g, "")
  if (text.length > maxLen) text = text.slice(0, maxLen)
  return text
}

// Parse TSV output emitted by probe.sh:
//   META\t<sshdRunning:0|1>\t<ports_csv>
//   SESSION\t<id>\t<user>\t<peer>\t<kind>\t<ageSec>\t<source>\t<connections>\t<localPort>\t<workerPid>\t<workerPidfsInode>
function parseProbeOutput(raw) {
  var sshdRunning = false
  var ports = []
  var sessions = []

  if (!raw || typeof raw !== "string") {
    return { sshdRunning: false, ports: [22], count: 0, sessions: [] }
  }

  var lines = raw.split(/\r?\n/)
  for (var i = 0; i < lines.length; i++) {
    var line = lines[i]
    if (!line) continue
    var cols = line.split("\t")
    var tag = cols[0]

    if (tag === "META") {
      sshdRunning = cols[1] === "1"
      var rawPorts = String(cols[2] || "").split(",")
      ports = []
      for (var p = 0; p < rawPorts.length && ports.length < 8; p++) {
        var portNum = parseInt(rawPorts[p], 10)
        if (isFinite(portNum) && portNum >= 1 && portNum <= 65535 && ports.indexOf(portNum) === -1) {
          ports.push(portNum)
        }
      }
    } else if (tag === "SESSION" && sessions.length < MAX_SESSIONS) {
      var peer = safePlainText(cols[3], 64)
      if (peer === "") continue
      var id = safePlainText(cols[1], 48) || (peer + "-" + sessions.length)
      var user = safePlainText(cols[2], 48)
      var kind = safePlainText(cols[4], 32)
      var ageSec = parseInt(cols[5], 10)
      if (!isFinite(ageSec) || ageSec < 0) ageSec = 0
      var source = safePlainText(cols[6], 16)
      var connections = parseInt(cols[7], 10)
      if (!isFinite(connections) || connections < 1) connections = 1
      var localPort = parseInt(cols[8], 10)
      if (!isFinite(localPort) || localPort < 0 || localPort > 65535) localPort = 0
      var workerPid = parseInt(cols[9], 10)
      if (!isFinite(workerPid) || workerPid < 0) workerPid = 0
      // pidfs inode: lets disconnect.sh signal race-free as PID:inode.
      var workerIno = /^[0-9]{1,20}$/.test(String(cols[10] || "")) ? String(cols[10]) : ""
      if (workerIno === "" || workerIno === "0") { workerPid = 0; workerIno = "" }

      sessions.push({
        id: id,
        user: user,
        peer: peer,
        kind: kind,
        ageSec: ageSec,
        source: source,
        connections: connections,
        localPort: localPort,
        workerPid: workerPid,
        workerIno: workerIno
      })
    }
  }

  if (ports.length === 0) ports = [22]

  sessions.sort(function(a, b) {
    if (a.peer !== b.peer) return a.peer < b.peer ? -1 : 1
    if (a.user !== b.user) return a.user < b.user ? -1 : 1
    return a.id < b.id ? -1 : (a.id > b.id ? 1 : 0)
  })

  return {
    sshdRunning: sshdRunning,
    ports: ports,
    count: sessions.length,
    sessions: sessions
  }
}

function formatDuration(seconds) {
  var s = parseInt(seconds, 10)
  if (!isFinite(s) || s < 0) return ""
  if (s < 60) return s + "s"
  var mins = Math.floor(s / 60)
  if (mins < 60) return mins + "m"
  var hrs = Math.floor(mins / 60)
  var remMins = mins % 60
  if (hrs < 24) return remMins > 0 ? (hrs + "h " + remMins + "m") : (hrs + "h")
  var days = Math.floor(hrs / 24)
  var remHrs = hrs % 24
  return remHrs > 0 ? (days + "d " + remHrs + "h") : (days + "d")
}

function sessionKey(session) {
  if (!session) return ""
  return safePlainText(session.id, 48) + "|" + safePlainText(session.user, 48) + "|" + safePlainText(session.peer, 64)
}

function sessionCopyTarget(session) {
  if (!session) return ""
  var peer = safePlainText(session.peer, 64)
  if (peer === "") return ""
  var user = safePlainText(session.user, 48)
  return user !== "" ? (user + "@" + peer) : peer
}

function canDisconnect(session) {
  if (!session) return false
  // Every disconnect path is bound to a logind session: disconnect.sh only
  // signals a worker PID that is still inside that session's scope.
  return session.source === "logind" && /^[A-Za-z0-9._-]+$/.test(String(session.id || ""))
}

function uniquePeers(sessions) {
  var seen = {}
  var peers = []
  if (!Array.isArray(sessions)) return peers
  for (var i = 0; i < sessions.length; i++) {
    var p = safePlainText(sessions[i] && sessions[i].peer, 64)
    if (p !== "" && !seen[p]) {
      seen[p] = true
      peers.push(p)
    }
  }
  return peers
}

function newlyConnected(previousSessions, currentSessions) {
  var prevKeys = {}
  if (Array.isArray(previousSessions)) {
    for (var i = 0; i < previousSessions.length; i++) {
      prevKeys[sessionKey(previousSessions[i])] = true
    }
  }
  var added = []
  if (Array.isArray(currentSessions)) {
    for (var j = 0; j < currentSessions.length; j++) {
      var cur = currentSessions[j]
      if (!prevKeys[sessionKey(cur)]) added.push(cur)
    }
  }
  return added
}

// Pick crisp ink color over a solid alert pill for any Omarchy theme.
function contrastForeground(r, g, b) {
  var lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
  return lum >= 0.36 ? "#111518" : "#f7f8f9"
}

// Compute the inline text rendered inside the active bar pill.
function formatBarLabel(mode, baseLabel, sessions, count, formatNumberFn) {
  var m = String(mode || "label")
  if (m === "icon") return ""
  var fmt = typeof formatNumberFn === "function" ? formatNumberFn : function(n) { return String(n) }
  var n = parseInt(count, 10)
  if (!isFinite(n) || n <= 0) return ""
  if (m === "count") return fmt(n)
  if (m === "peer") {
    var peers = uniquePeers(sessions)
    if (peers.length > 0) {
      var first = peers[0]
      return n > 1 ? (first + " +" + fmt(n - 1)) : first
    }
  }
  var base = safePlainText(baseLabel || "SSH", 16) || "SSH"
  return n > 1 ? (base + " " + fmt(n)) : base
}

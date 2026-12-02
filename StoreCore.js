// Shared state and leader-election core for Omasshd so multi-monitor bars
// run a single probe loop, display synchronized session state, and emit at
// most one desktop notification per connect/disconnect transition.

function createInitialState() {
  return {
    sshdRunning: false,
    listeningPorts: [22],
    sessions: [],
    sessionCount: 0,
    initialProbeDone: false
  }
}

function createStore() {
  var listeners = []
  var leader = null
  var state = createInitialState()

  function broadcast() {
    for (var i = 0; i < listeners.length; i++) {
      listeners[i].syncFromStore(state, listeners[i] === leader)
    }
  }

  function isLeader(adapter) {
    return leader === adapter
  }

  function register(adapter) {
    if (listeners.indexOf(adapter) < 0) listeners.push(adapter)
    if (!leader) leader = adapter
    broadcast()
  }

  function unregister(adapter) {
    listeners = listeners.filter(function(item) { return item !== adapter })
    if (leader === adapter) {
      leader = listeners.length > 0 ? listeners[0] : null
    }
    broadcast()
  }

  function setState(next) {
    state = {
      sshdRunning: next.sshdRunning === true,
      listeningPorts: Array.isArray(next.listeningPorts) ? next.listeningPorts : [22],
      sessions: Array.isArray(next.sessions) ? next.sessions : [],
      sessionCount: typeof next.sessionCount === "number" ? next.sessionCount : 0,
      initialProbeDone: next.initialProbeDone === true
    }
    broadcast()
  }

  function requestRefresh() {
    if (leader && typeof leader.runProbe === "function") {
      leader.runProbe()
    }
  }

  function reset() {
    listeners = []
    leader = null
    state = createInitialState()
  }

  return {
    getState: function() { return state },
    getLeader: function() { return leader },
    getListenerCount: function() { return listeners.length },
    isLeader: isLeader,
    register: register,
    unregister: unregister,
    setState: setState,
    requestRefresh: requestRefresh,
    broadcast: broadcast,
    reset: reset
  }
}

if (typeof module !== "undefined" && module.exports) {
  module.exports = {
    createInitialState: createInitialState,
    createStore: createStore
  }
}

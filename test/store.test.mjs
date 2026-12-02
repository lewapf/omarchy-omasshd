import assert from "node:assert/strict"
import { createRequire } from "node:module"
import path from "node:path"

const require = createRequire(import.meta.url)
const StoreCore = require(path.resolve(import.meta.dirname, "..", "StoreCore.js"))

const store = StoreCore.createStore()

let syncA = []
let syncB = []
let probeCallsA = 0
let probeCallsB = 0

const adapterA = {
  syncFromStore(state, isLeader) { syncA.push({ state, isLeader }) },
  runProbe() { probeCallsA++ }
}
const adapterB = {
  syncFromStore(state, isLeader) { syncB.push({ state, isLeader }) },
  runProbe() { probeCallsB++ }
}

// First registered monitor becomes leader; second becomes follower
store.register(adapterA)
store.register(adapterB)
assert.equal(store.getListenerCount(), 2)
assert.equal(store.isLeader(adapterA), true)
assert.equal(store.isLeader(adapterB), false)

// Refresh request runs only on the leader
store.requestRefresh()
assert.equal(probeCallsA, 1)
assert.equal(probeCallsB, 0)

// State update broadcasts to both monitors
store.setState({
  sshdRunning: true,
  listeningPorts: [22, 2222],
  sessions: [{ id: "3", user: "alice", peer: "192.0.2.10" }],
  sessionCount: 1,
  initialProbeDone: true
})
assert.equal(syncA[syncA.length - 1].state.sessionCount, 1)
assert.equal(syncB[syncB.length - 1].state.sessionCount, 1)

// Unregistering leader promotes follower cleanly
store.unregister(adapterA)
assert.equal(store.getListenerCount(), 1)
assert.equal(store.isLeader(adapterB), true)
store.requestRefresh()
assert.equal(probeCallsB, 1)

// Unregistering last listener clears leader
store.unregister(adapterB)
assert.equal(store.getListenerCount(), 0)
assert.equal(store.getLeader(), null)

console.log("store.test.mjs passed")

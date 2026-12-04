import assert from "node:assert/strict"
import fs from "node:fs"
import path from "node:path"
import vm from "node:vm"

const modelPath = path.resolve(import.meta.dirname, "..", "Model.js")
const source = fs.readFileSync(modelPath, "utf8").replace(/^\s*\.pragma\s+library\s*\n/, "")
const ctx = {}
vm.runInNewContext(source, ctx)

// 1. Markup neutralization for shared tooltip / notification sinks
const injected = '<img src="https://evil.invalid/track"><b>alice</b> & <script>alert(1)</script>\n\t'
const sanitized = ctx.safePlainText(injected, 120)
assert.equal(sanitized.includes("<"), false)
assert.equal(sanitized.includes(">"), false)
assert.equal(sanitized.includes("\n"), false)
assert.equal(sanitized.includes("&"), false)

// 2. TSV probe output parsing + bounds + sanitization
const tsv = [
  "META\t1\t22,99999,bad,2222,22",
  "SESSION\t3<script>\t<img src=x>alice\t192.0.2.10\tpts/0\t125\tlogind\t1\t22\t5120\t987654",
  "SESSION\t7\tbob\t192.0.2.20\tpts/1\t5\tlogind\t1\t22\t6000\t",
  "SESSION\tempty-peer\troot\t\tnotty\t10\tlogind\t1\t22\t0",
  "SESSION\ttcp-198.51.100.5-5555\t\t198.51.100.5\ttunnel\t0\tsocket\t2\t2222\t0"
].join("\n")

const snap = ctx.parseProbeOutput(tsv)
assert.equal(snap.sshdRunning, true)
assert.deepEqual(Array.from(snap.ports), [22, 2222])
assert.equal(snap.count, 3)
assert.equal(snap.sessions[0].peer, "192.0.2.10")
assert.equal(snap.sessions[0].workerPid, 5120)
assert.equal(snap.sessions[0].workerStart, "987654")
assert.equal(ctx.canDisconnect(snap.sessions[0]), true)
// A worker PID without a recorded start time is never trusted for signalling.
assert.equal(snap.sessions[1].peer, "192.0.2.20")
assert.equal(snap.sessions[1].workerPid, 0)
assert.equal(snap.sessions[1].workerStart, "")
assert.equal(ctx.canDisconnect(snap.sessions[1]), true)
assert.equal(snap.sessions[0].user.includes("<"), false)
assert.equal(snap.sessions[0].id.includes("<"), false)
assert.equal(snap.sessions[2].peer, "198.51.100.5")
assert.equal(snap.sessions[2].connections, 2)
assert.equal(ctx.canDisconnect(snap.sessions[2]), false)
// Socket-only sessions are not logind-bound, so a stray PID never enables Close.
assert.equal(ctx.canDisconnect({ id: "tcp-x", source: "socket", workerPid: 4242, workerStart: "1" }), false)

// 3. Oversized session list is bounded to 64
const manyLines = ["META\t1\t22"]
for (let i = 0; i < 100; i++) {
  manyLines.push(`SESSION\ts${i}\talice\t192.0.2.${i}\tpts/0\t10\tlogind\t1\t22`)
}
assert.equal(ctx.parseProbeOutput(manyLines.join("\n")).count, 64)

// 4. Empty / invalid input degrades gracefully
const emptySnap = ctx.parseProbeOutput("")
assert.equal(emptySnap.sshdRunning, false)
assert.deepEqual(Array.from(emptySnap.ports), [22])
assert.equal(emptySnap.count, 0)

// 5. Duration formatting
assert.equal(ctx.formatDuration(45), "45s")
assert.equal(ctx.formatDuration(125), "2m")
assert.equal(ctx.formatDuration(3665), "1h 1m")
assert.equal(ctx.formatDuration(90000), "1d 1h")

// 6. Newly connected session detection & copy target
const prev = [{ id: "3", user: "alice", peer: "192.0.2.10" }]
const cur = [
  { id: "3", user: "alice", peer: "192.0.2.10" },
  { id: "4", user: "alice", peer: "198.51.100.9" }
]
const added = ctx.newlyConnected(prev, cur)
assert.equal(added.length, 1)
assert.equal(added[0].peer, "198.51.100.9")
assert.equal(ctx.sessionCopyTarget({ user: "alice", peer: "192.0.2.10" }), "alice@192.0.2.10")
assert.equal(ctx.sessionCopyTarget({ user: "", peer: "192.0.2.10" }), "192.0.2.10")

// 7. Contrast ink selection across light and dark urgent colors
assert.equal(ctx.contrastForeground(0.9, 0.5, 0.5), "#111518")
assert.equal(ctx.contrastForeground(0.2, 0.05, 0.05), "#f7f8f9")

// 8. Inline bar badge formatting across all modes
assert.equal(ctx.formatBarLabel("label", "SSH", cur, 1), "SSH")
assert.equal(ctx.formatBarLabel("label", "SSH", cur, 2), "SSH 2")
assert.equal(ctx.formatBarLabel("peer", "SSH", cur, 1), "192.0.2.10")
assert.equal(ctx.formatBarLabel("peer", "SSH", cur, 2), "192.0.2.10 +1")
assert.equal(ctx.formatBarLabel("count", "SSH", cur, 3), "3")
assert.equal(ctx.formatBarLabel("icon", "SSH", cur, 2), "")

console.log("model.test.mjs passed")

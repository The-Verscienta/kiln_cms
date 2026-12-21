// Which pages connect again after the server closed the line, and how often
// (#3972). Run: `npm test` in assets/.
//
// Phoenix's own socket and channel, on a WebSocket and a clock made up here.
// What LiveView does with a 1000 close, until its first `disconnect`, and with a
// failed join is copied from its live_socket.ts (`reloadWithJitter`).
import {test} from "node:test"
import assert from "node:assert/strict"

globalThis.window = {addEventListener: () => {}}
const {Socket} = await import("../../deps/phoenix/priv/static/phoenix.mjs")
const {keepUnsavedLine} = await import("../js/kept_line.js")

function page(t, {unsaved = false, joins = true, opensIn = 50} = {}) {
  t.mock.timers.enable({apis: ["setTimeout", "setInterval", "Date"]})
  t.mock.method(Math, "random", () => 0.5)
  let now = 0
  const on = {}
  window.addEventListener = (name, fn) => (on[name] = fn)
  const state = {unsaved, joins, opensIn, reloads: 0, asked: [], line: null}

  class Line {
    constructor() {
      state.asked.push(now)
      state.line = this
      this.readyState = 0
      this.bufferedAmount = 0
      setTimeout(() => {
        if (this.readyState !== 0) return
        this.readyState = 1
        this.onopen({})
      }, state.opensIn)
    }
    send(frame) {
      const [joinRef, ref, topic, event] = JSON.parse(frame)
      const status = event === "phx_join" && !state.joins ? "error" : "ok"
      const data = JSON.stringify([joinRef, ref, topic, "phx_reply", {status, response: {}}])
      setTimeout(() => this.readyState === 1 && this.onmessage({data}), 10)
    }
    // The server answers a close without a code with 1000.
    close(code = 1000) {
      if (this.readyState > 1) return
      this.readyState = 2
      setTimeout(() => {
        this.readyState = 3
        this.onclose({code})
      }, 20)
    }
  }

  const socket = new Socket("ws://x/live", {transport: Line})
  const channel = socket.channel("lv:main")
  let reload = null
  let watching = null
  const liveSocket = {
    socket,
    main: {channel},
    connect: () => socket.connect(),
    disconnect(done) {
      clearTimeout(reload)
      if (watching) socket.off([watching])
      watching = null
      socket.disconnect(done)
    },
  }
  const reloadLater = () => {
    liveSocket.disconnect()
    reload = setTimeout(() => (state.reloads += 1), 5000)
  }
  channel.join().receive("error", () => socket.isConnected() && reloadLater())
  keepUnsavedLine(liveSocket, () => state.unsaved)
  watching = socket.onClose(event => event.code === 1000 && reloadLater())

  state.wait = ms => {
    for (let i = 0; i < ms; i += 10) {
      now += 10
      t.mock.timers.tick(10)
    }
  }
  state.joined = () => channel.state === "joined"
  state.type = () => {
    state.unsaved = true
    on.input()
  }
  state.rebuild = () => liveSocket.disconnect(() => liveSocket.connect())
  // How long after `from` each further attempt came.
  state.since = from => state.asked.filter(at => at > from).map(at => at - from)
  state.now = () => now
  liveSocket.connect()
  state.wait(200)
  return state
}

test("a page with unsaved text connects again, within two seconds", t => {
  const state = page(t, {unsaved: true})
  state.line.close(1000)
  state.wait(1500)
  assert.equal(state.asked.length, 2)
  assert.equal(state.joined(), true)
})

test("one without is left alone, until something is typed", t => {
  const state = page(t)
  state.line.close(1000)
  state.wait(4000)
  assert.equal(state.asked.length, 1)
  assert.equal(state.reloads, 0)
  const typed = state.now()
  state.type()
  state.wait(100)
  assert.deepEqual(state.since(typed), [10])
  state.type()
  state.wait(4000)
  assert.equal(state.asked.length, 2)
  assert.equal(state.joined(), true)
  assert.equal(state.reloads, 0)
})

test("typing on an open line changes nothing", t => {
  const state = page(t)
  state.type()
  state.wait(4000)
  assert.equal(state.asked.length, 1)
})

test("while the page can't be joined it waits longer each time, and never reloads", t => {
  const state = page(t, {unsaved: true})
  const closed = state.now()
  state.joins = false
  state.line.close(1000)
  state.wait(180_000)
  const gaps = state.since(closed).map((at, i, all) => at - (all[i - 1] || 0))
  assert.ok(gaps[0] <= 1500, `first after ${gaps[0]}`)
  assert.ok(gaps.length <= 13, `${gaps.length} attempts in three minutes`)
  for (let i = 1; i < 5; i++) assert.ok(gaps[i] > gaps[i - 1] * 1.5, `${gaps}`)
  assert.ok(Math.max(...gaps) <= 30_500, `${gaps}`)
  assert.equal(state.reloads, 0)

  // Typing does not cut the wait short.
  const before = state.asked.length
  state.wait(1000)
  const typed = state.asked.length
  for (let i = 0; i < 20; i++) {
    state.type()
    state.wait(100)
  }
  assert.ok(state.asked.length - before <= 1 && state.asked.length - typed <= 1)

  // And it comes back by itself.
  state.joins = true
  state.wait(31_000)
  assert.equal(state.joined(), true)
})

test("the wait starts over once the page was joined", t => {
  const state = page(t, {unsaved: true})
  state.joins = false
  state.line.close(1000)
  state.wait(60_000)
  state.joins = true
  state.wait(31_000)
  assert.equal(state.joined(), true)

  const closed = state.now()
  state.line.close(1000)
  state.wait(1500)
  assert.equal(state.since(closed).length, 1)
  assert.equal(state.joined(), true)
})

test("a page whose text was saved meanwhile is left to LiveView when joins fail", t => {
  const state = page(t, {unsaved: true})
  state.line.close(1000)
  state.wait(1500)
  state.unsaved = false
  state.joins = false
  state.line.close(1000)
  state.wait(12_000)
  assert.equal(state.reloads, 1)
})

test("an attempt that is still opening is left to finish", t => {
  const state = page(t, {unsaved: true, opensIn: 3000})
  state.wait(3000)
  assert.equal(state.joined(), true)
  const rebuilt = state.now()
  state.rebuild()
  state.wait(8000)
  assert.equal(state.since(rebuilt).length, 1)
  assert.equal(state.joined(), true)
})

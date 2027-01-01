// What a page does when the admin allowlist refuses its collaboration
// connection (#3941). Run: `npm test` in assets/.
import {test} from "node:test"
import assert from "node:assert/strict"

import {
  GIVE_UP_MS,
  lastingStorage,
  refusalHandler,
  RELOAD_MEMORY_MS,
  SAVE_WAIT_MS,
  STAYED_MS,
  trackedUpdates,
} from "../js/collab_refusal.js"

function fakeStorage() {
  const held = new Map()
  return {
    getItem: key => (held.has(key) ? held.get(key) : null),
    setItem: (key, value) => held.set(key, String(value)),
    removeItem: key => held.delete(key),
  }
}

// A clock the test moves; timers due on the way fire in order.
function fakeClock(start = 1_000_000) {
  let time = start
  let pending = []
  return {
    now: () => time,
    timers: {setTimeout: (fn, ms) => pending.push({fn, at: time + ms})},
    advance(ms) {
      const end = time + ms
      for (;;) {
        const next = pending.filter(t => t.at <= end).sort((a, b) => a.at - b.at)[0]
        if (!next) break
        pending = pending.filter(t => t !== next)
        time = next.at
        next.fn()
      }
      time = end
    },
  }
}

// One page load: `calls` lists what the handler did, in order.
function page({storage = fakeStorage(), clock = fakeClock(), unshared = false, unsaved = false, held = false, paused = false} = {}) {
  const calls = []
  const state = {unshared, unsaved, held, paused, frozen: false}
  const handler = refusalHandler({
    storage,
    reload: () => calls.push("reload"),
    leave: () => calls.push("leave"),
    detach: () => {
      calls.push("detach")
      state.unshared = false
    },
    unshared: () => state.unshared,
    unsaved: () => state.unsaved,
    held: () => state.held,
    paused: () => state.paused,
    freeze: on => (state.frozen = on),
    onAsked: callback => {
      state.ask = callback
      return () => (state.ask = null)
    },
    stop: () => calls.push("stop"),
    now: clock.now,
    timers: clock.timers,
  })
  return {handler, calls, state, storage, clock}
}

test("the first refusal reloads the page, once", () => {
  const {handler, calls} = page()
  handler.refused()
  handler.refused()
  assert.deepEqual(calls, ["reload"])
})

test("refused again after the reload, the page settles on the refusal page", () => {
  const first = page()
  first.handler.refused()

  const second = page({storage: first.storage, clock: first.clock})
  second.handler.refused()
  assert.deepEqual(second.calls, ["leave"])

  // Going back to the editor from there does not start a loop either.
  const third = page({storage: first.storage, clock: first.clock})
  third.handler.refused()
  assert.deepEqual(third.calls, ["leave"])
})

test("a connection admitted in between, or a while later, reloads again", () => {
  const first = page()
  first.handler.refused()

  const admitted = page({storage: first.storage, clock: first.clock})
  admitted.handler.joined()
  admitted.handler.refused()
  assert.deepEqual(admitted.calls, ["reload"])

  first.clock.advance(RELOAD_MEMORY_MS)
  const later = page({storage: first.storage, clock: first.clock})
  later.handler.refused()
  assert.equal(later.calls.at(-1), "reload")
})

test("a page that cannot remember a reload never reloads", () => {
  const none = page({storage: null})
  none.handler.joined()
  none.handler.refused()
  assert.deepEqual(none.calls, ["leave"])

  const full = page({
    storage: {
      ...fakeStorage(),
      setItem() {
        throw new Error("QuotaExceededError")
      },
    },
  })
  full.handler.refused()
  assert.deepEqual(full.calls, ["leave"])
})

test("text the room never got goes to the form, and is saved before the page goes", () => {
  const {handler, calls, state, clock} = page({unshared: true, unsaved: true})
  handler.refused()
  assert.deepEqual(calls, ["detach"])

  clock.advance(1000)
  assert.deepEqual(calls, ["detach"])

  state.unsaved = false
  clock.advance(300)
  assert.deepEqual(calls, ["detach", "reload"])
})

test("a save that never lands does not hold the page for good", () => {
  const {handler, calls, clock} = page({unshared: true, unsaved: true})
  handler.refused()
  clock.advance(SAVE_WAIT_MS - 300)
  assert.deepEqual(calls, ["detach"])
  clock.advance(600)
  assert.deepEqual(calls, ["detach", "reload"])
})

test("a form held in conflict keeps the page until the person decides", () => {
  const {handler, calls, state, clock} = page({unshared: true, unsaved: true})
  handler.refused()
  state.held = true
  clock.advance(SAVE_WAIT_MS * 10)
  assert.deepEqual(calls, ["detach"])

  // "Reload latest", or a Save that went through.
  state.held = false
  state.unsaved = false
  clock.advance(300)
  assert.deepEqual(calls, ["detach", "reload"])
})

test("a form with changes waiting for their autosave gets the same moment", () => {
  const {handler, calls, state, clock} = page({unsaved: true})
  handler.refused()
  assert.deepEqual(calls, ["detach"])
  state.unsaved = false
  clock.advance(300)
  assert.deepEqual(calls, ["detach", "reload"])
})

test("a person who stays on the page goes on editing on their own", () => {
  const {handler, calls, state, clock} = page()
  handler.refused()
  assert.equal(state.frozen, true)
  state.ask()
  clock.advance(STAYED_MS)
  assert.deepEqual(calls, ["reload", "detach"])
  assert.equal(state.frozen, false)
  assert.equal(state.ask, null)

  // The load they called off is not called off again under their typing.
  clock.advance(GIVE_UP_MS)
  assert.deepEqual(calls, ["reload", "detach"])
})

test("a slow server does not count as staying", () => {
  const {handler, calls, state, clock} = page()
  handler.refused()
  clock.advance(GIVE_UP_MS - 1)
  assert.deepEqual(calls, ["reload"])
  assert.equal(state.frozen, true)

  // Nothing came: the load is called off before the page takes typing again.
  clock.advance(1)
  assert.deepEqual(calls, ["reload", "stop", "detach"])
  assert.equal(state.frozen, false)
})

test("only the browser's own sessionStorage counts as lasting", () => {
  const sessionStorage = fakeStorage()
  assert.equal(lastingStorage({sessionStorage}), sessionStorage)

  const blocked = {
    get sessionStorage() {
      throw new Error("SecurityError")
    },
  }
  assert.equal(lastingStorage(blocked), null)
  assert.equal(lastingStorage(undefined), null)
})

test("an update waits until the server confirms it", () => {
  const sent = []
  const chan = {
    push(event, payload) {
      const push = {receive: (status, cb) => ((push[status] = cb), push)}
      sent.push({event, payload, push})
      return push
    },
  }
  const updates = trackedUpdates(chan)
  assert.equal(updates.any(), false)

  updates.push({update: "a"})
  updates.push({update: "b"})
  assert.deepEqual(sent.map(({event, payload}) => [event, payload.update]), [
    ["update", "a"],
    ["update", "b"],
  ])

  sent[0].push.ok()
  assert.equal(updates.any(), true)
  sent[1].push.ok()
  assert.equal(updates.any(), false)

  // A rejoin sends whatever is missing in one push of its own.
  updates.push({update: "c"})
  updates.restart()
  assert.equal(updates.any(), false)
})

test("while the live connection is refused too, the page stays, and the save gets its moment after", () => {
  const {handler, calls, state, clock} = page({unsaved: true, paused: true})
  handler.refused()
  clock.advance(10 * SAVE_WAIT_MS)
  assert.deepEqual(calls, ["detach"])
  state.paused = false
  clock.advance(SAVE_WAIT_MS / 2)
  assert.deepEqual(calls, ["detach"])
  state.unsaved = false
  clock.advance(1000)
  assert.deepEqual(calls, ["detach", "reload"])
})

test("a held page is not left even when the collaboration code sees nothing to lose", () => {
  const {handler, calls, clock} = page({paused: true})
  handler.refused()
  clock.advance(60_000)
  assert.deepEqual(calls, ["detach"])
})

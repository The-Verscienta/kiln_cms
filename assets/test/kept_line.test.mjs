// Which pages connect again after the server closed the line (#3972).
// Run: `npm test` in assets/.
import {test} from "node:test"
import assert from "node:assert/strict"

import {keepUnsavedLine} from "../js/kept_line.js"

function page(t, {unsaved = false} = {}) {
  t.mock.timers.enable({apis: ["setTimeout"]})
  const on = {}
  const state = {unsaved, log: []}
  globalThis.window = {addEventListener: (name, fn) => (on[name] = fn)}
  const socket = {
    closeWasClean: true,
    onOpen: fn => (state.open = fn),
    onClose: fn => (state.close = code => fn({code})),
  }
  const liveSocket = {
    socket,
    disconnect: done => (state.log.push("disconnect"), done()),
    connect: () => state.log.push(`connect ${socket.closeWasClean}`),
  }
  keepUnsavedLine(liveSocket, () => state.unsaved)
  state.type = () => ((state.unsaved = true), on.input())
  state.click = () => on.input()
  return state
}

const AGAIN = ["disconnect", "connect false"]

test("a page with unsaved text connects again, within two seconds", t => {
  const state = page(t, {unsaved: true})
  state.close(1000)
  assert.deepEqual(state.log, [])
  t.mock.timers.tick(1500)
  assert.deepEqual(state.log, AGAIN)
})

test("one without is left to LiveView, until something is typed", t => {
  const state = page(t)
  state.close(1000)
  t.mock.timers.tick(4000)
  state.click()
  assert.deepEqual(state.log, [])
  state.type()
  assert.deepEqual(state.log, AGAIN)
  state.type()
  assert.deepEqual(state.log, AGAIN)
})

test("other closes, and typing on an open line, are nobody's business here", t => {
  const state = page(t)
  state.type()
  state.close(1006)
  state.type()
  t.mock.timers.tick(4000)
  assert.deepEqual(state.log, [])
})

test("a page kept once is kept again, saved or not, and once per close", t => {
  const state = page(t, {unsaved: true})
  state.close(1000)
  t.mock.timers.tick(1500)
  state.open()
  state.unsaved = false
  state.close(1000)
  t.mock.timers.tick(1500)
  assert.deepEqual(state.log, [...AGAIN, ...AGAIN])
  state.close(1000)
  state.open()
  t.mock.timers.tick(1500)
  assert.equal(state.log.length, 4)
})

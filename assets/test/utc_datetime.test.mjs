// A date input kept across a reconnect (#3877). LiveView never patches it, so
// the old date in its hidden input went out with the next change to any field,
// over whatever had been saved while the line was down.
// Run: `npm test` in assets/.
import {test} from "node:test"
import assert from "node:assert/strict"

import {UtcDatetimeInput, afterRejoin, instant} from "../js/utc_datetime.js"

const OLD = "2099-01-01 10:00:00.000000Z"
const NEW = "2099-05-01 10:00:00.000000Z"
const TYPED = "2099-03-03T10:00:00.000Z"

test("the server's and the browser's way of writing an instant compare equal", () => {
  assert.equal(instant(OLD), instant("2099-01-01T10:00:00.000Z"))
  assert.equal(instant(""), null)
  assert.equal(instant(undefined), null)
  assert.equal(instant("nonsense"), null)
})

test("a new process's date replaces the old one, and nothing the person typed", () => {
  const after = (saved, typed, extra) => afterRejoin({saved, before: OLD, typed, ...extra})
  assert.equal(after(OLD, OLD), "keep")
  assert.equal(after(NEW, OLD), "adopt")
  assert.equal(after("", OLD), "adopt")
  assert.equal(after(OLD, TYPED), "keep")
  assert.equal(after(OLD, "", {partial: true}), "keep")
  assert.equal(after(NEW, TYPED), "hold")
  assert.equal(after(NEW, "", {partial: true}), "hold")
  // Saved just before the line dropped, with the answer lost.
  assert.equal(after(TYPED, TYPED), "keep")
  // Held before, and dropped again.
  assert.equal(after(OLD, TYPED, {held: true}), "hold")
})

const mounted = (t, value) => {
  const listeners = {}
  const form = {isConnected: true, stamp: "n-0", dataset: {reloads: "0"}, querySelector: () => ({value: form.stamp})}
  const local = {
    form,
    value: "",
    validity: {},
    addEventListener: (name, fn) => (listeners[name] = fn),
  }
  const hidden = {name: "form[unpublish_at]", value, dispatchEvent: e => posted.push(e.type)}
  const el = {
    isConnected: true,
    dataset: {formNonce: "n", savedValue: value},
    querySelector: selector => (selector === "[data-local-input]" ? local : hidden),
    addEventListener: () => {},
  }
  globalThis.document = {activeElement: null}
  globalThis.window = {
    dispatchEvent: ({type, detail}) =>
      sent.push(type === "kiln:unsent-lost" ? ["lost", detail.field, detail.nonce] : [type]),
  }
  t.after(() => {
    delete globalThis.document
    delete globalThis.window
  })
  const sent = []
  const posted = []
  const hook = Object.assign(Object.create(UtcDatetimeInput), {
    el,
    pushEvent: (event, {field, stamp}) => {
      sent.push([event, field, stamp])
      return Promise.resolve()
    },
  })
  hook.mounted()
  const patch = (formNonce, savedValue) => {
    el.dataset = {formNonce, savedValue}
    hook.updated()
  }
  return {hook, form, local, hidden, listeners, patch, sent, posted}
}

test("the kept input shows and posts the new date", t => {
  const {local, hidden, patch, sent} = mounted(t, "")
  patch("m", NEW)
  assert.equal(hidden.value, NEW)
  assert.match(local.value, /^2099-05-01T/)
  assert.deepEqual(sent, [])
})

test("a date typed over one that moved is kept, and the server told", t => {
  const {local, hidden, listeners, patch, sent} = mounted(t, OLD)
  local.value = "2099-03-03T10:00"
  listeners.input()
  const typed = hidden.value
  patch("m", NEW)
  patch("k", NEW)
  assert.equal(hidden.value, typed)
  assert.deepEqual(sent, [
    ["unsent_field", "form[unpublish_at]", "n-"],
    ["unsent_field", "form[unpublish_at]", "m-"],
  ])
})

test("within a session the pair is left alone", t => {
  const {hidden, patch, sent} = mounted(t, OLD)
  patch("n", NEW)
  assert.equal(hidden.value, OLD)
  // That was this person's own save of it, so a later one is not.
  hidden.value = NEW
  patch("m", OLD)
  assert.equal(hidden.value, OLD)
  assert.deepEqual(sent, [])
})

test("a typed date whose input the new process replaced is reported, an untouched one not", t => {
  const {hook, form, hidden, sent} = mounted(t, OLD)
  const gone = (stamp, isConnected = true) => {
    Object.assign(form, {stamp, isConnected})
    hook.destroyed()
  }
  gone("m-0")
  hidden.value = TYPED
  // Remounted within the session, then the page left.
  gone("n-1")
  gone("m-0", false)
  assert.deepEqual(sent, [])
  gone("m-0")
  assert.deepEqual(sent, [["lost", "form[unpublish_at]", "n"]])
})

// The new process never had it, and nothing else would send it.
test("a whole date kept over one nobody changed is sent as an edit, once", async t => {
  const after = async (nonce, saved, {value = TYPED, badInput = false, disabled = false} = {}) => {
    const {hidden, local, patch, posted} = mounted(t, OLD)
    hidden.value = value
    Object.assign(local, {validity: {badInput}, disabled})
    patch(nonce, saved)
    // Once the patch is through, and not again for the next one.
    assert.deepEqual(posted, [])
    patch(nonce, saved)
    await Promise.resolve()
    return posted
  }
  assert.deepEqual(await after("m", OLD), ["input"])
  assert.deepEqual(await after("m", OLD, {value: ""}), ["input"])
  // Held over a date that changed, the date already saved, or an untouched one.
  assert.deepEqual(await after("m", NEW), [])
  assert.deepEqual(await after("m", TYPED), [])
  assert.deepEqual(await after("m", OLD, {value: OLD}), [])
  assert.deepEqual(await after("m", NEW, {value: OLD}), [])
  assert.deepEqual(await after("m", OLD, {value: "", badInput: true}), [])
  assert.deepEqual(await after("m", OLD, {disabled: true}), [])
})

test("a held date that was saved after all is no longer held", async t => {
  const {hidden, patch, sent, posted} = mounted(t, OLD)
  hidden.value = TYPED
  patch("m", NEW)
  patch("m", TYPED)
  sent.length = 0
  hidden.value = "2099-04-04T10:00:00.000Z"
  patch("k", TYPED)
  await Promise.resolve()
  assert.deepEqual(sent, [])
  assert.deepEqual(posted, ["input"])
})

// As for text (form_focus.test.mjs): the next process must not go on from it.
test("a held date takes the content off the form's stamp until it is let go", t => {
  const {hook, form, hidden, patch} = mounted(t, OLD)
  const input = {value: "m-0-b"}
  form.querySelector = () => input
  hidden.value = TYPED
  patch("m", NEW)
  assert.equal(input.value, "m-0-")
  input.value = "m-0-c"
  patch("m", TYPED)
  assert.equal(input.value, "m-0-c")
  hook.destroyed()
})

test("half a date replaced within the session is said, but not after Reload latest", t => {
  const {hook, form, hidden, local, sent} = mounted(t, OLD)
  hidden.value = TYPED
  hook.destroyed()
  assert.deepEqual(sent, [])
  local.validity = {badInput: true}
  hook.destroyed()
  assert.deepEqual(sent, [["kiln:date-cleared"]])
  form.dataset.reloads = "1"
  hook.destroyed()
  form.dataset.reloads = "0"
  form.isConnected = false
  hook.destroyed()
  assert.equal(sent.length, 1)
})

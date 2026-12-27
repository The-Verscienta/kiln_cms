// The editor's focused input across a server-side rebuild (#3877).
// Run: `npm test` in assets/.
//
// LiveView never patches the input that has focus, so after another editor's
// save it kept the old value and the next keystroke posted it over theirs.
import {test} from "node:test"
import assert from "node:assert/strict"

import {
  FormFocus,
  announceReplaced,
  carryFocusedValue,
  fieldName,
  markResent,
  noteFocus,
  noteHeldDate,
  notePatchEnd,
  notePatchStart,
  noteSaved,
  unsent,
} from "../js/form_focus.js"

// An input as the server rendered it, in a saved form of generation `n-0`.
const input = (value, attrs = {}) => {
  const owner = {stamp: "n-0", dataset: {dirty: "false"}}
  owner.querySelector = () => ({value: owner.stamp})
  return {
    tagName: "INPUT",
    type: "text",
    name: "form[title]",
    value,
    defaultValue: value,
    dataset: {},
    validity: {},
    isConnected: true,
    form: owner,
    cloneNode: () => ({}),
    dispatchEvent: () => {},
    ...attrs,
  }
}

// One patch, as LiveView runs it: the form and its stamp come first. True when
// another person's value replaced the one on screen.
const patch = (el, value, {stamp = el.form.stamp, focused = el, dirty = false} = {}) => {
  el.form.stamp = stamp
  el.form.dataset.dirty = String(dirty)
  // Focused as the patch starts, though the patch may take it away meanwhile.
  const page = globalThis.document
  globalThis.document = {activeElement: focused}
  notePatchStart()
  globalThis.document = {activeElement: null}
  const replaced = carryFocusedValue(el, {value})
  globalThis.document = page
  if (focused !== el) el.value = value
  return replaced
}

test("only inputs holding a value of the record have a field name", () => {
  assert.equal(fieldName(input("")), "form[title]")
  assert.equal(fieldName(input("", {name: "col_child[b][c][text]"})), "col_child[b][c][text]")
  assert.equal(fieldName(input("", {name: "_kiln_inline[f][k][title]"})), "_kiln_inline[f][k][title]")
  assert.equal(fieldName(input("", {tagName: "TEXTAREA", type: "textarea"})), "form[title]")
  const date = input("", {name: "", type: "datetime-local"})
  date.dataset.caretField = "form[scheduled_at]"
  assert.equal(fieldName(date), "form[scheduled_at]")

  assert.equal(fieldName(null), null)
  assert.equal(fieldName({tagName: "BODY"}), null)
  assert.equal(fieldName({tagName: "SELECT", type: "select-one", name: "form[locale]"}), null)
  assert.equal(fieldName(input("", {name: ""})), null)
  for (const type of ["hidden", "checkbox", "radio", "file", "button"]) {
    assert.equal(fieldName(input("", {type})), null)
  }
})

test("a focused input with nothing unsent takes a rebuilt form's value", () => {
  const el = input("Alpha")
  noteFocus(el)
  patch(el, "From B", {stamp: "n-1"})
  assert.equal(el.value, "From B")
  assert.equal(unsent(el), false)
})

test("so does one after a reconnect, whose stamp has another nonce", () => {
  const el = input("Alpha")
  noteFocus(el)
  patch(el, "From B", {stamp: "m-0"})
  assert.equal(el.value, "From B")
})

test("unsent typing stays on screen through a rebuild", () => {
  const el = input("Alpha")
  noteFocus(el)
  el.value = "Alpha typed"
  patch(el, "From B", {stamp: "n-1"})
  assert.equal(el.value, "Alpha typed")
  assert.equal(unsent(el), true)
})

test("half a number is unsent typing, though its value reads as empty", () => {
  const el = input("", {type: "number", validity: {badInput: true}})
  noteFocus(el)
  assert.equal(unsent(el), true)
})

// The trimmed "abc" must not take the space from under the caret, and the
// text counts as sent all the same.
test("within a generation the server's version does not replace the typing", () => {
  const el = input("")
  noteFocus(el)
  el.value = "abc "
  assert.equal(unsent(el), true)
  patch(el, "abc ", {dirty: true})
  assert.equal(unsent(el), false)
  patch(el, "abc")
  assert.equal(el.value, "abc ")
  assert.equal(unsent(el), false)
  patch(el, "From B", {stamp: "n-1"})
  assert.equal(el.value, "From B")
})

test("typing back to an older value is unsent until the server has it", () => {
  const el = input("ab")
  noteFocus(el)
  el.value = "abc"
  patch(el, "abc")
  el.value = "ab"
  assert.equal(unsent(el), true)
  patch(el, "From B", {stamp: "n-1"})
  assert.equal(el.value, "ab")
})

// A textarea keeps the text content it was rendered with, so `defaultValue`
// would call every later value typing.
test("a value the server brought earlier is not typing", () => {
  const el = input("one", {tagName: "TEXTAREA", type: "textarea"})
  patch(el, "two", {focused: null})
  noteFocus(el)
  assert.equal(unsent(el), false)
  patch(el, "three", {stamp: "n-1"})
  assert.equal(el.value, "three")
})

// The server dropped the change, but the copy LiveView patches while the form
// waits for the reply was made with the typing in it.
test("typing dropped by a rebuild still counts as unsent", () => {
  const el = input("Alpha")
  noteFocus(el)
  el.value = "Alpha typed"
  patch(el, "Alpha typed", {stamp: "n-1"})
  assert.equal(unsent(el), true)
  el.value = "Alpha typed on"
  patch(el, "Alpha typed on")
  assert.equal(unsent(el), false)
})

test("focus on an input no patch touched since is of the form's generation now", () => {
  const el = input("abc")
  patch(el, "abc", {focused: null})
  el.form.stamp = "n-4"
  noteFocus(el)
  el.value = "abc "
  patch(el, "abc ")
  patch(el, "abc")
  assert.equal(el.value, "abc ")
})

test("the copy behind a locked form is left to LiveView", () => {
  const el = input("Alpha", {isConnected: false})
  patch(el, "From B", {stamp: "n-1"})
  assert.equal(el.value, "Alpha")
})

// The browser gives `value` back with LF, whatever the markup held.
test("a textarea stored with CRLF is not typing", () => {
  const browser = text => text.replace(/\r\n?/g, "\n")
  const el = input("one\r\ntwo", {
    tagName: "TEXTAREA",
    type: "textarea",
    value: "one\ntwo",
    cloneNode: () => ({
      set value(text) {
        this.text = browser(text)
      },
      get value() {
        return this.text
      },
    }),
  })
  noteFocus(el)
  assert.equal(unsent(el), false)
  patch(el, "three", {stamp: "n-1"})
  assert.equal(el.value, "three")
})

// ── A reconnect ─────────────────────────────────────────────────────────────

// The old process had this text and its autosave hadn't run: only the screen
// still has it.
test("text the old process had not saved stays through a reconnect", () => {
  const el = input("Alpha")
  noteFocus(el)
  el.value = "Alpha typed"
  patch(el, "Alpha typed", {dirty: true})
  assert.equal(unsent(el), false)
  patch(el, "Alpha", {stamp: "m-0"})
  assert.equal(el.value, "Alpha typed")
  assert.equal(unsent(el), true)
})

test("text saved before the reconnect is replaced, though typed here", () => {
  const el = input("Alpha")
  noteFocus(el)
  el.value = "Alpha typed"
  patch(el, "Alpha typed", {dirty: true})
  // A patch that left this input alone, but the form saved.
  el.form.dataset.dirty = "false"
  noteSaved(el)
  assert.equal(patch(el, "From B", {stamp: "m-0"}), true)
  assert.equal(el.value, "From B")
})

test("only someone else's value counts as a replacement", () => {
  const el = input("Alpha")
  noteFocus(el)
  assert.equal(patch(el, "Alpha", {stamp: "n-1"}), false)
  el.value = "abc "
  patch(el, "abc ", {dirty: true})
  patch(el, "abc")
  assert.equal(patch(el, "abc", {stamp: "n-2"}), false)
  assert.equal(patch(el, "From B", {stamp: "n-3"}), true)
  assert.equal(patch(el, "From C", {stamp: "n-4", focused: null}), false)
})

test("a replacement is read out, the second time as well", async () => {
  const said = []
  const region = {
    dataset: {updated: "Changed"},
    set textContent(text) {
      said.push(text)
    },
  }
  announceReplaced({querySelector: () => region})
  await new Promise(resolve => setTimeout(resolve, 120))
  assert.deepEqual(said, ["", "Changed"])
  announceReplaced(null)
})

// ── The reporter ────────────────────────────────────────────────────────────

const reporter = t => {
  const listeners = {}
  const owner = {
    stamp: "n-0",
    dataset: {dirty: "false"},
    querySelector: () => ({value: owner.stamp}),
    closest: () => null,
    hasAttribute: () => false,
    querySelectorAll: () => [],
    contains: el => el?.form === owner,
    addEventListener: (name, fn) => (listeners[name] = fn),
  }
  const page = {activeElement: {tagName: "BODY"}, hasFocus: () => true}
  Object.assign(globalThis, {
    document: page,
    window: {addEventListener: (name, fn) => (listeners[name] = fn)},
  })
  t.after(() => {
    delete globalThis.document
    delete globalThis.window
  })
  const sent = []
  const locks = []
  const hook = Object.assign(Object.create(FormFocus), {
    el: {closest: () => owner},
    pushEvent: (event, payload) => {
      if (event === "unsent_field") sent.push([event, payload.field, payload.stamp])
      else locks.push([event, payload])
      return hook.offline ? Promise.reject(new Error("offline")) : Promise.resolve()
    },
  })
  const focus = el => {
    page.activeElement = el
    listeners.focusin({target: el})
  }
  return {hook, listeners, owner, page, sent, locks, focus}
}

test("the reporter names the field once typing starts, and once it is sent", t => {
  const {hook, listeners, owner, sent, focus} = reporter(t)
  hook.mounted()
  const el = input("Alpha", {form: owner})
  focus(el)
  assert.deepEqual(sent, [["unsent_field", null, "n-0"]])

  el.value = "Alpha t"
  listeners.input()
  el.value = "Alpha ty"
  listeners.input()
  assert.deepEqual(sent.slice(1), [["unsent_field", "form[title]", "n-0"]])

  patch(el, "Alpha ty")
  listeners["phx:update"]()
  listeners["phx:update"]()
  assert.deepEqual(sent.slice(2), [["unsent_field", null, "n-0"]])
})

// A window or tab switch blurs the input but leaves it the active element.
test("a window switch does not clear the report; leaving the field does", async t => {
  const {hook, listeners, owner, page, sent, focus} = reporter(t)
  hook.mounted()
  const el = input("Alpha", {form: owner})
  focus(el)
  el.value = "Alpha t"
  listeners.input()

  listeners.focusout({target: {}})
  await new Promise(resolve => setTimeout(resolve))
  assert.equal(sent.length, 2)

  page.activeElement = {tagName: "BODY"}
  listeners.focusout({target: {}})
  await new Promise(resolve => setTimeout(resolve))
  assert.deepEqual(sent.at(-1), ["unsent_field", null, "n-0"])
})

test("a report that did not get through is sent again", async t => {
  const {hook, listeners, owner, sent, focus} = reporter(t)
  hook.mounted()
  const el = input("Alpha", {form: owner})
  focus(el)
  hook.offline = true
  el.value = "Alpha t"
  listeners.input()
  await new Promise(resolve => setTimeout(resolve))
  hook.offline = false
  listeners["phx:update"]()
  assert.deepEqual(sent.slice(1), [
    ["unsent_field", "form[title]", "n-0"],
    ["unsent_field", "form[title]", "n-0"],
  ])
})

// The stamp says what the typing was based on. Under the new process's own,
// the server would see nothing wrong with typing over a value saved while the
// line was down.
const rejoined = (t, ...values) => {
  const {hook, listeners, owner, sent, focus} = reporter(t)
  hook.mounted()
  const el = input("Alpha", {form: owner})
  focus(el)
  el.value = "Alpha t"
  listeners.input()
  values.forEach((value, i) => {
    patch(el, value, {stamp: `m${i}-0`})
    listeners["phx:update"]()
    assert.equal(el.value, "Alpha t")
  })
  return sent.slice(2)
}

test("a new process is told of typing over a value that changed, under the old stamp", t => {
  assert.deepEqual(rejoined(t, "From B"), [["unsent_field", "form[title]", "n-0"]])
})

test("and of typing over one that didn't, under its own", t => {
  assert.deepEqual(rejoined(t, "Alpha"), [["unsent_field", "form[title]", "m0-0"]])
})

// The banner went with the process that showed it, the question didn't.
test("a second reconnect does not settle the first", t => {
  assert.deepEqual(rejoined(t, "From B", "From B"), [
    ["unsent_field", "form[title]", "n-0"],
    ["unsent_field", "form[title]", "n-0"],
  ])
})

// The server had the typing, so it was no longer unsent; its text was still
// over the other person's.
const heldThenSent = (t, between) => {
  const {hook, listeners, owner, sent, focus} = reporter(t)
  hook.mounted()
  const el = input("Alpha", {form: owner})
  const run = (value, opts) => {
    patch(el, value, opts)
    listeners["phx:update"]()
  }
  focus(el)
  el.value = "Alpha t"
  listeners.input()
  run("From B", {stamp: "m-0"})
  run("From B", {dirty: true})
  el.value = "Alpha ty"
  listeners.input()
  run("Alpha ty", {dirty: true})
  run("Alpha ty", {dirty: true})
  between({el, run, focus, owner})
  sent.length = 0
  run("From B", {stamp: "k-0"})
  return {el, sent, hook, owner}
}

test("nor does typing the server had between the two", t => {
  const {el, sent} = heldThenSent(t, () => {})
  assert.equal(el.value, "Alpha ty")
  assert.deepEqual(sent, [["unsent_field", "form[title]", "n-0"]])
})

test("nor leaving the field and coming back", t => {
  const {el, sent} = heldThenSent(t, ({run, focus, el}) => {
    run("Alpha ty", {dirty: true, focused: null})
    focus(el)
  })
  assert.equal(el.value, "Alpha ty")
  assert.deepEqual(sent, [["unsent_field", "form[title]", "n-0"]])
})

// Its autosave ran after the line dropped, so the page never heard of it.
test("a saved value the old process had from this page is not someone else's", t => {
  const {hook, listeners, owner, sent, focus} = reporter(t)
  hook.mounted()
  const el = input("Alpha", {form: owner})
  focus(el)
  el.value = "Alpha t"
  patch(el, "Alpha t", {dirty: true})
  el.value = "Alpha ty"
  patch(el, "Alpha t", {stamp: "m-0"})
  listeners["phx:update"]()
  assert.equal(el.value, "Alpha ty")
  assert.deepEqual(sent.at(-1), ["unsent_field", "form[title]", "m-0"])
})

test("a save in between does settle it", t => {
  const {el, sent} = heldThenSent(t, ({run, el}) => {
    run("Alpha ty", {dirty: false})
    el.value = "Alpha typ"
  })
  // Over the value that was saved, which is not the one that came back.
  assert.deepEqual(sent, [["unsent_field", "form[title]", "m-0"]])
})

// ── A reconnect nobody saved during ─────────────────────────────────────────
//
// The last part of the stamp, the saved content, is the same on both sides.

test("typing back to the saved value stays, over what the new process was sent", () => {
  const el = input("Alpha")
  el.form.stamp = "n-0-a"
  noteFocus(el)
  el.value = "Alpha t"
  // Let through late, while the form waited for its answers.
  el.value = "Alpha"
  assert.equal(patch(el, "Alpha t", {stamp: "m-0-a", dirty: true}), false)
  assert.equal(el.value, "Alpha")
  assert.equal(unsent(el), true)
  // Over content someone changed, the same is an untouched input.
  const other = input("Alpha")
  other.form.stamp = "n-0-a"
  noteFocus(other)
  assert.equal(patch(other, "From B", {stamp: "m-0-b"}), true)
})

test("typing ahead of what the new process was sent counts as based on it", t => {
  const {hook, listeners, owner, sent, focus} = reporter(t)
  owner.stamp = "n-0-a"
  hook.mounted()
  const el = input("", {form: owner, dispatchEvent: () => {}})
  focus(el)
  el.value = "abc"
  patch(el, "ab", {stamp: "m-0-a", dirty: true})
  listeners["phx:update"]()
  assert.deepEqual(sent.at(-1), ["unsent_field", "form[title]", "m-0-a"])
})

test("this session's own save is not a rebuild", () => {
  const el = input("Alpha")
  el.form.stamp = "n-0-a"
  noteFocus(el)
  el.value = "abc "
  patch(el, "abc ", {stamp: "n-0-a", dirty: true})
  assert.equal(patch(el, "abc", {stamp: "n-0-b"}), false)
  assert.equal(el.value, "abc ")
})

// ── The stamp of a page in conflict ─────────────────────────────────────────
//
// Built from the other person's save, with this one's text still over it: the
// next process would mount from that same content and take the page for its own.

const stamped = t => {
  const page = reporter(t)
  const input = {}
  Object.defineProperty(input, "value", {
    get: () => page.owner.stamp,
    set: value => (page.owner.stamp = value),
  })
  page.owner.querySelector = () => input
  page.owner.stamp = "n-0-a"
  page.hook.mounted()
  return page
}

test("text over a rebuilt value takes the content off the stamp, also once left", t => {
  const {owner, listeners, focus} = stamped(t)
  const el = input("Alpha", {form: owner})
  focus(el)
  el.value = "Alpha t"
  patch(el, "From B", {stamp: "n-1-b"})
  listeners["phx:update"]()
  assert.equal(owner.stamp, "n-1-")

  // The server has the text by now, and has not said more.
  patch(el, "Alpha t", {stamp: "n-1-b", focused: null, dirty: true})
  listeners["phx:update"]()
  assert.equal(owner.stamp, "n-1-")

  patch(el, "From B", {stamp: "n-2-b", focused: null})
  listeners["phx:update"]()
  assert.equal(owner.stamp, "n-2-b")
})

test("text over a value that stayed does not", t => {
  const {owner, listeners, focus} = stamped(t)
  const el = input("Alpha", {form: owner})
  focus(el)
  el.value = "Alpha t"
  patch(el, "Alpha", {stamp: "n-1-b"})
  listeners["phx:update"]()
  assert.equal(owner.stamp, "n-1-b")
  patch(el, "Alpha", {stamp: "m-0-b"})
  listeners["phx:update"]()
  assert.equal(owner.stamp, "m-0-b")
})

// Reload latest replaces the date, and its hook hears of it after `phx:update`.
test("a held date takes the content off the stamp only while it is on the page", t => {
  const {hook, listeners, owner} = reporter(t)
  const stamp = {value: "n-1-b"}
  owner.querySelector = () => stamp
  hook.mounted()
  const date = {form: owner, el: {isConnected: true}}
  noteHeldDate(date, true)
  t.after(() => noteHeldDate(date, false))
  assert.equal(stamp.value, "n-1-")

  stamp.value = "n-1-c"
  listeners["phx:update"]()
  assert.equal(stamp.value, "n-1-")

  date.el.isConnected = false
  stamp.value = "n-2-c"
  listeners["phx:update"]()
  assert.equal(stamp.value, "n-2-c")
})

test("typing in a page whose conflict the next process does not know is reported", t => {
  const {owner, sent, listeners, focus} = stamped(t)
  owner.stamp = "n-1-"
  const el = input("Alpha", {form: owner})
  focus(el)
  el.value = "Alpha t"
  patch(el, "From B", {stamp: "m-0-b"})
  listeners["phx:update"]()
  assert.deepEqual(sent.at(-1), ["unsent_field", "form[title]", "n-1-"])
  assert.equal(owner.stamp, "m-0-")
})

// ── Typing kept through a reconnect, sent on ────────────────────────────────

const resent = async (t, saved, {value = "Alpha t", base = "Alpha", validity = {}} = {}) => {
  const {hook, listeners, owner, focus, sent} = reporter(t)
  hook.mounted()
  const events = []
  const dispatchEvent = e => {
    events.push(e.type)
    sent.push(e.type)
  }
  const el = input(base, {form: owner, validity, dispatchEvent})
  // The rest of the form comes after it in the same patch.
  const other = input("Other", {form: owner, name: "form[slug]"})
  patch(other, "Other", {focused: el})
  focus(el)
  el.value = value
  patch(el, saved, {stamp: "m-0"})
  patch(other, "Other", {focused: el})
  listeners["phx:update"]()
  listeners["phx:update"]()
  // Not from inside the patch.
  assert.deepEqual(events, [])
  await Promise.resolve()
  return {events, el, sent}
}

test("typing kept over a value nobody changed is sent as an edit, once", async t => {
  assert.deepEqual((await resent(t, "Alpha")).events, ["input"])
})

// The form takes it, in conflict, so that leaving the field does not lose it.
test("typing kept over a value that changed is sent once the server knows", async t => {
  const {events, sent} = await resent(t, "From B")
  assert.deepEqual(events, ["input"])
  assert.deepEqual(sent.slice(-2), [["unsent_field", "form[title]", "n-0"], "input"])
})

// The page may have said that the browser keeps the text there, and LiveView
// patches an input once it is left (#3972).
test("typing in a field that was left meanwhile is put back and sent at once", async t => {
  const {hook, listeners, owner, page, focus, sent} = reporter(t)
  hook.mounted()
  const events = []
  const el = input("Alpha", {form: owner, dispatchEvent: e => events.push(e.type)})
  focus(el)
  el.value = "Alpha t"
  page.activeElement = {tagName: "BODY"}
  listeners.focusout({target: el})
  patch(el, "From B", {stamp: "m-0", focused: null})
  el.value = "From B"
  listeners["phx:update"]()
  await Promise.resolve()
  assert.equal(el.value, "Alpha t")
  assert.deepEqual(events, ["input", "blur"])
  assert.ok(sent.some(([, field, stamp]) => field === "form[title]" && stamp === "n-0"))
  await new Promise(resolve => setTimeout(resolve))
})

test("what goes out again is marked, until the person does something", async t => {
  const {hook, listeners, owner} = reporter(t)
  const mark = {value: ""}
  owner.querySelector = selector =>
    selector === "[name=_resent]" ? mark : {value: owner.stamp}
  hook.mounted()
  markResent(owner)
  assert.equal(mark.value, "true")
  listeners.input({isTrusted: false})
  assert.equal(mark.value, "true")
  listeners.keydown({isTrusted: true})
  assert.equal(mark.value, "")
})

test("not what the server has, nor half a number", async t => {
  assert.deepEqual((await resent(t, "Alpha t")).events, [])
  assert.deepEqual((await resent(t, "Alpha", {value: "Alpha"})).events, [])
  const half = await resent(t, "", {value: "", base: "", validity: {badInput: true}})
  assert.deepEqual(half.events, [])
  assert.equal(unsent(half.el), true)
})

test("coming back to the window does not settle it either", t => {
  const {hook, owner, sent, focus} = reporter(t)
  hook.mounted()
  const el = input("Alpha", {form: owner})
  focus(el)
  el.value = "Alpha t"
  patch(el, "From B", {stamp: "m-0"})
  focus(el)
  assert.deepEqual(sent.at(-1), ["unsent_field", "form[title]", "n-0"])
})

test("a date lost with the old process's input is reported under its stamp", t => {
  const {hook, listeners, sent} = reporter(t)
  hook.mounted()
  listeners["kiln:unsent-lost"]({detail: {field: "form[unpublish_at]", nonce: "n"}})
  assert.deepEqual(sent.at(-1), ["unsent_field", "form[unpublish_at]", "n-"])
})

// ── The field lock (#3978) ──────────────────────────────────────────────────

const lockable = (form, attrs = {}) => {
  const bindings = {"phx-focus": "field_focus", "phx-value-field": "title"}
  return input("Alpha", {form, getAttribute: name => bindings[name], closest: () => null, ...attrs})
}
const again = {_resent: "true"}

test("a field that takes a lock asks for it at once, as the person's doing", t => {
  const {hook, owner, locks, focus} = reporter(t)
  hook.mounted()
  assert.deepEqual(locks, [])
  focus(lockable(owner))
  assert.deepEqual(locks, [["field_focus", {field: "title"}]])
  focus(lockable(owner, {getAttribute: () => null}))
  assert.equal(locks.length, 1)
})

test("a page that comes back says which field it is in, as its own doing", t => {
  const {hook, owner, page, locks} = reporter(t)
  hook.mounted()
  page.activeElement = lockable(owner)
  hook.reconnected()
  assert.deepEqual(locks.pop(), ["field_focus", {field: "title", ...again}])

  // The text of a rich-text block, but not a button beside it.
  const host = {dataset: {lockField: "form[blocks][0][body]"}}
  const prose = {closest: () => host}
  const inside = found => lockable(owner, {getAttribute: () => null, closest: () => found})
  page.activeElement = inside(prose)
  hook.reconnected()
  assert.deepEqual(locks.pop(), ["field_focus", {field: "form[blocks][0][body]", ...again}])
  page.activeElement = inside(null)
  hook.reconnected()
  assert.deepEqual(locks.pop(), ["field_blur", again])
})

test("in the background, or in no field, it says that it is in none", t => {
  const {hook, owner, page, locks} = reporter(t)
  hook.mounted()
  hook.reconnected()
  assert.deepEqual(locks.pop(), ["field_blur", again])
  page.activeElement = lockable(owner)
  page.hasFocus = () => false
  hook.reconnected()
  assert.deepEqual(locks, [["field_blur", again]])
})

// One patch that moves the form: the browser takes the focus away, and
// LiveView gives it back before `phx:update`. True when the blur got out.
const move = ({listeners, page, focus}, el, {back = true} = {}) => {
  let out = true
  notePatchStart()
  page.activeElement = {tagName: "BODY"}
  listeners.focusout({target: el, stopPropagation: () => (out = false)})
  if (back) focus(el)
  listeners["phx:update"]()
  notePatchEnd()
  return out
}

test("a patch that moves the form neither takes the lock nor gives it up", async t => {
  const r = reporter(t)
  r.hook.mounted()
  const el = lockable(r.owner)
  r.focus(el)
  r.locks.length = 0
  assert.equal(move(r, el), false)
  assert.deepEqual(r.locks, [])

  // The person's own blur and focus count again.
  let out = true
  r.listeners.focusout({target: el, stopPropagation: () => (out = false)})
  assert.equal(out, true)
  r.focus(el)
  assert.deepEqual(r.locks, [["field_focus", {field: "title"}]])
  await new Promise(resolve => setTimeout(resolve))
})

test("a field that lost its focus to a patch is given up", async t => {
  const r = reporter(t)
  r.hook.mounted()
  const el = lockable(r.owner)
  r.focus(el)
  r.locks.length = 0
  assert.equal(move(r, el, {back: false}), false)
  assert.deepEqual(r.locks, [["field_blur", {field: "title", ...again}]])
  move(r, input("x", {form: r.owner, getAttribute: () => null}), {back: false})
  assert.equal(r.locks.length, 1)
  await new Promise(resolve => setTimeout(resolve))
})

// It sends no `phx:update`.
test("a patch with nothing to update holds back no later blur or focus", async t => {
  const r = reporter(t)
  r.hook.mounted()
  const el = lockable(r.owner)
  r.page.activeElement = el
  notePatchStart()
  notePatchEnd()
  let out = true
  r.listeners.focusout({target: el, stopPropagation: () => (out = false)})
  assert.equal(out, true)
  r.focus(el)
  assert.equal(r.locks.length, 1)
  await new Promise(resolve => setTimeout(resolve))
})

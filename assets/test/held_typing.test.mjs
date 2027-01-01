// What the console sends again of the text typed while its page was on hold.
// Run: `npm test` in assets/.
import {beforeEach, test} from "node:test"
import assert from "node:assert/strict"

import {noteRendered} from "../js/form_unsaved.js"
import {changeCommand, heldTyping} from "../js/held_typing.js"

let page
let sent
let lost
let clock
let typing
let online

const element = attributes => ({
  getAttribute: name => attributes[name] ?? null,
  hasAttribute: name => name in attributes,
})

const form = (id, attributes = {"phx-change": "edit"}, more = {}) => ({
  ...element(attributes),
  id,
  querySelector: () => null,
  get elements() {
    return page.inputs.filter(el => el.form.id === id)
  },
  ...more,
})

const AT_ONCE = {"phx-change": "save_now", "data-writes-at-once": ""}

const input = (form, name, value, more = {}) => {
  const el = {
    ...element({}),
    cloneNode: () => ({}),
    tagName: "INPUT",
    form,
    name,
    value,
    // What the server drew.
    defaultValue: value,
    defaultChecked: !!more.checked,
    id: "",
    type: "text",
    isConnected: true,
    ...more,
  }
  page.inputs.push(el)
  return el
}

const type = (el, value) => {
  el.value = value
  return typing.typed(el)
}

const choose = el => {
  for (const other of el.form.elements) if (other.name === el.name) other.checked = other === el
  return typing.typed(el)
}

beforeEach(() => {
  page = {inputs: [], drafts: null}
  sent = []
  lost = 0
  clock = 0
  online = true
  globalThis.document = {
    activeElement: null,
    getElementById: id =>
      page.inputs.find(el => el.id === id) ?? page.inputs.find(el => el.form.id === id)?.form,
    querySelector: () => page.drafts,
  }
  typing = heldTyping({
    push: el => sent.push([el.name, el.checked ?? el.value]),
    lost: () => lost++,
    now: () => clock,
    joined: () => online,
  })
})

test("sends each input typed into, as it was, once the page is given back", () => {
  const f = form("f")
  const [a, b, c] = ["a", "b", "c"].map(name => input(f, name, "Before"))
  const tick = input(f, "tick", "on", {type: "checkbox", checked: false})
  typing.undecided()
  type(a, "Typed")
  type(b, "Typed too")
  tick.checked = true
  typing.typed(tick)
  typing.undecided()
  assert.deepEqual(sent, [])

  // Drawn over by the patch that gives the page back.
  a.value = "Before"
  tick.checked = false
  typing.decided()
  assert.deepEqual(sent, [["a", "Typed"], ["b", "Typed too"], ["tick", true]])
  assert.equal(c.value, "Before")
  assert.equal(lost, 0)
  typing.decided()
  assert.equal(sent.length, 3)
})

test("and the change that found the session unjudged, but no older one", () => {
  const f = form("f")
  type(input(f, "old", ""), "Taken long ago")
  clock = 20_000
  type(input(f, "first", ""), "Dropped")
  clock = 21_000
  typing.undecided()
  typing.decided()
  assert.deepEqual(sent, [["first", "Dropped"]])
})

test("nothing for an input no change event belongs to, or that another script sends", () => {
  const plain = form("plain", {})
  const editor = form("editor", {"phx-change": "validate"}, {querySelector: () => ({})})
  typing.undecided()
  type(input(plain, "a", ""), "Typed")
  type(input(editor, "b", ""), "Typed")
  type(input(form("f"), "", ""), "No name")
  type(input(form("f"), "file", "", {type: "file"}), "x")
  typing.decided()
  assert.deepEqual(sent, [])
})

test("finds them on the page of a new process, and says so when it can't", () => {
  const f = form("f")
  const byName = input(f, "a", "Before")
  const byId = input(f, "b", "Before", {id: "b"})
  const gone = input(f, "gone", "Before", {id: "gone"})
  typing.undecided()
  for (const el of [byName, byId, gone]) type(el, "Typed")
  for (const el of page.inputs) el.isConnected = false
  page.inputs = []
  input(f, "a", "Before")
  input(f, "b", "Before", {id: "b"})
  typing.rejoined()
  assert.deepEqual(sent, [["a", "Typed"], ["b", "Typed"]])
  assert.equal(lost, 1)
})

test("of a group of radios only the last one chosen is sent", () => {
  const f = form("f")
  const [a, b] = ["a", "b"].map(value => input(f, "who", value, {type: "radio"}))
  const other = input(f, "other", "x", {type: "radio"})
  choose(a)
  choose(b)
  choose(a)
  typing.undecided()
  typing.decided()
  assert.deepEqual(sent, [["who", true]])

  typing.undecided()
  choose(other)
  for (const el of [b, a, b, a]) choose(el)
  choose(b)
  choose(a)
  sent = []
  const [again, chosen] = [input(form("g"), "who", "a", {type: "radio"}), []]
  choose(again)
  // Drawn over by the patch that gives the page back.
  for (const el of [a, b, other, again]) el.checked = false
  typing.decided()
  for (const el of [a, b, other, again]) if (el.checked) chosen.push(el)
  assert.deepEqual(chosen, [a, other, again])
  assert.equal(sent.length, 3)
})

test("a radio finds its own place on the page of a new process", () => {
  const f = form("f")
  const [a, b] = ["a", "b"].map(value => input(f, "who", value, {type: "radio"}))
  typing.undecided()
  choose(b)
  for (const el of [a, b]) el.isConnected = false
  page.inputs = []
  const [, now] = ["a", "b"].map(value => input(f, "who", value, {type: "radio"}))
  typing.rejoined()
  assert.equal(now.checked, true)
  assert.deepEqual([sent, lost], [[["who", true]], 0])
})

test("inputs are sent in the order they were last typed into", () => {
  const f = form("f")
  const [standard, kind] = ["default", "kind"].map(name => input(f, name, ""))
  typing.undecided()
  type(standard, "1")
  type(kind, "number")
  type(standard, "2")
  typing.decided()
  assert.deepEqual(sent, [["kind", "number"], ["default", "2"]])
})

test("text still being typed into when the hold began goes with it, however old", () => {
  const a = input(form("f"), "a", "")
  type(a, "Typed")
  clock = 20_000
  document.activeElement = a
  typing.undecided()
  typing.decided()
  assert.deepEqual(sent, [["a", "Typed"]])
})

test("a change written at once goes back to what the server has, and is not sent", () => {
  for (const release of ["decided", "rejoined"]) {
    const f = form("f", AT_ONCE)
    const taken = input(f, "taken", "Before")
    const dropped = input(f, "dropped", "Before")
    const during = input(f, "during", "Before")
    const [on, off] = [true, false].map((checked, i) =>
      input(f, "columns[]", `c${i}`, {type: "checkbox", checked}),
    )
    assert.equal(type(taken, "Taken"), true)
    // Drawn by the server's answer.
    taken.defaultValue = "Taken"
    type(dropped, "Typed")
    typing.undecided()
    // LiveView does not hear of it, now or when its debounce would end.
    assert.equal(type(during, "Typed"), false)
    assert.equal(typing.blurred(during), false)
    off.checked = true
    on.checked = false
    typing.typed(off)
    lost = 0
    typing[release]()
    assert.deepEqual(sent, [])
    assert.deepEqual([taken.value, dropped.value, during.value], ["Taken", "Before", "Before"])
    assert.deepEqual([on.checked, off.checked], [true, false])
    assert.equal(lost, 1)
    assert.equal(typing.blurred(dropped), false)
    assert.equal(type(dropped, "Again"), true)
    assert.equal(typing.blurred(dropped), true)
    typing.left()
    page.inputs = []
  }
})

test("a form that is only not recovered is sent again, but not to a new process", () => {
  const key = input(form("f", {"phx-change": "check", "phx-auto-recover": "ignore"}), "key", "")
  typing.undecided()
  assert.equal(type(key, "Pasted"), true)
  assert.equal(typing.blurred(key), true)
  typing.decided()
  assert.deepEqual([key.value, sent, lost], ["Pasted", [["key", "Pasted"]], 0])
  typing.undecided()
  typing.rejoined()
  assert.deepEqual([sent.length, lost], [1, 1])
})

test("nor is anything said of one the server has taken in", () => {
  const a = input(form("f", AT_ONCE), "a", "Before")
  type(a, "Taken")
  a.defaultValue = "Taken"
  typing.undecided()
  typing.decided()
  assert.deepEqual([a.value, sent, lost], ["Taken", [], 0])
})

test("an input with such an event of its own is found, also in the content editor", () => {
  const editor = form("editor", {"phx-change": "validate"}, {querySelector: () => ({})})
  const parent = input(editor, "parent_id", "", element(AT_ONCE))
  typing.undecided()
  assert.equal(type(parent, "other"), false)
  typing.decided()
  assert.deepEqual([parent.value, sent, lost], ["", [], 1])
})

test("a select goes back to the choice the server drew", () => {
  const options = ["a", "b"].map(value => ({value, selected: value === "b", defaultSelected: value === "a"}))
  const select = input(form("f", AT_ONCE), "s", "b", {tagName: "SELECT", type: "select-one", options})
  typing.undecided()
  typing.typed(select)
  typing.decided()
  assert.deepEqual(options.map(option => option.selected), [true, false])
  assert.equal(lost, 1)
})

test("drafts only the process held are lost with it", () => {
  page.drafts = {}
  typing.undecided()
  typing.decided()
  assert.equal(lost, 0)
  typing.undecided()
  typing.rejoined()
  assert.equal(lost, 1)
  // An ordinary reconnect, with nothing on hold.
  typing.rejoined()
  assert.equal(lost, 1)
})

test("a page put on hold again before the answer keeps the text", () => {
  const a = input(form("f"), "a", "Before")
  typing.undecided()
  type(a, "Typed")
  typing.decided()
  typing.undecided()
  typing.decided()
  assert.deepEqual(sent, [["a", "Typed"], ["a", "Typed"]])
})

test("nothing follows the person to another page", () => {
  type(input(form("f"), "a", ""), "Typed")
  typing.undecided()
  typing.left()
  typing.rejoined()
  assert.deepEqual([sent, lost], [[], 0])
})

test("the event is the input's own or its form's, marked as sent again", () => {
  const value = {_resent: "true"}
  const command = el => JSON.parse(changeCommand(el))
  const f = form("f", {"phx-change": "edit", "phx-target": "3"})
  assert.deepEqual(command(input(f, "a", "")), [["push", {event: "edit", target: "3", value}]])
  const own = {...input(f, "b", ""), ...element({"phx-change": "draft"})}
  assert.deepEqual(command(own), [["push", {event: "draft", value}]])
  const js = JSON.stringify([["show", {to: "#x"}], ["push", {event: "edit", value: {id: 1}}]])
  assert.deepEqual(command(input(form("g", {"phx-change": js}), "c", "")), [
    ["show", {to: "#x"}],
    ["push", {event: "edit", value: {id: 1, ...value}}],
  ])
})

test("an input typed into counts until the person goes to another page", () => {
  assert.equal(typing.typedInto(), false)
  // Written already, or lost.
  type(input(form("g", AT_ONCE), "now", ""), "Typed")
  assert.equal(typing.typedInto(), false)
  const a = input(form("f"), "a", "")
  type(a, "Typed")
  assert.equal(typing.typedInto(), true)
  a.isConnected = false
  assert.equal(typing.typedInto(), false)
  a.isConnected = true
  typing.left()
  assert.equal(typing.typedInto(), false)
})

test("a page that was never joined keeps all of its typing, however old", () => {
  const settings = form("settings")
  const head = input(settings, "site[head]", "")
  type(head, "<meta>")
  clock += 60_000
  typing.undecided({all: true})
  head.value = ""
  typing.rejoined()
  assert.equal(head.value, "<meta>")
  assert.equal(sent.length, 1)
})

test("what is typed to search with need not count", () => {
  const f = form("filter")
  type(input(f, "q", "", {type: "search"}), "kiln")
  assert.equal(typing.typedInto(), true)
  assert.equal(typing.typedInto({refused: true}), false)
  type(input(f, "name", ""), "Kiln")
  assert.equal(typing.typedInto({refused: true}), true)
})

// A page that was joined, whose connection is then refused and later let in. The
// new process draws only what `draws` puts on its page.
const letInAfterRefusal = draws => {
  for (const el of page.inputs) el.isConnected = false
  page.inputs = []
  draws()
  typing.rejoined()
}

test("text in a form that only a click had opened is said to be lost after a refusal", () => {
  const edit = form("edit-webhook-1")
  type(input(edit, "webhook[url]", "", {id: "webhook_url"}), "https://example.com")
  typing.refused()
  letInAfterRefusal(() => {})
  assert.equal(lost, 1)

  // Said once: the next connection has nothing to do with it.
  typing.rejoined()
  assert.equal(lost, 1)
})

test("also when another form has an input of that id and name", () => {
  type(input(form("edit-webhook-1"), "webhook[url]", "", {id: "webhook_url"}), "https://example.com")
  typing.refused()
  letInAfterRefusal(() => input(form("new-webhook-form"), "webhook[url]", "", {id: "webhook_url"}))
  assert.equal(lost, 1)
})

test("and what is typed there while the connection is refused", () => {
  const url = input(form("edit"), "url", "")
  typing.refused()
  type(url, "https://example.com")
  letInAfterRefusal(() => {})
  assert.equal(lost, 1)
})

test("a form that came back has lost nothing, and LiveView sends it", () => {
  const settings = form("settings")
  type(input(settings, "name", "Before"), "Typed")
  type(input(settings, "q", "", {type: "search"}), "kiln")
  typing.refused()
  // The server may have put it in order.
  letInAfterRefusal(() => input(form("settings"), "name", "typed"))
  assert.deepEqual([lost, sent], [0, []])
})

test("unless LiveView does not recover it, and the text is not there", () => {
  for (const [id, attributes] of [["", {"phx-change": "edit"}], ["f", {"phx-change": "edit", "phx-auto-recover": "ignore"}]]) {
    const drawn = value => input(form(id, attributes), "a", value, {id: `${id}-a`})
    lost = 0
    type(drawn("Before"), "Typed")
    typing.refused()
    letInAfterRefusal(() => drawn("Before"))
    assert.equal(lost, 1)

    type(drawn("Before"), "Typed")
    typing.refused()
    letInAfterRefusal(() => drawn("Typed"))
    assert.equal(lost, 1)
  }
})

test("a form closed before the refusal, or a reconnect without one, says nothing", () => {
  const closed = input(form("edit"), "a", "")
  type(closed, "Typed")
  closed.isConnected = false
  typing.refused()
  letInAfterRefusal(() => {})
  assert.equal(lost, 0)

  type(input(form("edit"), "a", ""), "Typed")
  letInAfterRefusal(() => {})
  assert.equal(lost, 0)
})

test("text the process alone had is said to be lost after a refusal", () => {
  page.drafts = {}
  typing.refused()
  typing.rejoined()
  assert.equal(lost, 1)
})

test("a change to be written at once counts when nobody was there to take it", () => {
  const box = input(form("f", AT_ONCE), "on", "", {type: "text"})
  type(box, "sent")
  assert.equal(typing.typedInto({refused: true}), false)
  online = false
  type(box, "not sent")
  assert.equal(typing.typedInto({refused: true}), true)
  assert.equal(typing.typedInto(), false)
  typing.refused()
  letInAfterRefusal(() => {})
  assert.equal(lost, 1)
})

test("a page that was never joined does not put typing over what was changed since", () => {
  const settings = form("settings")
  const [mine, theirs] = ["a", "b"].map(name => input(settings, name, "Before"))
  type(mine, "Typed")
  type(theirs, "Typed")
  typing.undecided({all: true})
  // Drawn by the join.
  for (const [el, value] of [[mine, "Before"], [theirs, "Changed"]]) {
    noteRendered(el, {...el, defaultValue: value})
    el.value = value
  }
  typing.rejoined()
  assert.deepEqual(sent, [["a", "Typed"]])
  assert.equal(theirs.value, "Changed")
  assert.equal(lost, 1)
})

// What the server drew under an input in use, whose own value LiveView leaves alone.
const drawUnder = (el, value) => noteRendered(el, {...el, defaultValue: value})

test("a choice in use that never went out goes back to the server's, and is said to be lost", () => {
  // The parent of a page, and a form of settings that LiveView doesn't send again.
  const parent = input(form("content"), "parent", "A", {...element(AT_ONCE)})
  const settings = form("settings", {...AT_ONCE, "phx-auto-recover": "ignore"})
  const setting = input(settings, "setting", "A")
  online = false
  for (const el of [parent, setting]) {
    document.activeElement = el
    type(el, "B")
  }
  typing.refused()
  online = true
  drawUnder(parent, "A")
  drawUnder(setting, "C")
  typing.rejoined()
  assert.deepEqual([parent.value, setting.value], ["A", "C"])
  assert.deepEqual([lost, sent], [1, []])
  // Leaving them sends nothing, until they are used again.
  assert.deepEqual([typing.blurred(parent), typing.blurred(setting)], [false, false])
  type(parent, "B")
  assert.equal(typing.blurred(parent), true)
})

test("nothing is said of a choice in use that the server did take", () => {
  const parent = input(form("content"), "parent", "A", {...element(AT_ONCE)})
  document.activeElement = parent
  online = false
  type(parent, "B")
  typing.refused()
  online = true
  drawUnder(parent, "B")
  typing.rejoined()
  assert.equal(parent.value, "B")
  assert.deepEqual([lost, sent], [0, []])
  assert.equal(typing.blurred(parent), true)
})

test("text in use that LiveView doesn't send again is said to be lost, and stays", () => {
  const note = input(form("f", {"phx-change": "edit", "phx-auto-recover": "ignore"}), "note", "Old")
  document.activeElement = note
  type(note, "Typed")
  typing.refused()
  drawUnder(note, "Old")
  typing.rejoined()
  assert.equal(note.value, "Typed")
  assert.equal(lost, 1)
})

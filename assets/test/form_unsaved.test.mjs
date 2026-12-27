// What the content editor's page tells the next server process it holds
// unsaved (#3972).
// Run: `npm test` in assets/.
import {beforeEach, test} from "node:test"
import assert from "node:assert/strict"

import {
  FormUnsaved,
  editorPage,
  forgetText,
  hasUnsaved,
  isAway,
  noteRendered,
  trackText,
} from "../js/form_unsaved.js"

const listeners = {}

beforeEach(() => {
  globalThis.document = {activeElement: null}
  globalThis.window = {
    addEventListener: (name, fn) => (listeners[name] = fn),
    removeEventListener: () => {},
  }
})

// An input as the server rendered it.
const input = (name, value, attrs = {}) => ({
  tagName: "INPUT",
  type: "text",
  name,
  value,
  defaultValue: value,
  dataset: {},
  validity: {},
  isConnected: true,
  matches: () => false,
  hasAttribute: () => false,
  closest: () => null,
  cloneNode: () => ({}),
  ...attrs,
})

const box = (name, value, on) => ({
  ...input(name, value, {type: "checkbox"}),
  checked: on,
  defaultChecked: on,
})

const select = (name, chosen, values, attrs = {}) => ({
  ...input(name, chosen),
  tagName: "SELECT",
  options: values.map(value => ({
    value,
    selected: value === chosen,
    defaultSelected: value === chosen,
  })),
  ...attrs,
})

const page = (elements, {dirty = false, slugTyped = false, structure = []} = {}) => {
  const on = {}
  const form = {dataset: {dirty: String(dirty)}, structure, addEventListener: (name, fn) => (on[name] = fn), removeEventListener() {}}
  const hidden = {dataset: {slugTyped: String(slugTyped)}, form}
  form.querySelectorAll = () => form.structure.map(id => ({dataset: {blockId: id}}))
  form.querySelector = selector => (selector === "#form-unsaved" ? hidden : null)
  form.set = list => {
    list.forEach(el => (el.form = form))
    form.elements = [...list]
    list.forEach(el => el.name && (form.elements[el.name] ||= el))
  }
  form.set(elements)
  const hook = {...FormUnsaved, el: hidden, handleEvent: (name, fn) => (on[name] = fn)}
  hook.mounted()
  const list = () => (hook.write(), JSON.parse(hidden.value))
  return {form, hidden, hook, list, fire: (name, detail) => on[name](detail)}
}

// One patch as LiveView runs it, for the inputs named.
const patch = (form, changes, {dirty = false} = {}) => {
  form.dataset.dirty = String(dirty)
  for (const [el, value] of changes) {
    noteRendered(el, {...el, value, defaultValue: value})
    if (document.activeElement !== el) el.value = value
  }
  listeners["phx:update"]()
}

test("a page as rendered holds nothing unsaved", () => {
  const {form, list} = page([
    input("form[title]", "Alpha"),
    box("form[noindex]", "true", false),
    select("form[locale]", null, ["en", "es"]),
  ])
  assert.deepEqual(list(), {names: [], focused: null, texts: {}, structure: null})
  assert.equal(hasUnsaved(form), false)
})

test("what was typed is named, whether it still has focus or not", () => {
  const title = input("form[title]", "Alpha")
  const quote = input("form[blocks][0][citation]", "")
  const {form, list} = page([title, quote])
  title.value = "Typed"
  quote.value = "Typed too"
  document.activeElement = quote
  assert.deepEqual(list().names, ["form[title]", "form[blocks][0][citation]"])
  assert.equal(list().focused, "form[blocks][0][citation]")
  assert.equal(hasUnsaved(form), true)
})

test("text the server has and has not saved stays unsaved until a clean patch", () => {
  const title = input("form[title]", "Alpha")
  const {form, list} = page([title])
  title.value = "Typed"
  patch(form, [[title, "Typed"]], {dirty: true})
  assert.deepEqual(list().names, ["form[title]"])
  patch(form, [[title, "Typed"]])
  assert.deepEqual(list().names, [])
})

test("typing past the save that came in counts", () => {
  const title = input("form[title]", "Alpha")
  const {form, list} = page([title])
  document.activeElement = title
  title.value = "Typed on"
  patch(form, [[title, "Typed"]])
  assert.deepEqual(list().names, ["form[title]"])
})

test("a value the server stored otherwise under the caret is not unsaved", () => {
  const title = input("form[title]", "Typed ", {form: {dataset: {}}})
  title.defaultValue = "Typed "
  const {form, list} = page([title])
  document.activeElement = title
  patch(form, [[title, "Typed "]])
  assert.deepEqual(list().names, [])
})

test("a cleared box, a choice and a removed row count, a disabled input does not", () => {
  const tag = box("form[tag_ids][]", "a", true)
  const locale = select("form[locale]", "en", ["en", "es"])
  const row = input("form[custom_fields][links][0][url]", "x")
  const locked = input("form[seo_title]", "Shared", {matches: () => true})
  const {form, list} = page([tag, locale, row, locked])
  tag.checked = false
  locale.options.forEach(option => (option.selected = option.value === "es"))
  locked.value = "Changed"
  form.set([tag, locale, locked])
  assert.deepEqual(list().names, [
    "form[tag_ids][]",
    "form[locale]",
    "form[custom_fields][links][0][url]",
  ])
})

test("a date is compared as an instant, with the saved one its host gives", () => {
  const host = {dataset: {savedValue: "2099-01-01 10:00:00.000000Z"}}
  const date = input("form[scheduled_at]", "2099-01-01T10:00:00.000Z", {
    type: "hidden",
    hasAttribute: name => name === "data-utc-input",
    closest: () => host,
  })
  const {list} = page([date])
  assert.deepEqual(list().names, [])
  date.value = "2099-01-02T10:00:00.000Z"
  assert.deepEqual(list().names, ["form[scheduled_at]"])
})

test("the form's own plumbing and a rich-text block's HTML copy are left out", () => {
  const plumbing = ["_touched", "id", "legacy_html"].map(key => input(`form[blocks][0][${key}]`, "a"))
  const {list} = page([...plumbing, input("_kiln_ref_q[related]", ""), input("tag_filter", "")])
  plumbing.forEach(el => (el.value = "b"))
  assert.deepEqual(list().names, [])
})

test("a slug that follows the title is not the person's; one they typed is", () => {
  const slug = input("form[slug]", "alpha")
  const title = input("form[title]", "Alpha")
  const {form, list} = page([title, slug])
  title.value = "Beta"
  patch(form, [[title, "Beta"], [slug, "beta"]], {dirty: true})
  assert.deepEqual(list().names, ["form[title]"])
  slug.value = "mine"
  assert.deepEqual(list().names, ["form[title]", "form[slug]"])

  const own = input("form[slug]", "alpha")
  const typed = page([own], {slugTyped: true})
  own.value = "mine"
  patch(typed.form, [[own, "mine"]], {dirty: true})
  assert.deepEqual(typed.list().names, ["form[slug]"])
})

test("a panel with state of its own counts as long as it is open", () => {
  const box = input("_kiln_ref_new[author][title]", "")
  const {form, list} = page([input("form[title]", "Alpha")])
  form.set([...form.elements, box])
  patch(form, [])
  box.value = "New author"
  patch(form, [[box, "New author"]])
  assert.deepEqual(list().names, ["_kiln_ref_new[author][title]"])
  form.set(form.elements.filter(el => el !== box))
  assert.deepEqual(list().names, [])
})

test("blocks that are not the saved ones are listed in order", () => {
  const {form, list} = page([], {structure: ["a", "b"]})
  form.structure = ["b", "a"]
  assert.deepEqual(list().structure, ["b", "a"])
  assert.equal(hasUnsaved(form), true)
  patch(form, [])
  assert.equal(list().structure, null)
})

test("a form that appears unsaved has everything in it unsaved", () => {
  const {list} = page([input("form[title]", "First words")], {dirty: true, structure: ["a"]})
  assert.deepEqual(list().names, ["form[title]"])
  assert.deepEqual(list().structure, ["a"])
})

test("a page whose list the hook never wrote has nothing to warn of", () => {
  assert.equal(hasUnsaved({querySelector: () => ({value: "unknown"})}), false)
  assert.equal(hasUnsaved({querySelector: () => null}), false)
})

// ── Between two server processes ────────────────────────────────────────────

const live = (inputs = []) => {
  globalThis.FormData = class {
    *[Symbol.iterator]() {}
  }
  const sent = []
  const built = page(inputs)
  const {form, hidden, hook} = built
  const stamp = {value: "a-3-d"}
  form.id = "page-editor"
  form.isConnected = true
  form.fire = built.fire
  form.querySelector = at => (at === "#form-unsaved" ? hidden : stamp)
  Object.assign(hidden.dataset, {versions: '{"editor":2,"markdown":0,"dates":{"unpublish_at":1}}'})
  hook.destroyed()
  hook.pushEvent = event => (sent.push(event), Promise.resolve())
  hook.mounted()
  const pending = new Set()
  const view = {querySelector: () => hidden, phxPrivate: {view: {pendingForms: pending}}}
  const back = async value => {
    stamp.value = value
    listeners["phx:update"]()
    await Promise.resolve()
    await new Promise(resolve => setTimeout(resolve))
  }
  return {...built, sent, stamp, pending, view, back}
}

test("only a page that was live says which one it was", async () => {
  const {hidden, view, back} = live()
  assert.deepEqual(editorPage({querySelector: () => null}), {})
  assert.deepEqual(editorPage(undefined), {})
  assert.deepEqual(editorPage(view), {
    editor: {nonces: ["a"], editor: 2, markdown: 0, dates: {unpublish_at: 1}},
  })
  await back("b-0-d")
  assert.deepEqual(editorPage(view).editor.nonces, ["b", "a"])
  hidden.value = "unknown"
  assert.deepEqual(editorPage(view), {})
})

test("a replay without an answer goes out again, a few times", async () => {
  const {form, view, pending, sent, back} = live()
  form.structure = ["new"]
  for (const again of [true, true, true, false]) {
    pending.add("page-editor")
    editorPage(view)
    assert.equal(!pending.has("page-editor"), again)
  }
  // LiveView has put the saved record on screen.
  form.structure = []
  await back("b-0-d")
  assert.deepEqual(sent, ["recover_failed"])
  // The next drop starts over.
  assert.equal(pending.has("page-editor"), false)
  form.structure = ["newer"]
  pending.add("page-editor")
  editorPage(view)
  assert.equal(pending.has("page-editor"), false)
})

test("nothing is said of a replay that was answered, or had nothing in it", async () => {
  const {form, hidden, view, sent, back} = live()
  editorPage(view)
  await back("b-0-d")
  form.structure = ["new"]
  editorPage(view)
  hidden.dataset.replayed = "true"
  await back("c-0-d")
  assert.deepEqual(sent, [])
})

test("without an answer, only what is gone from the page is lost", async () => {
  const title = input("form[title]", "Before")
  const {form, view, sent, back} = live([title])
  title.value = "Mine"
  editorPage(view)
  // Typed after the page asked for the new process.
  title.value = "Mine, all of it"
  form.fire("input")
  await back("b-0-d")
  assert.deepEqual(sent, [])

  editorPage(view)
  title.value = "Before"
  await back("c-0-d")
  assert.deepEqual(sent, ["recover_failed"])
})

test("typing between the ask and the answer can be lost too", async () => {
  const title = input("form[title]", "Before")
  const {form, view, sent, back} = live([title])
  editorPage(view)
  title.value = "Mine"
  form.fire("input")
  title.value = "Before"
  await back("b-0-d")
  assert.deepEqual(sent, ["recover_failed"])
})

test("documents too long for one message are left out, and nothing else", t => {
  const title = input("form[title]", "Before")
  const {form, hidden, list, view} = live([title])
  let doc = "a"
  globalThis.FormData = class {
    *[Symbol.iterator]() {
      yield ["_form_unsaved", hidden.value]
    }
  }
  const text = {
    el: {dataset: {blockId: "b1"}, closest: () => form},
    editor: {getJSON: () => doc},
    unsavedText: () => true,
  }
  trackText(text)
  t.after(() => forgetText(text))
  title.value = "Mine"
  editorPage(view)
  assert.deepEqual(list().texts, {b1: "a"})
  doc = "ж".repeat(1_200_000)
  assert.deepEqual(list().texts, {})
  assert.deepEqual(list().names, ["form[title]"])
  doc = "a".repeat(1_200_000)
  assert.equal(list().texts.b1, doc)
})

test("rich text counts until it is saved, and is listed while the page is away", async () => {
  const {form, list, view, back} = live()
  const text = {
    el: {dataset: {blockId: "b1"}, closest: () => form},
    editor: {getJSON: () => ({type: "doc"})},
    unsavedText: () => true,
  }
  trackText(text)
  assert.equal(hasUnsaved(form), true)
  assert.deepEqual(list().texts, {})
  editorPage(view)
  assert.equal(isAway(), true)
  assert.deepEqual(list().texts, {b1: {type: "doc"}})
  await back("b-0-d")
  assert.equal(isAway(), false)
  assert.deepEqual(list().texts, {})
  text.unsavedText = () => false
  assert.equal(hasUnsaved(form), false)
  forgetText(text)
})

test("focus moving is enough to rewrite the list", () => {
  const title = input("form[title]", "Before")
  const {hidden, fire} = page([title])
  document.activeElement = title
  title.value = "Mine"
  fire("change")
  assert.equal(JSON.parse(hidden.value).focused, "form[title]")
  document.activeElement = null
  fire("focusout")
  assert.equal(JSON.parse(hidden.value).focused, null)
})

test("custom fields and columns may be called id or legacy_html", () => {
  const names = [
    "form[custom_fields][id]",
    "form[custom_fields][legacy_html]",
    "form[custom_fields][rows][0][id]",
  ]
  const inputs = [...names, "form[blocks][0][id]", "form[blocks][0][legacy_html]"].map(name =>
    input(name, "a"),
  )
  const {list} = page(inputs)
  inputs.forEach(el => (el.value = "b"))
  assert.deepEqual(list().names, names)
})

test("a panel's half-written text counts though the server has it", () => {
  for (const name of ["comment_body", "new_category_name"]) {
    const box = input(name, "")
    const {form, list} = page([box])
    box.value = "Half a"
    patch(form, [[box, "Half a"]])
    assert.deepEqual(list().names, [name])
    box.value = ""
    assert.deepEqual(list().names, [])
  }
})

const choose = (el, value) => el.options.forEach(option => (option.selected = option.value === value))

test("a choice for a new task or a release counts, a default does not", () => {
  const due = input("task_due_on", "")
  const who = select("task_assignee_id", null, ["", "ann"])
  const done = select("task_auto_complete", "", ["", "true"])
  const release = select("release_target", null, ["spring", "summer"])
  const action = select("release_action", "publish", ["publish", "unpublish"])
  const {form, list} = page([due, who, done, release, action])
  assert.deepEqual(list().names, [])

  due.value = "2026-12-24"
  choose(who, "ann")
  choose(done, "true")
  choose(release, "summer")
  choose(action, "unpublish")
  const names = [
    "task_due_on",
    "task_assignee_id",
    "task_auto_complete",
    "release_target",
    "release_action",
  ]
  assert.deepEqual(list().names, names)

  // The server has the choice now, and marks it, but nothing saved it.
  noteRendered(release, select("release_target", "summer", ["spring", "summer"]))
  listeners["phx:update"]()
  form.dataset.dirty = "false"
  assert.deepEqual(list().names, names)
})

test("another default from the server is no choice", () => {
  const release = select("release_target", null, ["spring", "summer"])
  const {list} = page([release])
  const next = select("release_target", null, ["autumn", "spring"])
  noteRendered(release, next)
  release.options = next.options
  listeners["phx:update"]()
  assert.deepEqual(list().names, [])
})

// A block's discussion has a new-task panel of its own, with a date filled in.
test("a second panel with inputs of the same name says nothing by itself", () => {
  const due = input("task_due_on", "")
  const {form, list} = page([due])
  const second = input("task_due_on", "2026-12-28")
  form.set([due, second])
  listeners["phx:update"]()
  assert.deepEqual(list().names, [])
  second.value = "2026-12-31"
  assert.deepEqual(list().names, ["task_due_on"])
})

test("asked for it, the page sends everything once, with the documents in full", () => {
  const title = input("form[title]", "Alpha")
  const note = input("task_note", "", {getAttribute: name => (name === "phx-change" ? "note" : null)})
  const {form, hidden, hook, fire} = page([title, note])
  title.getAttribute = () => null
  const sent = []
  hook.liveSocket = {
    execJS: (el, js, type) => sent.push([el === hidden ? JSON.parse(hidden.value) : el.name, js, type]),
  }
  const text = {
    el: {closest: () => form, dataset: {blockId: "a"}},
    editor: {getJSON: () => ({type: "doc"})},
    unsavedText: () => true,
    sendAgain: () => sent.push("text"),
  }
  trackText(text)
  title.value = "Typed"
  note.value = "Typed too"

  fire("kiln:undecided", {send_again: false})
  assert.equal(sent.length, 0)

  fire("kiln:undecided", {send_again: true})
  const [[list, js, type], own, last] = sent
  assert.deepEqual(list.names, ["form[title]", "task_note"])
  assert.deepEqual(list.texts, {a: {type: "doc"}})
  assert.deepEqual([js, type], ['[["push",{"event":"recover_form"}]]', "change"])
  assert.deepEqual(own, ["task_note", '[["push",{"event":"note"}]]', "change"])
  assert.equal(last, "text")
  // Every document in full is not for every keystroke.
  assert.deepEqual(JSON.parse(hidden.value).texts, {})
  forgetText(text)
})

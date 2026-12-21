// What the content editor's page tells the next server process it holds
// unsaved (#3972).
// Run: `npm test` in assets/.
import {beforeEach, test} from "node:test"
import assert from "node:assert/strict"

import {FormUnsaved, editorPage, hasUnsaved, noteRendered} from "../js/form_unsaved.js"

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
  const form = {dataset: {dirty: String(dirty)}, structure, addEventListener() {}}
  const hidden = {dataset: {slugTyped: String(slugTyped)}, form}
  form.querySelectorAll = () => form.structure.map(id => ({dataset: {blockId: id}}))
  form.querySelector = selector => (selector === "#form-unsaved" ? hidden : null)
  form.set = list => {
    list.forEach(el => (el.form = form))
    form.elements = [...list]
    list.forEach(el => el.name && (form.elements[el.name] ||= el))
  }
  form.set(elements)
  const hook = {...FormUnsaved, el: hidden}
  hook.mounted()
  return {form, list: () => (hook.write(), JSON.parse(hidden.value))}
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
  assert.deepEqual(list(), {names: [], focused: null, structure: null})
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

test("only a page that was live says which one it was", () => {
  const dataset = {versions: '{"editor":2,"markdown":0,"dates":{"unpublish_at":1}}'}
  const list = {value: "unknown", dataset, form: {querySelector: () => ({value: "abc-3-d"})}}
  const view = {querySelector: () => list}
  assert.deepEqual(editorPage(view), {})
  assert.deepEqual(editorPage({querySelector: () => null}), {})
  assert.deepEqual(editorPage(undefined), {})
  list.value = "{}"
  assert.deepEqual(editorPage(view), {
    editor: {nonce: "abc", editor: 2, markdown: 0, dates: {unpublish_at: 1}},
  })
})

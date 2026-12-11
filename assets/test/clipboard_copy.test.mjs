// The shared Clipboard hook's failure path (#2348), against fake clipboards
// and a fake DOM. Run: `npm test` in assets/.
import {test} from "node:test"
import assert from "node:assert/strict"

import {copyText, findShownText, selectShownText} from "../js/clipboard_copy.js"

// A tiny element tree: enough of the DOM for the hook's lookups.
function el(tagName, {value, text, dataset = {}, children = []} = {}) {
  const node = {
    tagName,
    value,
    dataset,
    children,
    parentElement: null,
    focused: false,
    selected: false,
    get textContent() {
      return text !== undefined ? text : this.children.map(c => c.textContent).join("")
    },
    querySelectorAll(_selector) {
      const out = []
      const walk = n => n.children.forEach(c => { if (c.tagName !== "DIV" && c.tagName !== "BUTTON") out.push(c); walk(c) })
      walk(this)
      return out
    },
    contains(other) {
      return other === this || this.children.some(c => c.contains(other))
    },
    focus() { this.focused = true },
    select() { this.selected = true },
  }
  children.forEach(c => { c.parentElement = node })
  return node
}

const fakeDoc = ({execResult = false, query = {}} = {}) => {
  const doc = {
    appended: [],
    execCalls: 0,
    body: {appendChild(n) { doc.appended.push(n) }},
    createElement(tag) {
      return {tag, style: {}, attrs: {}, setAttribute(k, v) { this.attrs[k] = v }, select() {}, remove() { this.removed = true }}
    },
    execCommand(cmd) {
      doc.execCalls++
      assert.equal(cmd, "copy")
      return execResult
    },
    querySelector(sel) { return query[sel] || null },
    createRange() {
      return {selectNodeContents(n) { this.node = n }}
    },
  }
  return doc
}

const fakeWin = () => {
  const ranges = []
  return {ranges, getSelection: () => ({removeAllRanges() { ranges.length = 0 }, addRange(r) { ranges.push(r) }})}
}

test("a granted write copies without touching the legacy path", async () => {
  const written = []
  const doc = fakeDoc()
  const ok = await copyText("s3cret", {clipboard: {writeText: async t => { written.push(t) }}, doc})

  assert.equal(ok, true)
  assert.deepEqual(written, ["s3cret"])
  assert.equal(doc.execCalls, 0)
})

test("a refused write falls back to execCommand and reports its result", async () => {
  const refused = {writeText: async () => { throw new Error("NotAllowedError") }}
  const button = {focused: false, focus() { this.focused = true }}

  const good = fakeDoc({execResult: true})
  assert.equal(await copyText("x", {clipboard: refused, doc: good, restoreFocus: button}), true)
  assert.equal(good.appended[0].value, "x")
  assert.equal(good.appended[0].removed, true, "the scratch textarea is removed")
  assert.equal(button.focused, true, "focus goes back to the button")

  const bad = fakeDoc({execResult: false})
  assert.equal(await copyText("x", {clipboard: refused, doc: bad}), false)
})

test("no navigator.clipboard at all (an older browser, plain HTTP) is a failure, not a throw", async () => {
  assert.equal(await copyText("x", {clipboard: undefined, doc: fakeDoc()}), false)
  assert.equal(await copyText("x", {clipboard: undefined, doc: {}}), false)

  const throwing = fakeDoc()
  throwing.execCommand = () => { throw new Error("SecurityError") }
  assert.equal(await copyText("x", {clipboard: undefined, doc: throwing}), false)
})

test("finds and selects a read-only input that shows the copied value", () => {
  const input = el("INPUT", {value: "<iframe src=x>"})
  const button = el("BUTTON", {text: "Copy"})
  el("DIV", {children: [input, button]})

  assert.equal(findShownText(button, "<iframe src=x>", fakeDoc()), input)
  assert.equal(selectShownText(button, "<iframe src=x>", fakeDoc(), fakeWin()), true)
  assert.equal(input.focused && input.selected, true)
})

test("selects a code element's text, looking up past the button's own wrapper", () => {
  // The mail DNS row: <li><div><code>host</code><button/></div><code>value</code></li>
  const host = el("CODE", {text: "example.com"})
  const value = el("CODE", {text: "\n  v=spf1 include:x ~all\n"})
  const button = el("BUTTON", {text: "Copy value"})
  el("LI", {children: [el("DIV", {children: [host, button]}), value]})

  const win = fakeWin()
  assert.equal(selectShownText(button, "v=spf1 include:x ~all", fakeDoc(), win), true)
  assert.equal(win.ranges[0].node, value)
})

test("data-clipboard-select names the element outright", () => {
  const target = el("PRE", {text: "anything"})
  const button = el("BUTTON", {dataset: {clipboardSelect: "#snippet"}})
  el("DIV", {children: [button]})

  assert.equal(findShownText(button, "other", fakeDoc({query: {"#snippet": target}})), target)
})

test("nothing to select when the text is not on screen", () => {
  const button = el("BUTTON", {text: "Copy"})
  el("DIV", {children: [el("SPAN", {text: "unrelated"}), button]})

  assert.equal(selectShownText(button, "s3cret", fakeDoc(), fakeWin()), false)
  assert.equal(findShownText(button, "", fakeDoc()), null)
})

// The parts of the confirmation dialog that need no browser: which words are the
// title, and whether a control still does what it did when the question was
// asked. Opening, focus and Escape are in e2e/tests/confirm_dialog.spec.js.
// Run: `npm test` in assets/.
import {test} from "node:test"
import assert from "node:assert/strict"

import {effectOf, splitMessage} from "../js/confirm_dialog.js"

test("the opening question is the title and the rest the body", () => {
  assert.deepEqual(splitMessage("Delete this redirect? The old URL will 404.", "Delete redirect"), {
    title: "Delete this redirect?",
    body: "The old URL will 404.",
  })
  assert.deepEqual(splitMessage("Delete this funnel?", "Delete funnel"), {
    title: "Delete this funnel?",
    body: "",
  })
})

test("a line break after the question starts the body", () => {
  const {title, body} = splitMessage("Forget the key ab12? This is final.\n\nIt is revoked.", "Forget key")
  assert.equal(title, "Forget the key ab12?")
  assert.equal(body, "This is final.\n\nIt is revoked.")
})

test("a question mark inside a quoted name doesn't end the question", () => {
  assert.equal(splitMessage("Move “Who? Me” to trash? Gone.", "x").title, "Move “Who? Me” to trash?")
  assert.equal(
    splitMessage("Supprimer « Qui ? Moi » ? C'est définitif.", "x").title,
    "Supprimer « Qui ? Moi » ?",
  )
  assert.equal(splitMessage("Remove /a?b=1 from the list? It returns.", "x").title, "Remove /a?b=1 from the list?")
})

test("Spanish questions split too", () => {
  assert.equal(splitMessage("¿Eliminar este menú? No se puede deshacer.", "x").title, "¿Eliminar este menú?")
})

test("a message with nothing to use as a title goes under the action's name", () => {
  const stuck = "Only do this if the release is stuck. It releases the claim."
  assert.deepEqual(splitMessage(stuck, "Release claim"), {title: "Release claim", body: stuck})

  const long = `${"word ".repeat(60)}?`
  assert.deepEqual(splitMessage(long, "Move values"), {title: "Move values", body: long})
})

const control = attributes => ({
  attributes: Object.entries(attributes).map(([name, value]) => ({name, value})),
})

test("a node reused for another row has another effect", () => {
  const row = control({"phx-click": "delete", "phx-value-id": "1", class: "btn"})
  assert.notEqual(effectOf(row), effectOf(control({"phx-click": "delete", "phx-value-id": "2", class: "btn"})))
})

test("looks and order of attributes don't matter", () => {
  assert.equal(
    effectOf(control({"phx-click": "delete", "phx-value-id": "1", class: "btn"})),
    effectOf(control({class: "btn phx-click-loading", "phx-value-id": "1", "phx-click": "delete", "aria-label": "x"})),
  )
})

test("new words in the question count, since they are what was agreed to", () => {
  assert.notEqual(
    effectOf(control({"phx-click": "delete", "data-confirm": "Delete? 1 page uses it."})),
    effectOf(control({"phx-click": "delete", "data-confirm": "Delete? 2 pages use it."})),
  )
})

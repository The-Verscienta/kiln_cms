// The step arithmetic of multi-step public forms (#2266): which step Back
// and Next go to when the form's conditions hide whole steps, what the
// progress line says, and where a refused submission reopens the form.
// The DOM wiring is covered in a browser (e2e/tests/form_steps.spec.js).
// Run: `npm test` in assets/.
import {test} from "node:test"
import assert from "node:assert/strict"

import {nextStep, prevStep, isFirst, isLast, progressText, startStep} from "../js/form_steps.js"

const none = [false, false, false]

test("next and back move one step at a time and stop at the ends", () => {
  assert.equal(nextStep(0, none), 1)
  assert.equal(nextStep(1, none), 2)
  assert.equal(nextStep(2, none), 2)
  assert.equal(prevStep(2, none), 1)
  assert.equal(prevStep(0, none), 0)
})

test("a step whose fields are all hidden is skipped both ways", () => {
  const middle = [false, true, false]
  assert.equal(nextStep(0, middle), 2)
  assert.equal(prevStep(2, middle), 0)
})

test("the last shown step is last even with hidden steps after it", () => {
  const tail = [false, false, true, true]
  assert.ok(isLast(1, tail))
  assert.ok(!isLast(0, tail))
  assert.ok(isFirst(0, tail))
  assert.ok(isFirst(1, [true, false, false]))
})

test("progress counts only the steps that are shown", () => {
  const template = "Step %{current} of %{total}"
  assert.equal(progressText(template, 0, none), "Step 1 of 3")
  assert.equal(progressText(template, 2, none), "Step 3 of 3")
  assert.equal(progressText(template, 2, [false, true, false]), "Step 2 of 2")
})

test("progress keeps a translated template's word order", () => {
  assert.equal(progressText("%{total} : étape %{current}", 1, none), "3 : étape 2")
})

test("the form opens on the step the server names after a refusal", () => {
  assert.equal(startStep("2", none), 2)
  assert.equal(startStep(undefined, none), 0)
  assert.equal(startStep("", none), 0)
  assert.equal(startStep("7", none), 0)
  assert.equal(startStep("-1", none), 0)
  assert.equal(startStep("x", none), 0)
})

test("a named step that is hidden opens the next shown one, else the one before", () => {
  assert.equal(startStep("1", [false, true, false]), 2)
  assert.equal(startStep("2", [false, false, true]), 1)
  assert.equal(startStep(undefined, [true, false]), 1)
})

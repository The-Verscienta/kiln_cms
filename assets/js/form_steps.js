// Multi-step public forms (#2266): shows one step of a form at a time.
//
// The server draws a form split by page breaks
// (`KilnCMSWeb.BlockComponents.public_form/1`) with `data-kiln-steps` and
// every step as a `<fieldset data-kiln-step>` headed by an `<h2 tabindex=-1>`.
// With no script every step shows, the Back/Next bar (`data-kiln-step-nav`)
// and the progress line (`data-kiln-step-progress`) stay hidden, and the
// submit button (inside `data-kiln-step-final`) follows the last step.
//
// Once this runs:
//   * only the current step shows; Back and Next move between steps and put
//     focus on the new step's heading, and the progress line (aria-live)
//     says "Step 2 of 3";
//   * Next checks the current step's controls with the Constraint Validation
//     API and stays, reporting the first problem, when one is invalid;
//   * a step whose fields `form_enhance.js` has all hidden (their conditions
//     don't hold) is skipped. Its controls are disabled, so they are never
//     validated or posted;
//   * the submit button and the human-verification widget show on the last
//     step only. Enter in a field of an earlier step moves to the next step
//     instead of submitting, and a submit re-checks every step first, so
//     the browser never refuses over a control it can't show;
//   * after a refused submission the form opens the step the server names
//     (`data-kiln-step-open`), the first with an error; a link in the error
//     summary opens the step holding its field before the browser follows it.
//
// Plain DOM, no LiveView: it runs on dead-rendered pages only, loaded through
// `challenge_static.js`. Inside a LiveView (a preview) every step stays shown.
//
// The step arithmetic below is pure, so `node --test` loads it as it is
// (assets/test/form_steps.test.mjs).

// The index of the next step after `current` that is not skipped, or
// `current` when there is none. `skipped` is a list of booleans, one per step.
export function nextStep(current, skipped) {
  for (let i = current + 1; i < skipped.length; i++) {
    if (!skipped[i]) return i
  }
  return current
}

// The index of the step before `current` that is not skipped, or `current`.
export function prevStep(current, skipped) {
  for (let i = current - 1; i >= 0; i--) {
    if (!skipped[i]) return i
  }
  return current
}

// Whether `current` is the last step that is not skipped.
export function isLast(current, skipped) {
  return nextStep(current, skipped) === current
}

// Whether `current` is the first step that is not skipped.
export function isFirst(current, skipped) {
  return prevStep(current, skipped) === current
}

// "Step 2 of 3", counting only the steps that are not skipped. `template`
// carries `%{current}` and `%{total}` (gettext, filled here).
export function progressText(template, current, skipped) {
  const shown = skipped.map((s, i) => (s ? -1 : i)).filter((i) => i >= 0)
  const position = shown.indexOf(current)
  return String(template)
    .replace("%{current}", String(position < 0 ? 1 : position + 1))
    .replace("%{total}", String(Math.max(shown.length, 1)))
}

// Where to start: the step the server named, when it is a valid index,
// else the first; a skipped one moves forward (or back) to a shown step.
export function startStep(named, skipped) {
  const total = skipped.length
  let start = Number.parseInt(named, 10)
  if (!Number.isInteger(start) || start < 0 || start >= total) start = 0
  if (!skipped[start]) return start
  const forward = nextStep(start, skipped)
  return forward !== start ? forward : prevStep(start, skipped)
}

// --- DOM -----------------------------------------------------------------------

const CONTROLS = "input, select, textarea"

// A step is skipped when it has field cells and every one is hidden: by its
// condition (`hidden`), or because it is a hidden-type field (class `hidden`).
function skippedSteps(steps) {
  return steps.map((step) => {
    const cells = Array.from(step.querySelectorAll("[data-kiln-field]"))
    if (cells.length === 0) return false
    return cells.every((cell) => cell.hidden || cell.classList.contains("hidden"))
  })
}

// The first control in `step` the browser would refuse, or null. Disabled
// controls (a hidden conditional field's) are never invalid.
//
// A required checkbox group carries `aria-required` on its fieldset, not
// `required` on each box (a browser would demand every box), so it is
// checked here: its first box reports "tick at least one" until one is.
function firstInvalid(step) {
  for (const group of step.querySelectorAll("fieldset[aria-required=true]")) {
    const boxes = Array.from(group.querySelectorAll("input[type=checkbox]")).filter((el) => !el.disabled)
    if (boxes.length === 0) continue
    boxes[0].setCustomValidity(boxes.some((el) => el.checked) ? "" : step.closest("form").dataset.kilnGroupRequired || "")
  }
  return Array.from(step.querySelectorAll(CONTROLS)).find((el) => !el.checkValidity()) || null
}

function wire(form) {
  const steps = Array.from(form.querySelectorAll("fieldset[data-kiln-step]"))
  if (steps.length < 2) return

  const nav = form.querySelector("[data-kiln-step-nav]")
  const back = form.querySelector("[data-kiln-step-back]")
  const next = form.querySelector("[data-kiln-step-next]")
  const final = form.querySelector("[data-kiln-step-final]")
  const progress = form.querySelector("[data-kiln-step-progress]")
  if (!nav || !back || !next || !final) return

  let current = startStep(form.dataset.kilnStepOpen, skippedSteps(steps))

  const show = (index, focus) => {
    const skipped = skippedSteps(steps)
    current = index
    steps.forEach((step, i) => { step.hidden = i !== current })
    back.hidden = isFirst(current, skipped)
    next.hidden = isLast(current, skipped)
    final.hidden = !isLast(current, skipped)
    if (progress) {
      // Written only when it changes: a live region rewritten on every
      // keystroke is read out on every keystroke.
      const text = progressText(progress.dataset.kilnStepProgress, current, skipped)
      if (progress.textContent !== text) progress.textContent = text
      progress.hidden = false
    }
    if (focus) {
      // The heading, not its legend: a selector list matches in tree order,
      // and a legend can't take focus.
      const heading = steps[current].querySelector("[data-kiln-step-title]") || steps[current].querySelector("h2")
      if (heading) heading.focus()
    }
  }

  const goNext = () => {
    const invalid = firstInvalid(steps[current])
    if (invalid) {
      invalid.reportValidity()
      return
    }
    const target = nextStep(current, skippedSteps(steps))
    if (target !== current) show(target, true)
  }

  const goBack = () => {
    const target = prevStep(current, skippedSteps(steps))
    if (target !== current) show(target, true)
  }

  back.addEventListener("click", goBack)
  next.addEventListener("click", goNext)

  // Enter in a field of an earlier step: the next step, not a submit the
  // browser would refuse over a control in a hidden step.
  form.addEventListener("keydown", (event) => {
    if (event.key !== "Enter" || event.defaultPrevented || event.isComposing) return
    const el = event.target
    if (!el || el.tagName === "TEXTAREA" || el.tagName === "BUTTON" || el.type === "submit") return
    if (!steps[current].contains(el)) return
    if (isLast(current, skippedSteps(steps))) return
    event.preventDefault()
    goNext()
  })

  // A submit checks every shown step in order and opens the first with a
  // problem, so the browser is never asked to report a control it can't show.
  final.addEventListener("click", (event) => {
    const button = event.target.closest("button[type=submit], input[type=submit]")
    if (!button) return
    const skipped = skippedSteps(steps)
    for (let i = 0; i < steps.length; i++) {
      if (skipped[i]) continue
      const invalid = firstInvalid(steps[i])
      if (invalid) {
        event.preventDefault()
        if (i !== current) show(i, false)
        invalid.reportValidity()
        return
      }
    }
  })

  // An answer can hide or show a later step (its fields' conditions), which
  // changes Next/Submit and the count. `form_enhance.js` applies conditions
  // on the same events; read its result once it has run.
  const refresh = (event) => {
    // A ticked box clears its group's "tick at least one".
    const group = event.target.closest && event.target.closest("fieldset[aria-required=true]")
    if (group) for (const box of group.querySelectorAll("input[type=checkbox]")) box.setCustomValidity("")
    setTimeout(() => show(current, false), 0)
  }
  form.addEventListener("input", refresh)
  form.addEventListener("change", refresh)

  // A link in the error summary to a field in another step opens that step
  // before the browser follows it, so the field can take focus.
  form.addEventListener("click", (event) => {
    const link = event.target.closest && event.target.closest("a[href^='#']")
    if (!link) return
    const id = decodeURIComponent(link.getAttribute("href").slice(1))
    const target = id && form.ownerDocument.getElementById(id)
    if (!target) return
    const index = steps.findIndex((step) => step.contains(target))
    if (index >= 0 && index !== current) show(index, false)
  })

  nav.hidden = false
  show(current, false)
}

// Wires every stepped form under `root` once. Idempotent.
export function enhanceSteps(root = document) {
  for (const form of root.querySelectorAll("form.kiln-form[data-kiln-steps]")) {
    if (form.hasAttribute("data-kiln-steps-enhanced")) continue
    if (form.closest("[data-phx-session]")) continue
    form.setAttribute("data-kiln-steps-enhanced", "")
    wire(form)
  }
}

export function enhanceStepsWhenReady(doc = document) {
  if (doc.readyState === "loading") {
    doc.addEventListener("DOMContentLoaded", () => enhanceSteps(doc), {once: true})
  } else {
    enhanceSteps(doc)
  }
}

// File fields on public forms (#2263): refuses a file that is too large
// before the browser sends it.
//
// The server marks each file input with its limits and the messages to show
// (`KilnCMSWeb.BlockComponents.public_form_field/1`): `data-kiln-max-bytes`
// for one file, `data-kiln-max-total-bytes` for all the files of the form.
// Over either, the input gets a custom validity, so the browser's own
// validation stops the submit and shows the message. Without this the whole
// upload is sent first, and a form over the total gets a bare 413.
//
// Only a courtesy: the server checks every size itself. Plain DOM, and
// idempotent, like `form_enhance.js`.
const FILES = "input[type=file][data-kiln-max-bytes]"

const size = (input) => Array.from(input.files || []).reduce((sum, file) => sum + file.size, 0)

// What a file input holding `own` bytes should say, when all the form's files
// weigh `total`: "" for fine. An empty input never carries the total's
// message: the visitor fixes that on an input that holds a file.
export function sizeMessage(own, total, {max, maxTotal, tooLarge, totalTooLarge}) {
  if (own > max) return tooLarge || ""
  if (own > 0 && total > maxTotal) return totalTooLarge || ""
  return ""
}

function check(form) {
  const inputs = Array.from(form.querySelectorAll(FILES))
  const total = inputs.reduce((sum, input) => sum + (input.disabled ? 0 : size(input)), 0)

  for (const input of inputs) {
    input.setCustomValidity(
      sizeMessage(size(input), total, {
        max: Number(input.dataset.kilnMaxBytes),
        maxTotal: Number(input.dataset.kilnMaxTotalBytes),
        tooLarge: input.dataset.kilnTooLarge,
        totalTooLarge: input.dataset.kilnTotalTooLarge,
      }),
    )
  }
}

// Wires every form under `root` that has a file field, once.
export function checkFileSizes(root = document) {
  for (const input of root.querySelectorAll(`form.kiln-form ${FILES}`)) {
    const form = input.form
    if (!form || form.hasAttribute("data-kiln-files-checked")) continue
    if (form.closest("[data-phx-session]")) continue
    form.setAttribute("data-kiln-files-checked", "")
    form.addEventListener("change", () => check(form))
    form.addEventListener("reset", () => setTimeout(() => check(form), 0))
  }
}

export function checkFileSizesWhenReady(doc = document) {
  if (doc.readyState === "loading") {
    doc.addEventListener("DOMContentLoaded", () => checkFileSizes(doc), {once: true})
  } else {
    checkFileSizes(doc)
  }
}

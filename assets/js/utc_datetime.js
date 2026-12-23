import {announceReplaced, formStamp, markResent, noteHeldDate} from "./form_focus.js"

// Bridge between a UTC-stored datetime attribute and a `datetime-local` input:
// the visible input shows/edits the editor's local wall-clock time, a hidden
// form input carries the ISO-8601 UTC instant the server stores. Without this,
// a non-UTC editor's entry was silently stored as UTC and published hours off.
// The pair sits in `phx-update="ignore"`, so LiveView patches neither.
//
// In the content editor the server remounts the pair under a new id when the
// date it shows is out of date. Only a reconnect can't be told that way
// (#3877): the new server process counts from zero again, so its input may
// have the old one's id, and the old date, still in the hidden input, would go
// out with the next change to any field and over whatever was saved while the
// line was down. The host therefore says which process rendered it
// (`data-form-nonce`) and the saved date (`data-saved-value`). Those LiveView
// does keep current.

// The instant, however it is written: the server's "2099-01-01 10:00:00.000000Z"
// or the browser's ISO string. `null` for none.
export function instant(value) {
  const ms = value ? Date.parse(value.replace(" ", "T")) : NaN
  return isNaN(ms) ? null : ms
}

// What to do with a pair a new server process kept on screen: "keep" it (the
// saved date is the one it was based on, or the one typed), "adopt" the new
// one, or "hold" both, for a date of the person's own over one that moved.
export function afterRejoin({saved, before, typed, partial, held}) {
  if (!partial && instant(typed) === instant(saved)) return "keep"
  if (held) return "hold"
  if (instant(saved) === instant(before)) return "keep"
  return partial || instant(typed) !== instant(before) ? "hold" : "adopt"
}

export const UtcDatetimeInput = {
  mounted() {
    this.local = this.el.querySelector("[data-local-input]")
    this.hidden = this.el.querySelector("[data-utc-input]")
    this.form = this.local.form
    this.reloads = this.form?.dataset.reloads
    this.note()
    this.show()

    this.local.addEventListener("input", () => {
      this.hidden.value = this.local.value ? new Date(this.local.value).toISOString() : ""
      this.hidden.dispatchEvent(new Event("input", {bubbles: true}))
    })

    // Set from elsewhere on the page (#1812: "Use this date" copies a
    // proposed publish date in). Through the same input event, so the
    // form sees a change and Save writes it.
    this.el.addEventListener("kiln:set-utc", e => {
      const d = new Date(e.detail.value)
      if (isNaN(d) || this.local.disabled) return
      this.local.value = this.toLocalValue(d)
      this.local.dispatchEvent(new Event("input", {bubbles: true}))
    })
  },
  updated() {
    const {formNonce, savedValue} = this.el.dataset
    if (formNonce !== this.nonce) {
      const next = afterRejoin({
        saved: savedValue,
        before: this.saved,
        typed: this.hidden.value,
        partial: this.local.validity.badInput,
        held: this.held,
      })
      if (next === "hold") this.hold(this.nonce)
      // Until "Reload latest" remounts it, however often the line drops.
      this.held = next === "hold"
      // A whole date the new process never had goes as if set now, like the
      // text in `FormFocus`.
      if (
        next === "keep" &&
        !this.local.disabled &&
        !this.local.validity.badInput &&
        instant(this.hidden.value) !== instant(savedValue)
      )
        queueMicrotask(() => {
          markResent(this.form)
          this.hidden.dispatchEvent(new Event("input", {bubbles: true}))
        })
      if (next === "adopt") {
        this.hidden.value = savedValue
        this.show()
        if (document.activeElement === this.local) announceReplaced(this.local.form)
      }
    } else if (instant(this.hidden.value) === instant(savedValue)) {
      this.held = false
    }
    noteHeldDate(this, this.held)
    this.note()
  },
  // Replaced, or taken away, with a date of the person's own in it: that one
  // can't be kept, so at least say so.
  destroyed() {
    noteHeldDate(this, false)
    // Not on leaving the page.
    if (!this.nonce || !this.form?.isConnected) return
    // Within the session the server has every whole date. Half a one is only
    // here, and only "Reload latest" has asked whether it may go.
    if (formStamp(this.form)?.startsWith(`${this.nonce}-`)) {
      if (this.local.validity.badInput && this.form.dataset.reloads === this.reloads)
        window.dispatchEvent(new CustomEvent("kiln:date-cleared"))
      return
    }
    if (!this.local.validity.badInput && instant(this.hidden.value) === instant(this.saved)) return
    window.dispatchEvent(
      new CustomEvent("kiln:unsent-lost", {detail: {field: this.hidden.name, nonce: this.nonce}})
    )
  },
  note() {
    this.nonce = this.el.dataset.formNonce
    this.saved = this.el.dataset.savedValue
  },
  show() {
    const ms = instant(this.hidden.value)
    this.local.value = ms === null ? "" : this.toLocalValue(new Date(ms))
  },
  // Typing based on a form the server no longer knows: it stops saving and
  // shows the conflict banner (`note_unsent_field/3`).
  hold(nonce) {
    this.pushEvent("unsent_field", {field: this.hidden.name, stamp: `${nonce}-`}).catch(() => {})
  },
  toLocalValue(d) {
    const pad = n => String(n).padStart(2, "0")
    return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}T${pad(d.getHours())}:${pad(d.getMinutes())}`
  },
}

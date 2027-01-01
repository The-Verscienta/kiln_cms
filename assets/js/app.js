// If you want to use Phoenix channels, run `mix help phx.gen.channel`
// to get started and then uncomment the line below.
// import "./user_socket.js"

// You can include dependencies in two ways.
//
// The simplest option is to put them in assets/vendor and
// import them using relative paths:
//
//     import "../vendor/some-package.js"
//
// Alternatively, you can `npm install some-package --prefix assets` and import
// them using a path starting with the package name:
//
//     import "some-package"
//
// If you have dependencies that try to import CSS, esbuild will generate a separate `app.css` file.
// To load it, simply add a second `<link>` to your `root.html.heex` file.

// Include phoenix_html to handle method=PUT/DELETE in forms and buttons.
import "phoenix_html"
// Establish Phoenix Socket and LiveView configuration.
import {Socket} from "phoenix"
import {LiveSocket} from "phoenix_live_view"
import {hooks as colocatedHooks} from "phoenix-colocated/kiln_cms"
import topbar from "../vendor/topbar"
import Sortable from "../vendor/sortable"
import {FocusTrap} from "./focus_trap"
import {afterDrag, keepDrag, watchDrags} from "./drag_patches"
import {FormFocus, announceReplaced, carryFocusedValue, notePatchEnd, notePatchStart} from "./form_focus"
import {
  FormUnsaved,
  editorPage,
  forgetText,
  hasUnsaved,
  isAway,
  noteRendered,
  trackText,
} from "./form_unsaved"
import {freeze, hasUnshared, holdPage, mayGo} from "./leaving"
import {ask, initConfirmDialog, replaying} from "./confirm_dialog"
import {UtcDatetimeInput} from "./utc_datetime"
import {initSearchShortcut} from "./search_shortcut"
import {PasskeyEnroll, PasskeySignIn, initPasskeyStepUp} from "./passkeys"
import {Challenge, mountAllWhenReady as mountFormChallenges} from "./challenge"
import {PushToggle} from "./push"
import {initAdvisoryJump} from "./advisory_jump"
import {initRevealSection, initServerReveal} from "./reveal_section"
import {initRevealInvalidField} from "./reveal_invalid_field"
import {FlashAutoDismiss} from "./flash_auto_dismiss"
import {SavedTicker} from "./saved_ticker"
import {TabKeys} from "./tab_keys"
import {ReferencePicker} from "./reference_picker"
import {PersonFilter} from "./person_filter"
import {FieldConditions} from "./field_conditions"
import {BodyImageUploader} from "./body_image_uploader"
import {keepUnsavedLine} from "./kept_line"
import {lastingStorage} from "./collab_refusal"
import {watchRefusals, watchTyping} from "./live_refusal"
import {watchLiveness} from "./liveness"
import {watchConnectionNotices} from "./connection_notice"
import {watchHeldTyping} from "./held_typing"
import {watchUntaken} from "./untaken"
import {safeStorage} from "./safe_storage"
import {InlineUnsaved, forgetRegion, inlineUnsaved, pushRegion, regionTyped, trackRegion} from "./inline_regions"
import {BackupDownload} from "./backup_download"
import {Clipboard} from "./clipboard_copy"

const clamp01 = (n) => Math.min(Math.max(n, 0), 1)

// Match the search shortcut cue to the platform: ⌘ on Apple, Ctrl elsewhere
// (the listener below accepts `metaKey || ctrlKey`). The server renders the
// Ctrl form; this rewrites it on the client.
const APPLE_PLATFORM = /Mac|iPhone|iPad|iPod/i.test(navigator.platform || navigator.userAgent || "")
const setSearchKbdCue = el => { el.textContent = APPLE_PLATFORM ? "⌘K" : "Ctrl+K" }

const Hooks = {
  // The console's search ⌘K/Ctrl+K cue. A hook rather than a one-shot pass at
  // page load: a live navigation mounts a fresh layout, which would render the
  // server's Ctrl+K again. The element is `phx-update="ignore"`, so a patch of
  // the surrounding layout cannot revert it either.
  SearchKbd: {
    mounted() { setSearchKbdCue(this.el) },
  },
  SavedTicker,
  // A backup file's download, posted with its one-minute token (part of
  // #2225) — see assets/js/backup_download.js.
  BackupDownload,
  // Arrow/Home/End keys on a kit `.tabs` tablist — see assets/js/tab_keys.js.
  TabKeys,
  // Combobox keys and drag-to-reorder for a reference custom field — see
  // assets/js/reference_picker.js.
  ReferencePicker,
  // Combobox keys for the content list's person filter (#3937) — see
  // assets/js/person_filter.js.
  PersonFilter,
  // Show/hide and required-when for conditional custom fields (#2277) — see
  // assets/js/field_conditions.js.
  FieldConditions,
  BodyImageUploader,
  FocusTrap,
  // Which editor field holds typing the server hasn't had (#3877) — see
  // assets/js/form_focus.js.
  FormFocus,
  FormUnsaved,
  // Info flashes close themselves after a few seconds — see
  // assets/js/flash_auto_dismiss.js.
  FlashAutoDismiss,
  // Passkey enrolment on /editor/settings (#331) — see assets/js/passkeys.js.
  PasskeyEnroll,
  // Passkey sign-in on /sign-in (#331, #1681): reveals the server-rendered,
  // hidden button where WebAuthn exists — see assets/js/passkeys.js.
  PasskeySignIn,
  // Human verification on the sign-in and registration forms (#2249): loads
  // the provider's script and draws the widget — see assets/js/challenge.js.
  Challenge,
  // Web Push opt-in on /editor/settings (#628) — see assets/js/push.js.
  PushToggle,
  // Presentation console (#355): relay the framed external front end's
  // click-to-edit `postMessage` up to the LiveView, and nudge the iframe to
  // refresh after a save. Mirrors embed.js's parent-side security check —
  // trust only messages from THIS iframe's window, and (when known) only from
  // the configured front-end origin.
  //
  // Same-origin previews are sandboxed without allow-same-origin (#1059), so
  // the frame posts with origin "null". contentWindow identity stays the guard;
  // opaqueOrigin marks that null is expected rather than forged.
  PresentationFrame: {
    mounted() {
      this.origin = this.el.dataset.frontendOrigin || null
      this.opaque = this.el.dataset.opaqueOrigin === "true"
      this.onMessage = e => {
        if (e.source !== this.el.contentWindow) return
        if (this.origin && e.origin !== this.origin) {
          if (!(this.opaque && e.origin === "null")) return
        }
        const d = e.data
        if (d && d.source === "kiln-bridge" && d.event === "edit" && d.payload) {
          this.pushEvent("edit_field", d.payload)
        }
      }
      window.addEventListener("message", this.onMessage)
      // Server → iframe: tell bridge.js to re-fetch after a Kiln-side save.
      this.handleEvent("presentation:refresh", () => {
        const win = this.el.contentWindow
        // Opaque frames cannot be addressed by a concrete origin string.
        const target = this.opaque ? "*" : (this.origin || "*")
        if (win) win.postMessage({source: "kiln-console", event: "refresh"}, target)
      })
    },
    destroyed() {
      window.removeEventListener("message", this.onMessage)
    },
  },
  // Deep-link focus from the visual-editing bridge (#355): when the in-context
  // editor is opened as `/editor/site/:type/:slug?focus=<block_id>`, scroll that
  // block into view, focus its editable region, and pulse it so the editor lands
  // exactly on the field the user clicked in their external front end.
  FocusBlock: {
    mounted() {
      // A block just added in place (#1801) is focused the same way, so the
      // author can start typing into it straight away.
      this.handleEvent("kiln:focus-block", ({id}) => this.focusBlock(id))
      const id = this.el.dataset.kilnFocus
      if (id) this.focusBlock(id)
    },
    focusBlock(id) {
      // Defer a frame so the block regions (phx-update="ignore") have mounted.
      requestAnimationFrame(() => {
        const wrap = document.getElementById(`block-wrap-${id}`)
        if (!wrap) return
        wrap.scrollIntoView({behavior: "smooth", block: "center"})
        wrap.classList.add("kiln-focus-pulse")
        setTimeout(() => wrap.classList.remove("kiln-focus-pulse"), 1600)
        // A rich-text region's editor (TipTap) mounts asynchronously, so give
        // it a few frames to appear before giving up.
        let tries = 20
        const focus = () => {
          const editable = wrap.querySelector("[contenteditable=true]")
          if (editable) editable.focus()
          else if (tries-- > 0) requestAnimationFrame(focus)
        }
        focus()
      })
    },
  },
  // Block-scoped presence: tell the server which block this editor is on, so
  // peers see "Alice is here" beside the block rather than only in the
  // document roster.
  //
  // focusin/focusout, not phx-focus/phx-blur — those bind focus/blur, which do
  // not bubble, so a card whose focusable children are the inputs inside it
  // would never fire them.
  //
  // The blur is deferred a tick and cancelled by any focusin that follows:
  // tabbing from one input to the next inside the same block emits
  // focusout-then-focusin, and sending the intervening null would make the
  // avatar flicker off and on for every field the author moves through.
  BlockPresence: {
    mounted() {
      this.blockId = this.el.dataset.blockId || null
      this.pending = null

      this.onIn = () => {
        clearTimeout(this.pending)
        this.pending = null
        if (this.sent === this.blockId) return
        this.sent = this.blockId
        this.pushEvent("presence_focus", {bid: this.blockId})
      }

      this.onOut = () => {
        clearTimeout(this.pending)
        this.pending = setTimeout(() => {
          this.sent = null
          this.pushEvent("presence_focus", {bid: null})
        }, 120)
      }

      this.el.addEventListener("focusin", this.onIn)
      this.el.addEventListener("focusout", this.onOut)
    },
    updated() {
      // A reorder re-renders this card with a different block's data; keep the
      // id we report in step with what is now inside it.
      this.blockId = this.el.dataset.blockId || null
    },
    destroyed() {
      clearTimeout(this.pending)
      this.el.removeEventListener("focusin", this.onIn)
      this.el.removeEventListener("focusout", this.onOut)
    },
  },
  // The comment composer's `@` autocomplete and typing indicator.
  //
  // The dropdown itself is server-rendered from `@mention_suggestions` — this
  // hook only throttles what reaches the server and puts the caret back after
  // a pick, because a mention the server did not choose is a mention
  // `Mentions.resolve/2` may refuse to resolve.
  MentionAutocomplete: {
    mounted() {
      this.blockId = this.el.dataset.blockId || null
      this.lastTyping = 0

      this.onInput = () => {
        // One typing broadcast per 1.5s per composer, well inside the server's
        // 3s expiry: continuous typing keeps the indicator lit without one
        // message per keystroke going out to every editor on the document.
        const now = Date.now()
        if (now - this.lastTyping > 1500) {
          this.lastTyping = now
          this.pushEvent("comment_typing", {bid: this.blockId})
        }
      }

      // The server owns the draft, so a pick rewrites the textarea's value;
      // restore the caret to the end or the author resumes typing mid-handle.
      this.onInserted = ({value}) => {
        this.el.value = value
        this.el.focus()
        this.el.setSelectionRange(value.length, value.length)
      }

      this.el.addEventListener("input", this.onInput)
      this.handleEvent("mention:inserted", this.onInserted)
    },
    destroyed() {
      this.el.removeEventListener("input", this.onInput)
    },
  },
  // Deep-link focus from an external front end (#355): when the structured
  // editor is opened as /editor/content/:type/:id?focus=<field>, scroll that
  // field's input into view, pulse it, and focus it. Custom fields anchor by
  // their stable input id (custom-field-<name>) and live inside a collapsed
  // <details>, which must be opened first; core fields (title/slug/excerpt/…)
  // anchor by their presence-tracking phx-value-field attribute.
  FocusField: {
    mounted() {
      const name = this.el.dataset.kilnFocus
      if (!name) return
      requestAnimationFrame(() => focusEditorField(name))
    },
  },
  // Multiplayer preview cursors (#343): report this viewer's pointer position
  // as fractions (0..1) of the preview surface, throttled, so co-viewers can
  // render it at the right spot regardless of their window size. The server
  // broadcasts it to the other viewers (never echoes it back to us).
  PreviewCursors: {
    mounted() {
      this.last = 0
      this.onMove = e => {
        const now = Date.now()
        if (now - this.last < 50) return // ~20 msgs/sec ceiling
        this.last = now
        const rect = this.el.getBoundingClientRect()
        if (rect.width === 0 || rect.height === 0) return
        this.pushEvent("cursor", {
          x: (e.clientX - rect.left) / rect.width,
          y: (e.clientY - rect.top) / rect.height,
        })
      }
      this.onLeave = () => this.pushEvent("cursor_leave", {})
      this.el.addEventListener("mousemove", this.onMove)
      this.el.addEventListener("mouseleave", this.onLeave)
    },
    destroyed() {
      this.el.removeEventListener("mousemove", this.onMove)
      this.el.removeEventListener("mouseleave", this.onLeave)
    },
  },
  // Warn before discarding unsaved editor changes. The server keeps
  // `data-dirty` on the form in sync with its save state; this hook guards
  // full page unloads (tab close, hard reload, plain links) via `beforeunload`
  // and in-app LiveView navigation (e.g. "← All content") by confirming
  // clicks on live links while dirty — and on `[data-guard-nav]` controls,
  // which navigate from the server (`push_navigate`) rather than being links:
  // the notification bell's items mark read *then* navigate, and without the
  // attribute a click on one discarded unsaved edits with no warning.
  UnsavedGuard: {
    mounted() {
      this.beforeUnload = e => {
        if (this.dirty() && !mayGo()) {
          e.preventDefault()
          e.returnValue = ""
        }
      }
      window.addEventListener("beforeunload", this.beforeUnload)

      this.onClick = e => {
        if (replaying() || !this.dirty()) return
        const link = e.target.closest && e.target.closest("a[data-phx-link], [data-guard-nav]")
        if (!link || link.target === "_blank") return
        // Opens a tab or window of its own, so this page stays.
        if (link.tagName === "A" && (e.metaKey || e.ctrlKey || e.shiftKey)) return
        const {unsavedMessage, unsavedAction, unsavedDismiss} = this.el.dataset
        const message = unsavedMessage || "You have unsaved changes. Leave without saving?"
        const asked = ask(link, {
          message,
          action: unsavedAction,
          dismiss: unsavedDismiss,
          danger: true,
        })
        if (asked || !window.confirm(message)) {
          e.preventDefault()
          e.stopImmediatePropagation()
        }
      }
      document.addEventListener("click", this.onClick, true)
    },
    destroyed() {
      window.removeEventListener("beforeunload", this.beforeUnload)
      document.removeEventListener("click", this.onClick, true)
    },
    dirty() {
      return this.el.dataset.dirty === "true" || hasUnsaved(this.el)
    },
  },
  // Bridge between a UTC-stored datetime attribute and a `datetime-local`
  // input — see assets/js/utc_datetime.js.
  UtcDatetimeInput,
  // Set the focal point on a media preview. Pointer: click position as
  // fractions of the rendered image (the <img> is display:block and unpadded,
  // so its element box equals the rendered image — no letterbox math needed).
  // Keyboard: the container is focusable; arrow keys nudge the point by 5%
  // from its current position (read off data-focal-*, refreshed each render).
  FocalPoint: {
    mounted() {
      this.el.addEventListener("click", (e) => {
        const img = this.el.querySelector("img")
        if (!img) return
        const rect = img.getBoundingClientRect()
        if (rect.width === 0 || rect.height === 0) return
        const x = clamp01((e.clientX - rect.left) / rect.width)
        const y = clamp01((e.clientY - rect.top) / rect.height)
        this.pushEvent("set_focal", {x, y})
      })

      this.el.addEventListener("keydown", (e) => {
        const step = 0.05
        const deltas = {
          ArrowLeft: [-step, 0], ArrowRight: [step, 0],
          ArrowUp: [0, -step], ArrowDown: [0, step],
        }
        const d = deltas[e.key]
        if (!d) return
        e.preventDefault()
        const cx = parseFloat(this.el.dataset.focalX) || 0.5
        const cy = parseFloat(this.el.dataset.focalY) || 0.5
        this.pushEvent("set_focal", {x: clamp01(cx + d[0]), y: clamp01(cy + d[1])})
      })
    },
  },
  // Render a <time datetime="..."> element's instant in the viewer's local
  // timezone (the server-rendered text stays as a UTC fallback without JS).
  LocalTime: {
    mounted() {
      this.format()
    },
    updated() {
      this.format()
    },
    format() {
      const d = new Date(this.el.dateTime)
      if (!isNaN(d)) {
        this.el.textContent = d.toLocaleString(undefined, {dateStyle: "medium", timeStyle: "short"})
      }
    },
  },
  // A Copy button with `data-clipboard-text`; a refused copy falls back,
  // selects the text and says so (#2348) — see assets/js/clipboard_copy.js.
  Clipboard,
  // Copy preview link (content editor): the link is minted on click, so there
  // is nothing to copy until the server replies. A refused write (the reply
  // arrived after the click's user activation lapsed) is not an error — the
  // editor renders the link on screen with its own Copy button.
  CopyPreviewLink: {
    mounted() {
      this.el.addEventListener("click", () => {
        this.pushEvent("share_preview", {}, (reply) => {
          if (!reply || !reply.url || !navigator.clipboard) return
          navigator.clipboard
            .writeText(reply.url)
            .then(() => this.pushEvent("copied", {}), () => {})
        })
      })
    },
  },
  // TipTap (and ProseMirror underneath) is admin-editor-only and heavy, so the
  // implementation is loaded on demand the first time a rich_text block mounts
  // — public pages never download it (audit P-M6). The dynamic import is what
  // makes esbuild split ./rich_text (+ deps) into its own chunk.
  RichText: {
    mounted() {
      trackText(this)
      this.isAway = isAway
      import("./rich_text").then(({mount}) => {
        if (!this._destroyed) mount(this)
      })

      // The document was published while this collab room was open (#1061).
      // The publish took the room's prose with it, so nothing is lost — but
      // nothing persists from here either, so the editor has to be told rather
      // than left typing into a doc that is going nowhere. Every rich-text
      // block hears it; the LiveView's handler is idempotent.
      this._collabPublished = () => this.pushEvent("collab_published", {})
      window.addEventListener("kiln:collab-published", this._collabPublished)
    },
    // `data-locked` follows the advisory field lock (another editor holds
    // this block, or took it over). `emitUpdate: false` — TipTap's setEditable
    // otherwise fires onUpdate, which would schedule a body push and mark the
    // record dirty for a change nobody made.
    //
    // The host is also `phx-update="ignore"`, so this is a patch the hook only
    // ever sees as attribute changes.
    updated() {
      if (this.editor) {
        const editable = this.el.dataset.locked !== "true"
        if (this.editor.isEditable !== editable) this.editor.setEditable(editable, false)
      }
      // `data-collab-persister` may have moved to this tab (#3462).
      if (this.onAttrsUpdated) this.onAttrsUpdated()
    },
    destroyed() {
      this._destroyed = true
      forgetText(this)
      // Replaced as the page came back, by a save the new process had taken in.
      if (isAway() && this.unsavedText?.()) {
        const detail = {id: this.el.dataset.blockId, text: this.editor.getText()}
        window.dispatchEvent(new CustomEvent("kiln:rich-text-lost", {detail}))
      }
      window.removeEventListener("phx:update", this._settle)
      // A pending debounced push would otherwise fire after a remount (conflict
      // reload, version restore) and send the PRE-reload document under the
      // same block id.
      clearTimeout(this._debounce)
      clearTimeout(this._blurTimer)
      window.removeEventListener("kiln:collab-published", this._collabPublished)
      this._flushRef && this.removeHandleEvent(this._flushRef)
      this.slash && this.slash.destroy()
      this.linkPrompt && this.linkPrompt.destroy()
      this.flushGuard && this.flushGuard.destroy()
      this.dropHint && this.dropHint.destroy()
      this.editor && this.editor.destroy()
      // Rich-text hosts remount on every conflict reload / version restore, so
      // a handler left registered would accumulate one dead listener per
      // remount for the life of the session.
      this._assistRef && this.removeHandleEvent(this._assistRef)
      // Collab prototype: drop this block's claim on the shared Y.Doc (the
      // channel is left once the last block releases it).
      const room = this.collab || this._leftRoom
      room && room.release()
    },
  },
  // The content editor's sticky action bar. Each rich-text block's formatting
  // toolbar sticks just under it while a long block scrolls past, so the bar
  // publishes its stuck bottom edge as `--kiln-action-bar-bottom` for the
  // toolbars' `top` (`.rt-block-toolbar`). Measured, not hard-coded: the bar
  // wraps onto a second line on narrow screens and as the editor roster grows,
  // and a toolbar pinned to a stale height would either float over the bar or
  // leave a strip of prose showing between them.
  EditorActionBar: {
    mounted() {
      this.publish = () => {
        const stuckTop = parseFloat(getComputedStyle(this.el).top) || 0
        document.documentElement.style.setProperty(
          "--kiln-action-bar-bottom",
          `${stuckTop + this.el.offsetHeight}px`,
        )
      }
      this.publish()
      this.observer = new ResizeObserver(this.publish)
      this.observer.observe(this.el)
    },
    destroyed() {
      this.observer && this.observer.disconnect()
      document.documentElement.style.removeProperty("--kiln-action-bar-bottom")
    },
  },
  // In-context editing (#354): a plain-text `contenteditable` region (heading /
  // quote block on the rendered page). Debounced input and blur push the region's
  // text back to the LiveView, which writes it through the block's Ash update.
  // The element is `phx-update="ignore"`, so the browser owns it while editing.
  InlineText: {
    mounted() {
      trackRegion(this)
      this.onInput = () => regionTyped(this)
      this.onBlur = () => pushRegion(this)
      this.el.addEventListener("input", this.onInput)
      this.el.addEventListener("blur", this.onBlur)
    },
    destroyed() {
      forgetRegion(this)
      this.el.removeEventListener("input", this.onInput)
      this.el.removeEventListener("blur", this.onBlur)
    },
    // innerText collapses the contenteditable's markup to the plain string
    // these blocks store.
    read() {
      return this.el.innerText.trim()
    },
  },
  // A plain input of the Presentation pane that is a field of the document, not
  // of a block: kept and sent again as a region is.
  InlineField: {
    mounted() {
      trackRegion(this)
      this.flush = () => this._debounce && pushRegion(this)
      this.el.addEventListener("input", () => regionTyped(this))
      this.el.addEventListener("blur", this.flush)
      // Ahead of LiveView, which listens on the window.
      this.el.form.addEventListener("submit", this.flush)
    },
    destroyed() {
      forgetRegion(this)
    },
    read() {
      return this.el.value
    },
    push(value) {
      return ["update_scalar", {field: this.el.dataset.kilnBlockId, value}]
    },
  },
  InlineUnsaved,
  // In-context editing (#354): a rich-text region on the rendered page. Loads the
  // shared TipTap implementation on demand (kept out of the public bundle) and
  // mounts it into this region with a floating formatting toolbar; edits push the
  // sanitized-on-write HTML back to the LiveView.
  InlineRichText: {
    mounted() {
      import("./rich_text").then(({mountInline}) => {
        if (!this._destroyed) mountInline(this)
      })
    },
    destroyed() {
      this._destroyed = true
      // While its editor can still be read.
      forgetRegion(this)
      clearTimeout(this._blurTimer)
      this.slash && this.slash.destroy()
      this.linkPrompt && this.linkPrompt.destroy()
      this.toolbar && this.toolbar.remove()
      this.editor && this.editor.destroy()
    },
  },
  // A rich `:text` custom field: TipTap over the field's hidden form input
  // (see `mountField` in ./rich_text). Same lazy chunk as the block editor.
  RichTextField: {
    mounted() {
      import("./rich_text").then(({mountField}) => {
        if (!this._destroyed) mountField(this)
      })
    },
    updated() {
      if (this.editor) import("./rich_text").then(({updateField}) => updateField(this))
    },
    // The input the form is replayed from after a reconnect must not be behind
    // the text (#3972), so it is written at once until then.
    disconnected() {
      this._offline = true
      if (this.editor) import("./rich_text").then(({flushField}) => flushField(this))
    },
    reconnected() {
      this._offline = false
    },
    destroyed() {
      this._destroyed = true
      clearTimeout(this._debounce)
      this.linkPrompt && this.linkPrompt.destroy()
      this.editor && this.editor.destroy()
    },
  },
  // The "add" box of a list field: a multiple select's tag picker, or a
  // scalar list — phrases, numbers, links, addresses (`data-split="lines"`),
  // or dates, times and colours (`data-split="none"`). Enter adds what is
  // typed. In a tag picker a comma does too, and a typed comma list splits
  // into terms; phrases may hold commas, so in lines mode only line breaks
  // split — pasting several lines adds one item per line. Picking a
  // `<datalist>` suggestion adds it straight away; Backspace in an empty box
  // removes the last item. In "none" mode the box holds exactly one value (a
  // date picker's), added by Enter or the sibling `[data-list-add]` button —
  // never on input or change, which a picker fires while the value is half
  // chosen — with no splitting, no paste handling and no Backspace removal.
  // The items themselves live in the form — the server edits them
  // (`list_item_add` / `list_item_remove`) and re-renders the list.
  TermPicker: {
    mounted() {
      const split = this.el.dataset.split
      const lines = split === "lines"
      const whole = split === "none"
      const push = text => {
        const field = this.el.dataset.field
        const items = whole ? [text] : text.split(lines ? /\r?\n/ : /[,\n]/)
        items
          .map(item => item.trim())
          .filter(Boolean)
          .forEach(item =>
            this.pushEvent("list_item_add", {field, item}, reply => {
              // Dropped by a page on hold: back in the box, to be added again.
              if (reply?.taken === false)
                this.el.value = [this.el.value, item].filter(Boolean).join(lines ? " " : ", ")
            }),
          )
      }
      const add = () => {
        push(this.el.value)
        this.el.value = ""
      }
      this.el.addEventListener("keydown", e => {
        if (e.isComposing) return
        if (e.key === "Enter" || (!lines && !whole && e.key === ",")) {
          e.preventDefault()
          add()
        } else if (!whole && e.key === "Backspace" && this.el.value === "") {
          const count = Number(this.el.dataset.count || 0)
          if (count > 0) {
            e.preventDefault()
            this.pushEvent("list_item_remove", {field: this.el.dataset.field, index: String(count - 1)})
          }
        }
      })
      if (whole) {
        const button = this.el.parentElement && this.el.parentElement.querySelector("[data-list-add]")
        if (button) button.addEventListener("click", () => add())
        return
      }
      // A pasted block of several lines is several items, wherever the caret
      // was; a single line pastes into the box as usual.
      this.el.addEventListener("paste", e => {
        const text = e.clipboardData && e.clipboardData.getData("text")
        if (text && /\r?\n/.test(text.trim())) {
          e.preventDefault()
          push(this.el.value + text)
          this.el.value = ""
        }
      })
      // A datalist pick arrives as an input event with no inputType (Safari,
      // Firefox) or "insertReplacementText" (Chromium).
      if (!lines) {
        this.el.addEventListener("input", e => {
          if (!e.inputType || e.inputType === "insertReplacementText") add()
        })
      }
    },
  },
  // Type-to-filter over the sectioned tag picker. The server renders every tag
  // it wants submittable (see `tag_picker/1` — an unrendered checkbox would be
  // *detached* on save), so narrowing happens purely client-side: matching is
  // hiding, never removing. Sections that end up empty collapse away too.
  //
  // The filter input is inside the content form, so it is deliberately unnamed
  // and wrapped in phx-update="ignore"; `updated()` re-applies the current query
  // after a LiveView patch re-renders the sections underneath it.
  //
  // The whole body — filter box included — is absent while the picker has no
  // sections to show (#524), and a reload can grow one into existence, so the
  // hook re-resolves its handles on every patch rather than once at mount.
  TagFilter: {
    mounted() {
      this.timer = null
      this.bind()
      // After an inline create (#1805) the server has cleared its query; the
      // box is phx-update="ignore", so emptying it is ours to do.
      this.handleEvent("tag-filter-reset", () => {
        if (this.timer) clearTimeout(this.timer)
        if (this.input) this.input.value = ""
      })
    },

    updated() {
      this.bind()
    },

    destroyed() {
      this.unbind()
      if (this.timer) clearTimeout(this.timer)
    },

    // Wire the filter box, if there is one. Idempotent: the input lives inside
    // phx-update="ignore", so on most patches it is the same node and this is a
    // no-op — but it is a *different* node once the picker goes from an empty
    // state to having sections, and an unbound box is worse than no box at all
    // (it filters nothing, and its keystrokes reach the form's phx-change).
    bind() {
      const input = this.el.querySelector("[data-tag-filter-input]")
      if (input === this.input) return

      this.unbind()
      this.input = input
      if (!input) return

      // stopPropagation is load-bearing, not tidiness: LiveView binds `change`
      // on the *form* and gates only on "is this a form-associated element",
      // never on `name`. Without this the filter box pushes `validate` on every
      // keystroke, which marks the document dirty and schedules a real draft
      // autosave — a DB write and a paper-trail version for a search box.
      //
      // The query itself is a server round-trip (#1149): the mount window is
      // capped, so filtering in the DOM would only ever search the page it has.
      this.onInput = e => {
        e.stopPropagation()
        if (this.timer) clearTimeout(this.timer)
        this.timer = setTimeout(() => {
          this.pushEvent("filter_tags", {q: e.target.value})
        }, 300)
      }
      input.addEventListener("input", this.onInput)
      // Same reason, for the blur-time `change` event.
      this.onChange = e => e.stopPropagation()
      input.addEventListener("change", this.onChange)
      // Enter in a search field would otherwise submit the whole content form.
      // Instead it adds what is typed as a tag (#1805) — the server ticks an
      // existing tag of that name, and ignores the push for a role that may
      // not create tags. Sent directly rather than by clicking the "Create"
      // button, which may still be showing the previous, debounced query.
      this.onKey = e => {
        if (e.key !== "Enter") return
        e.preventDefault()
        if (e.isComposing) return
        const name = e.target.value.trim()
        if (name === "") return
        if (this.timer) clearTimeout(this.timer)
        this.pushEvent("create_tag", {name})
      }
      input.addEventListener("keydown", this.onKey)
    },

    unbind() {
      if (!this.input) return
      this.input.removeEventListener("input", this.onInput)
      this.input.removeEventListener("change", this.onChange)
      this.input.removeEventListener("keydown", this.onKey)
      this.input = null
    },
  },
  // The inline "New category" field (#1805) sits inside the content form, so
  // Enter would submit the whole document. Enter adds instead, sending what is
  // typed (the synced draft may be one keystroke behind); Escape cancels.
  InlineCreate: {
    mounted() {
      this.onKey = e => {
        if (!e.target.matches("[data-inline-create-input]")) return
        if (e.key === "Enter") {
          e.preventDefault()
          if (e.isComposing) return
          this.pushEvent("create_category", {name: e.target.value})
        } else if (e.key === "Escape") {
          e.preventDefault()
          this.el.querySelector("[data-inline-create-cancel]")?.click()
        }
      }
      this.el.addEventListener("keydown", this.onKey)
    },
    destroyed() {
      this.el.removeEventListener("keydown", this.onKey)
    },
  },
  // Notion-style slash-command block inserter (#29). The server renders the
  // trigger button + a menu of real `add_block` buttons (one per registered
  // block type); this hook layers on open/close, type-to-filter, and full
  // keyboard navigation (↑/↓/Enter/Esc, plus a global "/" shortcut). Selecting
  // an option clicks its underlying button, so insertion still flows through the
  // LiveView and the menu works even without JS.
  BlockInserter: {
    mounted() {
      this.trigger = this.el.querySelector("[data-inserter-trigger]")
      this.menu = this.el.querySelector("[data-inserter-menu]")
      this.search = this.el.querySelector("[data-inserter-search]")
      this.list = this.el.querySelector("[data-inserter-list], #block-inserter-list")
      this.empty = this.el.querySelector("[data-inserter-empty]")
      this.activeIndex = 0

      this.trigger.addEventListener("click", () => this.toggle())

      this.search.addEventListener("input", () => this.filter())
      this.search.addEventListener("keydown", e => this.onSearchKey(e))

      // Selecting an option (click or Enter→click) inserts then closes.
      this.options().forEach(opt =>
        opt.addEventListener("click", () => this.close({focusTrigger: false})),
      )

      // Click outside closes the menu.
      this.onDocClick = e => {
        if (this.isOpen() && !this.el.contains(e.target)) this.close({focusTrigger: false})
      }
      document.addEventListener("click", this.onDocClick)

      // Global "/" opens the inserter — unless the user is typing in a field
      // (mirrors the ⌘K palette guard so it never hijacks text entry). Only the
      // instance flagged data-inserter-global owns the shortcut, so the inline
      // per-block "+" copies (B2) don't all open at once on "/".
      if (this.el.dataset.inserterGlobal === "true") {
        this.onDocKey = e => {
          if (e.key !== "/" || this.isOpen()) return
          const t = e.target
          const tag = (t.tagName || "").toLowerCase()
          if (tag === "input" || tag === "textarea" || t.isContentEditable) return
          e.preventDefault()
          this.open()
        }
        document.addEventListener("keydown", this.onDocKey)
      }
    },

    destroyed() {
      document.removeEventListener("click", this.onDocClick)
      if (this.onDocKey) document.removeEventListener("keydown", this.onDocKey)
    },

    options() {
      return Array.from(this.el.querySelectorAll("[data-inserter-item]"))
    },

    visibleOptions() {
      return this.options().filter(o => !o.closest("[data-inserter-option]").hidden)
    },

    isOpen() {
      return !this.menu.hidden
    },

    toggle() {
      this.isOpen() ? this.close() : this.open()
    },

    open() {
      this.menu.hidden = false
      this.trigger.setAttribute("aria-expanded", "true")
      this.search.value = ""
      this.filter()
      this.search.focus()
    },

    close({focusTrigger = true} = {}) {
      this.menu.hidden = true
      this.trigger.setAttribute("aria-expanded", "false")
      if (focusTrigger) this.trigger.focus()
    },

    filter() {
      const q = this.search.value.trim().toLowerCase()
      this.options().forEach(opt => {
        const li = opt.closest("[data-inserter-option]")
        const label = (li.dataset.label || "").toLowerCase()
        const type = (opt.getAttribute("phx-value-type") || "").toLowerCase()
        li.hidden = q !== "" && !label.includes(q) && !type.includes(q)
      })
      const visible = this.visibleOptions()
      this.empty.hidden = visible.length > 0
      this.activeIndex = 0
      this.highlight()
    },

    highlight() {
      const visible = this.visibleOptions()
      this.options().forEach(o => o.setAttribute("aria-selected", "false"))
      const active = visible[this.activeIndex]
      if (active) {
        active.setAttribute("aria-selected", "true")
        active.scrollIntoView({block: "nearest"})
        this.search.setAttribute("aria-activedescendant", active.id)
      } else {
        this.search.removeAttribute("aria-activedescendant")
      }
    },

    move(delta) {
      const count = this.visibleOptions().length
      if (count === 0) return
      this.activeIndex = (this.activeIndex + delta + count) % count
      this.highlight()
    },

    onSearchKey(e) {
      switch (e.key) {
        case "ArrowDown":
          e.preventDefault()
          this.move(1)
          break
        case "ArrowUp":
          e.preventDefault()
          this.move(-1)
          break
        case "Enter": {
          e.preventDefault()
          const active = this.visibleOptions()[this.activeIndex]
          if (active) active.click()
          break
        }
        case "Escape":
          e.preventDefault()
          this.close()
          break
      }
    },
  },
  // Drag-and-drop reordering for editor block lists. On drop it reads the new
  // order of `data-sort-id`s and pushes a "reorder" event to the LiveView —
  // or the event `data-sort-event` names, with `data-sort-field` as `field`,
  // for a list that is one of several on the page (a group field's rows).
  // `data-sort-handle` names the handle selector when a list nests inside
  // another one's items (a flexible field's item cards): each list then picks
  // out its own handles and a drag in the inner list never starts the outer.
  Sortable: {
    mounted() {
      this.sorter = Sortable.create(this.el, {
        animation: 150,
        handle: this.el.dataset.sortHandle || "[data-drag-handle]",
        ghostClass: "opacity-40",
        onEnd: () => {
          const order = Array.from(this.el.children)
            .map(c => c.dataset.sortId)
            .filter(id => id !== undefined)
          const {sortEvent, sortField} = this.el.dataset
          // For `FormUnsaved`: offline, the page is all that knows of the move.
          this.el.dispatchEvent(new CustomEvent("kiln:moved", {bubbles: true}))
          this.pushEvent(sortEvent || "reorder", sortField ? {field: sortField, order} : {order})
        },
      })
    },
    destroyed() {
      this.sorter && this.sorter.destroy()
    },
  },

  // Drag-to-reorder for one level of the navigation menu tree (#466). Unlike
  // `Sortable`, each list reports which parent it belongs to — a menu renders
  // one list per level, so a bare "reorder" would be ambiguous. Depth changes
  // are the indent/outdent buttons, not the drag: dropping *into* a sibling is
  // hard to hit and impossible with a keyboard, and this tree is the site's
  // navigation.
  MenuSortable: {
    mounted() {
      this.sorter = Sortable.create(this.el, {
        animation: 150,
        handle: "[data-drag-handle]",
        ghostClass: "opacity-40",
        onEnd: () => {
          const order = Array.from(this.el.children)
            .map(c => c.dataset.sortId)
            .filter(id => id !== undefined)
          this.pushEvent("reorder_items", {parent_id: this.el.dataset.parentId || "", order})
        },
      })
    },
    destroyed() {
      this.sorter && this.sorter.destroy()
    },
  },

  // Nested drag-and-drop for a `columns` block's children (#335): one Sortable
  // per column list, all sharing a group so a child can be dragged within a
  // column or across into a sibling column of the same block. On any drop it
  // reports the full new structure — the ordered child ids of every column — so
  // the server rebuilds the tree authoritatively (LiveView then reconciles the
  // DOM back to the server-rendered order, keying on each child's stable id).
  NestedBlockSortable: {
    mounted() {
      this.init()
    },
    updated() {
      if (afterDrag(this.el, () => this.updated())) return
      // Re-init so a newly added/removed column list gets (or drops) its sorter.
      this.destroySorters()
      this.init()
    },
    destroyed() {
      this.destroySorters()
    },
    init() {
      const blockId = this.el.dataset.blockId
      const group = `nested-cols-${blockId}`
      this.sorters = Array.from(this.el.querySelectorAll("[data-col-list]")).map(list =>
        Sortable.create(list, {
          group,
          animation: 150,
          handle: "[data-child-handle]",
          ghostClass: "opacity-40",
          onEnd: () => {
            const cols = Array.from(this.el.querySelectorAll("[data-col-list]")).map(col =>
              Array.from(col.querySelectorAll("[data-child-id]")).map(c => c.dataset.childId),
            )
            this.el.dispatchEvent(new CustomEvent("kiln:moved", {bubbles: true}))
            this.pushEvent("col_reorder", {id: blockId, cols})
          },
        }),
      )
    },
    destroySorters() {
      ;(this.sorters || []).forEach(s => s.destroy())
      this.sorters = []
    },
  },

  // Drag-to-reorder for a gallery block's images (#482). A single list, so it
  // needs neither the shared group of NestedBlockSortable nor its re-init on
  // update — but it does report the full new order rather than a delta, for the
  // same reason: the server rebuilds the list authoritatively and LiveView
  // reconciles the DOM back to the server-rendered order.
  //
  // Dragging is an enhancement, not the mechanism: each row also carries move
  // up/down buttons that push the same reorder through the keyboard, so a
  // pointer is never the only way to reorder a gallery.
  GallerySortable: {
    mounted() {
      const blockId = this.el.dataset.blockId
      this.sorter = Sortable.create(this.el, {
        animation: 150,
        handle: "[data-image-handle]",
        ghostClass: "opacity-40",
        onEnd: () => {
          const order = Array.from(this.el.querySelectorAll("[data-image-row]")).map(
            row => row.dataset.imageRow,
          )
          this.pushEvent("gallery_reorder", {bid: blockId, order})
        },
      })
    },
    destroyed() {
      this.sorter && this.sorter.destroy()
    },
  },

  // Drag-and-keyboard rescheduling on the editorial calendar's month/week grid.
  //
  // One hook on the whole grid rather than one per day: the day cells are drop
  // targets for each other, so they have to share a Sortable group, and a hook
  // per cell would create and destroy forty-two of them on every month change.
  //
  // Both paths end in the same server event with the same payload — the target
  // DATE, computed here. The alternative (drag sends a date, keys send a delta)
  // is two payload shapes into one handler, which is how a guard clause ends up
  // silently not matching one of them.
  //
  // Only chips marked `data-reschedulable` move. A go-live that already
  // happened is history, and a review-due date is derived from an attestation
  // and a cadence — there is no honest way to drag it without falsifying one of
  // them, so it stays put and offers "Mark reviewed" instead.
  //
  // That attribute lives on the cell's <li>, and `draggable` below depends on
  // it staying there: Sortable matches the selector against the list's DIRECT
  // CHILDREN, so moving it back down onto the <a> stops every drag from
  // starting — with no error, because "nothing is draggable" is a legitimate
  // state. `e2e/tests/calendar_drag.spec.js` is what notices.
  CalendarDrag: {
    mounted() {
      this.sorters = []
      this.setup()
      // Arrow keys move a focused chip: ←/→ by a day, ↑/↓ by a week, which is
      // what the grid's own geometry implies. Delegated on the container so it
      // survives LiveView patching the cells underneath.
      this.onKeyDown = e => this.nudge(e)
      this.el.addEventListener("keydown", this.onKeyDown)
    },

    updated() {
      if (afterDrag(this.el, () => this.updated())) return
      this.setup()
    },

    destroyed() {
      this.el.removeEventListener("keydown", this.onKeyDown)
      this.teardown()
    },

    teardown() {
      this.sorters.forEach(s => s.destroy())
      this.sorters = []
    },

    setup() {
      this.teardown()

      this.el.querySelectorAll("[data-calendar-drop]").forEach(list => {
        this.sorters.push(
          Sortable.create(list, {
            group: "calendar",
            animation: 150,
            draggable: "[data-reschedulable]",
            ghostClass: "opacity-40",
            onEnd: evt => {
              const date = evt.to.dataset.calendarDrop
              // Dropped back where it started — nothing moved, so don't write.
              if (!date || date === evt.from.dataset.calendarDrop) return
              this.reschedule(evt.item, date)
            },
          }),
        )
      })
    },

    nudge(e) {
      const chip = e.target.closest("[data-reschedulable]")
      if (!chip) return

      const days = {ArrowLeft: -1, ArrowRight: 1, ArrowUp: -7, ArrowDown: 7}[e.key]
      if (days === undefined) return

      // The chip is a link; arrows would otherwise scroll the page under it.
      e.preventDefault()

      const from = chip.dataset.eventDate
      if (!from) return

      // Parse as UTC noon, not midnight: adding days to a midnight Date drifts
      // across a DST boundary in local time and lands on the wrong day.
      const at = new Date(`${from}T12:00:00Z`)
      at.setUTCDate(at.getUTCDate() + days)
      this.reschedule(chip, at.toISOString().slice(0, 10))
    },

    reschedule(chip, date) {
      this.pushEvent("reschedule", {
        id: chip.dataset.eventId,
        type: chip.dataset.eventType,
        kind: chip.dataset.eventKind,
        date: date,
      })
    },
  },
}

// Collapsible nav sections (#1319), persisted the same way the rail is: the
// list of collapsed group keys lives on <html data-nav-collapsed>, which
// LiveView never patches, and in localStorage, which root.html.heex replays
// before first paint. The server always renders the expanded markup — CSS does
// the hiding — so the only thing left to correct here is `aria-expanded`.
const collapsedGroups = () =>
  (document.documentElement.dataset.navCollapsed || "").split(" ").filter(Boolean)

// One head, told what <html> already says. A section holding the current page
// is kept open by app.css whatever <html> says, so it reads as expanded too.
const markNavGroup = btn =>
  btn.setAttribute(
    "aria-expanded",
    String(
      !collapsedGroups().includes(btn.dataset.navGroupToggle) ||
        !!btn.closest(".side-group")?.querySelector("[aria-current]"),
    ),
  )

const syncNavGroups = () =>
  document.querySelectorAll("[data-nav-group-toggle]").forEach(markNavGroup)

// morphdom calls onNodeAdded for every node of an added subtree, so coalesce
// those calls into one pass over the few heads once the patch is done.
let navSyncQueued = false
const queueNavSync = () => {
  if (navSyncQueued) return
  navSyncQueued = true
  queueMicrotask(() => {
    navSyncQueued = false
    syncNavGroups()
  })
}

// Navigating moves aria-current, which changes which sections read as open.
window.addEventListener("phx:page-loading-stop", syncNavGroups)

// Blocked storage must not stop this file (#2773): LiveSocket reads both stores
// in its constructor, and the console toggles below write to the local one.
const localStore = safeStorage("localStorage")
const sessionStore = safeStorage("sessionStorage")

const toggleNavGroup = key => {
  const collapsed = collapsedGroups()
  const next = collapsed.includes(key)
    ? collapsed.filter(k => k !== key)
    : [...collapsed, key]
  if (next.length) document.documentElement.dataset.navCollapsed = next.join(" ")
  else delete document.documentElement.dataset.navCollapsed
  try {
    localStore.setItem("kiln:nav-collapsed", next.join(" "))
  } catch (_) {
    // Storage full: the section still toggles for this page view.
  }
  syncNavGroups()
}

syncNavGroups()

// A page a shared cache may store carries no token (#2630,
// KilnCMSWeb.SharedCache). Those pages mount no LiveView, so the socket never
// needs one there; reading it must not throw and stop the rest of this file.
const csrfToken = document.querySelector("meta[name='csrf-token']")?.getAttribute("content")
watchDrags(document)
// First, so that whatever else hears of a hold finds the text on screen.
const untaken = watchUntaken()
const liveSocket = new LiveSocket("/live", Socket, {
  longPollFallbackMs: 2500,
  localStorage: localStore,
  sessionStorage: sessionStore,
  params: view => ({_csrf_token: csrfToken, ...editorPage(view)}),
  hooks: {...colocatedHooks, ...Hooks},
  dom: {
    onPatchStart() {
      notePatchStart()
      untaken.patchStart()
    },
    onPatchEnd: notePatchEnd,
    // <details> open/closed is client-side state the server template doesn't
    // track, so a patch (e.g. the editor's per-keystroke validate) would reset
    // every accordion to its rendered default. Keep the user's toggle unless
    // the *server-rendered* value itself changed — that still lets the server
    // force a section open (e.g. "Custom fields" when it gains errors).
    // `data-server-open` (last seen server value) is seeded by the document
    // "toggle" listener below and kept current here.
    onBeforeElUpdated(from, to) {
      // The advisory click-to-locate marks (assets/js/advisory_jump.js) are
      // client-side classes on server-rendered elements — the block card, an
      // alt input — and the very act of landing on one triggers a patch
      // (BlockPresence reports the focus; a sidebar field pushes
      // `field_focus`) that would otherwise strip them the instant they
      // appeared. Carry them across; the module removes them itself.
      //
      // `fresh` (saved_ticker.js) is the same shape: the save that just
      // landed fires its own follow-up patches (preview refresh, presence),
      // and the server-rendered class never includes it, so an untimed
      // patch racing the 2.6s flash would clip it to a blink.
      for (const cls of ["kiln-issue-mark", "kiln-focus-pulse", "fresh"]) {
        if (from.classList.contains(cls)) to.classList.add(cls)
      }
      // The nav section heads always arrive from the server as expanded
      // (#1319) — the collapse lives on <html data-nav-collapsed> and in CSS,
      // so a patch would otherwise tell a screen reader a section is open
      // while it is drawn shut. `onNodeAdded` below covers the other half: a
      // live redirect rebuilds the sidebar rather than updating it.
      if (from.hasAttribute("data-nav-group-toggle")) markNavGroup(to)
      // A focused editor input takes a rebuilt form's value (#3877).
      if (carryFocusedValue(from, to)) announceReplaced(from.form)
      // An item being dragged stays where the person has it.
      keepDrag(from, to)
      noteRendered(from, to)
      if (from.tagName === "DETAILS") {
        const serverOpen = to.hasAttribute("open")
        const prevServerOpen = from.dataset.serverOpen
        if (prevServerOpen !== undefined && (prevServerOpen === "true") === serverOpen) {
          to.toggleAttribute("open", from.open)
        }
        to.dataset.serverOpen = String(serverOpen)
      }
    },

    onNodeAdded() {
      queueNavSync()
    },
  },
})

// First-toggle seed for the <details> preservation above: before any patch has
// stamped data-server-open, a user toggle means the pre-toggle state was the
// server-rendered one. "toggle" doesn't bubble, so listen in capture phase.
document.addEventListener(
  "toggle",
  e => {
    const el = e.target
    if (el.tagName === "DETAILS" && el.dataset.serverOpen === undefined) {
      el.dataset.serverOpen = String(!el.open)
    }
  },
  true
)

// Clicking a finding in the editor's advisory panels scrolls to and
// highlights what it is about — see assets/js/advisory_jump.js.
initAdvisoryJump()

// Human verification on public forms (#2249): the site's pages are dead
// renders, so their widgets are mounted here rather than by a hook — see
// `mountAll` in assets/js/challenge.js. The embed loads its own copy.
mountFormChallenges()

// A button carrying `data-kiln-reveal="<id>"` scrolls to and focuses that
// section once its click has been answered — see assets/js/reveal_section.js.
initRevealSection()

// The same, asked for by the server (`/editor/backups?run=<id>`, #2875) — see
// `initServerReveal` in assets/js/reveal_section.js.
initServerReveal()

// The passkey option on the second-factor prompt (#2247), a dead page — see
// `initPasskeyStepUp` in assets/js/passkeys.js.
initPasskeyStepUp()

// `data-confirm` asks in Kiln's own dialog — see assets/js/confirm_dialog.js.
initConfirmDialog()

// Safari on iOS applies `:active` only on a page that listens for touches, so
// without this the pressed states in app.css never show there.
document.addEventListener("touchstart", () => {}, {passive: true})

// ⌘K / Ctrl-K opens the editor search palette from anywhere — see
// assets/js/search_shortcut.js, which public.js shares.
initSearchShortcut()

// "?" opens the console's keyboard shortcut list (#1839) — the panel the
// account menu's "Keyboard shortcuts" item opens with `popovertarget`. Same
// guard as ⌘K and "/": never while typing in a field, where "?" is a character.
window.addEventListener("keydown", e => {
  if (e.key !== "?" || e.metaKey || e.ctrlKey || e.altKey || e.defaultPrevented) return
  const t = e.target
  const tag = (t.tagName || "").toLowerCase()
  if (tag === "input" || tag === "textarea" || tag === "select" || t.isContentEditable) return
  const panel = document.getElementById("keyboard-shortcuts")
  if (!panel || typeof panel.showPopover !== "function" || panel.matches(":popover-open")) return
  e.preventDefault()
  panel.showPopover()
  document.getElementById("keyboard-shortcuts-close")?.focus()
})

// A page without a LiveView socket gets the platform cue here; LiveView pages
// get it (and keep it across navigations) from the `SearchKbd` hook.
document.querySelectorAll("[data-kiln-search-kbd]").forEach(setSearchKbdCue)

// Show progress bar on live navigation and form submits
topbar.config({barColors: {0: "#29d"}, shadowColor: "rgba(0, 0, 0, .3)"})
window.addEventListener("phx:page-loading-start", _info => topbar.show(300))

// A field-lock takeover went through: put the caret where the person asked to
// be. Core fields are bare names ("title" → form[title]); block fields are full
// form paths; a rich-text body is its TipTap host, which may still be
// remounting when the lock arrives, so the lookup is retried briefly.
window.addEventListener("phx:lock_granted", ({detail}) => {
  const field = detail && detail.field
  if (!field) return
  const name = field.includes("[") ? field : `form[${field}]`
  const find = () =>
    document.querySelector(`[data-lock-field="${CSS.escape(field)}"] .ProseMirror`) ||
    document.querySelector(`[name="${CSS.escape(name)}"]`)
  let tries = 0
  const attempt = () => {
    const el = find()
    if (el) return el.focus()
    if (++tries < 10) setTimeout(attempt, 100)
  }
  attempt()
})
window.addEventListener("phx:page-loading-stop", _info => topbar.hide())

// Scroll an editor field into view, pulse it and focus it. Shared by the
// FocusField deep-link hook and `phx:kiln:focus-field`, which the content
// editor pushes when "Edit URL" (or a save refused on the slug) opens
// Settings → URL: the event lands after the patch that un-hides the panel.
function focusEditorField(name) {
  const target =
    document.getElementById(`custom-field-${name}`) ||
    document.querySelector(`[phx-value-field="${CSS.escape(name)}"]`)
  if (!target) return
  for (let d = target.closest("details"); d; d = d.parentElement.closest("details")) {
    d.open = true
  }
  target.scrollIntoView({behavior: "smooth", block: "center"})
  const wrap = target.closest("div") || target
  wrap.classList.add("kiln-focus-pulse")
  setTimeout(() => wrap.classList.remove("kiln-focus-pulse"), 1600)
  if (typeof target.focus === "function") target.focus({preventScroll: true})
}

window.addEventListener("phx:kiln:focus-field", ({detail}) => {
  if (detail && detail.field) requestAnimationFrame(() => focusEditorField(detail.field))
})

// A required custom field in a hidden tab or collapsed section is shown when
// the browser refuses a save over it — see assets/js/reveal_invalid_field.js.
initRevealInvalidField(liveSocket)

// A live connection the site's admin allowlist refuses (#4093). Before the first
// view is made; what it asks about is only there further down.
const plainTyping = watchTyping({
  lost: () => heldTyping.lost(),
  online: () => liveSocket.main?.channel.state === "joined",
})
const refusals = watchRefusals(liveSocket, {
  // What is typed to sign in or to search is not text to keep.
  hasUnsaved: () =>
    !document.querySelector("main[data-credentials]") && (pageHasUnsaved({refused: true}) || plainTyping.any()),
  storage: lastingStorage(),
  notify: cause => {
    if (cause) topbar.hide()
    if (cause) plainTyping.refused()
    // Nothing typed so far has gone out, however long ago it was.
    if (cause && !plainTyping.joined()) heldTyping.undecided({all: true})
    else if (cause) heldTyping.refused()
    window.dispatchEvent(new CustomEvent("kiln:live-refused", {detail: {cause}}))
    return !!document.getElementById("refused-notice")
  },
  hold: holdPage,
  freeze,
})
document.addEventListener("click", e => e.target.closest?.("[data-refused-leave]") && refusals.leave())

// connect if there are any LiveViews on the page
liveSocket.connect()
// Before a held page is given back, what was typed meanwhile.
const heldTyping = watchHeldTyping(liveSocket)
// In the content editor, a page edited in place, or any other form.
const pageHasUnsaved = which => {
  const form = document.querySelector("form[phx-hook=UnsavedGuard]")
  const dirty = !!form && (form.dataset.dirty === "true" || hasUnsaved(form))
  return dirty || inlineUnsaved() || heldTyping.typedInto(which) || hasUnshared()
}
// Unsaved text outlives the server closing the line, and a page it can't open.
keepUnsavedLine(liveSocket, () => pageHasUnsaved())
// A line that is cut without a goodbye looks exactly like a working one; this
// asks for itself while the page is in front and rebuilds a quiet line.
watchLiveness(liveSocket)
// "We can't find the internet" / "Something went wrong!" only once the trouble
// has lasted, with a "Try again" button (#1821) — see connection_notice.js.
watchConnectionNotices(liveSocket, pageHasUnsaved)

// Installable editor PWA (#65). Gated on the manifest link, which the root
// layout emits only for authorised editors/admins — so a public reader browsing
// delivered content never registers a service worker. Failure is silent by
// design: the worker only adds an offline fallback and the install prompt, and
// neither is worth a console error on a browser that refuses (private mode,
// disabled storage, insecure origin).
if ("serviceWorker" in navigator && document.querySelector('link[rel="manifest"]')) {
  window.addEventListener("load", () => {
    navigator.serviceWorker.register("/sw.js").catch(() => {})
  })
}

// expose liveSocket on window for web console debug logs and latency simulation:
// >> liveSocket.enableDebug()
// >> liveSocket.enableLatencySim(1000)  // enabled for duration of browser session
// >> liveSocket.disableLatencySim()
window.liveSocket = liveSocket

// The lines below enable quality of life phoenix_live_reload
// development features:
//
//     1. stream server logs to the browser console
//     2. click on elements to jump to their definitions in your code editor
//
// Console sidebar (Layouts.console/1). Plain document listeners rather than a
// hook: they work before the socket connects, and the rail state they flip
// lives on <html data-sidebar>, which LiveView never patches, so it outlives
// every live navigation. root.html.heex restores it before first paint.
const railMode = () =>
  document.documentElement.dataset.sidebar === "collapsed" &&
  matchMedia("(min-width: 64rem)").matches

// The rail shows icons alone, so name the one under the pointer or keyboard
// focus. One fixed element on <body>: the nav scrolls, and a tooltip placed
// inside it would be clipped by its own overflow.
let sideTip = null
const hideSideTip = () => sideTip?.remove()
const showSideTip = el => {
  if (!railMode()) return hideSideTip()
  sideTip ||= Object.assign(document.createElement("div"), {className: "side-tip"})
  sideTip.setAttribute("aria-hidden", "true")
  sideTip.textContent = el.dataset.sideTip
  const r = el.getBoundingClientRect()
  sideTip.style.top = `${r.top + r.height / 2}px`
  sideTip.style.left = `${r.right + 10}px`
  document.body.append(sideTip)
}
const onSideTipTarget = e => {
  const el = e.target.closest?.(".side-shell [data-side-tip]")
  el ? showSideTip(el) : hideSideTip()
}
document.addEventListener("pointerover", onSideTipTarget)
document.addEventListener("focusin", onSideTipTarget)
document.addEventListener("scroll", hideSideTip, true)
window.addEventListener("phx:page-loading-start", hideSideTip)

// The disclosure shape of a `data-autoclose` menu (see the click handler
// below). Its trigger opens it with a LiveView JS command, and LiveView
// re-applies a JS command's attributes after every patch, so closing goes
// through `liveSocket.js()` too: a plain setAttribute would be undone by the
// next patch, reopening the menu.
const openDisclosureTriggers = () => [
  ...document.querySelectorAll(
    '[data-autoclose]:not(details) [aria-expanded="true"][aria-controls]'
  )
]
function closeDisclosure(trigger) {
  const js = liveSocket.js()
  js.setAttribute(trigger, "aria-expanded", "false")
  const panel = document.getElementById(trigger.getAttribute("aria-controls"))
  if (panel) js.setAttribute(panel, "hidden", "hidden")
}

document.addEventListener("click", e => {
  if (e.target.closest("[data-sidebar-toggle]")) {
    const collapse = document.documentElement.dataset.sidebar !== "collapsed"
    if (collapse) document.documentElement.dataset.sidebar = "collapsed"
    else delete document.documentElement.dataset.sidebar
    try {
      localStore.setItem("kiln:sidebar", collapse ? "collapsed" : "expanded")
    } catch (_) {
      // Storage full: the rail still toggles for this page view, and the
      // focus hand-off and menu closing below still run.
    }
    hideSideTip()
    // The clicked toggle just hid itself; hand focus to its twin.
    document.querySelector(collapse ? ".side-expand" : ".side-collapse")?.focus()
  }
  // In rail mode the group heads are hairlines with no label, so a collapsed
  // section would lose its items with nothing on screen to say why. CSS
  // already forces them open there; refuse the toggle so the two agree.
  const groupToggle = e.target.closest("[data-nav-group-toggle]")
  if (groupToggle && !railMode()) toggleNavGroup(groupToggle.dataset.navGroupToggle)
  // Self-closing menus declare `data-autoclose`, in one of two shapes:
  //   - a <details data-autoclose> (the sidebar account menu, the top bar's
  //     notification bell): closed = no `open` attribute;
  //   - a disclosure, any other element holding a <button aria-expanded
  //     aria-controls> that shows and hides the panel it names (the content
  //     list's New menu): closed = panel `hidden`, trigger aria-expanded="false".
  // A click anywhere outside closes them. Keyed on the attribute rather than
  // each class, so the next such menu opts in by declaring it instead of by
  // editing this file.
  document.querySelectorAll("details[data-autoclose][open]").forEach(d => {
    if (!d.contains(e.target)) d.removeAttribute("open")
  })
  openDisclosureTriggers().forEach(t => {
    if (!t.closest("[data-autoclose]").contains(e.target)) closeDisclosure(t)
  })
})
document.addEventListener("keydown", e => {
  if (e.key !== "Escape") return
  // Only an open menu claims Escape; otherwise it belongs to whatever has
  // focus (a search box, a modal), and focus stays where it is.
  const details = document.querySelector("details[data-autoclose][open]")
  if (details) {
    details.removeAttribute("open")
    // Focus goes back to the control that opened it, not to <body>.
    details.querySelector("summary")?.focus()
    return
  }
  const trigger = openDisclosureTriggers()[0]
  if (!trigger) return
  closeDisclosure(trigger)
  trigger.focus()
})

// The mobile nav drawer (the same `console/1` shell). The checkbox + <label>
// pair keeps it opening with no JS at all; everything here is the layer on top:
// the state a screen reader hears, Escape, the keys a <label> ignores, focus
// moved in and handed back, and a close on navigation.
//
// That last one is not cosmetic: a live navigation patches the page in place
// rather than reloading it, so a drawer opened on a phone would otherwise stay
// spread over the page the reader just asked for.
const navToggle = () => document.getElementById("kiln-nav-toggle")
const navButton = () => document.getElementById("kiln-nav-button")
// Below lg the sidebar is a drawer; at lg and up it is simply the sidebar, and
// none of this applies.
const drawerMode = () => !matchMedia("(min-width: 64rem)").matches
const drawerOpen = () => !!navToggle()?.checked && drawerMode()
const drawerFocusables = () =>
  Array.from(
    document.getElementById("console-sidebar")?.querySelectorAll(
      'a[href], button:not([disabled]), summary, [tabindex]:not([tabindex="-1"])',
    ) || [],
  ).filter(el => el.offsetParent !== null)

const syncDrawer = () => navButton()?.setAttribute("aria-expanded", String(!!navToggle()?.checked))

const setDrawer = (open, {moveFocus = true} = {}) => {
  const cb = navToggle()
  if (!cb) return
  cb.checked = open
  syncDrawer()
  if (!moveFocus) return
  if (open) drawerFocusables()[0]?.focus()
  else navButton()?.focus()
}

// A click on the <label> — the hamburger or the backdrop — toggles the checkbox
// natively, so this is where a pointer-opened drawer is finished off. Focus has
// to follow it in: the Tab trap below holds focus inside the open drawer, and
// focus left outside it is exactly what that first Tab would carry away.
// (Setting `checked` from script fires no `change`, so `setDrawer` never
// re-enters here.)
document.addEventListener("change", e => {
  if (e.target.id !== "kiln-nav-toggle") return
  syncDrawer()
  if (!drawerMode()) return
  if (e.target.checked) drawerFocusables()[0]?.focus()
  else navButton()?.focus()
})

// `role="button"` promises Enter and Space; a <label> answers to neither.
document.addEventListener("keydown", e => {
  if (e.target.id !== "kiln-nav-button") return
  if (e.key !== "Enter" && e.key !== " ") return
  e.preventDefault()
  setDrawer(!navToggle()?.checked)
})

document.addEventListener("keydown", e => {
  if (!drawerOpen()) return
  if (e.key === "Escape") return setDrawer(false)
  // The drawer covers the page it sits over, so Tab stays inside it until it
  // is dismissed — otherwise focus walks into content hidden behind a scrim.
  if (e.key !== "Tab") return
  const items = drawerFocusables()
  if (items.length === 0) return
  const edge = e.shiftKey ? items[0] : items[items.length - 1]
  if (document.activeElement !== edge) return
  e.preventDefault()
  ;(e.shiftKey ? items[items.length - 1] : items[0]).focus()
})

document.addEventListener("click", e => {
  // Navigating away closes it; the preset switch and the theme buttons are not
  // navigation, so they leave it open. Focus follows the new page, not the
  // hamburger we just left.
  if (drawerOpen() && e.target.closest("#console-sidebar a[href]")) {
    setDrawer(false, {moveFocus: false})
  }
})
// Anything else that navigates (⌘K, a redirect after a save) closes it too.
window.addEventListener("phx:page-loading-start", () => {
  if (drawerOpen()) setDrawer(false, {moveFocus: false})
})
// Widening to desktop dissolves the drawer into the sidebar; leave no checked
// box behind to spring open when the window narrows again.
matchMedia("(min-width: 64rem)").addEventListener("change", e => {
  if (e.matches && navToggle()?.checked) setDrawer(false, {moveFocus: false})
})

if (process.env.NODE_ENV === "development") {
  window.addEventListener("phx:live_reload:attached", ({detail: reloader}) => {
    // Enable server log streaming to client.
    // Disable with reloader.disableServerLogs()
    reloader.enableServerLogs()

    // Open configured PLUG_EDITOR at file:line of the clicked element's HEEx component
    //
    //   * click with "c" key pressed to open at caller location
    //   * click with "d" key pressed to open at function component definition location
    let keyDown
    window.addEventListener("keydown", e => keyDown = e.key)
    window.addEventListener("keyup", _e => keyDown = null)
    window.addEventListener("click", e => {
      if(keyDown === "c"){
        e.preventDefault()
        e.stopImmediatePropagation()
        reloader.openEditorAtCaller(e.target)
      } else if(keyDown === "d"){
        e.preventDefault()
        e.stopImmediatePropagation()
        reloader.openEditorAtDef(e.target)
      }
    }, true)

    window.liveReloader = reloader
  })
}


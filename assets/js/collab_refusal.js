// What a page does when the site's admin allowlist refuses its collaboration
// connection (#3941): reload, so the HTTP gate judges the page and shows its own
// refusal. Kept apart from collab.js so it can be tested under `node --test`.
//
// The reload can be admitted all the same: a network with IPv4 and IPv6 may use
// one for the page and the other for the socket. Reloading again would loop, so
// a refusal that follows a reload goes to a page that says so instead. The
// reload is remembered in sessionStorage, which survives it and belongs to this
// tab. Where the browser keeps none, nothing would remember the reload, so the
// first refusal already goes to that page.
//
// Text comes first. What was typed while the line was down is in this page's
// copy of the room and nowhere else, and a title may be waiting for its
// autosave. A page holding any such text leaves the room (`detach`: the blocks
// go on as single-user editors, which save through the form) and gives that
// save a moment before it goes. When someone else saved in between, the form is
// `held` behind the conflict banner and only the person can say what becomes of
// it, so the page waits for that.
//
// A page whose live connection is refused as well can't save anything, and stays
// for as long as it holds something (`paused`, ./live_refusal.js). The moment for
// the save starts when that ends.
//
// While the page goes it takes no typing (`freeze`), however long the server
// takes: nothing would save it. It takes typing again when the browser asked
// about unsaved changes and the page is still here, which is how "stay" looks,
// or when nothing came for so long that the load is given up. Then it leaves the
// room too, or its typing would reach neither the room nor the form.
import {safeStorage} from "./safe_storage.js"

export const REFUSED_PAGE = "/editor/collaboration-refused"

const RELOADED_AT = "kiln:collab-refused-reload"

// How long a reload counts as "just now". Longer than a slow page takes to load
// and join; short enough that a refusal later in the day reloads again.
export const RELOAD_MEMORY_MS = 5 * 60 * 1000

// How long unsaved text gets to be saved before the page goes anyway. The
// browser then asks, since the form still holds unsaved changes.
export const SAVE_WAIT_MS = 10000
const SAVE_POLL_MS = 250

// How long after the browser asked the person a page still here counts as
// staying. Someone who chose to leave is gone by then, or on a slow server has
// already said that what they type may go.
export const STAYED_MS = 3000

// How long the next page may take before it is called off.
export const GIVE_UP_MS = 60 * 1000

// The tab's sessionStorage, or null when what is written there would not outlive
// the page (`safeStorage` then answers with an in-memory store).
export function lastingStorage(win = globalThis.window) {
  try {
    const storage = safeStorage("sessionStorage", win)
    return storage === win.sessionStorage ? storage : null
  } catch (_) {
    return null
  }
}

// Pushes of this page's own updates that the server has not confirmed: text the
// room may not have. An error or no answer leaves one waiting.
export function trackedUpdates(chan) {
  const waiting = new Set()
  return {
    push(payload) {
      const sent = {}
      waiting.add(sent)
      chan.push("update", payload).receive("ok", () => waiting.delete(sent))
    },
    // A join that succeeded: the caller now sends whatever the room lacks, in
    // one push, which stands for all the earlier ones.
    restart: () => waiting.clear(),
    any: () => waiting.size > 0,
  }
}

export function refusalHandler({
  storage,
  reload,
  leave,
  unshared,
  detach,
  freeze,
  onAsked,
  stop,
  unsaved,
  held,
  paused = () => false,
  now = Date.now,
  timers = globalThis,
}) {
  let handled = false

  const reloadedJustNow = () => {
    const at = storage.getItem(RELOADED_AT)
    const age = now() - Number(at)
    return at !== null && age >= 0 && age < RELOAD_MEMORY_MS
  }

  const go = () => {
    freeze(true)
    let going = true
    const stay = () => {
      if (!going) return
      going = false
      unwatch()
      freeze(false)
      detach()
    }
    const unwatch = onAsked(() => timers.setTimeout(stay, STAYED_MS))
    // Called off first, or the page could still arrive over what is typed next.
    timers.setTimeout(() => {
      if (going) stop()
      stay()
    }, GIVE_UP_MS)
    if (!storage || reloadedJustNow()) return leave()
    try {
      storage.setItem(RELOADED_AT, String(now()))
    } catch (_) {
      return leave()
    }
    reload()
  }

  const goOnceSaved = deadline => {
    if (paused()) deadline = now() + SAVE_WAIT_MS
    else if (!held() && (!unsaved() || now() >= deadline)) return go()
    timers.setTimeout(() => goOnceSaved(deadline), SAVE_POLL_MS)
  }

  return {
    // Once per page: every rejoin hears the refusal again.
    refused() {
      if (handled) return
      handled = true
      if (!paused() && !unshared() && !unsaved() && !held()) return go()
      detach()
      goOnceSaved(now() + SAVE_WAIT_MS)
    },
    // The connection is admitted again, so the next refusal is a new one.
    joined() {
      storage?.removeItem(RELOADED_AT)
    },
  }
}

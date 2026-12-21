// What a rich-text block's editor does with one document change (#3462).
// Kept apart from rich_text.js (TipTap, ProseMirror) so `npm test` can run it
// in node.
//
// Under collaboration the Yjs binding applies other peers' text as ordinary
// ProseMirror transactions, and TipTap's `onUpdate` fires for those as well
// as for the person's own typing. Pushing every one of them meant each tab in
// a room sent the server a body per remote keystroke: N peers, N events and N
// validations for one letter, and a tab nobody touched never idled out.
//
// Only one tab needs the other peers' words in its form: the elected
// persister's (`data-collab-persister`, `KilnCMSWeb.ContentEditor.Session`),
// whose autosave writes everyone's text. It relays them as
// `rich_text_mirror`, which the server handles like `rich_text_body` but does
// not count as the person's activity. Every other tab leaves remote changes
// alone; the person's own edits go out as `rich_text_body` as before, and
// carry the whole document, remote text included.
//
//   * `"local"`: the person's own change — push `rich_text_body`.
//   * `"mirror"`: another peer's change, this tab persists — push
//     `rich_text_mirror`.
//   * `"skip"`: another peer's change, another tab persists — push nothing,
//     but remember the form is behind, in case this tab is elected later.
export function updateKind({remote, persister}) {
  if (!remote) return "local"
  return persister ? "mirror" : "skip"
}

// Whether the host says this tab persists the room. A host without the
// attribute (collaboration off, or an older server) is treated as the
// persister, which is how every tab behaved before #3462.
export function isPersister(dataset) {
  return dataset.collabPersister !== "false"
}

// The event a push goes out under. A push carries the whole document, so it
// is the person's own (`rich_text_body`) whenever anything local is in it, or
// whenever the block is not in a room at all.
export function pushEventName({collab, pendingLocal}) {
  return !collab || pendingLocal ? "rich_text_body" : "rich_text_mirror"
}

// What becomes of a block's words when the LiveView socket rejoins, from the
// stamp of the form they were typed in and the one on the page now
// (`form_stamp/4` in the editor: `<process>-<generation>-<saved content>`).
//
//   * `"wait"`: the page is still the old process's.
//   * `"send"`: nobody saved meanwhile, so the document goes up again. Also in
//     a conflict (no saved content): the form takes it, saving nothing, and the
//     words stay on screen with the rest of the text held there (#3972).
//   * `"reload"`: someone saved, and theirs is what the block shows. With words
//     in it that are not theirs, the caller makes that `"hold"`.
export function afterRejoin(before, now) {
  const [process, , saved] = (before || "").split("-")
  const [nextProcess, , nextSaved] = (now || "").split("-")
  if (process === nextProcess) return "wait"
  return nextSaved === "" || saved === nextSaved ? "send" : "reload"
}

// What a rich-text block says to the server when the LiveView socket rejoins
// (#3387). The rejoin is a new LiveView process that knows nothing of this
// tab: it tracks presence as an ordinary collab tab. A block that fell back
// to a single-user editor (`collab_unavailable`, #2772) must say so again,
// first, or that tab stands in the persister election once more and either
// saves its own form over the room's text or stands down and never saves its
// own. Then the body goes up, if this block has unsaved words and `afterRejoin`
// lets it, or the page goes into conflict over it.
export function rejoinEvents({fellBack, next, edited}) {
  const events = fellBack ? ["collab_unavailable"] : []
  if (["send", "hold"].includes(next) && edited) events.push("rich_text_body")
  return events
}

// Whether the page is being sent away with nothing on it to lose (#3941).
//
// `UnsavedGuard` (app.js) asks before the page unloads while the editor form is
// dirty. The form also counts as dirty for as long as another editor saves this
// tab's text for it, which costs the person nothing. The collaboration code
// (collab.js) knows that case; it is loaded only when an editor joins a room,
// so what it finds is left here for the guard to ask.
let check = () => false

// `nothingToLose` is asked when the page unloads, not now.
export const letGoWhen = nothingToLose => (check = nothingToLose)
export const mayGo = () => check()

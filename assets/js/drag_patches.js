// A SortableJS drag across a LiveView patch.
//
// Pressing a drag handle takes the focus out of the field someone was in, and
// the server answers that blur with a patch, so nearly every drag that follows
// typing has one land in it. An autosave or another editor's change can land in
// any. A patch puts back what the server rendered, which knows nothing of the
// drag:
//
//   * between the press and the first movement it took off the `draggable`
//     SortableJS had just set, and the browser never started the drag;
//   * later on it moved the item back to where it came from, and a drop with no
//     further movement reported the old order.
//
// So the patch is made to agree with the drag before it is applied. Everything
// else in it still goes through: holding it back would leave old values under a
// new form stamp (assets/js/form_focus.js).

// What names a list or one of its items, where it has no id.
const NAMES = [
  "data-sort-id",
  "data-image-row",
  "data-event-id",
  "data-event-kind",
  "data-col-index",
  "data-calendar-drop",
]

// SortableJS's classes for the item: its defaults, and the `ghostClass` every
// list here sets.
const CLASSES = ["sortable-chosen", "sortable-drag", "opacity-40"]

// From the press to the release: `item`, and `scope`, the hook element that
// holds every list the item can be dropped in.
let drag = null
const waiting = new Map()

const active = () => !!drag && drag.item.isConnected

// SortableJS sends its events as DOM events that bubble too.
export function watchDrags(target) {
  target.addEventListener("choose", ({item}) => {
    if (item?.parentElement) drag = {item, scope: item.parentElement.closest("[phx-hook]")}
  })
  target.addEventListener("unchoose", () => {
    drag = null
    const last = [...waiting]
    waiting.clear()
    // After SortableJS is through with the drop, which this event is part of.
    queueMicrotask(() => last.forEach(([el, fn]) => el.isConnected && fn()))
  })
}

// Whether an item inside `el` is being dragged, in which case `fn` runs once it
// has been dropped. For a hook that rebuilds its lists on a patch: destroying
// one ends the drag.
export function afterDrag(el, fn) {
  if (!active() || !el.contains(drag.item)) return false
  waiting.set(el, fn)
  return true
}

// The element of the patch that `el` becomes.
function counterpart(el, root) {
  // LiveView's own name for it is all that is left of an unchanged element
  // that has no id.
  if (el.id) return root.querySelector(`#${CSS.escape(el.id)}`)
  const find = names => {
    const own = names.filter(name => el.hasAttribute(name))
    const selector = own.map(name => `[${name}="${CSS.escape(el.getAttribute(name))}"]`).join("")
    return selector ? root.querySelector(selector) : null
  }
  return find(["data-phx-id"]) || find(NAMES)
}

// Puts the dragged item where it is on the page. The others keep their order in
// a drag, so the item is all there is to move.
function place(to) {
  const {item, scope} = drag
  const moved = counterpart(item, to)
  const list = item.parentElement === scope ? to : counterpart(item.parentElement, to)
  if (!moved || !list || moved.contains(list)) return

  const beside = side => {
    for (let el = item[side]; el; el = el[side]) {
      const found = counterpart(el, list)
      if (found && found !== moved && found.parentElement === list) return found
    }
  }
  const next = beside("nextElementSibling")
  const previous = next ? null : beside("previousElementSibling")

  if (next) next.before(moved)
  else if (previous) previous.after(moved)
  else list.prepend(moved)
}

// From LiveSocket's `onBeforeElUpdated`, before the children are gone over.
export function keepDrag(from, to) {
  if (!active()) return
  if (from === drag.scope && from !== to) return place(to)
  if (!drag.item.contains(from)) return

  // On the item, and `false` on the links and images in it, which the browser
  // would otherwise drag by themselves.
  if (from.hasAttribute("draggable") && !to.hasAttribute("draggable"))
    to.setAttribute("draggable", from.getAttribute("draggable"))
  if (from === drag.item) CLASSES.forEach(c => from.classList.contains(c) && to.classList.add(c))
}

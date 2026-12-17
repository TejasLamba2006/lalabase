import { Controller } from "@hotwired/stimulus"

// Focuses its element once, as it connects: the reply field of a conversation
// opened in the lane beside the list, so the reader types at once. Not the
// `autofocus` attribute: Turbo focuses that after every frame load, whatever
// holds the focus by then. This one leaves the focus where it is
//   - while the person types in a field elsewhere (the list's search, clicked
//     while the lane was still loading), and
//   - on a touch screen, where a focused field opens the on-screen keyboard
//     over the conversation (the query of "Hover only with a mouse").
// Closing the lane gives the focus back to the open row (layout_toggle).
export default class extends Controller {
  static finePointer = "(hover: hover) and (pointer: fine)"

  connect() {
    const finePointer = Boolean(window.matchMedia?.(this.constructor.finePointer).matches)
    if (this.constructor.shouldFocus({ active: document.activeElement, finePointer })) this.element.focus()
  }

  static shouldFocus({ active, finePointer }) {
    if (!finePointer) return false

    return !(active?.isContentEditable || active?.matches?.("input, textarea, select"))
  }
}

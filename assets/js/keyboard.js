// Keyboard control in the manner of a BBS (ADR 0105): arrows or j/k move, → opens,
// ← leaves, / searches, ? shows the help.
//
// A key only moves focus or follows a link that is already on the page. Nothing
// here sends the server an event, so guests need nothing added to their list
// (ADR 0091). Keys can be turned off in the help (WCAG 2.1.4), and the help can
// always be opened by its buttons.

const STORAGE_KEY = "phx:keys"
const ROW = ".row-list-item, .comment-content"
// The one link a row is about. A row without one takes focus itself.
const ROW_LINK = [
  "a.row-list-title",
  "a.search-result-title",
  "a.timeline-item-title",
  "a.timeline-item-comment-article",
  "a.notification-target",
  "a.messages-search-link",
  "a.bookmark-title",
  "a.watching-board-name",
  "a.watching-article-title",
  "a.draft-resume",
  // Not the profiles on other servers, which open in a new tab.
  "a.follow-name:not([target])",
  "a.follower-name:not([target])",
].join(", ")
const TYPING = "input, textarea, select, [contenteditable='true']"
// Widgets with keys of their own.
const WIDGET =
  ".dropdown, details[open] .menu, [role=menu], [role=listbox], [role=toolbar], [role=tablist], [role=dialog], dialog, video, audio"

const enabled = () => {
  try {
    return localStorage.getItem(STORAGE_KEY) !== "off"
  } catch (_e) {
    return true
  }
}

const visible = (el) => (el.checkVisibility ? el.checkVisibility() : el.offsetParent !== null)
const help = () => document.getElementById("keyboard-help")

const rowTarget = (row) => {
  if (row.matches("a[href]")) return row
  // A row collapsed by a muted word hides its link until its summary is opened.
  return (
    [...row.querySelectorAll(ROW_LINK)].find(visible) ||
    [...row.querySelectorAll("summary")].find(visible) ||
    row
  )
}

const focusRow = (row) => {
  const target = rowTarget(row)
  if (target === row && !row.matches("a[href]") && !row.hasAttribute("tabindex")) {
    row.setAttribute("tabindex", "-1")
  }
  target.focus({preventScroll: true})
  // `scroll-padding` keeps the row clear of the header and the bottom bar.
  row.scrollIntoView({block: "nearest", behavior: "instant"})
}

// Moves to the next or previous row; false when there is none, so that the
// browser scrolls instead.
const move = (step, selector) => {
  const main = document.getElementById("main-content")
  if (!main) return false
  const rows = [...main.querySelectorAll(selector)].filter(visible)
  const current = document.activeElement?.closest(selector)
  if (current) {
    const next = rows[rows.indexOf(current) + step]
    if (next) focusRow(next)
    return !!next
  }
  if (step < 0) return false
  // Nothing chosen yet: start with the first row in view.
  const top = document.getElementById("site-header")?.offsetHeight ?? 0
  const first = rows.find((row) => row.getBoundingClientRect().top >= top) || rows[0]
  if (first) focusRow(first)
  return !!first
}

// A row taller than the window is read by scrolling before the arrows leave it.
const rowGoesOn = (step) => {
  const row = document.activeElement?.closest(".row-list-item")
  if (!row) return false
  const box = row.getBoundingClientRect()
  const top = document.getElementById("site-header")?.getBoundingClientRect().bottom ?? 0
  const bar = document.getElementById("status-line")
  const bottom = bar && visible(bar) ? bar.getBoundingClientRect().top : window.innerHeight
  return step > 0 ? box.bottom > bottom + 1 : box.top < top - 1
}

// ← and / leave the page, so they wait while there is unsent text on it. A
// hidden textarea counts: the Markdown preview hides the one being written in.
// Other fields say so themselves, as a search field may stay filled in.
const unsentText = () =>
  [...document.querySelectorAll("#main-content textarea, #main-content [data-unsent-text]")].some(
    (field) => field.value.trim() !== "",
  )

const follow = (link) => {
  if (!link) return false
  link.click()
  return true
}

const openRow = () => {
  const row = document.activeElement?.closest(ROW)
  if (!row || document.activeElement !== rowTarget(row)) return false
  return document.activeElement.matches("a[href]") && follow(document.activeElement)
}

const goBack = () => {
  if (unsentText()) return false
  const links = document.querySelectorAll("#main-content [data-key-back]")
  if (links.length > 0) return follow(links[links.length - 1])
  return window.location.pathname !== "/" && follow(document.getElementById("nav-logo"))
}

const goSearch = () => {
  const field = document.getElementById("search-query-input")
  if (field) {
    field.focus()
    field.select()
    return true
  }
  return !unsentText() && follow(document.querySelector("[data-key-search]"))
}

const showHelp = () => {
  const dialog = help()
  if (!dialog || dialog.open) return false
  dialog.querySelector("#keyboard-help-enabled").checked = enabled()
  dialog.showModal()
  return true
}

// A code block or a table that scrolls sideways keeps ← for itself.
const inScroller = () => {
  const box = document.activeElement?.closest("pre, .overflow-x-auto")
  return !!box && box.scrollWidth > box.clientWidth
}

const ACTIONS = {
  j: () => move(1, ROW),
  k: () => move(-1, ROW),
  // Only in lists: a long article scrolls with the arrows as usual.
  ArrowDown: () => !rowGoesOn(1) && move(1, ".row-list-item"),
  ArrowUp: () => !rowGoesOn(-1) && move(-1, ".row-list-item"),
  ArrowRight: openRow,
  ArrowLeft: () => !inScroller() && goBack(),
  "/": goSearch,
  "?": showHelp,
}

document.addEventListener("keydown", (e) => {
  if (e.defaultPrevented || e.ctrlKey || e.metaKey || e.altKey) return
  // An IME is composing (229 is what browsers send for its first key).
  if (e.isComposing || e.keyCode === 229) return
  if (!Object.hasOwn(ACTIONS, e.key) || !enabled()) return
  if (e.target instanceof Element && e.target.closest(`${TYPING}, ${WIDGET}`)) return
  if (document.querySelector("dialog[open], .modal-open")) return
  // Selecting text with Shift and the arrows.
  if (e.shiftKey && e.key.startsWith("Arrow")) return
  // Leaving once is enough: a held key would run through page after page.
  if (e.repeat && !["j", "k", "ArrowDown", "ArrowUp"].includes(e.key)) return
  if (ACTIONS[e.key]()) e.preventDefault()
})

document.addEventListener("click", (e) => {
  if (e.target instanceof Element && e.target.closest("[data-keyboard-help]")) showHelp()
})

document.addEventListener("change", (e) => {
  if (e.target.id !== "keyboard-help-enabled") return
  try {
    if (e.target.checked) localStorage.removeItem(STORAGE_KEY)
    else localStorage.setItem(STORAGE_KEY, "off")
  } catch (_e) {
    // Storage is blocked: the choice cannot be kept.
  }
})

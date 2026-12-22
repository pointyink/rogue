// @ts-check
//
// Live presence: stream the local caret/selection to the other members of a
// doc, and expose theirs as DOM ranges for the host to paint. Ephemeral by
// construction — the engine never stores it, it is not an op, and a host can
// drop the whole thing without touching the document.
//
// The wire is the existing `json_envelope_v0` (`{type:"presence", cursor:
// {start_id,end_id}}`), so no serde change and no new discriminator. `cursor`
// is the same node-id anchor pair comments use, which survives concurrent
// inserts ahead of it.
//
// Pointers are deliberately not here yet: they are the same pipeline, but the
// shape (coalescing, touch devices, fade) wants its own pass.

import { anchorForRange, resolveAnchor } from './comments.js'

/** @typedef {{ start_id: string, end_id: string, after?: boolean }} Cursor */
/** @typedef {ReturnType<typeof createPresence>} Presence */
/** @typedef {{ left: number, top: number, height: number }} CaretRect */
/**
 * @typedef {{
 *   userId: string,
 *   cursor: Cursor,
 *   range: { startNode: Node, startOffset: number, endNode: Node, endOffset: number } | null,
 *   rect: CaretRect | null,
 *   at: number,
 * }} Peer
 */

/** How long a caret waits after the selection changes before it is sent. */
export const SEND_DEBOUNCE_MS = 120
/** A peer that has not spoken for this long is gone (closed tab, no frame). */
export const PEER_TTL_MS = 10_000

/**
 * Where the local caret should be drawn, in the coordinate space the host uses
 * for its overlay (page coordinates, so a scroll does not move it).
 * @param {Window} win
 * @param {{ startNode: Node, startOffset: number, endNode: Node, endOffset: number } | null} range
 * @returns {CaretRect | null}
 */
export function caretRect(win, range) {
  if (!range || !range.startNode.isConnected) return null
  const doc = range.startNode.ownerDocument
  if (!doc) return null
  const collapsed = doc.createRange()
  try {
    collapsed.setStart(range.startNode, range.startOffset)
    collapsed.setEnd(range.endNode, range.endOffset)
  } catch {
    return null
  }
  // jsdom (unit tests) has no layout; a host without boxes simply has no caret.
  const box = typeof collapsed.getBoundingClientRect === 'function'
    ? collapsed.getBoundingClientRect()
    : null
  if (box && (box.height > 0 || box.width > 0)) {
    return {
      left: box.left + win.scrollX,
      top: box.top + win.scrollY,
      height: box.height || 18,
    }
  }
  // An empty line has no collapsed-range box; its block does.
  const el = range.startNode.nodeType === 1
    ? /** @type {Element} */ (range.startNode)
    : range.startNode.parentElement
  const fallback = el?.getBoundingClientRect()
  if (!fallback || fallback.height === 0) return null
  return {
    left: fallback.left + win.scrollX,
    top: fallback.top + win.scrollY,
    height: fallback.height,
  }
}

/**
 * @param {{
 *   crdt: import('./comments.js').CrdtSurface,
 *   rope: import('./comments.js').RopeSurface,
 *   element: HTMLElement,
 *   doc: Document,
 *   win: Window,
 *   send: (payload: { cursor?: Cursor, visible?: boolean }) => void,
 * }} options
 */
export function createPresence({ crdt, rope, element, doc, win, send }) {
  /** @type {Map<string, { cursor: Cursor, at: number }>} */
  const peers = new Map()
  /** @type {Set<(peers: Peer[]) => void>} */
  const listeners = new Set()
  /** @type {ReturnType<typeof setTimeout> | null} */
  let timer = null
  let lastSent = ''
  let destroyed = false
  /** Whether this tab is visible; a hidden tab must not send a cursor that
   *  arrives after its `visible:false` and resurrects the peer's caret. */
  let visible = !doc.hidden

  /**
   * The local selection as anchors. A collapsed caret names the character it
   * sits before; at the very end of the document there is no such character, so
   * it names the last one with `after` set.
   * @returns {Cursor | null}
   */
  function cursorNow() {
    const sel = win.getSelection()
    if (!sel || !sel.rangeCount || !sel.anchorNode || !element.contains(sel.anchorNode)) return null
    if (!sel.isCollapsed) {
      const r = sel.getRangeAt(0)
      return anchorForRange(crdt, rope, {
        startNode: r.startContainer,
        startOffset: r.startOffset,
        endNode: r.endContainer,
        endOffset: r.endOffset,
      })
    }
    const ix = rope.domPosToVisIx(sel.anchorNode, sel.anchorOffset)
    if (ix === null) return null
    const len = crdt.visLen()
    if (ix >= len) {
      const last = len > 0 ? crdt.idAtVisIx(len - 1) : null
      return last ? { start_id: last, end_id: last, after: true } : null
    }
    const id = crdt.idAtVisIx(ix)
    return id ? { start_id: id, end_id: id } : null
  }

  /**
   * Resolve a caret to a DOM point.
   *
   * The character a caret names can be one that has no DOM position: the line
   * break between two blocks is invisible, so `visIxToDomPos` returns null for
   * it. Walk back to the last visible character and put the caret after it —
   * that is the end of the line the user is on. A collapsed range on a tag
   * boundary (an empty line, the end of a block) still has no box; the host
   * falls back to the block's box, which is the line itself.
   * @param {Cursor} cursor
   */
  function resolveCaret(cursor) {
    let ix = crdt.visIxOf(cursor.start_id)
    if (ix === null) return null
    let pos = rope.visIxToDomPos(ix)
    let after = cursor.after === true
    while (!pos && ix > 0) {
      ix -= 1
      pos = rope.visIxToDomPos(ix)
      after = true
    }
    if (!pos) return null
    const node = pos.node
    if (node.nodeType === 3) {
      const t = /** @type {Text} */ (node)
      const offset = after ? Math.min(t.data.length, pos.offset + 1) : pos.offset
      return { startNode: t, startOffset: offset, endNode: t, endOffset: offset }
    }
    const el = /** @type {Element} */ (node)
    let point = pos.offset
    if (after) {
      if (pos.offset >= el.childNodes.length && el.parentNode) {
        // A close tag: the caret is after the element.
        point = Array.from(el.parentNode.childNodes).indexOf(el) + 1
        return { startNode: el.parentNode, startOffset: point, endNode: el.parentNode, endOffset: point }
      }
      point = Math.min(el.childNodes.length, pos.offset + 1)
    }
    return { startNode: el, startOffset: point, endNode: el, endOffset: point }
  }

  /** @param {Cursor | null} cursor */
  function resolve(cursor) {
    if (!cursor) return null
    if (cursor.start_id === cursor.end_id) return resolveCaret(cursor)
    return resolveAnchor(crdt, rope, cursor.start_id, cursor.end_id)
  }

  /** @returns {Peer[]} */
  function snapshot() {
    const out = []
    for (const [userId, peer] of peers) {
      const range = resolve(peer.cursor)
      out.push({ userId, cursor: peer.cursor, range, rect: caretRect(win, range), at: peer.at })
    }
    return out
  }

  function notify() {
    if (destroyed || listeners.size === 0) return
    const peersNow = snapshot()
    for (const fn of listeners) fn(peersNow)
  }

  /** @param {{ cursor?: Cursor, visible?: boolean }} state */
  function transmit(state) {
    const key = JSON.stringify(state)
    if (key === lastSent) return
    lastSent = key
    send(state)
  }

  function sendCursor() {
    if (destroyed || !visible) return
    const cursor = cursorNow()
    if (cursor) transmit({ cursor, visible: true })
  }

  /** @param {boolean} next */
  function sendVisible(next) {
    if (destroyed) return
    visible = next
    if (!next) {
      // Cancel a debounced cursor send from before the tab hid: otherwise it
      // lands after `visible:false` and brings the peer's caret back.
      if (timer !== null) {
        clearTimeout(timer)
        timer = null
      }
      // Keep the cursor in the frame so a peer that reopens the tab is not
      // guessed back in: the host drops the peer on visible:false.
      lastSent = ''
      send({ visible: false })
      return
    }
    sendCursor()
  }

  function scheduleSend() {
    if (destroyed || !visible) return
    if (timer !== null) clearTimeout(timer)
    timer = setTimeout(() => {
      timer = null
      sendCursor()
    }, SEND_DEBOUNCE_MS)
  }

  // Hide only when the tab is actually hidden. A window blur is not "away":
  // moving focus to another window is exactly a two-window collaboration, and
  // hiding the caret then makes presence flicker off for the other person.
  const onVisibility = () => sendVisible(!doc.hidden)
  const onPageHide = () => sendVisible(false)

  doc.addEventListener('selectionchange', scheduleSend)
  doc.addEventListener('visibilitychange', onVisibility)
  win.addEventListener('pagehide', onPageHide)
  // A click or key-up can move the caret without a selectionchange in some
  // engines; the debounce makes the duplicate free.
  element.addEventListener('pointerup', scheduleSend)
  element.addEventListener('keyup', scheduleSend)

  // Presence can arrive *before* the op that created the character it points
  // at (ops are broadcast after the room's flush; presence is immediate), so an
  // anchor may not resolve yet. Re-resolve on a slow tick while anyone is here:
  // a few divs, and it makes the caret appear the moment the text does.
  const retry = setInterval(() => {
    if (peers.size > 0) notify()
  }, 500)

  const prune = setInterval(() => {
    const cutoff = Date.now() - PEER_TTL_MS
    let changed = false
    for (const [userId, peer] of peers) {
      if (peer.at < cutoff) {
        peers.delete(userId)
        changed = true
      }
    }
    if (changed) notify()
  }, 2000)

  return {
    /** Feed a server-stamped presence envelope in. @param {any} msg */
    receive(msg) {
      if (destroyed) return
      const userId = typeof msg?.user_id === 'string' ? msg.user_id : ''
      if (!userId) return
      if (msg.visible === false) {
        if (peers.delete(userId)) notify()
        return
      }
      const cursor = msg?.cursor
      if (
        !cursor ||
        typeof cursor.start_id !== 'string' ||
        typeof cursor.end_id !== 'string' ||
        !cursor.start_id ||
        !cursor.end_id
      ) {
        return
      }
      peers.set(userId, { cursor, at: Date.now() })
      notify()
    },
    /** @param {(peers: Peer[]) => void} fn @returns {() => void} unsubscribe */
    subscribe(fn) {
      listeners.add(fn)
      fn(snapshot())
      return () => listeners.delete(fn)
    },
    /** Re-emit the current peers (the host calls this on scroll/resize). */
    refresh: notify,
    destroy() {
      destroyed = true
      if (timer !== null) clearTimeout(timer)
      timer = null
      clearInterval(prune)
      clearInterval(retry)
      doc.removeEventListener('selectionchange', scheduleSend)
      doc.removeEventListener('visibilitychange', onVisibility)
      win.removeEventListener('pagehide', onPageHide)
      element.removeEventListener('pointerup', scheduleSend)
      element.removeEventListener('keyup', scheduleSend)
      listeners.clear()
      peers.clear()
    },
  }
}

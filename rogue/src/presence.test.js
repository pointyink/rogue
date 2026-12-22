// @vitest-environment jsdom

import { describe, it, expect, afterEach } from 'vitest'
import { createPresence, SEND_DEBOUNCE_MS } from './presence.js'

/** A presence controller over a two-character fake document. */
function harness() {
  const element = document.createElement('div')
  element.textContent = 'hi'
  document.body.appendChild(element)

  const crdt = {
    visLen: () => 2,
    visIxOf: (/** @type {string} */ id) => (id === '1:1' ? 0 : id === '1:2' ? 1 : null),
    idAtVisIx: (/** @type {number} */ ix) => (ix === 0 ? '1:1' : ix === 1 ? '1:2' : null),
  }
  const rope = {
    domPosToVisIx: () => 1,
    visIxToDomPos: (/** @type {number} */ ix) => {
      const text = /** @type {Text} */ (element.firstChild)
      return { node: text, offset: ix }
    },
  }
  /** @type {any[]} */
  const sent = []
  const presence = createPresence({
    crdt: /** @type {any} */ (crdt),
    rope: /** @type {any} */ (rope),
    element,
    doc: document,
    win: window,
    send: (payload) => sent.push(payload),
  })
  return { presence, sent, element }
}

afterEach(() => {
  document.body.innerHTML = ''
})

describe('presence', () => {
  it('resolves a peer cursor to a range and reports it to subscribers', () => {
    const { presence } = harness()
    /** @type {any[]} */
    const seen = []
    presence.subscribe((peers) => seen.push(peers))

    presence.receive({ type: 'presence', user_id: 'peer-1', cursor: { start_id: '1:1', end_id: '1:1' } })

    const last = seen.at(-1)
    expect(last).toHaveLength(1)
    expect(last[0].userId).toBe('peer-1')
    expect(last[0].range).not.toBeNull()
    expect(last[0].range.startOffset).toBe(0)
  })

  it('resolves an end-of-document caret to the end of the last text', () => {
    const { presence } = harness()
    /** @type {any[]} */
    const seen = []
    presence.subscribe((peers) => seen.push(peers))

    presence.receive({
      type: 'presence',
      user_id: 'peer-1',
      cursor: { start_id: '1:2', end_id: '1:2', after: true },
    })

    const peer = seen.at(-1)[0]
    expect(peer.range.startOffset).toBe(2) // end of the two-character line
  })

  it('cancels a pending cursor send on pagehide so the caret does not reappear', async () => {
    const { presence, sent } = harness()
    presence.subscribe(() => {})
    // A keystroke schedules a debounced cursor send...
    document.dispatchEvent(new Event('selectionchange'))
    // ...then the tab hides before the debounce fires.
    window.dispatchEvent(new Event('pagehide'))
    await new Promise((r) => setTimeout(r, SEND_DEBOUNCE_MS + 40))
    expect(sent.at(-1)).toEqual({ visible: false })
    expect(sent.some((p) => p.visible === true)).toBe(false)
    presence.destroy()
  })

  it('drops a peer that says it is not visible', () => {
    const { presence } = harness()
    /** @type {any[]} */
    const seen = []
    presence.subscribe((peers) => seen.push(peers))

    presence.receive({ type: 'presence', user_id: 'peer-1', cursor: { start_id: '1:1', end_id: '1:1' } }) 
    presence.receive({ type: 'presence', user_id: 'peer-1', visible: false })

    expect(seen.at(-1)).toHaveLength(0)
  })

  it('ignores an envelope without an identity or a cursor', () => {
    const { presence } = harness()
    /** @type {any[]} */
    const seen = []
    presence.subscribe((peers) => seen.push(peers))

    presence.receive({ type: 'presence', cursor: { start_id: '1:1', end_id: '1:1' } })
    presence.receive({ type: 'presence', user_id: 'peer-1' })
    presence.receive({ type: 'presence', user_id: 'peer-1', cursor: { start_id: '', end_id: '' } })

    expect(seen).toHaveLength(1) // only the initial snapshot from subscribe
    expect(seen.at(-1)).toHaveLength(0)
  })

  it('unsubscribe stops the callback', () => {
    const { presence } = harness()
    /** @type {any[]} */
    const seen = []
    const off = presence.subscribe((peers) => seen.push(peers))
    off()

    presence.receive({ type: 'presence', user_id: 'peer-1', cursor: { start_id: '1:1', end_id: '1:1' } })

    expect(seen).toHaveLength(1)
  })
})

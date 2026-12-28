// @ts-check
//
// Own-op journal for the same-turn reload/close window: `send()` is synchronous
// but its IndexedDB writes are not, so an edit committed just before `pagehide`
// could vanish from the cache, the outbox and the server at once. A pagehide /
// hidden flush stashes in-flight own ops in localStorage (synchronous); the
// next load drains them into both stores before bootstrap reads them.
//
// Runs in jsdom with fake-indexeddb and a socket that never opens (nothing
// connects; only the local durability path is under test).

import 'fake-indexeddb/auto'
import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest'
import { createSyncClient } from './sync-client.js'
import { clearDoc as clearCache, cachedRows } from './doc-cache.js'
import { clearDoc as clearOplog, pendingFor } from './oplog.js'
import { op, sameBytes } from './sync.faults.harness.js'

/** A socket the test controls: never connects unless asked. */
class ManualSocket {
  /** @type {ManualSocket[]} */
  static instances = []
  /** @type {Record<string, ((e: any) => void)[]>} */
  listeners = {}
  readyState = 0
  /** @param {string} url @param {string[]} [protocols] */
  constructor(url, protocols) {
    this.url = url
    this.protocols = protocols
    ManualSocket.instances.push(this)
  }
  /** @param {string} type @param {(e: any) => void} fn */
  addEventListener(type, fn) {
    ;(this.listeners[type] ||= []).push(fn)
  }
  send() {}
  close() {}
  /** @param {any} data */
  emitMessage(data) {
    for (const fn of this.listeners.message || []) fn({ data })
  }
}

/** @param {Uint8Array} bytes */
function b64(bytes) {
  let bin = ''
  for (const b of bytes) bin += String.fromCharCode(b)
  return btoa(bin)
}

/** @param {string} s */
function unb64(s) {
  const bin = atob(s)
  const out = new Uint8Array(bin.length)
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i)
  return out
}

/** A v3 unit header (magic/version/flags/deps/replica/startSeq/rank + opCount). */
function v3Unit(/** @type {number} */ replica, /** @type {number} */ startSeq, /** @type {number} */ rank) {
  const out = new Uint8Array(16)
  out[0] = 0x52 // 'R'
  out[1] = 2 // unit codec version
  out[2] = 0
  out[3] = 0
  const view = new DataView(out.buffer)
  view.setUint16(4, replica, true)
  view.setUint32(6, startSeq, true)
  view.setUint32(10, rank, true)
  out[14] = 1 // opCount varint
  return out
}

describe('own-op journal (pagehide flush)', () => {
  /** @type {string} */
  let docId
  let restoreWS = () => {}
  let counter = 0

  beforeEach(async () => {
    ManualSocket.instances = []
    localStorage.clear()
    docId = `doc-wal-${Date.now()}-${counter++}`
    await clearOplog(docId).catch(() => {})
    await clearCache(docId).catch(() => {})
    const prev = globalThis.WebSocket
    // @ts-ignore — the manual socket stands in for the browser's WebSocket
    globalThis.WebSocket = ManualSocket
    restoreWS = () => {
      // @ts-ignore
      globalThis.WebSocket = prev
    }
  })

  afterEach(() => {
    restoreWS()
    localStorage.clear()
  })

  it('pagehide stashes an own op before its IndexedDB writes land, and the durable writes clear it', async () => {
    const payload = op(1, 1, { dependsOn: null })
    const client = createSyncClient({
      wsUrl: `wss://fake/ws/${docId}`,
      docId,
      mergeOp: () => 'applied',
      getToken: () => Promise.resolve('t'),
    })
    const key = `rogue.wal.${docId}.1:1`

    client.send(payload)
    // Same event-loop turn as the send: the async chain has not run yet.
    window.dispatchEvent(new Event('pagehide'))
    const stashed = localStorage.getItem(key)
    expect(stashed, 'pagehide must stash before any await').toBeTruthy()
    expect(sameBytes(unb64(stashed || ''), payload)).toBe(true)

    // Once both durable writes land, the journal entry is dropped.
    await vi.waitFor(() => expect(localStorage.getItem(key)).toBeNull())
    expect((await pendingFor(docId)).map((p) => p.id)).toContain('1:1')
    expect((await cachedRows(docId)).some((r) => r.own)).toBe(true)
    client.destroy()
  })

  it('the next load drains a stashed v2 op into the cache and outbox', async () => {
    const payload = op(2, 1, { dependsOn: null })
    const key = `rogue.wal.${docId}.2:1`
    localStorage.setItem(key, b64(payload))
    const events = /** @type {string[]} */ ([])
    const client = createSyncClient({
      wsUrl: `wss://fake/ws/${docId}`,
      docId,
      mergeOp: () => 'applied',
      getToken: () => Promise.resolve('t'),
      localFirst: true,
      onLocalReady: () => events.push('localReady'),
    })

    await vi.waitFor(async () => {
      expect((await pendingFor(docId)).map((p) => p.id)).toContain('2:1')
    })
    const rows = await cachedRows(docId)
    expect(rows).toHaveLength(1)
    expect(rows[0].own).toBe(true)
    expect(sameBytes(rows[0].payload, payload)).toBe(true)
    expect(localStorage.getItem(key)).toBeNull()
    await vi.waitFor(() => expect(events).toContain('localReady'))
    client.destroy()
  })

  it('the next load drains a stashed v3 unit and queues it for envelope replay', async () => {
    const payload = v3Unit(3, 1, 1)
    const key = `rogue.wal.${docId}.3:1`
    localStorage.setItem(key, b64(payload))
    let localReady = 0
    /** @type {number[]} */
    const merged = []
    const client = createSyncClient({
      wsUrl: `wss://fake/ws/${docId}?format=v3`,
      docId,
      format: 'v3',
      replicaId: 1,
      mergeOp: (p) => {
        merged.push(p.byteLength)
        return 'applied'
      },
      getToken: () => Promise.resolve('t'),
      localFirst: true,
      onLocalReady: () => localReady++,
    })

    await vi.waitFor(async () => {
      expect((await pendingFor(docId)).map((p) => p.id)).toContain('3:1')
    })
    expect(localStorage.getItem(key)).toBeNull()
    await vi.waitFor(() => expect(localReady).toBe(1))
    expect(merged.length).toBeGreaterThan(0)
    // It went into the v3 cache with its unit header intact.
    const rows = await cachedRows(docId)
    expect(rows.some((r) => r.format === 'v3' && r.own === true)).toBe(true)
    client.destroy()
  })

  it('visibilitychange(hidden) flushes the journal too', async () => {
    const payload = op(1, 1, { dependsOn: null })
    const client = createSyncClient({
      wsUrl: `wss://fake/ws/${docId}`,
      docId,
      mergeOp: () => 'applied',
      getToken: () => Promise.resolve('t'),
    })
    const key = `rogue.wal.${docId}.1:1`
    client.send(payload)
    // jsdom's visibilityState is a prototype getter; shadow it for the test.
    Object.defineProperty(document, 'visibilityState', { configurable: true, get: () => 'hidden' })
    try {
      document.dispatchEvent(new Event('visibilitychange'))
      expect(localStorage.getItem(key)).toBeTruthy()
    } finally {
      delete (/** @type {any} */ (document)).visibilityState
    }
    await vi.waitFor(() => expect(localStorage.getItem(key)).toBeNull())
    client.destroy()
  })

  it('persist:false neither journals nor attaches listeners', async () => {
    const client = createSyncClient({
      wsUrl: `wss://fake/ws/${docId}`,
      docId,
      persist: false,
      mergeOp: () => 'applied',
      getToken: () => Promise.resolve('t'),
    })
    client.send(op(1, 1, { dependsOn: null }))
    window.dispatchEvent(new Event('pagehide'))
    document.dispatchEvent(new Event('visibilitychange'))
    expect(localStorage.getItem(`rogue.wal.${docId}.1:1`)).toBeNull()
    client.destroy()
  })

  it('a doc deleted server-side drops its journal', async () => {
    const client = createSyncClient({
      wsUrl: `wss://fake/ws/${docId}`,
      docId,
      mergeOp: () => 'applied',
      getToken: () => Promise.resolve('t'),
    })
    await vi.waitFor(() => expect(ManualSocket.instances.length).toBeGreaterThan(0))
    const key = `rogue.wal.${docId}.1:1`
    localStorage.setItem(key, b64(op(1, 1, { dependsOn: null })))

    const json = new TextEncoder().encode(JSON.stringify({ type: 'doc_deleted' }))
    const frame = new Uint8Array(6 + json.length)
    const view = new DataView(frame.buffer)
    view.setUint16(0, 5, true) // DISC_JSON
    view.setUint32(2, json.length, true)
    frame.set(json, 6)
    ManualSocket.instances[0].emitMessage(frame.buffer)

    await vi.waitFor(() => expect(localStorage.getItem(key)).toBeNull())
    client.destroy()
  })
})

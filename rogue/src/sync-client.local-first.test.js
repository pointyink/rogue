// @ts-check
//
// Local-first open: a client whose cache (IndexedDB, or a restored snapshot)
// already holds the document can become usable before the socket's initial
// sync completes. The doc renders from the cache, the host unlocks editing, and
// the server catches up in the background — the same outbox path an offline
// edit already takes.
//
// Runs in jsdom with `fake-indexeddb`, the real `createSyncClient` + doc cache,
// and the fault-matrix harness's fake hub/socket.

import 'fake-indexeddb/auto'
import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest'
import { createSyncClient } from './sync-client.js'
import { clearDoc as clearCache, cacheOp, isSyncedEmpty } from './doc-cache.js'
import { clearDoc as clearOplog, pendingFor } from './oplog.js'
import { FakeHub, FakeSocket, installWebSocket, makeModel, op, settle } from './sync.faults.harness.js'

/** A socket the test opens by hand, to type an op in the window between local
 *  ready and sync_done. */
class ManualSocket {
  /** @type {ManualSocket[]} */
  static instances = []
  /** @type {Record<string, ((e: any) => void)[]>} */
  listeners = {}
  /** @type {Uint8Array[]} */
  sent = []
  readyState = 0
  /** @param {string} url */
  constructor(url) {
    this.url = url
    ManualSocket.instances.push(this)
  }
  /** @param {string} type @param {(e: any) => void} fn */
  addEventListener(type, fn) {
    ;(this.listeners[type] ||= []).push(fn)
  }
  /** @param {any} data */
  send(data) {
    this.sent.push(data instanceof Uint8Array ? data : new Uint8Array(data))
  }
  close() {}
  open() {
    this.readyState = 1
    for (const fn of this.listeners.open || []) fn({})
  }
  /** @param {any} data */
  emitMessage(data) {
    for (const fn of this.listeners.message || []) fn({ data })
  }
}

describe('local-first open', () => {
  /** @type {FakeHub} */
  let hub
  /** @type {string} */
  let docId
  /** @type {() => void} */
  let restoreWS
  let counter = 0

  beforeEach(async () => {
    FakeSocket.instances = []
    ManualSocket.instances = []
    hub = new FakeHub()
    docId = `doc-lf-${Date.now()}-${counter++}`
    await clearOplog(docId).catch(() => {})
    await clearCache(docId).catch(() => {})
    restoreWS = installWebSocket(hub, () => docId)
  })

  afterEach(() => restoreWS())

  /**
   * @param {{
   *   localFirst?: boolean,
   *   events?: string[],
   *   onLocalReady?: () => void,
   *   mergeOp?: (p: Uint8Array) => any,
   * }} [o]
   */
  function startClient(o = {}) {
    const model = makeModel()
    const events = o.events ?? []
    const client = createSyncClient({
      wsUrl: `wss://fake/ws/${docId}`,
      docId,
      mergeOp: o.mergeOp ?? ((p) => model.merge(/** @type {Uint8Array} */ (p))),
      getToken: () => Promise.resolve('t'),
      ...(o.localFirst ? { localFirst: true } : {}),
      onLocalReady: () => {
        events.push('localReady')
        o.onLocalReady?.()
      },
      onReady: () => events.push('ready'),
    })
    return { client, model, events }
  }

  it('unlocks on a cached doc before the socket has synced', async () => {
    // A previous session cached its ops; the server now has one more.
    await cacheOp(docId, op(1, 1), { own: false })
    hub.doc(docId).set('1:1', op(1, 1))
    hub.doc(docId).set('2:1', op(2, 1, { dependsOn: null }))

    const events = /** @type {string[]} */ ([])
    let appliedAtLocal = -1
    /** @type {ReturnType<typeof makeModel> | null} */
    let model = null
    const client = startClient({
      localFirst: true,
      events,
      onLocalReady: () => {
        appliedAtLocal = model?.applied.size ?? -1
      },
    })
    model = client.model
    await settle(80)

    // localReady fires first — and by then the cached op is already applied.
    expect(events[0]).toBe('localReady')
    expect(events).toContain('ready')
    expect(appliedAtLocal).toBe(1)
    expect(client.model.applied.has('1:1')).toBe(true)
    // The server's op arrived afterwards through the socket.
    expect(client.model.applied.has('2:1')).toBe(true)
  })

  it('does not fire localReady when the cache is empty (cold load waits for sync)', async () => {
    const events = /** @type {string[]} */ ([])
    startClient({ localFirst: true, events })
    await settle(80)
    expect(events).toEqual(['ready'])
  })

  it('does not unlock when cached rows exist but none of them merge', async () => {
    // A corrupt/version-mismatched cache: rows are there, the merge rejects
    // every one. Unlocking would show an empty editor for a non-empty doc.
    await cacheOp(docId, op(1, 1), { own: false })
    const events = /** @type {string[]} */ ([])
    startClient({
      localFirst: true,
      events,
      mergeOp: () => {
        throw new Error('corrupt cached op')
      },
    })
    await settle(80)
    expect(events).toEqual(['ready'])
  })

  it('does not fire localReady unless the host opted in (default unchanged)', async () => {
    await cacheOp(docId, op(1, 1), { own: false })
    const events = /** @type {string[]} */ ([])
    startClient({ events })
    await settle(80)
    expect(events).toEqual(['ready'])
  })

  it('a throwing onLocalReady does not stop the socket from syncing', async () => {
    await cacheOp(docId, op(1, 1), { own: false })
    const events = /** @type {string[]} */ ([])
    const client = startClient({
      localFirst: true,
      events,
      onLocalReady: () => {
        throw new Error('host unlock failed')
      },
    })
    await settle(120)
    // The callback threw, and sync still ran: `ready` fired and the socket
    // exists (the op had somewhere to sync from).
    expect(events).toEqual(['localReady', 'ready'])
    expect(FakeSocket.instances).toHaveLength(1)
    expect(client.model.applied.has('1:1')).toBe(true)
  })

  it('keeps an op typed between local ready and sync_done, and sends it at sync_done (v2)', async () => {
    await cacheOp(docId, op(1, 1), { own: false })
    const prevWS = globalThis.WebSocket
    // @ts-ignore — the manual socket stands in for the browser's WebSocket
    globalThis.WebSocket = ManualSocket
    try {
      const model = makeModel()
      const events = /** @type {string[]} */ ([])
      const client = createSyncClient({
        wsUrl: `wss://fake/ws/${docId}`,
        docId,
        mergeOp: (p) => model.merge(/** @type {Uint8Array} */ (p)),
        getToken: () => Promise.resolve('t'),
        localFirst: true,
        onLocalReady: () => events.push('localReady'),
        onReady: () => events.push('ready'),
      })
      await vi.waitFor(() => expect(events).toContain('localReady'))
      expect(events).not.toContain('ready')
      expect(ManualSocket.instances).toHaveLength(1)
      const ws = ManualSocket.instances[0]
      expect(ws.readyState).toBe(0)

      // Type while the socket is still connecting: applied locally, queued.
      const typed = op(2, 1, { dependsOn: null })
      model.merge(typed)
      client.send(typed)
      await settle(40)
      expect(model.applied.has('2:1')).toBe(true)
      const queued = await pendingFor(docId)
      expect(queued.map((p) => p.id)).toContain('2:1')

      // Socket comes up and sync finishes: the queued op is replayed in a frame.
      ws.open()
      const json = new TextEncoder().encode(JSON.stringify({ type: 'sync_done' }))
      const syncDone = new Uint8Array(6 + json.length)
      const dv = new DataView(syncDone.buffer)
      dv.setUint16(0, 5, true) // DISC_JSON
      dv.setUint32(2, json.length, true)
      syncDone.set(json, 6)
      ws.emitMessage(syncDone.buffer)
      await settle(120)

      expect(events).toEqual(['localReady', 'ready'])
      // Replayed as a DISC_MULTI_OP frame carrying exactly the typed payload.
      const frames = ws.sent.map((f) => {
        const view = new DataView(f.buffer, f.byteOffset, f.byteLength)
        const len = view.getUint32(2, true)
        return { disc: view.getUint16(0, true), payload: f.slice(6, 6 + len) }
      })
      const sentTyped = frames.find(
        (f) => f.disc === 3 && f.payload.length === typed.length && f.payload.every((b, i) => b === typed[i]),
      )
      expect(sentTyped, 'typed op was not replayed after sync_done').toBeTruthy()
    } finally {
      globalThis.WebSocket = prevWS
    }
  })

  it('fires localReady once, and a reconnect does not fire it again', async () => {
    await cacheOp(docId, op(1, 1), { own: false })
    const events = /** @type {string[]} */ ([])
    startClient({ localFirst: true, events })
    await settle(80)
    expect(events.filter((e) => e === 'localReady')).toHaveLength(1)

    // Drop the socket: the client reconnects after its retry delay (1 s).
    hub.socket?.emitClose()
    await settle(1300)
    expect(FakeSocket.instances.length).toBeGreaterThan(1)
    expect(events.filter((e) => e === 'localReady')).toHaveLength(1)
  })

  it('unlocks an empty doc this client synced before, and queues offline edits', async () => {
    // First session: sync a genuinely empty doc to completion → marker.
    const first = startClient({ localFirst: true })
    await settle(80)
    expect(first.events).toEqual(['ready'])
    await vi.waitFor(async () => {
      expect(await isSyncedEmpty(docId)).toBe(true)
    })

    // Second session offline (manual socket, not opened): no rows, no socket,
    // but this is a known-empty local doc — local-first unlocks the editor.
    const prevWS = globalThis.WebSocket
    // @ts-ignore — the manual socket stands in for the browser's WebSocket
    globalThis.WebSocket = ManualSocket
    try {
      const events = /** @type {string[]} */ ([])
      const model = makeModel()
      const client = createSyncClient({
        wsUrl: `wss://fake/ws/${docId}`,
        docId,
        mergeOp: (p) => model.merge(/** @type {Uint8Array} */ (p)),
        getToken: () => Promise.resolve('t'),
        localFirst: true,
        onLocalReady: () => events.push('localReady'),
        onReady: () => events.push('ready'),
      })
      await vi.waitFor(() => expect(events).toContain('localReady'))
      expect(events).toEqual(['localReady'])

      // Typing before the socket opens queues in the outbox like any offline edit.
      const typed = op(1, 1, { dependsOn: null })
      client.send(typed)
      await settle(40)
      expect((await pendingFor(docId)).map((p) => p.id)).toContain('1:1')

      // The socket comes up and sync finishes: ready fires as usual.
      const ws = ManualSocket.instances[ManualSocket.instances.length - 1]
      ws.open()
      const json = new TextEncoder().encode(JSON.stringify({ type: 'sync_done' }))
      const syncDone = new Uint8Array(6 + json.length)
      const dv = new DataView(syncDone.buffer)
      dv.setUint16(0, 5, true)
      dv.setUint32(2, json.length, true)
      syncDone.set(json, 6)
      ws.emitMessage(syncDone.buffer)
      await settle(120)
      expect(events).toEqual(['localReady', 'ready'])
    } finally {
      globalThis.WebSocket = prevWS
    }
  })

  it('does not mark a doc with ops as synced-empty', async () => {
    hub.doc(docId).set('1:1', op(1, 1))
    const events = /** @type {string[]} */ ([])
    startClient({ events })
    await settle(120)
    expect(events).toEqual(['ready'])
    expect(await isSyncedEmpty(docId)).toBe(false)
  })
})

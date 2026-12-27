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
import { describe, it, expect, beforeEach, afterEach } from 'vitest'
import { createSyncClient } from './sync-client.js'
import { clearDoc as clearCache, cacheOp } from './doc-cache.js'
import { clearDoc as clearOplog } from './oplog.js'
import { FakeHub, FakeSocket, installWebSocket, makeModel, op, settle } from './sync.faults.harness.js'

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
    hub = new FakeHub()
    docId = `doc-lf-${Date.now()}-${counter++}`
    await clearOplog(docId).catch(() => {})
    await clearCache(docId).catch(() => {})
    restoreWS = installWebSocket(hub, () => docId)
  })

  afterEach(() => restoreWS())

  /**
   * @param {{ localFirst?: boolean, events?: string[], onLocalReady?: () => void }} [o]
   */
  function startClient(o = {}) {
    const model = makeModel()
    const events = o.events ?? []
    const client = createSyncClient({
      wsUrl: `wss://fake/ws/${docId}`,
      docId,
      mergeOp: (p) => model.merge(/** @type {Uint8Array} */ (p)),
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

  it('does not fire localReady unless the host opted in (default unchanged)', async () => {
    await cacheOp(docId, op(1, 1), { own: false })
    const events = /** @type {string[]} */ ([])
    startClient({ events })
    await settle(80)
    expect(events).toEqual(['ready'])
  })

  it('fires localReady once, not again on reconnect', async () => {
    await cacheOp(docId, op(1, 1), { own: false })
    const events = /** @type {string[]} */ ([])
    startClient({ localFirst: true, events })
    await settle(80)
    expect(events.filter((e) => e === 'localReady')).toHaveLength(1)

    // Drop the socket: the client reconnects; the doc is already loaded.
    hub.socket?.emitClose()
    await settle(150)
    expect(events.filter((e) => e === 'localReady')).toHaveLength(1)
  })
})

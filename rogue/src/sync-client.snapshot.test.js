// @ts-check
import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest'
import { createSyncClient } from './sync-client.js'
import { encodeEnvelope } from './v3/envelope.js'
import * as ackV0 from '@pointyink/serde/ack_v0'
import { cachedRows, maxEnvSeqPerReplica, addRejectedGid, rejectedGids, REJECT_VERSION, markSyncedEmpty } from './doc-cache.js'
import { enqueue, pendingFor } from './oplog.js'

// In-memory outbox standing in for the IndexedDB oplog, so the tests can see
// the persisted env_seq and what a reload/resend actually sends.
const outbox = vi.hoisted(() => {
  /** @type {Map<string, { docId: string, id: string, payload: Uint8Array, ts: number, envSeq?: number }>} */
  const rows = new Map()
  /** @param {string} docId @param {string} id */
  const key = (docId, id) => `${docId}/${id}`
  return { rows, key }
})
vi.mock('./oplog.js', () => ({
  enqueue: vi.fn(
    async (
      /** @type {string} */ docId,
      /** @type {string} */ id,
      /** @type {Uint8Array} */ payload,
      /** @type {{ envSeq?: number } | undefined} */ opts,
    ) => {
      /** @type {{ docId: string, id: string, payload: Uint8Array, ts: number, envSeq?: number }} */
      const row = { docId, id, payload, ts: outbox.rows.size }
      if (opts && Number.isInteger(opts.envSeq)) row.envSeq = opts.envSeq
      outbox.rows.set(outbox.key(docId, id), row)
    },
  ),
  setEnvSeq: vi.fn(async (/** @type {string} */ docId, /** @type {string} */ id, /** @type {number} */ envSeq) => {
    const row = outbox.rows.get(outbox.key(docId, id))
    if (row) row.envSeq = envSeq
  }),
  ackMany: vi.fn(async (/** @type {string} */ docId, /** @type {string[]} */ ids) => {
    for (const id of ids) outbox.rows.delete(outbox.key(docId, id))
  }),
  pendingFor: vi.fn(async (/** @type {string} */ docId) =>
    [...outbox.rows.values()].filter((r) => r.docId === docId).sort((a, b) => a.ts - b.ts),
  ),
  pendingCount: vi.fn(async (/** @type {string} */ docId) =>
    [...outbox.rows.values()].filter((r) => r.docId === docId).length,
  ),
  clearDoc: vi.fn(async (/** @type {string} */ docId) => {
    for (const [k, r] of outbox.rows) if (r.docId === docId) outbox.rows.delete(k)
  }),
}))
vi.mock('./doc-cache.js', () => ({
  cacheOp: vi.fn(() => Promise.resolve()),
  cachedRows: vi.fn(() => Promise.resolve([])),
  maxSeqPerReplica: vi.fn(() => Promise.resolve({})),
  maxEnvSeqPerReplica: vi.fn(() => Promise.resolve({})),
  countPerReplica: vi.fn(() => Promise.resolve({})),
  markAcked: vi.fn(() => Promise.resolve()),
  addRejectedGid: vi.fn(() => Promise.resolve()),
  rejectedGids: vi.fn(() => Promise.resolve([])),
  REJECT_VERSION: '0.4.3',
  clearDoc: vi.fn(() => Promise.resolve()),
  markSyncedEmpty: vi.fn(() => Promise.resolve()),
  isSyncedEmpty: vi.fn(() => Promise.resolve(false)),
}))

class FakeWebSocket {
  /** @type {FakeWebSocket[]} */
  static instances = []
  /** @param {string} url @param {string[]} protocols */
  constructor(url, protocols) {
    this.url = url
    this.protocols = protocols
    FakeWebSocket.instances.push(this)
  }
  /** @type {Record<string, ((e: any) => void)[]>} */
  listeners = {}
  /** @type {Uint8Array[]} */
  sent = []
  readyState = 0
  /** @param {string} type @param {(e: any) => void} fn */
  addEventListener(type, fn) { (this.listeners[type] ||= []).push(fn) }
  /** @param {any} data */
  send(data) { this.sent.push(data instanceof ArrayBuffer ? new Uint8Array(data) : data) }
  close() {}
  /** @param {string} type @param {any} event */
  dispatch(type, event) { for (const fn of this.listeners[type] || []) fn(event) }
  /** @param {any} data */
  emit(data) { this.dispatch('message', { data }) }
  open() { this.readyState = 1; this.dispatch('open', {}) }
}

const DISC_ACK = 4
const DISC_JSON = 5
const DISC_OPAQUE = 7
const tick = () => new Promise((r) => setTimeout(r, 0))

/** @param {number} disc @param {Uint8Array} payload */
function frame(disc, payload) {
  const out = new Uint8Array(6 + payload.length)
  const v = new DataView(out.buffer)
  v.setUint16(0, disc, true)
  v.setUint32(2, payload.length, true)
  out.set(payload, 6)
  return out.buffer
}
const json = (/** @type {unknown} */ obj) => new TextEncoder().encode(JSON.stringify(obj))
/**
 * Minimal one-op v3 unit header for the transport's id parse.
 * @param {number} replica @param {number} seq @param {number} [rank]
 */
function v3Body(replica, seq, rank = 1) {
  const b = new Uint8Array(15)
  b[0] = 0x52; b[1] = 2; b[2] = 0; b[3] = 0
  const v = new DataView(b.buffer)
  v.setUint16(4, replica, true)
  v.setUint32(6, seq, true)
  v.setUint32(10, rank, true)
  b[14] = 1
  return b
}
/** @param {number} replica @param {number} envSeq @param {Uint8Array} body */
const envFrame = (replica, envSeq, body) => frame(DISC_OPAQUE, encodeEnvelope({ replica, envSeq, body }))

const meta = (/** @type {Record<string, any>} */ o = {}) => ({
  id: 's1', size: 3, format: 'v3', engine_version: 'R3S2', created_at: '', floors: { '1': 5 }, ...o,
})

/** @param {{ list?: any[], blobs?: Record<string, number[]>, restored?: boolean }} snap */
function stubSnapshotFetch({ list = [], blobs = {}, restored = true }) {
  /** @type {Array<{url: string, method: string, body?: any}>} */
  const calls = []
  const fetchMock = vi.fn(async (/** @type {string} */ url, /** @type {any} */ init = {}) => {
    calls.push({ url: String(url), method: init.method ?? 'GET', body: init.body })
    if ((init.method ?? 'GET') === 'POST') return { ok: true, json: async () => meta({ id: 'new' }) }
    if (String(url).endsWith('/snapshots')) return { ok: true, json: async () => list }
    const id = String(url).split('/').pop()
    const blob = blobs[id ?? '']
    if (!blob) return { ok: false, status: 404 }
    return { ok: true, arrayBuffer: async () => new Uint8Array(blob).buffer }
  })
  vi.stubGlobal('fetch', fetchMock)
  return { calls, restored }
}

beforeEach(() => {
  FakeWebSocket.instances = []
  outbox.rows.clear()
  vi.clearAllMocks()
  vi.stubGlobal('WebSocket', FakeWebSocket)
  vi.mocked(cachedRows).mockResolvedValue([])
  vi.mocked(maxEnvSeqPerReplica).mockResolvedValue({})
  vi.mocked(rejectedGids).mockResolvedValue([])
  vi.mocked(addRejectedGid).mockResolvedValue(undefined)
})
afterEach(() => vi.unstubAllGlobals())

describe('v3 snapshot bootstrap', () => {
  it('restores the newest compatible snapshot, skips cache replay, and connects with its floors as since', async () => {
    const { calls } = stubSnapshotFetch({
      list: [
        meta({ id: 'old-ver', engine_version: 'OLD' }),
        meta({ id: 's2', floors: { '1': 5, '2': 7 } }),
      ],
      blobs: { s2: [1, 2, 3] },
    })
    const restoreSnapshot = vi.fn(() => true)
    const mergeOp = vi.fn(() => /** @type {'applied'} */ ('applied'))
    const onReady = vi.fn()

    const client = createSyncClient({
      wsUrl: 'wss://sync.example.com/ws/doc-v3',
      docId: 'doc-v3',
      mergeOp,
      getToken: () => Promise.resolve('tok'),
      format: 'v3',
      replicaId: 4,
      persist: true,
      snapshot: () => new Uint8Array([1, 2, 3]),
      restoreSnapshot,
      onReady,
    })

    await vi.waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1))
    expect(restoreSnapshot).toHaveBeenCalledWith(new Uint8Array([1, 2, 3]))
    expect(client.snapshotUsed()?.id).toBe('s2')
    expect(mergeOp).not.toHaveBeenCalled() // cache replay skipped
    const ws = FakeWebSocket.instances[0]
    expect(ws.url).toContain('format=v3')
    expect(ws.url).toContain(`since=${encodeURIComponent('{"1":5,"2":7}')}`)
    expect(calls.some((c) => c.url.endsWith('/snapshots/s2'))).toBe(true)

    ws.open()
    ws.emit(frame(DISC_JSON, json({ type: 'sync_state', format: 'v3', addressing: 'batch', epoch: 0, replicas: {} })))
    ws.emit(frame(DISC_JSON, json({ type: 'sync_done' })))
    await vi.waitFor(() => expect(onReady).toHaveBeenCalled())
    // A snapshot-restored doc has content but no cached rows: it must never be
    // recorded as synced-empty, or the next cold open would skip the snapshot
    // and unlock an empty editor.
    await new Promise((r) => setTimeout(r, 20))
    expect(vi.mocked(markSyncedEmpty)).not.toHaveBeenCalled()
  })

  it('falls back to a cold load when the snapshot fetch fails (empty cache)', async () => {
    const { calls } = stubSnapshotFetch({ list: [meta({ id: 'bad' })] }) // blob missing -> 404
    const restoreSnapshot = vi.fn(() => true)
    const mergeOp = vi.fn(() => /** @type {'applied'} */ ('applied'))

    const client = createSyncClient({
      wsUrl: 'wss://sync.example.com/ws/doc-v3',
      docId: 'doc-v3',
      mergeOp,
      getToken: () => Promise.resolve('tok'),
      format: 'v3',
      replicaId: 4,
      persist: true,
      snapshot: () => new Uint8Array([1]),
      restoreSnapshot,
    })

    await vi.waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1))
    // The probe was made (cold cache) and the snapshot was rejected, so the
    // client connects without floors and streams the history.
    expect(calls.some((c) => c.url.endsWith('/snapshots'))).toBe(true)
    expect(restoreSnapshot).not.toHaveBeenCalled()
    expect(mergeOp).not.toHaveBeenCalled()
    expect(client.snapshotUsed()).toBeNull()
    expect(FakeWebSocket.instances[0].url).not.toContain('since=')
  })

  it('tries older snapshots when a newer one fails to restore', async () => {
    stubSnapshotFetch({
      list: [meta({ id: 'bad-shape' }), meta({ id: 'good', floors: { '3': 2 } })],
      blobs: { 'bad-shape': [0], good: [4, 5] },
    })
    const restoreSnapshot = vi
      .fn()
      .mockReturnValueOnce(false)
      .mockReturnValueOnce(true)
    const client = createSyncClient({
      wsUrl: 'wss://sync.example.com/ws/doc-v3',
      docId: 'doc-v3',
      mergeOp: () => 'applied',
      getToken: () => Promise.resolve('tok'),
      format: 'v3',
      replicaId: 4,
      persist: true,
      restoreSnapshot,
    })

    await vi.waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1))
    expect(restoreSnapshot).toHaveBeenCalledTimes(2)
    expect(client.snapshotUsed()?.id).toBe('good')
    expect(FakeWebSocket.instances[0].url).toContain(`since=${encodeURIComponent('{"3":2}')}`)
  })

  it('skips a snapshot with malformed floors and bootstraps from the next one', async () => {
    stubSnapshotFetch({
      list: [
        meta({ id: 'bad-floors', floors: { '0': 1 } }),
        meta({ id: 'bad-type', floors: 'nope' }),
        meta({ id: 'good', floors: { '2': 4 } }),
      ],
      blobs: { 'bad-floors': [1], 'bad-type': [1], good: [9] },
    })
    const restoreSnapshot = vi.fn(() => true)
    const client = createSyncClient({
      wsUrl: 'wss://sync.example.com/ws/doc-v3',
      docId: 'doc-v3',
      mergeOp: () => 'applied',
      getToken: () => Promise.resolve('tok'),
      format: 'v3',
      replicaId: 4,
      persist: true,
      restoreSnapshot,
    })

    await vi.waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1))
    // Malformed floors never reach the engine; the next candidate restores.
    expect(restoreSnapshot).toHaveBeenCalledWith(new Uint8Array([9]))
    expect(client.snapshotUsed()?.id).toBe('good')
    expect(FakeWebSocket.instances[0].url).toContain(`since=${encodeURIComponent('{"2":4}')}`)
  })

  it('does not claim a rejected envelope in snapshot floors', async () => {
    vi.stubGlobal('fetch', vi.fn(async () => ({ ok: true, json: async () => meta({ id: 'new' }) })))
    const snapBytes = new Uint8Array([1, 2, 3])
    const client = createSyncClient({
      wsUrl: 'wss://sync.example.com/ws/doc-v3',
      docId: 'doc-v3',
      // Envelope 5:1 applies; 5:2 is refused by the validator (deterministic
      // rejection, not a park) and is in neither the doc nor the durable floor.
      mergeOp: (/** @type {Uint8Array} */ p) => (p[6] === 2 ? 'rejected' : 'applied'),
      getToken: () => Promise.resolve('tok'),
      format: 'v3',
      replicaId: 4,
      persist: false,
      snapshot: () => snapBytes,
    })

    await vi.waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1))
    const ws = FakeWebSocket.instances[0]
    ws.open()
    ws.emit(frame(DISC_JSON, json({ type: 'sync_state', format: 'v3', addressing: 'batch', epoch: 0, replicas: { '5': { floor: 2, next: 3 } } })))
    ws.emit(envFrame(5, 1, v3Body(5, 1)))
    ws.emit(envFrame(5, 2, v3Body(5, 2)))
    ws.emit(frame(DISC_JSON, json({ type: 'sync_done' })))
    await tick()

    const uploaded = await client.saveSnapshot()
    expect(uploaded?.id).toBe('new')
    const call = vi.mocked(fetch).mock.calls.find((c) => c[1]?.method === 'POST')
    // sync_state says replica 5 is at floor 2, but envelope 2 was rejected: the
    // snapshot does not contain it, so the horizon must stop below it.
    expect(decodeURIComponent(String(call?.[0]))).toContain('floors={"5":1}')
  })

  it('owns the envelope seq with the outbox row: a resend after an ack loss is byte-identical', async () => {
    /** @param {number} floor @param {number} next */
    const syncState = (floor, next) =>
      frame(
        DISC_JSON,
        json({ type: 'sync_state', format: 'v3', addressing: 'batch', replicas: { '4': { floor, next } } }),
      )
    const opts = {
      wsUrl: 'wss://sync.example.com/ws/doc-v3',
      docId: 'doc-v3',
      mergeOp: () => /** @type {'applied'} */ ('applied'),
      getToken: () => Promise.resolve('tok'),
      format: /** @type {'v3'} */ ('v3'),
      replicaId: 4,
      persist: false,
    }

    // First session: the op is assigned env_seq 1 and persisted with the row.
    const c1 = createSyncClient(opts)
    await vi.waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1))
    const ws1 = FakeWebSocket.instances[0]
    ws1.open()
    ws1.emit(syncState(0, 1))
    ws1.emit(frame(DISC_JSON, json({ type: 'sync_done' })))
    await tick()
    c1.send(v3Body(4, 1, 1))
    await vi.waitFor(() => expect(ws1.sent).toHaveLength(1))
    const row = outbox.rows.get(outbox.key('doc-v3', '4:1'))
    expect(row?.envSeq).toBe(1)
    const firstEnvelope = ws1.sent[0]

    // Reload with the same outbox and the server still at floor 0: the retry
    // sends the same envelope bytes at the same seq (idempotent re-ack).
    const c2 = createSyncClient(opts)
    await vi.waitFor(() => expect(FakeWebSocket.instances).toHaveLength(2))
    const ws2 = FakeWebSocket.instances[1]
    ws2.open()
    ws2.emit(syncState(0, 1))
    ws2.emit(frame(DISC_JSON, json({ type: 'sync_done' })))
    await vi.waitFor(() => expect(ws2.sent).toHaveLength(1))
    expect(ws2.sent[0]).toEqual(firstEnvelope)

    // A server floor at 1 means the lost ack's envelope is already durable:
    // the reload drops the row instead of resending, and the next op takes 2.
    const c3 = createSyncClient(opts)
    await vi.waitFor(() => expect(FakeWebSocket.instances).toHaveLength(3))
    const ws3 = FakeWebSocket.instances[2]
    ws3.open()
    ws3.emit(syncState(1, 2))
    ws3.emit(frame(DISC_JSON, json({ type: 'sync_done' })))
    await tick()
    expect(outbox.rows.size).toBe(0)
    expect(ws3.sent).toHaveLength(0)
    c3.send(v3Body(4, 2, 2))
    await vi.waitFor(() => expect(ws3.sent).toHaveLength(1))
    expect(outbox.rows.get(outbox.key('doc-v3', '4:2'))?.envSeq).toBe(2)
  })

  it('sends queued v3 ops in envelope order, never jumping an unsequenced one', async () => {
    // Two edits made before the socket is up: both queue without an env_seq.
    // At sync_done they take consecutive seqs in creation order — envelope
    // order has to match inner order or receivers reject the stream.
    const c = createSyncClient({
      wsUrl: 'wss://sync.example.com/ws/doc-v3',
      docId: 'doc-v3',
      mergeOp: () => /** @type {'applied'} */ ('applied'),
      getToken: () => Promise.resolve('tok'),
      format: /** @type {'v3'} */ ('v3'),
      replicaId: 4,
      persist: false,
    })
    await vi.waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1))
    const ws = FakeWebSocket.instances[0]
    c.send(v3Body(4, 1, 1))
    c.send(v3Body(4, 2, 2))
    await vi.waitFor(() => expect(outbox.rows.size).toBe(2))
    expect([...outbox.rows.values()].every((r) => r.envSeq === undefined)).toBe(true)

    ws.open()
    ws.emit(frame(DISC_JSON, json({ type: 'sync_state', format: 'v3', addressing: 'batch', replicas: { '4': { floor: 0, next: 1 } } })))
    ws.emit(frame(DISC_JSON, json({ type: 'sync_done' })))
    await vi.waitFor(() => expect(ws.sent).toHaveLength(2))
    /** @param {Uint8Array} f */
    const envSeqOf = (f) => new DataView(f.buffer, f.byteOffset + 6 + 8, 4).getUint32(0, true)
    expect(envSeqOf(ws.sent[0])).toBe(1)
    expect(envSeqOf(ws.sent[1])).toBe(2)
    // The rows now own their seqs (persisted before the frames went out).
    expect(outbox.rows.get(outbox.key('doc-v3', '4:1'))?.envSeq).toBe(1)
    expect(outbox.rows.get(outbox.key('doc-v3', '4:2'))?.envSeq).toBe(2)
  })

  it('a send during the outbox replay queues behind it, keeping envelope order', async () => {
    // The user keeps typing while the queued outbox replays. The new op must
    // not take an env_seq ahead of the older queued op (envelope order has to
    // match inner order or receivers reject the stream as OutOfOrder).
    const gate = /** @type {{ resolve: () => void }} */ ({ resolve: () => {} })
    const blocked = new Promise((r) => {
      gate.resolve = () => r(undefined)
    })
    vi.mocked(pendingFor).mockReturnValueOnce(
      blocked.then(() => [{ docId: 'doc-v3', id: '4:1', payload: v3Body(4, 1, 1), ts: 1 }]),
    )
    const c = createSyncClient({
      wsUrl: 'wss://sync.example.com/ws/doc-v3',
      docId: 'doc-v3',
      mergeOp: () => /** @type {'applied'} */ ('applied'),
      getToken: () => Promise.resolve('tok'),
      format: /** @type {'v3'} */ ('v3'),
      replicaId: 4,
      persist: false,
    })
    await vi.waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1))
    const ws = FakeWebSocket.instances[0]
    ws.open()
    ws.emit(frame(DISC_JSON, json({ type: 'sync_state', format: 'v3', addressing: 'batch', replicas: { '4': { floor: 0, next: 1 } } })))
    ws.emit(frame(DISC_JSON, json({ type: 'sync_done' })))
    await tick() // the replay is now awaiting the outbox read

    c.send(v3Body(4, 2, 2)) // newer local edit, inner seq 2
    await tick()
    // Nothing leaves while the older op is still queued.
    expect(ws.sent).toHaveLength(0)

    gate.resolve()
    await vi.waitFor(() => expect(ws.sent).toHaveLength(2))
    /** @param {Uint8Array} f */
    const envSeqOf = (f) => new DataView(f.buffer, f.byteOffset + 6 + 8, 4).getUint32(0, true)
    /** @param {Uint8Array} f */
    const bodyOf = (f) => f.subarray(6 + 12)
    expect(envSeqOf(ws.sent[0])).toBe(1)
    expect(bodyOf(ws.sent[0])).toEqual(v3Body(4, 1, 1)) // older op first
    expect(envSeqOf(ws.sent[1])).toBe(2)
    expect(bodyOf(ws.sent[1])).toEqual(v3Body(4, 2, 2))
  })

  it('does not consume an env_seq when the outbox write fails', async () => {
    const c = createSyncClient({
      wsUrl: 'wss://sync.example.com/ws/doc-v3',
      docId: 'doc-v3',
      mergeOp: () => /** @type {'applied'} */ ('applied'),
      getToken: () => Promise.resolve('tok'),
      format: /** @type {'v3'} */ ('v3'),
      replicaId: 4,
      persist: false,
    })
    await vi.waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1))
    const ws = FakeWebSocket.instances[0]
    ws.open()
    ws.emit(frame(DISC_JSON, json({ type: 'sync_state', format: 'v3', addressing: 'batch', replicas: { '4': { floor: 0, next: 1 } } })))
    ws.emit(frame(DISC_JSON, json({ type: 'sync_done' })))
    await tick()

    vi.mocked(enqueue).mockRejectedValueOnce(new Error('quota exceeded'))
    c.send(v3Body(4, 1, 1))
    await vi.waitFor(() => expect(vi.mocked(enqueue)).toHaveBeenCalledTimes(1))
    c.send(v3Body(4, 2, 2))
    await vi.waitFor(() => expect(vi.mocked(enqueue)).toHaveBeenCalledTimes(2))
    await tick()

    // The failed op consumed no seq and nothing was sent; the next edit queues
    // behind the lost one instead of jumping to seq 1.
    expect(ws.sent).toHaveLength(0)
    expect(vi.mocked(enqueue).mock.calls[0].slice(3)).toEqual([{ envSeq: 1 }])
    expect(vi.mocked(enqueue).mock.calls[1]).toEqual(['doc-v3', '4:2', expect.any(Uint8Array)])
    expect(outbox.rows.size).toBe(1)
    expect([...outbox.rows.values()][0].envSeq).toBeUndefined()
  })

  it('an op sent between sync_state and sync_done queues behind the offline outbox', async () => {
    // A previous session left three unsequenced rows in the outbox. On reload
    // the fresh in-memory counters know nothing about them; a send between
    // sync_state (which sets ownNextEnv) and sync_done (which replays the
    // outbox) must not fast-path ahead of them.
    for (const seq of [1, 2, 3]) {
      outbox.rows.set(outbox.key('doc-v3', `4:${seq}`), {
        docId: 'doc-v3',
        id: `4:${seq}`,
        payload: v3Body(4, seq, seq),
        ts: seq,
      })
    }
    const c = createSyncClient({
      wsUrl: 'wss://sync.example.com/ws/doc-v3',
      docId: 'doc-v3',
      mergeOp: () => /** @type {'applied'} */ ('applied'),
      getToken: () => Promise.resolve('tok'),
      format: /** @type {'v3'} */ ('v3'),
      replicaId: 4,
      persist: false,
    })
    await vi.waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1))
    const ws = FakeWebSocket.instances[0]
    ws.open()
    ws.emit(frame(DISC_JSON, json({ type: 'sync_state', format: 'v3', addressing: 'batch', replicas: { '4': { floor: 0, next: 1 } } })))
    await tick()
    c.send(v3Body(4, 4, 4))
    await tick()
    expect(ws.sent).toHaveLength(0) // nothing leaves ahead of the offline rows

    ws.emit(frame(DISC_JSON, json({ type: 'sync_done' })))
    await vi.waitFor(() => expect(ws.sent).toHaveLength(4))
    /** @param {Uint8Array} f */
    const envSeqOf = (f) => new DataView(f.buffer, f.byteOffset + 6 + 8, 4).getUint32(0, true)
    /** @param {Uint8Array} f */
    const bodyOf = (f) => f.subarray(6 + 12)
    expect(ws.sent.map(envSeqOf)).toEqual([1, 2, 3, 4])
    for (let i = 0; i < 4; i++) expect(bodyOf(ws.sent[i])).toEqual(v3Body(4, i + 1, i + 1))
  })

  it('a v3_rejections verdict skips the envelope through skipOp instead of mergeOp', async () => {
    const mergeOp = vi.fn((/** @type {Uint8Array} */ _p) => /** @type {'applied'} */ ('applied'))
    const skipOp = vi.fn((/** @type {Uint8Array} */ _p) => /** @type {'applied'} */ ('applied'))
    const client = createSyncClient({
      wsUrl: 'wss://sync.example.com/ws/doc-v3',
      docId: 'doc-v3',
      mergeOp,
      skipOp,
      getToken: () => Promise.resolve('tok'),
      format: /** @type {'v3'} */ ('v3'),
      replicaId: 4,
      persist: false,
    })
    await vi.waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1))
    const ws = FakeWebSocket.instances[0]
    ws.open()
    ws.emit(frame(DISC_JSON, json({ type: 'sync_state', format: 'v3', addressing: 'batch', replicas: { '5': { floor: 2, next: 3 } } })))
    // One verdict for this validator, one for an older one (ignored).
    ws.emit(frame(DISC_JSON, json({ type: 'v3_rejections', rejected: { '5:2': [REJECT_VERSION] } })))
    ws.emit(frame(DISC_JSON, json({ type: 'v3_rejections', rejected: { '5:1': ['0.0.1'] } })))
    ws.emit(frame(DISC_JSON, json({ type: 'sync_done' })))
    await tick()

    ws.emit(envFrame(5, 1, v3Body(5, 1)))
    ws.emit(envFrame(5, 2, v3Body(5, 2)))
    await tick()
    // 5:1 (mismatched version) applied normally; 5:2 skip-folded as a ghost.
    expect(mergeOp).toHaveBeenCalledTimes(1)
    expect(mergeOp.mock.calls[0][0]).toEqual(v3Body(5, 1))
    expect(skipOp).toHaveBeenCalledTimes(1)
    expect(skipOp.mock.calls[0][0]).toEqual(v3Body(5, 2))
    expect(addRejectedGid).toHaveBeenCalledWith('doc-v3', 'env:5:2')
  })

  it('cache replay skip-folds rows whose envelope is in the local verdict store', async () => {
    vi.mocked(rejectedGids).mockResolvedValueOnce(['env:5:2'])
    const mergeOp = vi.fn((/** @type {Uint8Array} */ _p) => /** @type {'applied'} */ ('applied'))
    const skipOp = vi.fn((/** @type {Uint8Array} */ _p) => /** @type {'applied'} */ ('applied'))
    vi.mocked(cachedRows).mockResolvedValue([
      { payload: v3Body(5, 1), own: false, acked: true, format: 'v3', envReplica: 5, envSeq: 1 },
      { payload: v3Body(5, 2), own: false, acked: true, format: 'v3', envReplica: 5, envSeq: 2 },
    ])
    createSyncClient({
      wsUrl: 'wss://sync.example.com/ws/doc-v3',
      docId: 'doc-v3',
      mergeOp,
      skipOp,
      getToken: () => Promise.resolve('tok'),
      format: /** @type {'v3'} */ ('v3'),
      replicaId: 4,
      persist: true,
    })
    await vi.waitFor(() => expect(mergeOp).toHaveBeenCalledTimes(1))
    expect(mergeOp.mock.calls[0][0]).toEqual(v3Body(5, 1))
    expect(skipOp).toHaveBeenCalledTimes(1)
    expect(skipOp.mock.calls[0][0]).toEqual(v3Body(5, 2))
  })

  it('reject() maps the inner id to its envelope address and re-reports unrecorded verdicts', async () => {
    const mergeOp = vi.fn(() => /** @type {'applied'} */ ('applied'))
    const client = createSyncClient({
      wsUrl: 'wss://sync.example.com/ws/doc-v3',
      docId: 'doc-v3',
      mergeOp,
      getToken: () => Promise.resolve('tok'),
      format: /** @type {'v3'} */ ('v3'),
      replicaId: 4,
      persist: false,
    })
    await vi.waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1))
    const ws = FakeWebSocket.instances[0]
    ws.open()
    ws.emit(frame(DISC_JSON, json({ type: 'sync_state', format: 'v3', addressing: 'batch', replicas: { '5': { floor: 1, next: 2 } } })))
    ws.emit(frame(DISC_JSON, json({ type: 'sync_done' })))
    await tick()
    ws.emit(envFrame(5, 1, v3Body(5, 9)))
    await tick()

    // The node rejected the unit (inner id 5:9) it applied from envelope 5:1.
    client.reject('5:9')
    /** @param {Uint8Array} f */
    const jsons = (f) => {
      if (new DataView(f.buffer, f.byteOffset).getUint16(0, true) !== DISC_JSON) return null
      return JSON.parse(new TextDecoder().decode(f.subarray(6)))
    }
    const sent = ws.sent.map(jsons).filter((m) => m && m.type === 'reject_op')
    expect(sent).toEqual([{ type: 'reject_op', gid: '5:1', version: expect.any(String) }])
    expect(addRejectedGid).toHaveBeenCalledWith('doc-v3', 'env:5:1')

    // At bootstrap the server's verdict list omits our local verdict: re-report.
    ws.emit(frame(DISC_JSON, json({ type: 'v3_rejections', rejected: {} })))
    await tick()
    const re = ws.sent.map(jsons).filter((m) => m && m.type === 'reject_op')
    expect(re).toHaveLength(2)
    expect(re[1]).toEqual({ type: 'reject_op', gid: '5:1', version: expect.any(String) })
  })

  it('a cached row rejected later maps its inner id to its envelope address', async () => {
    vi.mocked(cachedRows).mockResolvedValueOnce([
      { payload: v3Body(9, 7), own: false, acked: true, format: 'v3', envReplica: 5, envSeq: 2 },
    ])
    const mergeOp = vi.fn((/** @type {Uint8Array} */ _p) => /** @type {'applied'} */ ('applied'))
    const client = createSyncClient({
      wsUrl: 'wss://sync.example.com/ws/doc-v3',
      docId: 'doc-v3',
      mergeOp,
      getToken: () => Promise.resolve('tok'),
      format: /** @type {'v3'} */ ('v3'),
      replicaId: 4,
      persist: true,
    })
    await vi.waitFor(() => expect(mergeOp).toHaveBeenCalledTimes(1))
    await vi.waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1))
    const ws = FakeWebSocket.instances[0]
    ws.open()

    // The node later rejects the cached unit (inner id 9:7).
    client.reject('9:7')
    expect(addRejectedGid).toHaveBeenCalledWith('doc-v3', 'env:5:2')
    const sent = ws.sent
      .filter((f) => new DataView(f.buffer, f.byteOffset).getUint16(0, true) === DISC_JSON)
      .map((f) => JSON.parse(new TextDecoder().decode(f.subarray(6))))
      .filter((m) => m.type === 'reject_op')
    expect(sent).toEqual([{ type: 'reject_op', gid: '5:2', version: expect.any(String) }])
  })

  it('saveSnapshot uploads the snapshot with contiguous durable floors', async () => {
    vi.stubGlobal('fetch', vi.fn(async (/** @type {string} */ url, /** @type {any} */ init = {}) => {
      if ((init.method ?? 'GET') === 'GET' && String(url).endsWith('/snapshots')) return { ok: true, json: async () => [] }
      return { ok: true, json: async () => meta({ id: 'new' }) }
    }))
    const snapBytes = new Uint8Array([1, 2, 3, 4])
    const client = createSyncClient({
      wsUrl: 'wss://sync.example.com/ws/doc-v3',
      docId: 'doc-v3',
      mergeOp: () => 'applied',
      getToken: () => Promise.resolve('tok'),
      format: 'v3',
      replicaId: 4,
      persist: false,
      snapshot: () => snapBytes,
    })

    await vi.waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1))
    const ws = FakeWebSocket.instances[0]
    ws.open()
    ws.emit(frame(DISC_JSON, json({ type: 'sync_state', format: 'v3', addressing: 'batch', epoch: 0, replicas: { '4': { floor: 1, next: 2 } } })))
    ws.emit(frame(DISC_JSON, json({ type: 'sync_done' })))
    await tick()

    // Remote envelopes 1 then 3 (gap at 2): only the contiguous floor 1 counts.
    ws.emit(envFrame(5, 1, v3Body(5, 1)))
    ws.emit(envFrame(5, 3, v3Body(5, 3)))
    await tick()
    // Own op envSeq 2 is acked; it advances the own replica floor to 2.
    const own = v3Body(4, 9)
    client.send(own)
    await tick()
    ws.emit(frame(DISC_ACK, ackV0.encode([{ replica_id: 4, sequence: 2 }])))
    await tick()

    const uploaded = await client.saveSnapshot()
    expect(uploaded?.id).toBe('new')
    const post = /** @type {any} */ (await vi.mocked(fetch).mock.results.at(-1)?.value)
    expect(post.ok).toBe(true)
    const call = vi.mocked(fetch).mock.calls.find((c) => c[1]?.method === 'POST')
    expect(String(call?.[0])).toContain('engine_version=R3S2')
    expect(decodeURIComponent(String(call?.[0]))).toContain('floors={"4":2,"5":1}')
    expect(call?.[1]?.body).toEqual(snapBytes)
  })
})

describe('warm-cache probe skip and local-first open (v3)', () => {
  const baseOpts = {
    wsUrl: 'wss://sync.example.com/ws/doc-v3',
    docId: 'doc-v3',
    getToken: () => Promise.resolve('tok'),
    format: /** @type {'v3'} */ ('v3'),
    replicaId: 4,
    persist: true,
  }

  it('a warm cache skips the snapshot REST probe and plays from the cache', async () => {
    const { calls } = stubSnapshotFetch({ list: [meta({ id: 's1' })], blobs: { s1: [1] } })
    vi.mocked(cachedRows).mockResolvedValue([{ payload: new Uint8Array([9]), own: false, acked: true, format: 'v3', envReplica: 9, envSeq: 1 }])
    vi.mocked(maxEnvSeqPerReplica).mockResolvedValue({ 9: 1 })
    const restoreSnapshot = vi.fn(() => true)
    const mergeOp = vi.fn(() => /** @type {'applied'} */ ('applied'))
    const onLocalReady = vi.fn()
    const onReady = vi.fn()

    const client = createSyncClient({
      ...baseOpts,
      mergeOp,
      snapshot: () => new Uint8Array([1]),
      restoreSnapshot,
      localFirst: true,
      onLocalReady,
      onReady,
    })

    await vi.waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1))
    // Local content exists: no probe, no snapshot fetch, no restore.
    expect(calls).toHaveLength(0)
    expect(restoreSnapshot).not.toHaveBeenCalled()
    expect(mergeOp).toHaveBeenCalled()
    expect(client.snapshotUsed()).toBeNull()
    expect(onLocalReady).toHaveBeenCalledTimes(1)
    expect(FakeWebSocket.instances[0].url).toContain(`since=${encodeURIComponent('{"9":1}')}`)
    const ws = FakeWebSocket.instances[0]
    ws.open()
    ws.emit(frame(DISC_JSON, json({ type: 'sync_state', format: 'v3', addressing: 'batch', epoch: 0, replicas: {} })))
    ws.emit(frame(DISC_JSON, json({ type: 'sync_done' })))
    await vi.waitFor(() => expect(onReady).toHaveBeenCalled())
  })

  it('fires localReady after a snapshot restore, before sync_done', async () => {
    stubSnapshotFetch({ list: [meta({ id: 's2', floors: { '1': 5 } })], blobs: { s2: [1, 2, 3] } })
    const events = /** @type {string[]} */ ([])
    const restoreSnapshot = vi.fn(() => true)

    createSyncClient({
      ...baseOpts,
      mergeOp: () => 'applied',
      snapshot: () => new Uint8Array([1, 2, 3]),
      restoreSnapshot,
      localFirst: true,
      onLocalReady: () => events.push('localReady'),
      onReady: () => events.push('ready'),
    })

    await vi.waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1))
    expect(events).toEqual(['localReady'])
    const ws = FakeWebSocket.instances[0]
    ws.open()
    ws.emit(frame(DISC_JSON, json({ type: 'sync_state', format: 'v3', addressing: 'batch', epoch: 0, replicas: {} })))
    ws.emit(frame(DISC_JSON, json({ type: 'sync_done' })))
    await vi.waitFor(() => expect(events).toEqual(['localReady', 'ready']))
  })

  it('fires localReady on a cached v3 doc and still connects with its envelope floors', async () => {
    stubSnapshotFetch({ list: [] })
    vi.mocked(cachedRows).mockResolvedValue([{ payload: new Uint8Array([9]), own: false, acked: true, format: 'v3', envReplica: 9, envSeq: 1 }])
    vi.mocked(maxEnvSeqPerReplica).mockResolvedValue({ 9: 1 })
    const events = /** @type {string[]} */ ([])

    createSyncClient({
      ...baseOpts,
      mergeOp: () => 'applied',
      localFirst: true,
      onLocalReady: () => events.push('localReady'),
      onReady: () => events.push('ready'),
    })

    await vi.waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1))
    expect(events).toEqual(['localReady'])
    expect(FakeWebSocket.instances[0].url).toContain(`since=${encodeURIComponent('{"9":1}')}`)
    const ws = FakeWebSocket.instances[0]
    ws.open()
    ws.emit(frame(DISC_JSON, json({ type: 'sync_state', format: 'v3', addressing: 'batch', epoch: 0, replicas: {} })))
    ws.emit(frame(DISC_JSON, json({ type: 'sync_done' })))
    await vi.waitFor(() => expect(events).toEqual(['localReady', 'ready']))
  })

  it('does not fire localReady without localFirst, even with a cached doc', async () => {
    stubSnapshotFetch({ list: [] })
    vi.mocked(cachedRows).mockResolvedValue([{ payload: new Uint8Array([9]), own: false, acked: true, format: 'v3', envReplica: 9, envSeq: 1 }])
    vi.mocked(maxEnvSeqPerReplica).mockResolvedValue({ 9: 1 })
    const events = /** @type {string[]} */ ([])

    createSyncClient({
      ...baseOpts,
      mergeOp: () => 'applied',
      onLocalReady: () => events.push('localReady'),
      onReady: () => events.push('ready'),
    })

    await vi.waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1))
    expect(events).toEqual([])
    const ws = FakeWebSocket.instances[0]
    ws.open()
    ws.emit(frame(DISC_JSON, json({ type: 'sync_state', format: 'v3', addressing: 'batch', epoch: 0, replicas: {} })))
    ws.emit(frame(DISC_JSON, json({ type: 'sync_done' })))
    await vi.waitFor(() => expect(events).toEqual(['ready']))
  })
})

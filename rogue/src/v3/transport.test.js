// @ts-check
import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest'
import { createSyncClient } from '../sync-client.js'
import { encodeEnvelope, decodeEnvelope } from './envelope.js'
import * as ackV0 from '@pointyink/serde/ack_v0'
import { enqueue, setEnvSeq, ackMany, pendingFor } from '../oplog.js'
import { cacheOp, cachedRows, maxEnvSeqPerReplica, markAcked } from '../doc-cache.js'

vi.mock('../oplog.js', () => ({
  enqueue: vi.fn(() => Promise.resolve()),
  setEnvSeq: vi.fn(() => Promise.resolve()),
  ackMany: vi.fn(() => Promise.resolve()),
  pendingFor: vi.fn(() => Promise.resolve([])),
  pendingCount: vi.fn(() => Promise.resolve(0)),
  clearDoc: vi.fn(() => Promise.resolve()),
}))
vi.mock('../doc-cache.js', () => ({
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
  fail() { this.dispatch('close', {}) }
}

const DISC_MULTI_OP = 3
const DISC_ACK = 4
const DISC_JSON = 5
const DISC_OPAQUE_ENVELOPE = 7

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
/** @param {number} replica @param {number} seq @param {number} [rank] */
function v3Frame(replica, seq, rank = 1) {
  // Minimal v2 unit header enough for the transport's first-op id parse:
  // 14 fixed bytes + op_count varint = 1. Ops are opaque to the transport.
  const b = new Uint8Array(15)
  b[0] = 0x52; b[1] = 2; b[2] = 0; b[3] = 0
  const v = new DataView(b.buffer)
  v.setUint16(4, replica, true)
  v.setUint32(6, seq, true)
  v.setUint32(10, rank, true)
  b[14] = 1
  return b
}
const tick = () => new Promise((r) => setTimeout(r, 0))

beforeEach(() => {
  FakeWebSocket.instances = []
  vi.clearAllMocks()
  vi.stubGlobal('WebSocket', FakeWebSocket)
  vi.mocked(pendingFor).mockResolvedValue([])
  vi.mocked(cachedRows).mockResolvedValue([])
  vi.mocked(maxEnvSeqPerReplica).mockResolvedValue({})
})
afterEach(() => vi.unstubAllGlobals())

describe('v3 sync-client transport', () => {
  it('dials ?format=v3 and sends envelopes with dense own env_seq after sync_state', async () => {
    /** @type {Uint8Array[]} */
    const merged = []
    const client = createSyncClient({
      wsUrl: 'wss://sync.example.com/ws/doc-1',
      docId: 'doc-1',
      mergeOp: (p) => { merged.push(p) },
      getToken: () => Promise.resolve('tok'),
      format: 'v3',
      replicaId: 4,
      persist: false,
    })
    await vi.waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1))
    const ws = FakeWebSocket.instances[0]
    expect(ws.url).toBe('wss://sync.example.com/ws/doc-1?format=v3')
    ws.open()
    ws.emit(frame(DISC_JSON, json({
      type: 'sync_state', format: 'v3', addressing: 'batch', epoch: 2,
      replicas: { '4': { floor: 2, next: 3 } },
    })))
    ws.emit(frame(DISC_JSON, json({ type: 'sync_done' })))
    await tick()

    const body = v3Frame(4, 7)
    client.send(body)
    await tick()
    expect(ws.sent).toHaveLength(1)
    const sentView = new DataView(ws.sent[0].buffer, ws.sent[0].byteOffset, ws.sent[0].byteLength)
    expect(sentView.getUint16(0, true)).toBe(DISC_OPAQUE_ENVELOPE)
    const len = sentView.getUint32(2, true)
    const env = decodeEnvelope(ws.sent[0].subarray(6, 6 + len))
    expect(env).toEqual({ replica: 4, envSeq: 3, body })
    // The outer seq is assigned in the transport and persisted with the outbox row.
    expect(enqueue).toHaveBeenCalledWith('doc-1', '4:7', body, { envSeq: 3 })

    // Server acks the envelope address; the pending queue drops by inner id.
    ws.emit(frame(DISC_ACK, ackV0.encode([{ replica_id: 4, sequence: 3 }])))
    await tick()
    expect(ackMany).toHaveBeenCalledWith('doc-1', ['4:7'])
    expect(markAcked).toHaveBeenCalledWith('doc-1', [{ replica: 4, seq: 7 }])
  })

  it('rejects a v2 multi_op_v0 frame on a v3 doc', async () => {
    /** @type {Uint8Array[]} */
    const merged = []
    const errSpy = vi.spyOn(console, 'error').mockImplementation(() => {})
    try {
      createSyncClient({
        wsUrl: 'wss://sync.example.com/ws/doc-1',
        docId: 'doc-1',
        mergeOp: (p) => { merged.push(p) },
        getToken: () => Promise.resolve('tok'),
        format: 'v3',
        replicaId: 4,
        persist: false,
      })
      await vi.waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1))
      const ws = FakeWebSocket.instances[0]
      ws.open()
      ws.emit(frame(DISC_JSON, json({ type: 'sync_state', format: 'v3', addressing: 'batch', epoch: 0, replicas: {} })))
      ws.emit(frame(DISC_JSON, json({ type: 'sync_done' })))
      await tick()

      const body = v3Frame(5, 2)
      const env = encodeEnvelope({ replica: 5, envSeq: 2, body })
      ws.emit(frame(DISC_MULTI_OP, env))
      await tick()
      expect(merged).toHaveLength(0)
      expect(errSpy).toHaveBeenCalledWith('[sync-client] v3 doc received a v2 multi_op_v0 frame')
    } finally {
      errSpy.mockRestore()
    }
  })

  it('unwraps incoming envelopes, caches frames, and uses env floors in since', async () => {
    vi.mocked(maxEnvSeqPerReplica).mockResolvedValue({ 5: 1 })
    /** @type {Uint8Array[]} */
    const merged = []
    createSyncClient({
      wsUrl: 'wss://sync.example.com/ws/doc-1',
      docId: 'doc-1',
      mergeOp: (p) => { merged.push(p) },
      getToken: () => Promise.resolve('tok'),
      format: 'v3',
      replicaId: 4,
      persist: true,
    })
    await vi.waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1))
    const ws = FakeWebSocket.instances[0]
    expect(ws.url).toBe(
      `wss://sync.example.com/ws/doc-1?format=v3&since=${encodeURIComponent('{"5":1}')}`,
    )
    ws.open()
    ws.emit(frame(DISC_JSON, json({ type: 'sync_state', format: 'v3', addressing: 'batch', epoch: 0, replicas: {} })))
    ws.emit(frame(DISC_JSON, json({ type: 'sync_done' })))
    await tick()

    const body = v3Frame(5, 2)
    const env = encodeEnvelope({ replica: 5, envSeq: 2, body })
    ws.emit(frame(DISC_OPAQUE_ENVELOPE, env))
    await tick()
    expect(merged.map((b) => Array.from(b))).toContainEqual(Array.from(body))
    expect(cacheOp).toHaveBeenCalledWith('doc-1', expect.any(Uint8Array), expect.objectContaining({
      format: 'v3', envReplica: 5, envSeq: 2,
    }))
  })

  it('rejects an opaque_envelope_v0 frame on a v2 doc', async () => {
    /** @type {Uint8Array[]} */
    const merged = []
    const errSpy = vi.spyOn(console, 'error').mockImplementation(() => {})
    try {
      createSyncClient({
        wsUrl: 'wss://sync.example.com/ws/doc-1',
        docId: 'doc-1',
        mergeOp: (p) => { merged.push(p) },
        getToken: () => Promise.resolve('tok'),
        format: 'v2',
        persist: false,
      })
      await vi.waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1))
      const ws = FakeWebSocket.instances[0]
      ws.open()
      ws.emit(frame(DISC_JSON, json({ type: 'sync_done' })))
      await tick()

      const body = v3Frame(5, 2)
      const env = encodeEnvelope({ replica: 5, envSeq: 2, body })
      ws.emit(frame(DISC_OPAQUE_ENVELOPE, env))
      await tick()
      expect(merged).toHaveLength(0)
      expect(errSpy).toHaveBeenCalledWith('[sync-client] v2 doc received an opaque_envelope_v0 frame')
    } finally {
      errSpy.mockRestore()
    }
  })

  it('replays pending inner frames in fresh envelopes after reconnect', async () => {
    const body = v3Frame(4, 9)
    vi.mocked(pendingFor).mockResolvedValue([{ id: '4:9', payload: body, ts: 1 }])
    createSyncClient({
      wsUrl: 'wss://sync.example.com/ws/doc-1',
      docId: 'doc-1',
      mergeOp: () => {},
      getToken: () => Promise.resolve('tok'),
      format: 'v3',
      replicaId: 4,
      persist: false,
    })
    await vi.waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1))
    const ws = FakeWebSocket.instances[0]
    ws.open()
    ws.emit(frame(DISC_JSON, json({ type: 'sync_state', format: 'v3', addressing: 'batch', epoch: 0, replicas: {} })))
    ws.emit(frame(DISC_JSON, json({ type: 'sync_done' })))
    await tick()
    expect(ws.sent).toHaveLength(1)
    const v = new DataView(ws.sent[0].buffer, ws.sent[0].byteOffset, ws.sent[0].byteLength)
    const env = decodeEnvelope(ws.sent[0].subarray(6, 6 + v.getUint32(2, true)))
    expect(env?.envSeq).toBe(1)
    expect(env?.body).toEqual(body)
    // The queued op had no seq yet; the replay assigned and persisted one.
    expect(setEnvSeq).toHaveBeenCalledWith('doc-1', '4:9', 1)
  })

  it('runs a v2 client and a v3 client side by side without sharing envelope state', async () => {
    // Both formats on one page: v2 has no outer envelope and never grows an
    // env_seq; the v3 client's seq assignment stays its own.
    const v2 = createSyncClient({
      wsUrl: 'wss://sync.example.com/ws/doc-1',
      docId: 'doc-v2',
      mergeOp: () => {},
      getToken: () => Promise.resolve('tok'),
      persist: false,
    })
    const v3 = createSyncClient({
      wsUrl: 'wss://sync.example.com/ws/doc-1',
      docId: 'doc-v3',
      mergeOp: () => {},
      getToken: () => Promise.resolve('tok'),
      format: /** @type {'v3'} */ ('v3'),
      replicaId: 4,
      persist: false,
    })
    await vi.waitFor(() => expect(FakeWebSocket.instances).toHaveLength(2))
    const wsV2 = FakeWebSocket.instances[0]
    const wsV3 = FakeWebSocket.instances[1]
    wsV2.open()
    wsV3.open()
    wsV2.emit(frame(DISC_JSON, json({ type: 'sync_done' })))
    wsV3.emit(frame(DISC_JSON, json({ type: 'sync_state', format: 'v3', addressing: 'batch', replicas: { '4': { floor: 0, next: 1 } } })))
    wsV3.emit(frame(DISC_JSON, json({ type: 'sync_done' })))
    await tick()

    // A v2 op payload: first 6 bytes are node_id_v0(replica, sequence).
    const v2Body = new Uint8Array(10)
    const dv = new DataView(v2Body.buffer)
    dv.setUint16(0, 1, true)
    dv.setUint32(2, 10, true)
    v2.send(v2Body)
    const v3Body = v3Frame(4, 7)
    v3.send(v3Body)
    await tick()

    expect(new DataView(wsV2.sent[0].buffer, wsV2.sent[0].byteOffset).getUint16(0, true)).toBe(DISC_MULTI_OP)
    // v2's outbox row carries no envelope seq: the third argument only.
    expect(enqueue).toHaveBeenCalledWith('doc-v2', '1:10', v2Body)
    expect(new DataView(wsV3.sent[0].buffer, wsV3.sent[0].byteOffset).getUint16(0, true)).toBe(DISC_OPAQUE_ENVELOPE)
    expect(enqueue).toHaveBeenCalledWith('doc-v3', '4:7', v3Body, { envSeq: 1 })
    expect(vi.mocked(enqueue).mock.calls.filter((c) => c[0] === 'doc-v2').every((c) => c.length === 3)).toBe(true)
  })

  it('refuses to become ready or send when sync_done arrives without sync_state', async () => {
    let ready = 0
    const errSpy = vi.spyOn(console, 'error').mockImplementation(() => {})
    try {
      const client = createSyncClient({
        wsUrl: 'wss://sync.example.com/ws/doc-1',
        docId: 'doc-1',
        mergeOp: () => {},
        getToken: () => Promise.resolve('tok'),
        format: 'v3',
        replicaId: 4,
        onReady: () => { ready++ },
        persist: false,
      })
      await vi.waitFor(() => expect(FakeWebSocket.instances).toHaveLength(1))
      const ws = FakeWebSocket.instances[0]
      ws.open()
      ws.emit(frame(DISC_JSON, json({ type: 'sync_done' })))
      await tick()
      expect(ready).toBe(0)
      expect(errSpy).toHaveBeenCalled()
      client.send(v3Frame(4, 7))
      await tick()
      expect(ws.sent).toHaveLength(0)
    } finally {
      errSpy.mockRestore()
    }
  })
})

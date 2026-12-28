// @ts-check
//
// WebSocket-based sync transport for a Rogue doc. Encapsulates:
//   - WS lifecycle (connect, exponential-backoff reconnect)
//   - Outgoing op queue (IndexedDB-backed via oplog.js) — enqueue before send
//   - Incoming op + sync message dispatch — calls `mergeOp` for each
//   - Hard-ack handling — drops acked ops from the queue
//   - Replay on every open — resends anything still unacked
//
// Wire format (all binary frames; see serde/discriminators.md):
//   - Op v2 (client↔server):  [disc=3 u16][len u32][multi_op_v0 bytes]
//   - Op v3 (client↔server):  [disc=7 u16][len u32][opaque_envelope_v0 bytes]
//   - Ack (server→client):    [disc=4 u16][len u32][ack_v0 bytes]
//   - Sync-done marker:       [disc=5 u16][len u32][json {"type":"sync_done"}]
//
// Consumer wires `mergeOp` to a rogue node's `mergeOp`, and pipes the node's
// `onCommit` into `syncClient.send`. Status changes (`connecting`/`connected`/
// `disconnected`) are reported via the optional `onStatus` callback.

import { enqueue, setEnvSeq, ackMany, pendingFor, pendingCount as pendingCountOp, clearDoc as clearOplogDoc } from './oplog.js'
import {
  cacheOp,
  cachedRows,
  maxSeqPerReplica,
  maxEnvSeqPerReplica,
  countPerReplica,
  markAcked,
  addRejectedGid,
  rejectedGids,
  REJECT_VERSION,
  clearDoc as clearCacheDoc,
  markSyncedEmpty,
  isSyncedEmpty,
} from './doc-cache.js'
import { appendSince } from './checkpoint.js'
import { encodeEnvelope, decodeEnvelope, parseAddress } from './v3/envelope.js'
import { readUnitHeader } from './v3/frame.js'
import { listSnapshots, fetchSnapshot, uploadSnapshot, SNAPSHOT_FORMAT } from './v3/snapshots.js'
import * as ackV0 from '@pointyink/serde/ack_v0'
import * as nodeIdV0 from '@pointyink/serde/node_id_v0'
import * as opaqueEnvelopeV0 from '@pointyink/serde/opaque_envelope_v0'

const DISC_MULTI_OP = 3
const DISC_ACK = 4
const DISC_JSON_ENVELOPE = 5
const DISC_OPAQUE_ENVELOPE = opaqueEnvelopeV0.DISC

const FRAME_HEADER_BYTES = 2 + 4 // u16 disc + u32 len for variable types

// How many cached ops to merge before yielding to the event loop. The replay is
// a synchronous merge loop, and on a phone a few thousand ops in one task is
// long enough for Safari to kill the tab outright — the same thing a long loop
// looks like to the watchdog. Yielding lets it paint and keeps the timer alive;
// the chunk is a count rather than a time budget so the yield cost stays
// predictable (~n/250 macrotasks, each clamped to ~4 ms after nesting).
const REPLAY_CHUNK_OPS = 250

/**
 * Extract the group NodeId from a multi_op_v0 payload (first 6 bytes are the
 * node_id_v0 of the group). Returns "replica:sequence" as the stable id used
 * by the oplog. Returns null if the payload is too small.
 * @param {Uint8Array} payload
 * @returns {string | null}
 */
function extractGroupId(payload) {
  if (payload.byteLength < nodeIdV0.SIZE) return null
  const view = new DataView(payload.buffer, payload.byteOffset, payload.byteLength)
  const id = nodeIdV0.decode(view, 0)
  return `${id.replica_id}:${id.sequence}`
}

/**
 * Split a payload's group id into its parts, or null when it is too short.
 * @param {Uint8Array} payload
 * @returns {{ replica: number, seq: number } | null}
 */
function groupParts(payload) {
  if (payload.byteLength < nodeIdV0.SIZE) return null
  const view = new DataView(payload.buffer, payload.byteOffset, payload.byteLength)
  const id = nodeIdV0.decode(view, 0)
  return { replica: id.replica_id, seq: id.sequence }
}

/** @param {Uint8Array} payload @returns {{ replica: number, seq: number } | null} */
function groupPartsV3(payload) {
  const h = readUnitHeader(payload)
  return h ? { replica: h.replica, seq: h.startSeq } : null
}

/** @param {string} url @param {string} format @returns {string} */
function withFormatParam(url, format) {
  if (format !== 'v3') return url
  if (/[?&]format=/.test(url)) return url
  return `${url}${url.includes('?') ? '&' : '?'}format=v3`
}

// ── own-op journal (synchronous, localStorage) ──────────────────────────────
//
// `send()` runs synchronously from the engine's commit callback, but its
// IndexedDB writes (doc cache + outbox) are asynchronous. An edit committed in
// the same event-loop turn as a reload or a closed tab therefore reaches
// neither store — and the server never hears about it either, because the send
// waits on those writes. A pagehide / visibilitychange(hidden) flush takes the
// ops whose durable writes are still in flight and stashes them in
// localStorage, which is synchronous and so survives the unload; the next load
// drains the journal back into the cache + outbox before reading either. Only
// the handful of ops in flight at unload are stashed, so the journal stays
// small; a payload over the storage quota (or storage disabled) falls back to
// the async write alone.

/** @param {string} docId @returns {string} */
function walKeyPrefix(docId) {
  return `rogue.wal.${docId}.`
}

/** @param {Uint8Array} bytes @returns {string} */
function bytesToBase64(bytes) {
  let bin = ''
  const CHUNK = 0x8000
  for (let i = 0; i < bytes.length; i += CHUNK) {
    bin += String.fromCharCode.apply(null, /** @type {any} */ (bytes.subarray(i, i + CHUNK)))
  }
  return btoa(bin)
}

/** @param {string} b64 @returns {Uint8Array | null} */
function base64ToBytes(b64) {
  try {
    const bin = atob(b64)
    const out = new Uint8Array(bin.length)
    for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i)
    return out
  } catch {
    return null
  }
}

/**
 * Wrap a typed payload in the wire frame (disc + len + payload) and return
 * one Uint8Array suitable for WebSocket.send.
 * @param {number} disc
 * @param {Uint8Array} payload
 * @returns {Uint8Array}
 */
function frameVariable(disc, payload) {
  const out = new Uint8Array(FRAME_HEADER_BYTES + payload.byteLength)
  const view = new DataView(out.buffer)
  view.setUint16(0, disc, true)
  view.setUint32(2, payload.byteLength, true)
  out.set(payload, FRAME_HEADER_BYTES)
  return out
}

/**
 * @typedef {'applied' | 'parked' | 'rejected' | 'deferred'} ApplyOutcome
 *
 * @typedef {'connecting' | 'connected' | 'disconnected'} SyncStatus
 *
 * `persist` defaults to true: every merged op is appended to the IndexedDB doc
 * cache so a browser reload can resume offline. Server-side replicas that never
 * reload from local storage should pass false — the per-op cache writes dominate
 * cold-load time at scale, and the cache only grows for the process lifetime.
 *
 * @typedef {{
 *   wsUrl: string,
 *   docId: string,
 *   mergeOp: (payload: Uint8Array) => (ApplyOutcome | void),
 *   getToken: () => Promise<string>,
 *   onStatus?: (status: SyncStatus) => void,
 *   onReady?: () => void,
 *   localFirst?: boolean,
 *   onLocalReady?: () => void,
 *   onSyncStart?: (bytes: number) => void,
 *   onProgress?: (progress: number) => void,
 *   onCommentChanged?: (info: { comment_id: string, op: string, thread?: any }) => void,
 *   onSuggestionChanged?: (info: { suggestion_id: string, op: string }) => void,
 *   onPresence?: (msg: { user_id?: string, cursor?: { start_id: string, end_id: string }, pointer?: { x: number, y: number }, visible?: boolean }) => void,
 *   onDocDeleted?: (docId: string) => void,
 *   onLimit?: (info: { kind: string, level: 'warning' | 'exceeded', limit: number, used: number }) => void,
 *   onRejections?: (gids: string[]) => void,
 *   onSyncState?: (state: any) => void,
 *   format?: 'v2' | 'v3',
 *   replicaId?: number,
 *   persist?: boolean,
 *   snapshot?: () => Uint8Array | null,
 *   restoreSnapshot?: (bytes: Uint8Array) => boolean,
 *   skipOp?: (payload: Uint8Array) => ApplyOutcome | void,
 * }} SyncClientOptions
 *
 * `localFirst` lets a host with a cached doc become usable without waiting for
 * the server: after the local replay (doc cache or restored snapshot) the client
 * calls `onLocalReady` (once per client) and then connects as usual. `onReady`
 * still fires when the socket's initial sync completes; edits made in between
 * go through the outbox and are replayed at `sync_done`, the same path as
 * editing while disconnected.
 *
 * Snapshots are probed only when the local cache is empty (a cold load): a
 * warm cache is replayed directly and the socket streams the tail, so a load
 * that has local content never pays the snapshot REST round trip.
 *
 * @typedef {{
 *   send: (payload: Uint8Array) => void,
 *   reject: (gid: string) => void,
 *   sendPresence: (payload: { cursor?: { start_id: string, end_id: string }, pointer?: { x: number, y: number }, visible?: boolean }) => void,
 *   sendDelete: () => void,
 *   destroy: () => void,
 *   flushPending: () => void,
 *   isReady: () => boolean,
 *   pendingCount: () => Promise<number>,
 *   saveSnapshot: () => Promise<import('./v3/snapshots.js').SnapshotMeta | null>,
 *   snapshotUsed: () => import('./v3/snapshots.js').SnapshotMeta | null,
 * }} SyncClient
 */

// Subprotocol marker the server (jwtauth.WSProtocol) negotiates; the JWT rides
// as the second offered subprotocol since browsers can't set WS headers.
const WS_PROTOCOL = 'rogue.jwt'

/**
 * @param {SyncClientOptions} options
 * @returns {SyncClient}
 */
export function createSyncClient({ wsUrl, docId, mergeOp, getToken, onStatus, onReady, localFirst = false, onLocalReady, onSyncStart, onProgress, onCommentChanged, onSuggestionChanged, onPresence, onDocDeleted, onRejections, onLimit, onSyncState, format = 'v2', replicaId, persist = true, snapshot, restoreSnapshot, skipOp }) {
  const isV3 = format === 'v3'
  if (isV3 && !Number.isInteger(replicaId)) throw new Error('v3 sync-client requires replicaId')
  /** @param {Uint8Array} payload @returns {string | null} */
  const groupIdOf = (payload) => {
    if (!isV3) return extractGroupId(payload)
    const p = groupPartsV3(payload)
    return p ? `${p.replica}:${p.seq}` : null
  }
  /** @param {Uint8Array} payload @returns {{ replica: number, seq: number } | null} */
  const groupPartsOf = (payload) => (isV3 ? groupPartsV3(payload) : groupParts(payload))

  // Own ops whose durable writes (doc cache and outbox) have not both landed.
  // `stashed` tracks whether a pagehide flush actually wrote a journal entry,
  // so the steady-state path (no unload) never touches localStorage.
  /** @type {Map<string, { payload: Uint8Array, stashed: boolean }>} */
  const pendingOwn = new Map()
  const walPrefix = walKeyPrefix(docId)

  /** @param {string} id @param {Uint8Array} payload @returns {boolean} whether the entry was stored */
  function stashPendingOp(id, payload) {
    try {
      globalThis.localStorage?.setItem(walPrefix + id, bytesToBase64(payload))
      return true
    } catch (err) {
      // Quota or storage disabled: the async write remains the primary path,
      // and the same-turn window stays open for this op. Surface it so the
      // fallback is observable instead of a silent loss.
      console.warn('[sync-client] own-op journal flush failed:', err)
      return false
    }
  }

  /** @param {string} id */
  function dropStashedOp(id) {
    try {
      globalThis.localStorage?.removeItem(walPrefix + id)
    } catch {
      /* nothing to drop */
    }
  }

  function clearStashedOps() {
    try {
      const ls = globalThis.localStorage
      if (!ls) return
      /** @type {string[]} */
      const keys = []
      for (let i = 0; i < ls.length; i++) {
        const k = ls.key(i)
        if (k && k.startsWith(walPrefix)) keys.push(k)
      }
      for (const k of keys) ls.removeItem(k)
    } catch {
      /* storage unavailable */
    }
  }

  /**
   * Persist every own op whose durable writes are still in flight (or failed).
   * Synchronous, so it is safe from a `pagehide` / `visibilitychange` handler;
   * the next load drains the journal into the cache + outbox.
   */
  function flushPending() {
    if (!persist || pendingOwn.size === 0) return
    for (const [id, entry] of pendingOwn) {
      if (stashPendingOp(id, entry.payload)) entry.stashed = true
    }
  }

  const pagehideListener = () => flushPending()
  const visibilityListener = () => {
    const d = /** @type {any} */ (globalThis.document)
    if (d && d.visibilityState === 'hidden') flushPending()
  }
  if (persist && typeof globalThis.addEventListener === 'function' && typeof globalThis.document !== 'undefined') {
    globalThis.addEventListener('pagehide', pagehideListener)
    globalThis.document.addEventListener('visibilitychange', visibilityListener)
  }

  /**
   * Drain the synchronous journal into the durable stores before bootstrap
   * reads them: the page unloaded with these ops in flight, so the journal is
   * their only copy. Idempotent with whatever async writes did land.
   *
   * Note: two tabs on one doc share `rogue.replicaId.<docId>` (see
   * plan-replica-ids), so a sibling tab's in-flight entry may be picked up and
   * enqueued by whoever loads first. That is deliberately not filtered: the
   * inner op is idempotent and recovering stranded content beats waiting; a
   * duplicate send is absorbed by the server's per-op idempotency, and the
   * shared-replica cross-tab hazard predates this journal.
   */
  async function recoverPendingOwn() {
    if (!persist) return
    /** @type {string[]} */
    let keys = []
    try {
      const ls = globalThis.localStorage
      if (!ls) return
      for (let i = 0; i < ls.length; i++) {
        const k = ls.key(i)
        if (k && k.startsWith(walPrefix)) keys.push(k)
      }
    } catch {
      return
    }
    for (const key of keys) {
      /** @type {string | null} */
      let raw = null
      try {
        raw = globalThis.localStorage.getItem(key)
      } catch {
        return
      }
      if (!raw) continue
      const payload = base64ToBytes(raw)
      const parts = payload ? groupPartsOf(payload) : null
      const id = key.slice(walPrefix.length)
      // Accept a matching id from any replica: a stale entry (cache cleared,
      // replica reallocated) is still the author's content and recovers as an
      // own op; the server validates and dedupes by the inner event id.
      if (!payload || !parts || `${parts.replica}:${parts.seq}` !== id) {
        // Unreadable or foreign entry: drop it so it cannot wedge every load.
        try {
          globalThis.localStorage.removeItem(key)
        } catch {
          /* ignore */
        }
        continue
      }
      try {
        if (isV3) await cacheOp(docId, payload, { own: true, format })
        else await cacheOp(docId, payload, { own: true })
        await enqueue(docId, id, payload)
        noteCached(parts.replica, parts.seq)
        try {
          globalThis.localStorage.removeItem(key)
        } catch {
          /* ignore */
        }
      } catch (err) {
        console.error('[sync-client] own-op recovery failed:', err)
        // Keep the journal entry: the next load tries again.
        return
      }
    }
  }

  /** @type {WebSocket | null} */
  let ws = null
  let retryDelay = 1000
  let destroyed = false
  let ready = false // received the sync_done marker on this connection?

  // Load-progress tracking: `onSyncStart` advertises the total op bytes (cache
  // replay or WS sync_start), and we report completed/total as ops merge. Byte-
  // based, so it needs no per-op decode — the frame length is the unit.
  let totalBytes = 0
  let completedBytes = 0
  let lastProgressAt = 0
  /** @param {boolean} force */
  function reportProgress(force) {
    if (!onProgress || totalBytes === 0) return
    const now = Date.now()
    if (!force && now - lastProgressAt < 100) return
    lastProgressAt = now
    onProgress(Math.min(1, completedBytes / totalBytes))
  }

  /** @type {ReturnType<typeof setTimeout> | null} */
  let reconnectTimer = null

  // Serialize enqueue→send so a fast ack can't race ahead of the IndexedDB
  // write. Without this, a "drop on ack" might run before the corresponding
  // "enqueue" completed, leaving a stale entry that's resent forever (CRDT
  // idempotency rescues correctness but wastes bytes on every reconnect).
  let opChain = Promise.resolve()

  // Per-replica `since`: the highest seq this client has *cached* for that
  // replica. `(replica, seq)` is a Lamport clock, so seqs have gaps by design —
  // a contiguous floor can never advance past the first one, and `since` would
  // then re-stream the replica on every connect (which is what 0.4.x did).
  // A count, not a floor, is how a hole is detected (see the plan doc); the max
  // is only "don't ask for what I already have".
  //
  // It is derived from the cached rows (`maxSeqPerReplica`) and advanced here
  // after a row is written, so it can never claim an op that is not on disk.
  /** @type {Record<string, number>} */
  const maxSeen = {}

  // v3 outer envelope state.
  /** @type {Record<string, number>} highest cached envelope seq per replica */
  const envSeen = {}
  // v3 rejection skip list, keyed by the outer envelope address the server
  // owns ("replica:envSeq"): server `v3_rejections` verdicts matching this
  // validator version plus our own local verdicts. A payload whose envelope is
  // in this set is skip-folded (ghost event) instead of applied.
  /** @type {Set<string>} */
  const skipAddrs = new Set()
  /** Verdicts this device holds that the server may not have recorded yet. */
  /** @type {Set<string>} */
  const localRejectAddrs = new Set()
  /** inner unit group id -> envelope address it arrived in / was sent as. */
  /** @type {Map<string, string>} */
  const innerToAddr = new Map()

  /** @param {string} addr */
  const envRejectKey = (addr) => `env:${addr}`

  /** Remember a rejection locally (the doc-cache rejected store is keyed by
   *  version, so a validator fix reconsiders) and skip the envelope. */
  function rememberRejection(/** @type {string} */ addr) {
    if (!addr) return
    skipAddrs.add(addr)
    localRejectAddrs.add(addr)
    addRejectedGid(docId, envRejectKey(addr)).catch((err) =>
      console.error('[sync-client] rejection not remembered:', err),
    )
  }

  /** Report one rejected envelope address to the server, as `reject_op` with
   *  the address in `gid` (the v3 wire contract). Advisory and idempotent. */
  function sendRejectOp(/** @type {string} */ addr) {
    if (!addr || !ws || ws.readyState !== 1) return
    const payload = new TextEncoder().encode(
      JSON.stringify({ type: 'reject_op', gid: String(addr), version: REJECT_VERSION }),
    )
    ws.send(/** @type {BufferSource} */ (frameVariable(DISC_JSON_ENVELOPE, payload)))
  }

  /** Seed the skip list from this device's durable verdicts (env-keyed). */
  async function loadLocalRejections() {
    if (!isV3) return
    try {
      const keys = await rejectedGids(docId)
      for (const k of keys) {
        if (typeof k === 'string' && k.startsWith('env:')) {
          const addr = k.slice(4)
          skipAddrs.add(addr)
          localRejectAddrs.add(addr)
        }
      }
    } catch {
      /* storage unavailable: an optimisation only */
    }
  }

  /** @type {number | null} next outer seq for our own replica (null until sync_state) */
  let ownNextEnv = null
  /** Last durable outer seq for our own replica, from sync_state (0 until then). */
  let ownFloorEnv = 0
  /** Count of queued v3 ops not yet assigned an envelope seq. While any exist,
   *  a new op must queue behind them (envelope order has to match the inner
   *  canonical order or receivers reject the stream as OutOfOrder). */
  let pendingUnsequenced = 0
  /** Has the outbox been reconciled against sync_state in this session? Until
   *  the first replay completes, the in-memory counters know nothing about the
   *  rows a previous session left queued, so no send may take a seq yet. */
  let outboxChecked = false
  let sawSyncState = false
  /** @type {Map<string, string>} envelope address "rep:envSeq" -> inner group id */
  const addrToInner = new Map()

  // Snapshot horizon: contiguous durable outer-envelope floors per replica
  // (only envelopes whose op is actually in this engine's state). A snapshot's
  // `floors` tells a restoring client which tail the snapshot covers; it is
  // built from this map, never from `envSeen` maxima (which may skip a hole).
  /** @type {Record<string, number>} */
  const envFloor = {}
  /** @type {Map<string, Set<number>>} */
  const envAhead = new Map()
  /** @type {import('./v3/snapshots.js').SnapshotMeta | null} */
  let snapshotUsed = null
  /** @type {any} */
  let lastSyncState = null

  /** @param {string} rep */
  function advanceEnvFloor(rep) {
    const ahead = envAhead.get(rep)
    let f = envFloor[rep] ?? 0
    while (ahead && ahead.has(f + 1)) {
      ahead.delete(f + 1)
      f++
    }
    if (f !== (envFloor[rep] ?? 0)) envFloor[rep] = f
  }

  /** @param {number} rep @param {number} seq */
  function noteDurableEnv(rep, seq) {
    if (!Number.isInteger(rep) || !Number.isInteger(seq) || rep <= 0 || seq <= 0) return
    const key = String(rep)
    if (seq <= (envFloor[key] ?? 0)) return
    let ahead = envAhead.get(key)
    if (!ahead) {
      ahead = new Set()
      envAhead.set(key, ahead)
    }
    ahead.add(seq)
    advanceEnvFloor(key)
  }

  /** @returns {Record<string, number>} */
  function snapshotFloors() {
    /** @type {Record<string, number>} */
    const out = {}
    for (const [rep, seq] of Object.entries(envFloor)) {
      if (Number.isInteger(seq) && seq > 0) out[rep] = seq
    }
    return out
  }

  /** @param {unknown} raw @returns {Record<string, number> | null} */
  function parseFloors(raw) {
    let obj = raw
    if (typeof raw === 'string') {
      try {
        obj = JSON.parse(raw)
      } catch {
        return null
      }
    }
    if (!obj || typeof obj !== 'object' || Array.isArray(obj)) return null
    /** @type {Record<string, number>} */
    const out = {}
    for (const [k, v] of Object.entries(/** @type {Record<string, unknown>} */ (obj))) {
      if (!/^[1-9][0-9]{0,4}$/.test(k) || !Number.isInteger(v) || /** @type {number} */ (v) < 0) return null
      out[k] = /** @type {number} */ (v)
    }
    return out
  }

  /** @param {Record<string, number>} floors */
  function seedFloors(floors) {
    for (const k of Object.keys(envFloor)) delete envFloor[k]
    envAhead.clear()
    for (const [k, v] of Object.entries(floors)) envFloor[k] = v
  }

  /**
   * Record that an op is now cached, so `since` need not ask for it again.
   * Monotonic; never persisted — it is re-derived from the rows on load.
   * @param {number} replica
   * @param {number} seq
   */
  function noteCached(replica, seq) {
    if (seq > (maxSeen[replica] ?? -1)) maxSeen[replica] = seq
  }

  /** @type {Set<string>} */
  /** localStorage key for the repair state: which replicas need a full replay,
   *  and how many replays each has already had. `since` itself is
   *  deliberately not persisted (see checkpoint.js), but a *gap* is different: it
   *  says "my history here is incomplete", which stays true across reloads until
   *  a replay fills it. Without this a hole is only noticed in the session that
   *  hits it — the failed op is never cached, so a reload can't rediscover it
   *  from the cache alone. */
  const repairKey = `rogue.gaps.${docId}`

  // A gap whose parent is genuinely absent from the server cannot be repaired by
  // asking again, so a replica gets at most this many full replays. Past that it
  // is marked unrepairable and left alone: re-downloading its whole history on
  // every connect would be a permanent bandwidth loop that never succeeds.
  const MAX_REPAIR_REPLAYS = 2

  /** @returns {{ gone: string[], attempts: Record<string, number>, countMisses: Record<string, number> }} */
  function loadRepairState() {
    try {
      const raw = globalThis.localStorage?.getItem(repairKey)
      if (!raw) return { gone: [], attempts: {}, countMisses: {} }
      const parsed = JSON.parse(raw)
      // Older/partial shapes degrade to "nothing known".
      return {
        gone: Array.isArray(parsed?.gone) ? parsed.gone.map(String) : [],
        attempts: parsed?.attempts && typeof parsed.attempts === 'object' ? parsed.attempts : {},
        countMisses:
          parsed?.countMisses && typeof parsed.countMisses === 'object' ? parsed.countMisses : {},
      }
    } catch {
      return { gone: [], attempts: {}, countMisses: {} }
    }
  }

  const initialRepair = loadRepairState()
  /** @type {Set<string>} replicas that need a full replay on the next connect */
  const incomplete = new Set(initialRepair.gone)
  /** @type {Map<string, number>} replica -> full replays attempted */
  const repairAttempts = new Map(
    Object.entries(initialRepair.attempts).map(([replica, n]) => [replica, Number(n)]),
  )

  function saveRepairState() {
    try {
      if (incomplete.size === 0 && repairAttempts.size === 0 && Object.keys(countMisses).length === 0) {
        globalThis.localStorage?.removeItem(repairKey)
        return
      }
      globalThis.localStorage?.setItem(
        repairKey,
        JSON.stringify({
          gone: [...incomplete],
          attempts: Object.fromEntries(repairAttempts),
          countMisses,
        }),
      )
    } catch {
      /* storage unavailable (private mode, server-side replica): in-memory only */
    }
  }

  // Serialises cache writes so the count check below can wait for them: a row
  // still in flight would look like a missing op and cost a full replay.
  /** @type {Promise<void>} */
  let cacheTail = Promise.resolve()
  // Whether any op was seen at all this session (cached rows, streamed or our
  // own). An empty doc at sync_done is only "synced while empty" when none was:
  // a failed cache write must not turn a real doc into a known-empty one.
  let sawOp = false

  // What the server says it holds, per replica, from this connection's
  // `sync_counts`. Compared with the cache at `sync_done`.
  /** @type {Record<string, {n: number, max: number}> | null} */
  let serverCounts = null

  // Replicas whose counts disagreed and did not heal after a replay. Kept apart
  // from `repairAttempts` because that budget is cleared whenever a connection
  // replays cleanly, which is exactly the case a persistent mismatch survives.
  /** @type {Record<string, number>} */
  const countMisses = { ...initialRepair.countMisses }

  // Did anything fail to merge on this connection? If not, a full replay of the
  // omitted replicas has healed them.
  let failedThisSync = false
  // Did the engine *reject* an op on this connection (deterministic validator
  // refusal, not a park)? A rejected op is cached and applied in neither the
  // document nor the durable envelope floor, so the snapshot horizon must not
  // bridge past it: a snapshot floor that claims an envelope the body does not
  // contain would hide that op from every R3S2 client for good (the same
  // "fixed validator reconsiders rejected ops" guarantee REJECT_VERSION keeps).
  let rejectedThisSync = false

  // Replicas this connection is replaying in full (omitted from `since`).
  /** @type {Set<string>} */
  let replaying = new Set()

  /**
   * Stop re-requesting a hole that two full replays could not fill.
   *
   * The repair loop is driven by `incomplete` (it is what omits a replica from
   * `since`), so dropping it here is the whole mechanism. Deliberately does NOT
   * advance `since`: `since` is derived from the rows, and moving it past an op
   * this client does not have would tell the server to skip content it still
   * holds. A genuine leaf gap is found by the per-replica count instead.
   * @param {string} replica
   */
  function giveUpOn(replica) {
    if (incomplete.delete(replica)) saveRepairState()
  }

  /**
   * Note that an op's replica has a hole this client can't fill locally.
   *
   * The repair (omitting the replica from `since`) takes effect on the **next**
   * connect: a live socket is not dropped just because one op failed, since a
   * forced reconnect here could flap. So a failure mid-session leaves that op
   * unapplied — readable document, one missing change — until the next natural
   * reconnect (network blip, token refresh, reload).
   * @param {Uint8Array} payload
   */
  function noteGap(payload) {
    const parts = groupPartsOf(payload)
    if (!parts) return
    const replica = String(parts.replica)
    failedThisSync = true
    const attempts = repairAttempts.get(replica) ?? 0
    if (attempts >= MAX_REPAIR_REPLAYS) {
      // Known-unrepairable: its parent is not on the server. Leave it alone —
      // re-queuing it would restart the replay loop.
      giveUpOn(replica)
      return
    }
    if (replaying.has(replica)) {
      const next = attempts + 1
      repairAttempts.set(replica, next)
      if (next >= MAX_REPAIR_REPLAYS) {
        // The full replay we just asked for did not produce the parent. Stop
        // omitting the replica; surface it once and let the host offer a repair.
        incomplete.delete(replica)
        saveRepairState()
        console.error('[sync-client] gap unresolved after full replay:', { docId, replica })
        giveUpOn(replica)
        return
      }
      saveRepairState()
    }
    incomplete.add(replica)
    saveRepairState()
  }

  /**
   * Compare the server's per-replica counts with the cache. A server count above
   * the local one is an op that never arrived — the one failure `since` cannot
   * express, because a per-replica maximum cannot see a hole below it.
   *
   * On a mismatch the replica is omitted from `since` on the next connect, which
   * replays it in full; merges are idempotent, so that is over-fetch, not risk.
   * `countMisses` bounds that: a mismatch that survives a replay is not something
   * more fetching can fix (a failing cache write, a server hole), so it stops
   * after MAX_REPAIR_REPLAYS and says so instead of re-streaming for ever.
   */
  async function verifyCounts() {
    const expected = serverCounts
    if (isV3 || !expected || !persist) return
    try {
      await cacheTail
    } catch {
      /* the write site logged it */
    }
    let local
    try {
      local = await countPerReplica(docId)
    } catch (err) {
      console.error('[sync-client] count read failed:', err)
      return
    }
    let changed = false
    for (const [replica, s] of Object.entries(expected)) {
      const have = local[replica] ?? 0
      const haveMax = maxSeen[replica] ?? -1
      if (s.n <= have && s.max <= haveMax) {
        if (replica in countMisses) {
          delete countMisses[replica]
          changed = true
        }
        continue
      }
      const misses = countMisses[replica] ?? 0
      // Already given up: say nothing and do nothing. Re-reporting every connect
      // would grow the counter and the log for ever without changing anything.
      if (misses > MAX_REPAIR_REPLAYS) continue
      countMisses[replica] = misses + 1
      changed = true
      if (misses + 1 > MAX_REPAIR_REPLAYS) {
        console.error('[sync-client] ops missing and not repairable by replay', {
          docId,
          replica,
          server: s,
          cached: have,
        })
        continue
      }
      if (!incomplete.has(replica)) {
        incomplete.add(replica)
        console.warn('[sync-client] missing ops — replaying this replica next connect', {
          docId,
          replica,
          server: s,
          cached: have,
        })
      }
    }
    if (changed) saveRepairState()
  }

  /** Merge an op, account for its bytes in the load meter, and (optionally)
   *  append it to the doc cache.
   *  @param {Uint8Array} payload
   *  @param {boolean} cache
   *  @param {{ envReplica?: number, envSeq?: number, wireBytes?: number }} [env] */
  function mergeAndAccount(payload, cache, env, useSkip = false) {
    sawOp = true
    // Merge first. A *parked* op (dependency missing) is not applied — and the
    // engine parks rather than throwing, so the outcome, not just an exception,
    // decides whether we may claim it. Either way the replica is recorded: a
    // later op from it might merge fine and raise the floor past this hole, so
    // the gap has to be requested explicitly.
    /** @type {ApplyOutcome} */
    let outcome
    try {
      // A known-rejected v3 envelope folds as a ghost (`skipOp`), not applied
      // and not validated; it counts as applied for the cache and the floor.
      outcome =
        (useSkip && typeof skipOp === 'function' ? skipOp(payload) : mergeOp(payload)) ?? 'applied'
      if (outcome === 'rejected') rejectedThisSync = true
      // Only a *parked* op is a hole: 'deferred' merely means an IME owns the DOM
      // and it will be applied on composition end — flagging it as a gap would
      // burn the repair budget and log a false "unresolved".
      if (outcome === 'parked') noteGap(payload)
    } catch (err) {
      noteGap(payload)
      throw err
    }
    completedBytes += env?.wireBytes ?? payload.byteLength
    reportProgress(false)
    if (persist && cache) {
      // Note it only once the row exists, so `since` can never claim an op this
      // client cannot replay. Outcome does not matter: a parked or rejected op
      // is still ours, and asking for it again would be pure waste.
      cacheTail = cacheTail
        .then(() =>
          isV3
            ? cacheOp(docId, payload, {
                format,
                envReplica: env && Number.isInteger(env.envReplica) ? env.envReplica : undefined,
                envSeq: env && Number.isInteger(env.envSeq) ? env.envSeq : undefined,
              })
            : cacheOp(docId, payload),
        )
        .then(() => {
          const id = groupPartsOf(payload)
          if (id) noteCached(id.replica, id.seq)
          if (isV3 && env && typeof env.envReplica === 'number' && typeof env.envSeq === 'number') {
            const rep = String(env.envReplica)
            if (env.envSeq > (envSeen[rep] ?? 0)) envSeen[rep] = env.envSeq
          }
        })
        .catch((err) => console.error('[sync-client] cache write failed:', err))
    }
    if (isV3 && env && outcome === 'applied') {
      if (typeof env.envReplica === 'number' && typeof env.envSeq === 'number') {
        noteDurableEnv(env.envReplica, env.envSeq)
      }
    }
    return outcome
  }

  /** Merge an op and append it to the doc cache (remote/WS path).
   *  @param {Uint8Array} payload
   *  @param {{ envReplica?: number, envSeq?: number, wireBytes?: number }} [env] */
  function mergeOpTracked(payload, env, useSkip = false) {
    return mergeAndAccount(payload, true, env, useSkip)
  }

  /** @param {SyncStatus} s */
  function setStatus(s) {
    onStatus?.(s)
  }

  /** Send an op payload over the WS as a framed binary message (v2 payload or
   *  v3 envelope around the inner payload).
   *
   *  For v3 the caller owns the outer envelope seq: a new local op takes the
   *  next one from `ownNextEnv` and persists it with the outbox row before the
   *  send, and a retry passes the row's stored seq back in — so a resend is
   *  byte-identical and the server re-acks it instead of storing a second
   *  envelope. Without `envSeq`, a new seq is minted here (v2 has none).
   *  @param {Uint8Array} payload
   *  @param {number} [envSeqArg] */
  function sendOpFrame(payload, envSeqArg) {
    if (!isV3) {
      ws?.send(/** @type {BufferSource} */ (frameVariable(DISC_MULTI_OP, payload)))
      return
    }
    if (!ws || ws.readyState !== 1) return
    let envSeq = envSeqArg
    if (envSeq === undefined) {
      if (ownNextEnv === null) {
        console.error('[sync-client] v3 send requires sync_state; op remains queued until next bootstrap')
        return
      }
      envSeq = ownNextEnv++
    }
    const innerId = groupIdOf(payload)
    if (innerId) {
      const addr = `${replicaId}:${envSeq}`
      addrToInner.set(addr, innerId)
      innerToAddr.set(innerId, addr)
    }
    const envelope = encodeEnvelope({ replica: /** @type {number} */ (replicaId), envSeq, body: payload })
    ws.send(/** @type {BufferSource} */ (frameVariable(DISC_OPAQUE_ENVELOPE, envelope)))
  }

  /**
   * Replay all unacked pending ops:
   *   1. Apply each locally first, so the user sees their unsent work
   *      immediately after reload (don't wait for the server to bounce it
   *      back). Idempotent via the CRDT's op_index.
   *   2. Send to the server, which persists, acks, and broadcasts.
   *
   * Must run *after* the bootstrap sync arrives — pending ops can have
   * `parent` ids that only exist in the sync history; applying before sync
   * would throw `UnknownParent`.
   */
  function replayPending() {
    // Serialised with send(): both own the transport cursor (ownNextEnv,
    // pendingUnsequenced), and an edit made while the outbox replays must
    // queue *behind* the replay, not race it for a seq. The caller awaits the
    // returned promise (sync_done holds readiness until the queue is flushed).
    const run = opChain
      .then(() => replayOutbox())
      .catch((err) => console.error('[sync-client] replay failed:', err))
    opChain = run.then(() => {})
    return run
  }

  async function replayOutbox() {
    try {
      const items = await pendingFor(docId)
      if (isV3) {
        // Flush in envelope order: rows that already own a seq by seq, then
        // the never-sent ones in inner canonical order (rank, replica, seq) —
        // not `ts`, so two ops queued in the same millisecond still keep the
        // canonical order receivers enforce. They take the next seqs.
        /** @param {{ payload: Uint8Array }} it */
        const innerKey = (it) => readUnitHeader(it.payload)
        items.sort((a, b) => {
          const as = typeof a.envSeq === 'number' ? a.envSeq : Infinity
          const bs = typeof b.envSeq === 'number' ? b.envSeq : Infinity
          if (as !== bs) return as - bs
          const ah = innerKey(a)
          const bh = innerKey(b)
          if (!ah || !bh) return a.ts - b.ts
          return ah.rank - bh.rank || ah.replica - bh.replica || ah.startSeq - bh.startSeq
        })
      }
      let remainingUnsequenced = 0
      for (const it of items) {
        try {
          if (isV3) mergeAndAccount(it.payload, false)
          else mergeOpTracked(it.payload)
        } catch (err) {
          console.error('[sync-client] local replay apply failed:', err)
        }
        if (!isV3) {
          sendOpFrame(it.payload)
          continue
        }
        // v3: the outbox row owns its outer envelope seq.
        const stored = typeof it.envSeq === 'number' ? it.envSeq : null
        if (stored !== null && stored <= ownFloorEnv) {
          // The server already has this envelope (its ack was lost, or this
          // tab closed after sending): drop the outbox row and confirm the
          // cache copy rather than sending it again.
          await ackMany(docId, [it.id]).catch((err) =>
            console.error('[sync-client] outbox drop failed:', err),
          )
          const p = parseAddress(it.id)
          if (p) markAcked(docId, [{ replica: p.replica, seq: p.seq }]).catch((err) =>
            console.error('[sync-client] ack mark failed:', err),
          )
          continue
        }
        if (ownNextEnv === null) {
          // no sync_state yet; the row stays queued (and keeps newer sends
          // queueing behind it until it has a seq)
          if (stored === null) remainingUnsequenced++
          continue
        }
        // The server's next is the only free seq: keep the stored one when it
        // still lines up (byte-identical retry), re-anchor otherwise (the
        // server never saw the old number, so nothing is skipped).
        const envSeq = stored === ownNextEnv ? stored : ownNextEnv
        if (envSeq !== stored) {
          await setEnvSeq(docId, it.id, envSeq).catch((err) =>
            console.error('[sync-client] outbox env_seq write failed:', err),
          )
        }
        ownNextEnv = envSeq + 1
        sendOpFrame(it.payload, envSeq)
      }
      // Rows we could not sequence yet (no sync_state) still block newer sends;
      // everything else was assigned or dropped. Either way the outbox has now
      // been seen, so new sends may take seqs again (when nothing is blocking).
      if (isV3) {
        pendingUnsequenced = ownNextEnv === null ? remainingUnsequenced : 0
        outboxChecked = true
      }
    } catch (err) {
      console.error('[sync-client] replay failed:', err)
    }
  }

  /**
   * Dispatch one incoming WS binary frame by its discriminator.
   * @param {ArrayBuffer} buf
   */
  function handleBinaryFrame(buf) {
    if (buf.byteLength < 2) return
    const view = new DataView(buf)
    const disc = view.getUint16(0, true)
    switch (disc) {
      case DISC_MULTI_OP: {
        if (isV3) {
          console.error('[sync-client] v3 doc received a v2 multi_op_v0 frame')
          return
        }
        if (buf.byteLength < FRAME_HEADER_BYTES) return
        const len = view.getUint32(2, true)
        if (buf.byteLength < FRAME_HEADER_BYTES + len) return
        const payload = new Uint8Array(buf, FRAME_HEADER_BYTES, len)
        try {
          mergeOpTracked(payload)
        } catch (err) {
          // A bad/out-of-order op: skip it — the cache row was not written, so
          // it's re-fetched on the next sync.
          console.error('[sync-client] merge failed:', err)
        }
        return
      }
      case DISC_OPAQUE_ENVELOPE: {
        if (!isV3) {
          console.error('[sync-client] v2 doc received an opaque_envelope_v0 frame')
          return
        }
        if (buf.byteLength < FRAME_HEADER_BYTES) return
        const len = view.getUint32(2, true)
        if (buf.byteLength < FRAME_HEADER_BYTES + len) return
        const payload = new Uint8Array(buf, FRAME_HEADER_BYTES, len)
        try {
          const env = decodeEnvelope(payload)
          if (!env) {
            console.error('[sync-client] bad v3 envelope')
            return
          }
          const rep = String(env.replica)
          const addr = `${env.replica}:${env.envSeq}`
          const innerId = groupIdOf(env.body)
          if (innerId) innerToAddr.set(innerId, addr)
          if (env.envSeq > (envSeen[rep] ?? 0)) envSeen[rep] = env.envSeq
          const outcome = mergeOpTracked(
            env.body,
            {
              envReplica: env.replica,
              envSeq: env.envSeq,
              wireBytes: payload.byteLength,
            },
            skipAddrs.has(addr),
          )
          if (outcome === 'applied') noteDurableEnv(env.replica, env.envSeq)
        } catch (err) {
          // A bad/out-of-order op: skip it — the cache row was not written, so
          // it's re-fetched on the next sync.
          console.error('[sync-client] merge failed:', err)
        }
        return
      }
      case DISC_ACK: {
        if (buf.byteLength < FRAME_HEADER_BYTES) return
        const len = view.getUint32(2, true)
        const body = new Uint8Array(buf, FRAME_HEADER_BYTES, len)
        try {
          const ack = ackV0.decode(body)
          if (isV3) {
            const innerIds = []
            const marks = []
            for (const g of ack.group_ids) {
              const addr = `${g.replica_id}:${g.sequence}`
              const inner = addrToInner.get(addr)
              if (!inner) continue
              addrToInner.delete(addr)
              if (g.replica_id === replicaId) noteDurableEnv(g.replica_id, g.sequence)
              innerIds.push(inner)
              const p = parseAddress(inner)
              if (p) marks.push({ replica: p.replica, seq: p.seq })
            }
            if (innerIds.length > 0) {
              ackMany(docId, innerIds).catch((err) => console.error('[sync-client] ack drop failed:', err))
              markAcked(docId, marks).catch((err) => console.error('[sync-client] ack mark failed:', err))
            }
            return
          }
          const ids = ack.group_ids.map((id) => `${id.replica_id}:${id.sequence}`)
          // Nothing to advance: a cached row moved `since` when it was written.
          if (ids.length > 0) {
            // Two records of the same fact: the queue (oplog) drops it, and the
            // cache row marks it confirmed so a reload can tell pending from
            // settled. See plan-sync-model.md.
            ackMany(docId, ids).catch((err) =>
              console.error('[sync-client] ack drop failed:', err),
            )
            markAcked(
              docId,
              ack.group_ids.map((g) => ({ replica: g.replica_id, seq: g.sequence })),
            ).catch((err) => console.error('[sync-client] ack mark failed:', err))
          }
        } catch (err) {
          console.error('[sync-client] bad ack frame:', err)
        }
        return
      }
      case DISC_JSON_ENVELOPE: {
        if (buf.byteLength < FRAME_HEADER_BYTES) return
        const len = view.getUint32(2, true)
        const body = new Uint8Array(buf, FRAME_HEADER_BYTES, len)
        let msg
        try {
          msg = JSON.parse(new TextDecoder().decode(body))
        } catch {
          return
        }
        if (msg?.type === 'sync_state') {
          if (isV3) {
            if (msg.format !== 'v3' || msg.addressing !== 'batch') {
              console.error('[sync-client] unsupported sync_state', msg.format, msg.addressing)
              return
            }
            sawSyncState = true
            lastSyncState = msg
            const own = msg.replicas?.[String(replicaId)]
            const next = own && typeof own.next === 'number' && own.next > 0 ? own.next : 1
            ownNextEnv = next
            ownFloorEnv = own && typeof own.floor === 'number' && own.floor > 0 ? own.floor : 0
            onSyncState?.(msg)
          }
          return
        }
        if (msg?.type === 'sync_start') {
          totalBytes = typeof msg.bytes === 'number' ? msg.bytes : 0
          completedBytes = 0
          onSyncStart?.(totalBytes)
          return
        }
        if (msg?.type === 'sync_counts') {
          // What the server holds per replica. Checked after this connection has
          // streamed and replayed, so it can only disagree for a real reason.
          /** @type {Record<string, {n: number, max: number}>} */
          const counts = {}
          for (const [replica, v] of Object.entries(msg.counts ?? {})) {
            const c = /** @type {{n?: unknown, max?: unknown}} */ (v)
            if (typeof c?.n === 'number' && typeof c?.max === 'number') {
              counts[replica] = { n: c.n, max: c.max }
            }
          }
          serverCounts = counts
          return
        }
        if (msg?.type === 'sync_rejections') {
          // Verdicts recorded by the server, delivered before the op stream.
          // Only the ones naming this engine's validator apply: a verdict is a
          // claim about the engine that made it, so a fixed one reconsiders.
          const gids = []
          for (const [gid, versions] of Object.entries(msg.rejected ?? {})) {
            if (Array.isArray(versions) && versions.includes(REJECT_VERSION)) gids.push(gid)
          }
          if (gids.length > 0) onRejections?.(gids)
          return
        }
        if (msg?.type === 'v3_rejections') {
          // v3: verdicts keyed by the outer envelope address, before the stream.
          if (!isV3) return
          const known = new Set()
          for (const [addr, versions] of Object.entries(msg.rejected ?? {})) {
            if (!Array.isArray(versions) || !versions.includes(REJECT_VERSION)) continue
            known.add(addr)
            if (!skipAddrs.has(addr)) {
              skipAddrs.add(addr)
              addRejectedGid(docId, envRejectKey(addr)).catch((err) =>
                console.error('[sync-client] verdict not remembered:', err),
              )
            }
          }
          // Verdicts this device holds that the server has not recorded (made
          // offline, and never re-validated once skipped): report them once.
          for (const addr of localRejectAddrs) {
            if (!known.has(addr)) sendRejectOp(addr)
          }
          return
        }
        if (msg?.type === 'sync_done') {
          if (isV3 && !sawSyncState) {
            console.error('[sync-client] v3 sync_done arrived without sync_state; refusing to become ready')
            return
          }
          if (!ready) {
            // A replay that merged everything has healed whatever was missing.
            if (!failedThisSync && incomplete.size > 0) {
              incomplete.clear()
              repairAttempts.clear()
              saveRepairState()
            }
            // Every durable envelope at connect time is now applied (or was
            // rejected/parked: failedThisSync blocks claiming a parked hole).
            // sync_state floors are the authoritative durable cursor; merging
            // them keeps snapshot horizons useful even when this page loaded
            // from local cache and the tail was empty.
            if (isV3 && !failedThisSync && !rejectedThisSync && lastSyncState?.replicas) {
              for (const [rep, st] of Object.entries(lastSyncState.replicas)) {
                const floor = /** @type {{ floor?: unknown }} */ (st)?.floor
                if (typeof floor === 'number' && floor > 0) {
                  envFloor[rep] = Math.max(envFloor[rep] ?? 0, floor)
                }
              }
            }
            // Replay pending ops, then mark ready + notify. The consumer
            // uses onReady to do its single first render and re-enable
            // editing, so ready must only go true once that's done.
            replayPending().then(() => {
              ready = true
              reportProgress(true)
              onReady?.()
              // After ready: a mismatch only affects the *next* connect, so the
              // check must not delay the first render.
              void verifyCounts()
              // A synced-empty doc unlocks offline next time (bootstrap reads
              // the marker); it has no rows, so nothing else records it.
              void noteSyncedState()
            })
          }
        }
        if (msg?.type === 'comment_changed') {
          // A comment/reply changed server-side (REST). The server sends the
          // resolved thread with the event so the consumer can apply it without
          // a REST refetch; an older server sends only the id/op, and the
          // consumer falls back to refetching.
          onCommentChanged?.({
            comment_id: msg.comment_id,
            op: msg.op,
            ...(msg.thread ? { thread: msg.thread } : {}),
          })
        }
        if (msg?.type === 'presence') {
          // Ephemeral position for another member of the doc. Never stored, and
          // absent unless the host enabled presence. A host callback that throws
          // must not abort the message loop.
          try {
            onPresence?.(msg)
          } catch (err) {
            console.error('[sync-client] presence handler failed:', err)
          }
          return
        }
        if (msg?.type === 'suggestion_changed') {
          // A suggestion changed server-side (REST). Same signal-and-refetch
          // pattern as comments.
          onSuggestionChanged?.({ suggestion_id: msg.suggestion_id, op: msg.op })
        }
        if (msg?.type === 'limit_warning' || msg?.type === 'limit_exceeded') {
          // The server enforces the ceiling and sends the numbers with the event,
          // so a client can say something useful without knowing the policy in
          // advance. `exceeded` means an op was dropped — the writer has to hear
          // about it, or the edit retries into a void.
          onLimit?.({
            kind: typeof msg.kind === 'string' ? msg.kind : 'unknown',
            level: msg.type === 'limit_exceeded' ? 'exceeded' : 'warning',
            limit: typeof msg.limit === 'number' ? msg.limit : 0,
            used: typeof msg.used === 'number' ? msg.used : 0,
          })
          return
        }
        if (msg?.type === 'doc_deleted') {
          // The doc was deleted server-side — stop retrying and flush local state.
          destroyed = true
          if (reconnectTimer) {
            clearTimeout(reconnectTimer)
            reconnectTimer = null
          }
          if (ws) {
            try { ws.close() } catch { /* already closed */ }
            ws = null
          }
          clearOplogDoc(docId).catch(() => {})
          clearCacheDoc(docId).catch(() => {})
          clearStashedOps()
          pendingOwn.clear()
          incomplete.clear()
          repairAttempts.clear()
          saveRepairState()
          onDocDeleted?.(docId)
        }
        return
      }
      default:
        console.warn('[sync-client] unknown disc on incoming frame:', disc)
    }
  }

  function scheduleReconnect() {
    if (destroyed) return
    reconnectTimer = setTimeout(connect, retryDelay)
    retryDelay = Math.min(retryDelay * 2, 30000)
  }

  async function connect() {
    if (destroyed) return
    // A connection that dies before its `sync_counts` must not leave the previous
    // connection's inventory behind: it would be compared against this one's cache.
    serverCounts = null
    setStatus('connecting')
    ready = false
    failedThisSync = false
    rejectedThisSync = false
    sawSyncState = false
    lastSyncState = null

    // Fetch a fresh token every connect, so an expired token is transparently
    // refreshed on reconnect (the server closes the socket once `exp` passes).
    let token
    try {
      token = await getToken()
    } catch (err) {
      console.error('[sync-client] token fetch failed:', err)
      setStatus('disconnected')
      scheduleReconnect()
      return
    }
    if (destroyed) return

    replaying = new Set(incomplete)
    ownNextEnv = null
    ownFloorEnv = 0
    // Do NOT zero pendingUnsequenced here: a reconnect still has the rows this
    // session queued offline, and a fresh page has rows a previous session
    // left queued that the in-memory counter never saw. The fast path stays
    // closed (outboxChecked) until replayOutbox has reconciled the outbox.
    outboxChecked = false
    addrToInner.clear()
    const baseUrl = withFormatParam(wsUrl, format)
    const url = isV3
      ? appendSince(baseUrl, envSeen, incomplete)
      : appendSince(baseUrl, maxSeen, incomplete)
    ws = new WebSocket(url, [WS_PROTOCOL, token])
    ws.binaryType = 'arraybuffer'

    ws.addEventListener('open', () => {
      retryDelay = 1000
      setStatus('connected')
      // Don't replay yet — wait for the sync_done marker so pending ops can
      // resolve their parent ids in the merged history.
    })

    ws.addEventListener('close', () => {
      setStatus('disconnected')
      scheduleReconnect()
    })

    ws.addEventListener('message', (e) => {
      if (e.data instanceof ArrayBuffer) {
        handleBinaryFrame(e.data)
      } else {
        // Unexpected text frame — log and ignore. The protocol is binary
        // post-migration; if we ever resurrect a text channel it'll go here.
        console.warn('[sync-client] unexpected text frame:', e.data)
      }
    })
  }

  /** Send a CRDT op payload (multi_op_v0 bytes). Enqueued to oplog first so
   *  it survives reload before the server acks.
   *  @param {Uint8Array} payload */
  function send(payload) {
    const pendingId = persist ? groupIdOf(payload) : null
    // Synchronously visible to the pagehide flush: until the cache + outbox
    // writes below both land, this is the only copy if the page goes away in
    // the same event-loop turn.
    if (pendingId) pendingOwn.set(pendingId, { payload, stashed: false })
    opChain = opChain
      .then(async () => {
        // Cache first and independently of the oplog: the cache is what a
        // reload replays, so it has to survive an oplog failure or the edit
        // vanishes from the local doc. `own` marks it as ours, so bootstrap
        // knows which cached ops it may have to re-send.
        //
        // Neither write claims anything: `since` is built from the confirmed
        // floor, which moves only when this op's *ack* arrives. So a crash
        // between the two writes leaves an op the server has not been told
        // about — `reconcile` finds it at the next bootstrap and re-enqueues
        // it — instead of an op the server is told we already have.
        //
        // Awaited, not fired and forgotten: the ack can arrive at any moment
        // after `sendOpFrame`, and the ack path advances the floor. If the
        // write were still in flight (or had failed) the floor would claim an
        // op this client cannot replay — the stale-cache hole, one layer up.
        const id = groupIdOf(payload)
        let cached = !persist
        if (persist) {
          try {
            if (isV3) await cacheOp(docId, payload, { own: true, format })
            else await cacheOp(docId, payload, { own: true })
            const parts = groupPartsOf(payload)
            if (parts) noteCached(parts.replica, parts.seq)
            cached = true
          } catch (err) {
            console.error('[sync-client] cache write failed:', err)
          }
        }
        let queued = false
        if (isV3 && id && ownNextEnv !== null && ws && ws.readyState === 1 && pendingUnsequenced === 0 && outboxChecked) {
          // Assign the envelope's outer seq here and persist it with the
          // outbox row before the send: a retry after an ack loss re-sends the
          // exact same envelope (the server re-acks it), and a crash between
          // the write and the send leaves a row that resumes at this seq.
          // The cursor only advances once the row is durable: a failed write
          // must not consume a seq (a hole would make the server reject every
          // later envelope as a gap). The op is already in the cache as own and
          // is re-queued on the next bootstrap; blocking newer sends behind it
          // keeps the recovered op's place in envelope order.
          const envSeq = ownNextEnv
          try {
            await enqueue(docId, id, payload, { envSeq })
          } catch (err) {
            pendingUnsequenced++
            throw err
          }
          ownNextEnv = envSeq + 1
          queued = true
          sendOpFrame(payload, envSeq)
        } else if (isV3 && id) {
          // No socket/sync_state yet, the outbox has not been reconciled this
          // session, or older ops are still waiting for their seq: queue behind
          // them — envelope order must match inner order or receivers reject
          // the stream as OutOfOrder. replayPending assigns and sends the whole
          // queue in order at the next sync_done.
          pendingUnsequenced++
          await enqueue(docId, id, payload)
          queued = true
        } else if (id) {
          await enqueue(docId, id, payload)
          queued = true
          sendOpFrame(payload)
        }
        // Both durable stores hold the op: the journal entry is no longer the
        // only copy (it may exist if a pagehide flush ran while we were writing).
        if (id && cached && queued) {
          const entry = pendingOwn.get(id)
          if (entry?.stashed && persist) dropStashedOp(id)
          pendingOwn.delete(id)
        }
      })
      .catch((err) => console.error('[sync-client] enqueue/send failed:', err))
  }

  /** Ask the server to delete this doc (sync-native `delete_doc` message). The
   *  server authorizes the owner, tombstones the doc, and broadcasts the
   *  deletion to every connected client. No-op when the socket is down. */
  /**
   * Tell the server this engine cannot render an op. Advisory: the op stays in
   * the stream and every other client may disagree. Offline it is a no-op — the
   * local verdict still skips the op on this device, and the report happens
   * again the next time the engine meets it online.
   * @param {string} gid
   */
  function reject(gid) {
    if (!gid) return
    if (isV3) {
      // v3 verdicts name the outer envelope the op arrived in, not the inner
      // unit id the engine reports.
      const addr = innerToAddr.get(String(gid))
      if (!addr) return
      rememberRejection(addr)
      sendRejectOp(addr)
      return
    }
    if (!ws || ws.readyState !== 1) return
    const payload = new TextEncoder().encode(
      JSON.stringify({ type: 'reject_op', gid: String(gid), version: REJECT_VERSION }),
    )
    ws.send(/** @type {BufferSource} */ (frameVariable(DISC_JSON_ENVELOPE, payload)))
  }

  /** Send ephemeral presence (cursor/pointer). Best-effort: a no-op offline. */
  function sendPresence(/** @type {{ cursor?: { start_id: string, end_id: string }, pointer?: { x: number, y: number }, visible?: boolean }} */ payload) {
    if (!ws || ws.readyState !== 1) return
    const body = new TextEncoder().encode(JSON.stringify({ type: 'presence', ...payload }))
    ws.send(/** @type {BufferSource} */ (frameVariable(DISC_JSON_ENVELOPE, body)))
  }

  function sendDelete() {
    const payload = new TextEncoder().encode('{"type":"delete_doc"}')
    ws?.send(/** @type {BufferSource} */ (frameVariable(DISC_JSON_ENVELOPE, payload)))
  }

  function destroy() {
    // A host tearing the session down and then unloading in the same turn still
    // gets the ops journaled (the send chain drops the entry if the writes land).
    flushPending()
    destroyed = true
    if (reconnectTimer) {
      clearTimeout(reconnectTimer)
      reconnectTimer = null
    }
    if (ws) {
      try { ws.close() } catch {}
      ws = null
    }
    try {
      globalThis.removeEventListener?.('pagehide', pagehideListener)
      const d = /** @type {any} */ (globalThis.document)
      d?.removeEventListener?.('visibilitychange', visibilityListener)
    } catch {
      /* listeners were never attached */
    }
  }

  let localReadyFired = false
  /**
   * Local-first open: if the doc cache (or a restored snapshot) already holds
   * the document, tell the host it can unlock editing now. The socket still
   * connects and syncs in the background; edits made before `sync_done` go
   * through the outbox like any other offline edit. At most once per client.
   * @param {boolean} hasLocalDoc
   */
  function noteLocalDoc(hasLocalDoc) {
    if (!localFirst || localReadyFired || !hasLocalDoc) return
    localReadyFired = true
    try {
      onLocalReady?.()
    } catch (err) {
      // A host callback (or the session's endLoad validation) must never
      // strand the socket: sync still has to connect.
      console.error('[sync-client] onLocalReady failed:', err)
    }
  }

  /**
   * Try to bootstrap from the newest snapshot this client can decode. Returns
   * true when the engine was restored (caller skips cache replay and connects
   * with `since` = the snapshot floors); false falls back to the existing
   * cache-replay path. Each candidate is tried newest-first, so a corrupt or
   * incompatible snapshot never blocks a load.
   * @returns {Promise<boolean>}
   */
  async function restoreFromSnapshot() {
    if (!isV3 || typeof restoreSnapshot !== 'function') return false
    // Ephemeral rooms have no sync.docs row / snapshot table; don't probe REST.
    if (docId.startsWith('demo_') || docId.startsWith('file_')) return false
    let list
    try {
      list = await listSnapshots({ wsUrl, docId, getToken })
    } catch (err) {
      console.warn('[sync-client] snapshot list failed:', err)
      return false
    }
    if (!Array.isArray(list)) return false
    // Newest first regardless of server ordering; the server already sorts, so
    // this is a stable no-op there and a guard everywhere else.
    const candidates = list
      .filter((m) => m && m.format === 'v3' && m.engine_version === SNAPSHOT_FORMAT && m.id)
      .sort((a, b) => (Date.parse(b.created_at) || 0) - (Date.parse(a.created_at) || 0))
    for (const meta of candidates) {
      const floors = parseFloors(meta.floors)
      if (!floors) continue
      let bytes
      try {
        bytes = await fetchSnapshot({ wsUrl, docId, getToken, snapId: meta.id })
      } catch (err) {
        console.warn('[sync-client] snapshot fetch failed:', meta.id, err)
        continue
      }
      if (!bytes || bytes.byteLength === 0) continue
      if (!restoreSnapshot(bytes)) {
        console.warn('[sync-client] snapshot restore rejected:', meta.id)
        continue
      }
      snapshotUsed = meta
      seedFloors(floors)
      for (const k of Object.keys(envSeen)) delete envSeen[k]
      Object.assign(envSeen, floors)
      incomplete.clear()
      repairAttempts.clear()
      saveRepairState()
      return true
    }
    return false
  }

  /** Create and upload a snapshot of the current document with its durable
   *  envelope floors. Returns the stored metadata, or null when unsupported. */
  async function saveSnapshot() {
    if (!isV3 || typeof snapshot !== 'function') return null
    if (docId.startsWith('demo_') || docId.startsWith('file_')) return null
    const bytes = snapshot()
    if (!bytes || bytes.byteLength === 0) return null
    return uploadSnapshot({
      wsUrl,
      docId,
      getToken,
      engineVersion: SNAPSHOT_FORMAT,
      floors: snapshotFloors(),
      bytes,
    })
  }

  /**
   * Replay the cached op log into the (fresh) CRDT once on init, before the
   * first connect. This warms the doc from cache — the editor renders
   * immediately, offline or while the WS is still dialing — and rebuilds
   * `since` from the rows actually present, so the first connect asks for a
   * history the client genuinely holds. Then connect for the delta.
   */
  async function bootstrap() {
    setStatus('connecting')
    // Ops stashed by a pagehide flush before the cache/outbox writes landed:
    // drain them into both stores first, so the cache read and the outbox
    // replay below see them like any other own op.
    await recoverPendingOwn()
    // Durable v3 verdicts first: cache replay and the tail both need the skip
    // list before they apply anything.
    await loadLocalRejections()
    if (!persist) {
      // A server-side replica never has a local cache: try a snapshot directly.
      const fromSnapshot = await restoreFromSnapshot()
      noteLocalDoc(fromSnapshot)
      connect()
      return
    }
    // Read the local cache before considering a snapshot. A warm cache is the
    // most local source and the fastest load, so the snapshot REST probe (one
    // round trip, plus the token it needs) is only worth paying when nothing
    // is cached — a cold load, where a snapshot is the difference between
    // streaming history and restoring it. Every warm load skips the probe.
    let rows = /** @type {Awaited<ReturnType<typeof cachedRows>>} */ ([])
    try {
      rows = await cachedRows(docId)
    } catch (err) {
      // A failed read is treated as an empty cache: fall through to the
      // snapshot probe and the socket, which can still rebuild the doc.
      console.error('[sync-client] cache load failed:', err)
    }
    if (rows.length > 0) sawOp = true
    // An empty doc this client already synced (e.g. a fresh doc) has no rows to
    // replay but is not a cold cache: skip the snapshot probe and let
    // local-first unlock an empty editor with no network.
    let syncedEmpty = false
    if (rows.length === 0) {
      try {
        syncedEmpty = await isSyncedEmpty(docId)
      } catch (err) {
        console.error('[sync-client] synced-empty read failed:', err)
      }
    }
    let fromSnapshot = false
    if (rows.length === 0 && !syncedEmpty) {
      // Snapshot bootstrap: a v3 client with a restore callback tries the
      // newest compatible snapshot, then connects with `since` = its floors so
      // only the tail streams. A failure falls back to the normal load.
      fromSnapshot = await restoreFromSnapshot()
      // A restored snapshot is content the op log does not hold: this doc must
      // never be recorded as synced-empty (the next cold open would then skip
      // the snapshot and unlock an empty editor).
      if (fromSnapshot) sawOp = true
    }
    if (!fromSnapshot) {
      // What we already have, per replica, before `connect` asks for the rest.
      try {
        if (isV3) Object.assign(envSeen, await maxEnvSeqPerReplica(docId))
        else Object.assign(maxSeen, await maxSeqPerReplica(docId))
      } catch (err) {
        console.error('[sync-client] floor load failed:', err)
      }
    }
    // Only a row that actually merged counts as a usable local doc: rows that
    // all fail (corrupt cache) must not unlock the editor onto an empty render.
    let appliedCount = 0
    try {
      const cached = fromSnapshot ? [] : rows.map((r) => r.payload)
      if (cached.length > 0) {
        let cacheBytes = 0
        for (const payload of cached) {
          cacheBytes += payload.byteLength
        }
        // Size hint for the cache replay — same hook as the WS sync_start, so
        // the warm-load replay reports determinate progress too (not just the
        // cold-load WS sync).
        totalBytes = cacheBytes
        completedBytes = 0
        onSyncStart?.(cacheBytes)
      }
      let replayed = 0
      for (let i = 0; i < cached.length; i++) {
        if (destroyed) return
        const payload = cached[i]
        const row = rows[i]
        try {
          // The op is already in the cache, so replay skips re-caching
          // (mergeAndAccount(cache=false)).
          const envReplica = row?.envReplica
          const envSeq = row?.envSeq
          if (isV3 && typeof envReplica === 'number' && typeof envSeq === 'number') {
            // Remember where this cached row came from: if it is rejected later
            // in this session (a validator reconsidering it), reject() needs the
            // envelope address to persist and report the verdict.
            const innerId = groupIdOf(payload)
            if (innerId) innerToAddr.set(innerId, `${envReplica}:${envSeq}`)
          }
          const useSkip =
            isV3 &&
            typeof envReplica === 'number' &&
            typeof envSeq === 'number' &&
            skipAddrs.has(`${envReplica}:${envSeq}`)
          const outcome = mergeAndAccount(payload, false, undefined, useSkip)
          if (outcome === 'applied') appliedCount++
          if (isV3 && outcome === 'applied' && typeof envReplica === 'number' && typeof envSeq === 'number') {
            noteDurableEnv(envReplica, envSeq)
          }
        } catch (err) {
          console.error('[sync-client] cache replay failed:', err)
        }
        // Hand the main thread back regularly, or a large document is a
        // synchronous multi-second task — which iOS treats as a crash, not a
        // slow load.
        if (++replayed % REPLAY_CHUNK_OPS === 0) {
          await new Promise((resolve) => setTimeout(resolve, 0))
        }
      }
    } catch (err) {
      console.error('[sync-client] cache load failed:', err)
    }
    // Ops the cache holds but the queue does not: an op that was applied
    // locally, cached, and then never enqueued (a crash between the two writes
    // in `send`, or a failed oplog write). Without this it would be replayed
    // into the doc on every load and never leave the machine.
    await reconcile()
    noteLocalDoc(fromSnapshot || appliedCount > 0 || syncedEmpty)
    connect()
  }

  /**
   * After a completed sync, remember a doc that is empty on both sides: there
   * are no rows to replay, so only the marker lets the next local-first open
   * unlock an empty editor offline. Skipped whenever any op was seen this
   * session (a failed cache write must not be mistaken for an empty doc).
   */
  async function noteSyncedState() {
    if (!persist || sawOp) return
    try {
      // Let any cache writes from the replay land before reading the rows.
      await cacheTail
      if ((await cachedRows(docId)).length > 0) return
      await markSyncedEmpty(docId)
    } catch (err) {
      console.error('[sync-client] synced-empty marker failed:', err)
    }
  }

  /**
   * Re-enqueue our own cached ops that the server has not confirmed and the
   * oplog no longer knows about. Idempotent: re-sending an op the server
   * already holds is a no-op insert plus a second ack, which also repairs the
   * floor. Only `own` rows are considered — another replica's op is the
   * server's to re-send, not ours.
   */
  async function reconcile() {
    if (!persist) return
    try {
      const [rows, pending] = await Promise.all([cachedRows(docId), pendingFor(docId)])
      const queued = new Set(pending.map((p) => p.id))
      for (const row of rows) {
        if (!row.own) continue
        const id = groupPartsOf(row.payload)
        if (!id) continue
        // Only ops the server has not confirmed: an acked one is already there,
        // and re-sending every own op on every load would be a flood.
        if (row.acked) continue
        const groupId = `${id.replica}:${id.seq}`
        if (queued.has(groupId)) continue
        await enqueue(docId, groupId, row.payload)
        queued.add(groupId)
      }
    } catch (err) {
      console.error('[sync-client] reconcile failed:', err)
    }
  }

  bootstrap()
  return {
    send,
    reject,
    sendPresence,
    sendDelete,
    destroy,
    flushPending,
    isReady: () => ready,
    /** Unacked local ops still queued for the server. Async: it counts in
     *  IndexedDB, so it stays correct across reloads and reconnects. */
    pendingCount: () => pendingCountOp(docId),
    saveSnapshot,
    snapshotUsed: () => snapshotUsed,
  }
}

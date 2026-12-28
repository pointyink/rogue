// @ts-check
import 'fake-indexeddb/auto'
import { describe, it, expect } from 'vitest'
import {
  cacheOp,
  cachedOps,
  cachedRows,
  maxSeqPerReplica,
  maxEnvSeqPerReplica,
  countPerReplica,
  rejectedGids,
  addRejectedGid,
  markSyncedEmpty,
  isSyncedEmpty,
  clearDoc,
} from './doc-cache.js'
import * as nodeIdV0 from '@pointyink/serde/node_id_v0'

/** Build a minimal multi_op payload whose first 6 bytes are a node_id_v0.
 *  @param {number} replicaId
 *  @param {number} sequence
 */
function opPayload(replicaId, sequence) {
  const out = new Uint8Array(nodeIdV0.SIZE + 4)
  const view = new DataView(out.buffer)
  nodeIdV0.encode({ replica_id: replicaId, sequence }, view, 0)
  return out
}

/** Decode a payload's group node id back to {replica_id, sequence}.
 *  @param {Uint8Array} payload */
function idOf(payload) {
  const view = new DataView(payload.buffer, payload.byteOffset, payload.byteLength)
  return nodeIdV0.decode(view, 0)
}

describe('doc-cache', () => {
  it('round-trips ops and returns them in (seq, replica) order', async () => {
    const doc = 'doc-order'
    await cacheOp(doc, opPayload(2, 5))
    await cacheOp(doc, opPayload(1, 10))
    await cacheOp(doc, opPayload(1, 3))

    const ops = await cachedOps(doc)
    expect(ops.map(idOf)).toEqual([
      { replica_id: 1, sequence: 3 },
      { replica_id: 2, sequence: 5 },
      { replica_id: 1, sequence: 10 },
    ])
  })

  it('records a doc that synced while empty and drops the marker with the history', async () => {
    const doc = 'doc-synced-empty'
    expect(await isSyncedEmpty(doc)).toBe(false)
    await markSyncedEmpty(doc)
    expect(await isSyncedEmpty(doc)).toBe(true)
    expect(await isSyncedEmpty('doc-synced-other')).toBe(false)
    await clearDoc(doc)
    expect(await isSyncedEmpty(doc)).toBe(false)
  })

  it('dedupes re-cached ops (same replica+seq)', async () => {
    const doc = 'doc-dedupe'
    await cacheOp(doc, opPayload(1, 7))
    await cacheOp(doc, opPayload(1, 7))

    expect(await cachedOps(doc)).toHaveLength(1)
  })

  it('scopes ops by docId', async () => {
    await cacheOp('doc-c', opPayload(1, 1))
    await cacheOp('doc-d', opPayload(1, 2))

    const c = await cachedOps('doc-c')
    const d = await cachedOps('doc-d')
    expect(c).toHaveLength(1)
    expect(d).toHaveLength(1)
    expect(idOf(c[0]).sequence).toBe(1)
    expect(idOf(d[0]).sequence).toBe(2)
  })

  it('clearDoc drops one doc without touching others', async () => {
    await cacheOp('doc-e', opPayload(1, 1))
    await cacheOp('doc-f', opPayload(2, 2))

    await clearDoc('doc-e')

    expect(await cachedOps('doc-e')).toHaveLength(0)
    expect(await cachedOps('doc-f')).toHaveLength(1)
  })

  it('ignores a payload too small for a node id', async () => {
    await cacheOp('doc-g', new Uint8Array(4))

    expect(await cachedOps('doc-g')).toHaveLength(0)
  })

  it('records provenance so bootstrap can tell our ops from the server\'s', async () => {
    await cacheOp('doc-own', opPayload(1, 1), { own: true })
    await cacheOp('doc-own', opPayload(2, 1))

    const rows = await cachedRows('doc-own')
    expect(rows.map((r) => r.own)).toEqual([true, false])
    // Remote rows are acked on arrival; own rows are not until the server says so.
    expect(rows.map((r) => r.acked)).toEqual([false, true])
  })

  it('treats a legacy own row as unacked, so a stranded op is resent', async () => {
    // Rows written before 0.5.0 have no `acked` field, and there is no DB
    // version bump to backfill them (an upgrade can wedge a second tab). An own
    // row from 0.4.x may be exactly the cache-only orphan `acked` exists to
    // find — a duplicate send is idempotent, a stranded op is lost content.
    const doc = 'legacy-acked'
    await cacheOp(doc, opPayload(1, 1), { own: true }) // creates the DB/store
    const db = await new Promise((resolve, reject) => {
      const req = indexedDB.open('rogue-doc-cache')
      req.onsuccess = () => resolve(req.result)
      req.onerror = () => reject(req.error)
    })
    await new Promise((resolve, reject) => {
      const tx = db.transaction('ops', 'readwrite')
      tx.objectStore('ops').put({
        docId: doc,
        seq: 7,
        replica: 5,
        payload: opPayload(5, 7),
        own: true,
        // no `acked`
      })
      tx.oncomplete = () => resolve(undefined)
      tx.onerror = () => reject(tx.error)
    })
    db.close()

    const rows = await cachedRows(doc)
    expect(rows.filter((r) => r.own).map((r) => r.acked)).toEqual([false, false])
    expect(rows).toHaveLength(2)
  })
})

describe('since (max seq per replica)', () => {
  it('is empty for a fresh doc, so the client asks for everything', async () => {
    expect(await maxSeqPerReplica('since-fresh')).toEqual({})
  })

  it('is the maximum per replica, gaps and all', async () => {
    // `seq` is a Lamport clock: 1, 14, 27 is a normal replica. A contiguous
    // floor can never pass the first gap, which is why `since` is a maximum.
    const doc = 'since-gaps'
    await cacheOp(doc, opPayload(1, 1))
    await cacheOp(doc, opPayload(1, 14))
    await cacheOp(doc, opPayload(1, 27))
    await cacheOp(doc, opPayload(2, 58))

    expect(await maxSeqPerReplica(doc)).toEqual({ 1: 27, 2: 58 })
  })

  it('goes away with the history', async () => {
    const doc = 'since-clear'
    await cacheOp(doc, opPayload(1, 9))
    await clearDoc(doc)
    expect(await maxSeqPerReplica(doc)).toEqual({})
  })
})

describe('count per replica (the server-facing check)', () => {
  it('counts rows per replica, gaps and all', async () => {
    // The server reports how many rows it holds; the client needs the same
    // number from its own cache. Gaps are normal — only the total matters.
    const doc = 'counts-basic'
    await cacheOp(doc, opPayload(1, 1))
    await cacheOp(doc, opPayload(1, 14))
    await cacheOp(doc, opPayload(2, 58))
    await cacheOp(doc, opPayload(3, 3))

    expect(await countPerReplica(doc)).toEqual({ 1: 2, 2: 1, 3: 1 })
  })

  it('is empty for a doc with nothing cached', async () => {
    expect(await countPerReplica('counts-empty')).toEqual({})
  })
})

describe('rejected ops', () => {
  it('remembers an op this engine cannot render', async () => {
    const doc = 'reject-basic'
    expect(await rejectedGids(doc)).toEqual([])
    await addRejectedGid(doc, '3:42')
    await addRejectedGid(doc, '3:42') // idempotent
    expect(await rejectedGids(doc)).toEqual(['3:42'])
  })

  it('ignores a verdict from an older engine version', async () => {
    // A rejected op is a claim about *this* engine, so a validator fix must get
    // to look at it again rather than keep it hidden for ever.
    const doc = 'reject-versioned'
    await addRejectedGid(doc, '1:1', { version: '0.4.0' })
    expect(await rejectedGids(doc, { version: '0.4.0' })).toEqual(['1:1'])
    expect(await rejectedGids(doc, { version: '0.4.1' })).toEqual([])
  })

  it('applies a verdict regardless of how much the document has grown', async () => {
    // It used to be keyed on the cache size, to re-examine an op invalid alone but
    // valid once later ops arrive. But that size is read while the last cache
    // writes are still in flight, so it is routinely recorded a few short: the
    // verdict never matched, every load walked back again, and each load found one
    // more bad op. Correctness does not need the count (a stale verdict can only
    // hide an op that would now render); re-examining is a separate, cheap job.
    const doc = 'reject-grown'
    await cacheOp(doc, opPayload(1, 1))
    await addRejectedGid(doc, '1:1')
    await cacheOp(doc, opPayload(1, 2))
    await cacheOp(doc, opPayload(1, 3))
    expect(await rejectedGids(doc)).toEqual(['1:1'])
  })

  it('clearDoc drops the verdict with the history', async () => {
    const doc = 'reject-clear'
    await cacheOp(doc, opPayload(1, 1))
    await addRejectedGid(doc, '1:1')
    await clearDoc(doc)
    expect(await rejectedGids(doc)).toEqual([])
  })
})


/**
 * Minimal v3 unit header for cache id/rank extraction.
 * @param {number} replica @param {number} seq @param {number} rank
 */
function v3Payload(replica, seq, rank) {
  const b = new Uint8Array(15)
  b[0] = 0x52; b[1] = 2; b[2] = 0; b[3] = 0
  const v = new DataView(b.buffer)
  v.setUint16(4, replica, true)
  v.setUint32(6, seq, true)
  v.setUint32(10, rank, true)
  b[14] = 1
  return b
}

describe('doc-cache v3', () => {
  it('stores v3 inner frames keyed by first-frame id with rank and env provenance', async () => {
    const doc = 'doc-v3-order'
    // Insert in non-canonical order: canonical is by rank, then replica, seq.
    await cacheOp(doc, v3Payload(2, 1, 5), { format: 'v3', envReplica: 2, envSeq: 2 })
    await cacheOp(doc, v3Payload(1, 1, 2), { format: 'v3', envReplica: 1, envSeq: 1 })
    await cacheOp(doc, v3Payload(3, 1, 5), { format: 'v3', envReplica: 3, envSeq: 1 })

    const rows = await cachedRows(doc)
    expect(rows.map((r) => [r.rank, r.format])).toEqual([
      [2, 'v3'],
      [5, 'v3'],
      [5, 'v3'],
    ])
    expect(Array.from(rows[1].payload)).toEqual(Array.from(v3Payload(2, 1, 5))) // replica 2 before 3 at rank 5
    expect(Array.from(rows[2].payload)).toEqual(Array.from(v3Payload(3, 1, 5)))
    expect(await maxEnvSeqPerReplica(doc)).toEqual({ 1: 1, 3: 1 }) // replica 2 missing env 1 -> floor 0
  })

  it('maxEnvSeqPerReplica returns the highest contiguous floor, not raw max', async () => {
    const doc = 'doc-v3-floor'
    await cacheOp(doc, v3Payload(5, 1, 1), { format: 'v3', envReplica: 5, envSeq: 1 })
    await cacheOp(doc, v3Payload(5, 2, 2), { format: 'v3', envReplica: 5, envSeq: 2 })
    await cacheOp(doc, v3Payload(5, 3, 3), { format: 'v3', envReplica: 5, envSeq: 4 }) // hole at 3
    expect(await maxEnvSeqPerReplica(doc)).toEqual({ 5: 2 })
  })
})

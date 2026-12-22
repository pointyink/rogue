// @ts-check
//
// Engine-level tests for the v3 adapter, driven through the shell's vocabulary:
// `"r:s"` ids, a batch per local edit, merge 1/0/-1. Two engines are two
// replicas and only see each other through payload bytes.
import { describe, test, expect } from 'vitest'
import { createEngine } from './engine.js'

/** @param {number} replica */
const replicaOf = (replica) => createEngine({ replica, capacity: 64 })

/** @param {any} e @param {number} at @param {string} text */
function insert(e, at, text) {
  e.beginBatch()
  e.writeTextAt(0, text)
  expect(e.insert(at, 0, text.length * 2)).toBe(true)
  return e.commitBatch()
}

/** @param {any} e @param {number} at @param {number} len */
function hide(e, at, len) {
  e.beginBatch()
  expect(e.hide(at, len)).toBe(true)
  return e.commitBatch()
}

describe('v3 engine (shell surface)', () => {
  test('a batch applies once and the payload rebuilds another replica', async () => {
    const a = await replicaOf(1)
    const b = await replicaOf(2)
    try {
      /** @type {Uint8Array} */ let f1 = new Uint8Array()
      /** @type {Uint8Array} */ let f2 = new Uint8Array()
      f1 = /** @type {Uint8Array} */ (insert(a, 0, 'hello '))
      f2 = /** @type {Uint8Array} */ (insert(a, 6, 'world'))
      expect(a.render()).toBe('hello world')
      expect(a.visLen()).toBe(11)

      expect(b.merge(f1)).toBe(1)
      expect(b.merge(f2)).toBe(1)
      expect(b.render()).toBe('hello world')
    } finally {
      a.deinit()
      b.deinit()
    }
  })

  test('replaying own-replica history advances the mint clock (reload/tab safety)', async () => {
    // A fresh engine resumes a persisted replica id and replays the doc's ops
    // as incoming events. Its next local edit must not reuse an applied seq.
    const a = await replicaOf(1)
    const b = await replicaOf(1)
    try {
      const f1 = /** @type {Uint8Array} */ (insert(a, 0, 'hello'))
      expect(b.merge(f1)).toBe(1)
      expect(b.render()).toBe('hello')

      const f2 = /** @type {Uint8Array} */ (insert(b, 5, ' world'))
      expect(f2).toBeInstanceOf(Uint8Array)
      expect(b.payloadGid(f2).seq).toBe(6)
      expect(b.render()).toBe('hello world')

      expect(a.merge(f2)).toBe(1)
      expect(a.render()).toBe('hello world')
    } finally {
      a.deinit()
      b.deinit()
    }
  })

  test('multiple ops in one batch stay one unit and use pre-edit positions', async () => {
    const a = await replicaOf(1)
    try {
      insert(a, 0, 'abcdef')
      a.beginBatch()
      a.writeTextAt(0, 'XY')
      expect(a.insert(1, 0, 4)).toBe(true) // at old index 1
      expect(a.hide(2, 1)).toBe(true) // old index 2 is 'c'
      const payload = a.commitBatch()
      expect(payload).toBeInstanceOf(Uint8Array)
      expect(a.render()).toBe('aXYbdef')
    } finally {
      a.deinit()
    }
  })

  test('a local edit on one replica converges on the other; hide round-trips', async () => {
    const a = await replicaOf(1)
    const b = await replicaOf(2)
    try {
      const f1 = /** @type {Uint8Array} */ (insert(a, 0, 'cat'))
      expect(b.merge(f1)).toBe(1)
      const f2 = /** @type {Uint8Array} */ (insert(b, 3, 's'))
      expect(b.render()).toBe('cats')
      expect(a.merge(f2)).toBe(1)
      expect(a.render()).toBe(b.render())

      const f3 = /** @type {Uint8Array} */ (hide(a, 1, 1))
      expect(a.render()).toBe('cts')
      expect(b.merge(f3)).toBe(1)
      expect(b.render()).toBe('cts')

      // Redelivery is an applied no-op, not a second edit.
      expect(b.merge(f3)).toBe(1)
      expect(b.render()).toBe('cts')
    } finally {
      a.deinit()
      b.deinit()
    }
  })

  test('an out-of-order payload is rejected and a rewind+replay converges', async () => {
    const a = await replicaOf(1)
    const b = await replicaOf(2)
    const c = await replicaOf(3)
    try {
      const f1 = /** @type {Uint8Array} */ (insert(a, 0, 'a'))
      const f2 = /** @type {Uint8Array} */ (insert(b, 0, 'b'))
      // Higher-key replica 2 lands first; replica 1's lower key is out of order.
      expect(c.merge(f2)).toBe(1)
      expect(c.merge(f1)).toBe(-1)
      expect(c.readCrdtError()?.name).toBe('out_of_order')
      expect(c.render()).toBe('b')
      // Driver shape: unwind the suffix, replay in canonical order.
      expect(c.revertTail(1)).toBe(1)
      expect(c.merge(f1)).toBe(1)
      expect(c.merge(f2)).toBe(1)
      expect(c.visLen()).toBe(2)
      expect(c.render()).toBe('ba')
    } finally {
      a.deinit()
      b.deinit()
      c.deinit()
    }
  })

  test('a payload with a missing dependency parks and applies nothing', async () => {
    const a = await replicaOf(1)
    const b = await replicaOf(2)
    try {
      insert(a, 0, 'seed')
      const dep = /** @type {Uint8Array} */ (insert(a, 4, '!'))
      expect(b.merge(dep)).toBe(0) // no dep yet
      expect(b.render()).toBe('')
      expect(b.visLen()).toBe(0)
      const seedFrameLen = a.visLen() // keep the helper honest
      expect(seedFrameLen).toBe(5)
    } finally {
      a.deinit()
      b.deinit()
    }
  })

  test('ids round-trip as "r:s" and skip hidden runs', async () => {
    const a = await replicaOf(1)
    try {
      insert(a, 0, 'abcd')
      expect(a.idAtVisIx(0)).toBe('1:1')
      expect(a.visIxOf('1:1')).toBe(0)
      expect(a.visIxOf('1:4')).toBe(3)
      expect(a.prevVisId('1:1')).toBeNull()
      expect(a.nextVisId('1:1')).toBe('1:2')
      expect(a.nextVisId('1:4')).toBeNull()

      hide(a, 1, 2) // b, c
      expect(a.visLen()).toBe(2)
      expect(a.visIxOf('1:2')).toBeNull()
      expect(a.nextVisId('1:1')).toBe('1:4')
      expect(a.prevVisId('1:4')).toBe('1:1')
      expect(a.idAtVisIx(1)).toBe('1:4')
    } finally {
      a.deinit()
    }
  })

  test('ranged render is inclusive and unknown or inverted ranges fall back', async () => {
    const a = await replicaOf(1)
    try {
      insert(a, 0, 'abcdef')
      expect(a.render('1:2', '1:4')).toBe('bcd')
      expect(a.render('1:4', '1:2')).toBeNull()
      expect(a.render('1:2', '9:9')).toBeNull()
    } finally {
      a.deinit()
    }
  })

  test('op bounds locate a payload before it is applied', async () => {
    const a = await replicaOf(1)
    const b = await replicaOf(2)
    try {
      const base = /** @type {Uint8Array} */ (insert(a, 0, 'abc'))
      expect(b.merge(base)).toBe(1)
      a.beginBatch()
      a.writeTextAt(0, 'X')
      expect(a.insert(1, 0, 2)).toBe(true)
      const payload = /** @type {Uint8Array} */ (a.commitBatch())
      const bounds = b.visIxBounds(payload)
      expect(bounds).toEqual({ minIx: 0, maxIx: 1 })
    } finally {
      a.deinit()
      b.deinit()
    }
  })

  test('revertTail unwinds whole payloads', async () => {
    const a = await replicaOf(1)
    try {
      const f1 = /** @type {Uint8Array} */ (insert(a, 0, 'one'))
      const f2 = /** @type {Uint8Array} */ (insert(a, 3, 'two'))
      expect(a.render()).toBe('onetwo')
      expect(a.revertTail(1)).toBe(1)
      expect(a.render()).toBe('one')
      expect(a.revertTail(1)).toBe(1)
      expect(a.render()).toBe('')
      expect(a.merge(f1)).toBe(1)
      expect(a.merge(f2)).toBe(1)
      expect(a.render()).toBe('onetwo')
    } finally {
      a.deinit()
    }
  })

  test('undo and redo emit compensating ops that peers apply as edits', async () => {
    const a = await replicaOf(1)
    const b = await replicaOf(2)
    try {
      const f1 = /** @type {Uint8Array} */ (insert(a, 0, 'abc'))
      expect(b.merge(f1)).toBe(1)

      // Undo emits a hide payload; it is an ordinary edit the shell applies.
      const u = a.undo(null)
      expect(u).not.toBeNull()
      expect(u?.nextCa).toBe('1:1')
      expect(a.merge(/** @type {Uint8Array} */ (u?.payload))).toBe(1)
      expect(a.render()).toBe('')
      expect(b.merge(/** @type {Uint8Array} */ (u?.payload))).toBe(1)
      expect(b.render()).toBe('')

      // Nothing below the undone op.
      expect(a.undo(u?.nextCa ?? null)).toBeNull()

      // Redo emits a show payload that restores the text.
      const r = a.redo(u?.nextCa ?? null)
      expect(r).not.toBeNull()
      expect(a.merge(/** @type {Uint8Array} */ (r?.payload))).toBe(1)
      expect(a.render()).toBe('abc')
      expect(b.merge(/** @type {Uint8Array} */ (r?.payload))).toBe(1)
      expect(b.render()).toBe('abc')

      // Unknown cursor is an error, not "nothing to undo".
      expect(a.undo('9:9')).toBeNull()
      expect(a.readCrdtError()?.name).toBe('unknown_id')
    } finally {
      a.deinit()
      b.deinit()
    }
  })

  test('a missing-target hide fails as a batch and leaves the doc alone', async () => {
    const a = await replicaOf(1)
    try {
      insert(a, 0, 'abc')
      a.beginBatch()
      a.writeTextAt(0, 'X')
      expect(a.insert(0, 0, 2)).toBe(true)
      expect(a.hide(99, 1)).toBe(false)
      expect(a.readCrdtError()).not.toBeNull()
      // Commit the one op that did mint; the doc applies it normally.
      const payload = a.commitBatch()
      expect(payload).toBeInstanceOf(Uint8Array)
      expect(a.render()).toBe('Xabc')
    } finally {
      a.deinit()
    }
  })

  test('restoring a snapshot as a replica that appears in it resumes its clock', async () => {
    const a = await replicaOf(1)
    const b = await replicaOf(2)
    const c = await replicaOf(1)
    try {
      const f1 = /** @type {Uint8Array} */ (insert(a, 0, 'a'))
      expect(b.merge(f1)).toBe(1)
      const f2 = /** @type {Uint8Array} */ (insert(b, 1, 'b'))
      expect(a.merge(f2)).toBe(1)
      // B snapshots a fold that contains replica 1's earlier event.
      const snap = b.snapshot()
      expect(snap).toBeInstanceOf(Uint8Array)
      if (!snap) throw new Error('snapshot failed')
      expect(c.restore(snap)).toBe(true)
      expect(c.render()).toBe('ab')
      // C is replica 1: its next op must be above the replica-1 event in snap.
      const f3 = /** @type {Uint8Array} */ (insert(c, 2, '!'))
      expect(c.payloadGid(f3).replica).toBe(1)
      expect(c.payloadGid(f3).seq).toBeGreaterThan(1)
      expect(c.render()).toBe('ab!')
      expect(a.merge(f3)).toBe(1)
      expect(a.render()).toBe('ab!')
    } finally {
      a.deinit()
      b.deinit()
      c.deinit()
    }
  })

  test('skip() folds a rejected unit as a ghost: deps and ordering keep working', async () => {
    const a = await replicaOf(1)
    const b = await replicaOf(2)
    const c = await replicaOf(3)
    const d = await replicaOf(4)
    try {
      const fa = /** @type {Uint8Array} */ (insert(a, 0, 'a'))
      expect(b.merge(fa)).toBe(1)
      const fb = /** @type {Uint8Array} */ (insert(b, 1, 'b')) // deps on fa

      // c applies fa, then skips fb: no content, but the event is in the fold.
      expect(c.merge(fa)).toBe(1)
      expect(c.skip(fb)).toBe(true)
      expect(c.render()).toBe('a')
      expect(c.skip(fb)).toBe(true) // redelivery is a no-op
      expect(c.render()).toBe('a')

      // d saw both and inserts a root 'x' whose deps include fb.
      expect(d.merge(fa)).toBe(1)
      expect(d.merge(fb)).toBe(1)
      const fd = /** @type {Uint8Array} */ (insert(d, 0, 'x'))
      // c folds fd normally: its dep is the skipped event.
      expect(c.merge(fd)).toBe(1)
      expect(c.render()).toBe('xa')

      // A unit anchored to the rejected char folds as a ghost too, not an error.
      const fc = /** @type {Uint8Array} */ (insert(d, 3, 'y')) // anchored to 'b' (d renders 'xab')
      expect(c.merge(fc)).toBe(1)
      expect(c.render()).toBe('xa')

      // Unapplying the log unwinds the ghosts and the real content.
      expect(c.unapply(4)).toBe(4)
      expect(c.render()).toBe('')
    } finally {
      a.deinit()
      b.deinit()
      c.deinit()
      d.deinit()
    }
  })

  test('snapshot and restore cross the old 1 MB input cap', async () => {
    const a = await replicaOf(1)
    const b = await replicaOf(2)
    try {
      const chunk = 'x'.repeat(20_000)
      for (let i = 0; i < 4; i++) insert(a, i * 20_000, chunk)
      expect(a.visLen()).toBe(80_000)
      const snap = a.snapshot()
      expect(snap).toBeInstanceOf(Uint8Array)
      if (!snap) throw new Error('snapshot failed')
      expect(snap.byteLength).toBeGreaterThan(1 << 20)
      expect(b.restore(snap)).toBe(true)
      expect(b.visLen()).toBe(80_000)
      expect(b.renderText().length).toBe(80_000)
      b.beginBatch()
      expect(b.hide(0, 1)).toBe(true)
      expect(b.commitBatch()).toBeInstanceOf(Uint8Array)
      expect(b.renderText().length).toBe(79_999)
    } finally {
      a.deinit()
      b.deinit()
    }
  })

  test('snapshot and restore round-trip full state', async () => {
    const a = await replicaOf(1)
    try {
      insert(a, 0, 'abc')
      hide(a, 1, 1) // "ac"
      const snap = /** @type {Uint8Array} */ (a.snapshot())
      expect(snap).toBeInstanceOf(Uint8Array)

      // Restore on a fresh replica not present in the snapshot.
      const b = await replicaOf(2)
      try {
        expect(b.restore(snap)).toBe(true)
        expect(b.render()).toBe('ac')
        expect(b.visLen()).toBe(2)
        expect(b.undo(null)).toBeNull() // restored: no applied log
        insert(b, 2, '!')
        expect(b.render()).toBe('ac!')
        expect(b.idAtVisIx(2)).toBe('2:1')
      } finally {
        b.deinit()
      }

      // Restore as the author preserves next_seq.
      const c = await replicaOf(1)
      try {
        expect(c.restore(snap)).toBe(true)
        insert(c, 2, '!')
        expect(c.idAtVisIx(2)).toBe('1:5')

        // A malformed body fails and leaves the engine untouched.
        const bad = /** @type {Uint8Array} */ (snap.slice())
        bad[0] ^= 1
        expect(c.restore(bad)).toBe(false)
        expect(c.readCrdtError()).not.toBeNull()
        expect(c.render()).toBe('ac!')
      } finally {
        c.deinit()
      }
    } finally {
      a.deinit()
    }
  })

  test('loadHistory enables unapply across a restored snapshot boundary', async () => {
    const a = await replicaOf(1)
    try {
      const f1 = /** @type {Uint8Array} */ (insert(a, 0, 'abc'))
      const f2 = /** @type {Uint8Array} */ (hide(a, 1, 1))
      const snap = /** @type {Uint8Array} */ (a.snapshot())
      const log = new Uint8Array(f1.length + f2.length)
      log.set(f1, 0)
      log.set(f2, f1.length)

      const b = await replicaOf(2)
      try {
        expect(b.restore(snap)).toBe(true)
        expect(b.render()).toBe('ac')
        expect(b.unapply(1)).toBe(false)
        expect(b.readCrdtError()?.name).toBe('need_history')
        expect(b.loadHistory(log)).toBe(2)
        expect(b.unapply(1)).toBe(1) // hide
        expect(b.render()).toBe('abc')
        expect(b.unapply(1)).toBe(1) // insert
        expect(b.render()).toBe('')
        expect(b.unapply(1)).toBe(false)
        expect(b.readCrdtError()?.name).toBe('parse_error') // E_BAD_UNWIND
      } finally {
        b.deinit()
      }
    } finally {
      a.deinit()
    }
  })

  test('addrOf and renderAt are read-only historical views', async () => {
    const a = await replicaOf(1)
    try {
      insert(a, 0, 'abc')
      const early = a.addrOf()
      expect(early).toBe('[[1,3]]')
      hide(a, 1, 1)
      const late = a.addrOf()
      expect(late).toBe('[[1,4]]')
      expect(late).not.toBe(early)

      const before = a.snapshot()
      expect(a.renderAt(/** @type {string} */ (early))).toBe('abc')
      expect(a.renderAt(/** @type {string} */ (late))).toBe('ac')
      expect(a.renderAt(/** @type {string} */ (early), '1:2', '1:3')).toBe('bc')
      expect(a.renderAt(/** @type {string} */ (early), '1:3', '1:2')).toBeNull()
      expect(a.renderAt(/** @type {string} */ (early), '9:9', '1:3')).toBeNull()
      expect(a.addrOf('1:1', '1:2')).toBe('[[1,4]]')
      expect(a.addrOf('1:1', '1:1')).toBe('[[1,1]]')
      expect(a.addrOf('1:3', '1:1')).toBeNull()
      expect(a.addrOf('9:9', '1:1')).toBeNull()
      expect(a.renderAt('not-an-address')).toBe('')
      expect(a.snapshot()).toEqual(before)
    } finally {
      a.deinit()
    }
  })
})

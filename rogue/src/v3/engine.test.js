// @ts-check
//
// Engine-level tests for the v3 adapter: two engines are two replicas, and they
// only ever see each other through encoded frames — the same way sync.js talks
// to the wire. No DOM here; the DOM/sync integration tests come with the ported
// fuzz.
import { describe, test, expect } from 'vitest'
import { createEngine, packId, splitId } from './engine.js'

/** @param {number} replica */
const replicaOf = (replica) => createEngine({ replica, capacity: 64 })

describe('v3 engine', () => {
  test('local edits render, and the emitted frame rebuilds another replica', async () => {
    const a = await replicaOf(1)
    const b = await replicaOf(2)
    try {
      const f1 = a.insert(0, 'hello ')
      const f2 = a.insert(6, 'world')
      expect(a.render()).toBe('hello world')
      expect(a.visLen()).toBe(11)

      expect(b.merge(f1)).toBe(1)
      expect(b.merge(f2)).toBe(1)
      expect(b.render()).toBe('hello world')
      expect(b.visLen()).toBe(11)
    } finally {
      a.dispose()
      b.dispose()
    }
  })

  test('a local edit on one replica converges on the other', async () => {
    const a = await replicaOf(1)
    const b = await replicaOf(2)
    try {
      const f1 = a.insert(0, 'cat')
      expect(b.merge(f1)).toBe(1)

      const f2 = b.insert(3, 's')
      expect(b.render()).toBe('cats')
      expect(a.merge(f2)).toBe(1)
      expect(a.render()).toBe(b.render())
    } finally {
      a.dispose()
      b.dispose()
    }
  })

  test('a hide round-trips as a frame and is reversible', async () => {
    const a = await replicaOf(1)
    const b = await replicaOf(2)
    try {
      const f1 = a.insert(0, 'abcdef')
      expect(b.merge(f1)).toBe(1)

      const f2 = b.hide(1, 2)
      expect(b.render()).toBe('adef')
      expect(a.merge(f2)).toBe(1)
      expect(a.render()).toBe('adef')

      // Redelivery is a no-op, not a second edit.
      expect(a.merge(f2)).toBe(1)
      expect(a.render()).toBe('adef')
    } finally {
      a.dispose()
      b.dispose()
    }
  })

  test('a payload with a missing dependency parks, and does not partially apply', async () => {
    const a = await replicaOf(1)
    const b = await replicaOf(2)
    try {
      const f1 = a.insert(0, 'seed')
      // b never saw f1, so the insert anchored to nil still needs its dep.
      const anchored = a.insert(4, '!')
      const r = b.apply(anchored)
      expect(r.outcome).toBe('park')
      expect(r.error?.name).toBe('missing_dep')
      expect(b.render()).toBe('')
      expect(b.visLen()).toBe(0)

      // Once the dep arrives the parked payload applies.
      expect(b.merge(f1)).toBe(1)
      expect(b.merge(anchored)).toBe(1)
      expect(b.render()).toBe('seed!')
    } finally {
      a.dispose()
      b.dispose()
    }
  })

  test('ids round-trip and the cursor helpers skip hidden runs', async () => {
    const a = await replicaOf(1)
    try {
      a.insert(0, 'abcd')
      const first = a.idAt(0)
      const last = a.idAt(3)
      expect(a.visIx(first)).toBe(0)
      expect(a.visIx(last)).toBe(3)
      expect(a.prevVisId(first)).toBe(0n)
      expect(a.nextVisId(last)).toBe(0n)
      expect(a.nextVisId(first)).toBe(packId(1, 2))

      // Hide b,c: the neighbours jump the gap and the hidden ids have no index.
      a.hide(1, 2)
      expect(a.visLen()).toBe(2)
      expect(a.visIx(packId(1, 2))).toBeNull()
      expect(a.nextVisId(first)).toBe(last)
      expect(a.prevVisId(last)).toBe(first)

      const round = splitId(first)
      expect(round).toEqual({ replica: 1, seq: 1 })
    } finally {
      a.dispose()
    }
  })

  test('ranged render is inclusive and refuses unknown endpoints', async () => {
    const a = await replicaOf(1)
    try {
      a.insert(0, 'abcdef')
      const start = a.idAt(1)
      const end = a.idAt(3)
      expect(a.renderRange(start, end)).toBe('bcd')
      expect(a.renderRange(a.idAt(3), a.idAt(1))).toBe('')
      expect(a.renderRange(start, packId(9, 9))).toBe('')
    } finally {
      a.dispose()
    }
  })

  test('op bounds locate a payload before it is applied', async () => {
    const a = await replicaOf(1)
    const b = await replicaOf(2)
    try {
      const f1 = a.insert(0, 'abc')
      expect(b.merge(f1)).toBe(1)
      // The next local edit on a is predicted against b's doc.
      const f2 = a.insert(1, 'X')
      const bounds = b.opBounds(f2)
      expect(bounds).not.toBeNull()
      expect(bounds?.minIx).toBe(0)
      expect(bounds?.maxIx).toBe(1)
    } finally {
      a.dispose()
      b.dispose()
    }
  })

  test('revertTail unwinds whole payloads, and unapply is exact', async () => {
    const a = await replicaOf(1)
    try {
      const f1 = a.insert(0, 'one')
      const f2 = a.insert(3, 'two')
      expect(a.render()).toBe('onetwo')
      expect(a.revertTail(1)).toBe(1)
      expect(a.render()).toBe('one')
      expect(a.revertTail(1)).toBe(1)
      expect(a.render()).toBe('')
      expect(() => a.unapplyEvents(1)).toThrow()

      // The unwound payloads still apply from their frames.
      expect(a.merge(f1)).toBe(1)
      expect(a.merge(f2)).toBe(1)
      expect(a.render()).toBe('onetwo')
    } finally {
      a.dispose()
    }
  })

  test('show re-reveals hidden ids (undo as edit)', async () => {
    const a = await replicaOf(1)
    const b = await replicaOf(2)
    try {
      const f1 = a.insert(0, 'abc')
      const bId = a.idAt(1)
      const f2 = a.hide(1, 1)
      const f3 = a.show([{ id: bId, len: 1 }])
      expect(a.render()).toBe('abc')

      // The compensating op is an ordinary op: a peer replays the whole history.
      expect(b.merge(f1)).toBe(1)
      expect(b.merge(f2)).toBe(1)
      expect(b.render()).toBe('ac')
      expect(b.merge(f3)).toBe(1)
      expect(b.render()).toBe('abc')
    } finally {
      a.dispose()
      b.dispose()
    }
  })
})

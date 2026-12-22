// @vitest-environment jsdom
//
// Shell-level snapshot behaviour on a v3 RogueNode: a restore replaces the
// whole document, so anything parked against the old state must go with it.
import { describe, it, expect, afterEach } from 'vitest'
import { createRogueNode } from '../sync.js'
import { createEngine } from './engine.js'

afterEach(() => {
  document.body.innerHTML = ''
})

describe('v3 node snapshot', () => {
  it('skipOp folds a rejected unit into the fold without content', async () => {
    const el = document.createElement('div')
    el.setAttribute('contenteditable', 'true')
    document.body.appendChild(el)
    const node = await createRogueNode({ element: el, format: 'v3', replicaId: 9 })

    const a = await createEngine({ replica: 1, capacity: 64 })
    const b = await createEngine({ replica: 2, capacity: 64 })
    const d = await createEngine({ replica: 4, capacity: 64 })
    try {
      a.beginBatch()
      a.writeTextAt(0, 'a')
      expect(a.insert(0, 0, 2)).toBe(true)
      const fa = /** @type {Uint8Array} */ (a.commitBatch())
      expect(b.merge(fa)).toBe(1)
      b.beginBatch()
      b.writeTextAt(0, 'b')
      expect(b.insert(1, 0, 2)).toBe(true)
      const fb = /** @type {Uint8Array} */ (b.commitBatch())
      expect(d.merge(fa)).toBe(1)
      expect(d.merge(fb)).toBe(1)
      d.beginBatch()
      d.writeTextAt(0, 'x')
      expect(d.insert(0, 0, 2)).toBe(true)
      const fd = /** @type {Uint8Array} */ (d.commitBatch()) // deps include fb

      expect(node.mergeOp(fa)).toBe('applied')
      // The rejected unit: skipped as a ghost — same text, event applied.
      expect(node.skipOp(fb)).toBe('applied')
      expect(node.getString()).toBe('a')
      // A later unit depending on the skipped event still applies.
      expect(node.mergeOp(fd)).toBe('applied')
      expect(node.getString()).toBe('xa')
      // Redelivery is a no-op.
      expect(node.skipOp(fb)).toBe('applied')
      expect(node.getString()).toBe('xa')
      expect(node.stats().ops).toBe(3)
    } finally {
      a.deinit()
      b.deinit()
      d.deinit()
    }
  })

  it('a v3 unit that fails validation is folded as a ghost and reported', async () => {
    const el = document.createElement('div')
    el.setAttribute('contenteditable', 'true')
    document.body.appendChild(el)
    /** @type {string[]} */
    const rejected = []
    const node = await createRogueNode({
      element: el,
      format: 'v3',
      replicaId: 9,
      validateHtml: (html) => !html.includes('BAD'),
      onRejectOps: (gids) => rejected.push(...gids),
    })

    const a = await createEngine({ replica: 1, capacity: 64 })
    const b = await createEngine({ replica: 2, capacity: 64 })
    try {
      a.beginBatch()
      a.writeTextAt(0, 'ok')
      expect(a.insert(0, 0, 4)).toBe(true)
      const f1 = /** @type {Uint8Array} */ (a.commitBatch())
      expect(node.mergeOp(f1)).toBe('applied')
      expect(node.getString()).toBe('ok')

      expect(b.merge(f1)).toBe(1)
      b.beginBatch()
      b.writeTextAt(0, 'BAD')
      expect(b.insert(2, 0, 6)).toBe(true)
      const f2 = /** @type {Uint8Array} */ (b.commitBatch())

      // Its render is rejected: the unit folds as a ghost (no content), counts
      // as applied, and the verdict is reported.
      expect(node.mergeOp(f2)).toBe('applied')
      expect(node.getString()).toBe('ok')
      expect(rejected).toEqual(['2:1'])

      // A later unit whose dep is the rejected event still applies.
      b.beginBatch()
      b.writeTextAt(0, 'z')
      expect(b.insert(0, 0, 2)).toBe(true)
      const f3 = /** @type {Uint8Array} */ (b.commitBatch())
      expect(node.mergeOp(f3)).toBe('applied')
      expect(node.getString()).toBe('zok')
      expect(node.stats().ops).toBe(3)
    } finally {
      a.deinit()
      b.deinit()
    }
  })

  it('recoverLoad keeps a skip-set ghost skipped instead of re-applying its content', async () => {
    const el = document.createElement('div')
    el.setAttribute('contenteditable', 'true')
    document.body.appendChild(el)
    const node = await createRogueNode({
      element: el,
      format: 'v3',
      replicaId: 9,
      validateHtml: (html) => !html.includes('BAD'),
    })

    const a = await createEngine({ replica: 1, capacity: 64 })
    const b = await createEngine({ replica: 2, capacity: 64 })
    const g = await createEngine({ replica: 3, capacity: 64 })
    try {
      a.beginBatch()
      a.writeTextAt(0, 'ok')
      expect(a.insert(0, 0, 4)).toBe(true)
      const f1 = /** @type {Uint8Array} */ (a.commitBatch())
      expect(b.merge(f1)).toBe(1)
      b.beginBatch()
      b.writeTextAt(0, 'BAD')
      expect(b.insert(2, 0, 6)).toBe(true)
      const f2 = /** @type {Uint8Array} */ (b.commitBatch()) // invalid content
      expect(g.merge(f1)).toBe(1)
      expect(g.merge(f2)).toBe(1)
      g.beginBatch()
      g.writeTextAt(0, 'X')
      expect(g.insert(0, 0, 2)).toBe(true)
      const f3 = /** @type {Uint8Array} */ (g.commitBatch()) // ghost, newer than f2

      node.beginLoad()
      expect(node.mergeOp(f1)).toBe('applied')
      expect(node.mergeOp(f2)).toBe('applied') // loading: unvalidated
      expect(node.skipOp(f3)).toBe('applied') // a verdict: ghost tracked with skip
      node.endLoad() // render invalid -> recoverLoad ghosts f2 and replays f3
      expect(node.getString()).toBe('ok')
      expect(node.getString()).not.toContain('X')
    } finally {
      a.deinit()
      b.deinit()
      g.deinit()
    }
  })

  it('restore drops ops parked against the document it replaces', async () => {
    const el = document.createElement('div')
    el.setAttribute('contenteditable', 'true')
    document.body.appendChild(el)
    const node = await createRogueNode({ element: el, format: 'v3', replicaId: 9 })
    const snap = node.snapshot()
    expect(snap).toBeInstanceOf(Uint8Array)
    if (!snap) return

    // Replica 1 writes "ab" in one op; replica 2's insert depends on it, so the
    // child op parks on a node that has never seen replica 1's op.
    const a = await createEngine({ replica: 1, capacity: 64 })
    const b = await createEngine({ replica: 2, capacity: 64 })
    try {
      a.beginBatch()
      a.writeTextAt(0, 'ab')
      expect(a.insert(0, 0, 2)).toBe(true)
      const f1 = /** @type {Uint8Array} */ (a.commitBatch())
      expect(b.merge(f1)).toBe(1)
      b.beginBatch()
      b.writeTextAt(0, '!')
      expect(b.insert(1, 0, 2)).toBe(true)
      const f2 = /** @type {Uint8Array} */ (b.commitBatch())

      expect(node.mergeOp(f2)).toBe('parked')
      expect(node.stats().parked).toBe(1)

      expect(node.restore(snap)).toBe(true)
      expect(node.stats().parked).toBe(0)
    } finally {
      a.deinit()
      b.deinit()
    }
  })
})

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

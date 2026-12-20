// @ts-check
import { describe, it, expect } from 'vitest'
import { createRogueNode } from '../sync.js'

describe('format selection', () => {
  it('createRogueNode({ format: "v3" }) selects the v3 adapter', async () => {
    const el = document.createElement('div')
    const node = await createRogueNode({ element: el, format: 'v3', replicaId: 7 })
    try {
      expect(typeof node.snapshot).toBe('function')
      expect(typeof node.renderAt).toBe('function')
      expect(typeof node.addrOf).toBe('function')
    } finally {
      node.destroy()
      el.remove()
    }
  })
})

import { describe, it, expect, vi, afterEach } from 'vitest'
import { listSnapshots, fetchSnapshot, uploadSnapshot, deleteSnapshot, SNAPSHOT_FORMAT } from './snapshots.js'

const opts = {
  wsUrl: 'wss://sync.example.com/ws/doc-1',
  docId: 'doc-1',
  getToken: async () => 'tok',
  engineVersion: '0.9.0',
}

afterEach(() => vi.unstubAllGlobals())

describe('v3 snapshot REST helpers', () => {
  it('lists, uploads, fetches and deletes opaque snapshots', async () => {
    const meta = { id: 's1', size: 3, format: 'v3', epoch: 0, engine_version: '0.9.0', created_at: '', floors: { '1': 7 } }
    const fetchMock = vi.fn(async (url, init) => {
      if (init.method === 'GET' && !String(url).endsWith('/s1')) return { ok: true, json: async () => [meta] }
      if (init.method === 'POST') return { ok: true, json: async () => meta }
      if (init.method === 'GET') return { ok: true, arrayBuffer: async () => new Uint8Array([1, 2, 3]).buffer }
      return { ok: true }
    })
    vi.stubGlobal('fetch', fetchMock)

    expect(await listSnapshots(opts)).toEqual([meta])
    expect(await uploadSnapshot({ ...opts, floors: { '1': 7 }, bytes: new Uint8Array([1, 2, 3]) })).toEqual(meta)
    expect(SNAPSHOT_FORMAT).toBe('R3S1')
    expect(await fetchSnapshot({ ...opts, snapId: 's1' })).toEqual(new Uint8Array([1, 2, 3]))
    await deleteSnapshot({ ...opts, snapId: 's1' })

    expect(fetchMock.mock.calls.map((c) => [c[0], c[1].method])).toEqual([
      ['https://sync.example.com/docs/doc-1/snapshots', 'GET'],
      ['https://sync.example.com/docs/doc-1/snapshots?engine_version=0.9.0&floors=%7B%221%22%3A7%7D', 'POST'],
      ['https://sync.example.com/docs/doc-1/snapshots/s1', 'GET'],
      ['https://sync.example.com/docs/doc-1/snapshots/s1', 'DELETE'],
    ])
  })

  it('throws on non-ok responses', async () => {
    vi.stubGlobal('fetch', vi.fn(async () => ({ ok: false, status: 409 })))
    await expect(listSnapshots(opts)).rejects.toThrow('snapshot GET failed: 409')
  })
})

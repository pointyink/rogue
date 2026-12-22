// @ts-check
//
// Client helpers for the sync service's v3 snapshot REST surface
// (/docs/{id}/snapshots). Bodies are opaque snapshot bytes produced by the v3
// engine adapter (`node.crdt.snapshot()`), never parsed here.
import { syncBaseUrlFromWsUrl } from '../replica.js'

/** Snapshot body format (snapshot_codec magic). Uploaded in `engine_version`
 *  so clients only bootstrap from a snapshot they can decode. */
export const SNAPSHOT_FORMAT = 'R3S1'

/**
 * @typedef {{
 *   wsUrl: string,
 *   docId: string,
 *   getToken: () => Promise<string>,
 *   engineVersion?: string,
 *   floors?: Record<string, number>,
 * }} SnapshotOpts
 * @typedef {{
 *   id: string,
 *   size: number,
 *   format: string,
 *   epoch: number,
 *   engine_version: string,
 *   created_at: string,
 *   floors?: Record<string, number>,
 * }} SnapshotMeta
 */

/**
 * @param {SnapshotOpts} opts
 * @param {string} method
 * @param {string} [path]
 * @param {Uint8Array} [body]
 */
async function snapshotRequest(opts, method, path = '', body) {
  const token = await opts.getToken()
  const base = syncBaseUrlFromWsUrl(opts.wsUrl)
  const url = `${base}/docs/${encodeURIComponent(opts.docId)}/snapshots${path}`
  /** @type {Record<string, string>} */
  const headers = { Authorization: `Bearer ${token}` }
  if (body) headers['Content-Type'] = 'application/octet-stream'
  const res = await fetch(url, { method, headers, body: /** @type {any} */ (body) })
  if (!res.ok) throw new Error(`snapshot ${method} failed: ${res.status}`)
  return res
}

/** @param {SnapshotOpts} opts @returns {Promise<SnapshotMeta[]>} */
export async function listSnapshots(opts) {
  const res = await snapshotRequest(opts, 'GET')
  return res.json()
}

/** @param {SnapshotOpts & { snapId: string }} opts @returns {Promise<Uint8Array>} */
export async function fetchSnapshot(opts) {
  const res = await snapshotRequest(opts, 'GET', `/${encodeURIComponent(opts.snapId)}`)
  return new Uint8Array(await res.arrayBuffer())
}

/** @param {SnapshotOpts & { bytes: Uint8Array }} opts @returns {Promise<SnapshotMeta>} */
export async function uploadSnapshot(opts) {
  const params = []
  const version = opts.engineVersion ?? SNAPSHOT_FORMAT
  if (version) params.push(`engine_version=${encodeURIComponent(version)}`)
  if (opts.floors) params.push(`floors=${encodeURIComponent(JSON.stringify(opts.floors))}`)
  const q = params.length ? `?${params.join('&')}` : ''
  const res = await snapshotRequest(opts, 'POST', q, opts.bytes)
  return res.json()
}

/** @param {SnapshotOpts & { snapId: string }} opts @returns {Promise<void>} */
export async function deleteSnapshot(opts) {
  await snapshotRequest(opts, 'DELETE', `/${encodeURIComponent(opts.snapId)}`)
}

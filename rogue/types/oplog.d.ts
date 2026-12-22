/**
 * Add an op to the pending queue. Called before the op is sent over the wire.
 * IndexedDB stores the Uint8Array via the structured-clone algorithm — no
 * encoding wrapper needed; survives reload as the original bytes.
 *
 * For v3 the row also carries the outer envelope `envSeq` once one has been
 * assigned (see `setEnvSeq`): the transport cursor is the client's, so a retry
 * re-sends the same envelope bytes and the server re-acks it instead of
 * storing a second envelope.
 * @param {string} docId
 * @param {string} id      group NodeId "r:s"
 * @param {Uint8Array} payload multi_op_v0 binary as emitted by the CRDT
 * @param {{ envSeq?: number }} [opts]
 */
export function enqueue(docId: string, id: string, payload: Uint8Array, opts?: {
    envSeq?: number;
}): Promise<void>;
/**
 * Record the outer envelope seq assigned to a queued v3 op, keeping the row's
 * place in the queue (`ts` untouched). No-op for an id that is no longer
 * queued (it was acked meanwhile). Idempotent.
 * @param {string} docId
 * @param {string} id
 * @param {number} envSeq
 */
export function setEnvSeq(docId: string, id: string, envSeq: number): Promise<void>;
/**
 * Drop a batch of ids in one transaction. Missing ids are no-ops.
 * @param {string} docId
 * @param {string[]} ids
 */
export function ackMany(docId: string, ids: string[]): Promise<void>;
/**
 * Drop a doc's pending ops (e.g. on doc delete) so they're never re-sent.
 * @param {string} docId
 */
export function clearDoc(docId: string): Promise<void>;
/**
 * Count the doc's unacked ops without materializing them. Cheaper than
 * `pendingFor(docId).length` for a recovery panel polling "N ops not sent".
 * @param {string} docId
 * @returns {Promise<number>}
 */
export function pendingCount(docId: string): Promise<number>;
/**
 * Return all unacked ops for a doc, oldest first.
 * Uses a range query on the compound key prefix — `[]` upper bound sorts
 * above any primitive, so this matches every `[docId, *]` entry.
 * @param {string} docId
 * @returns {Promise<{id: string, payload: Uint8Array, ts: number, envSeq?: number}[]>}
 */
export function pendingFor(docId: string): Promise<{
    id: string;
    payload: Uint8Array;
    ts: number;
    envSeq?: number;
}[]>;

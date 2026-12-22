/** @param {SnapshotOpts} opts @returns {Promise<SnapshotMeta[]>} */
export function listSnapshots(opts: SnapshotOpts): Promise<SnapshotMeta[]>;
/** @param {SnapshotOpts & { snapId: string }} opts @returns {Promise<Uint8Array>} */
export function fetchSnapshot(opts: SnapshotOpts & {
    snapId: string;
}): Promise<Uint8Array>;
/** @param {SnapshotOpts & { bytes: Uint8Array }} opts @returns {Promise<SnapshotMeta>} */
export function uploadSnapshot(opts: SnapshotOpts & {
    bytes: Uint8Array;
}): Promise<SnapshotMeta>;
/** @param {SnapshotOpts & { snapId: string }} opts @returns {Promise<void>} */
export function deleteSnapshot(opts: SnapshotOpts & {
    snapId: string;
}): Promise<void>;
/** Snapshot body format (snapshot_codec magic). Uploaded in `engine_version`
 *  so clients only bootstrap from a snapshot they can decode. */
export const SNAPSHOT_FORMAT: "R3S1";
export type SnapshotOpts = {
    wsUrl: string;
    docId: string;
    getToken: () => Promise<string>;
    engineVersion?: string;
    floors?: Record<string, number>;
};
export type SnapshotMeta = {
    id: string;
    size: number;
    format: string;
    epoch: number;
    engine_version: string;
    created_at: string;
    floors?: Record<string, number>;
};

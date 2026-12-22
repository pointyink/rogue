/**
 * @param {SyncClientOptions} options
 * @returns {SyncClient}
 */
export function createSyncClient({ wsUrl, docId, mergeOp, getToken, onStatus, onReady, onSyncStart, onProgress, onCommentChanged, onSuggestionChanged, onPresence, onDocDeleted, onRejections, onLimit, onSyncState, format, replicaId, persist, snapshot, restoreSnapshot, skipOp }: SyncClientOptions): SyncClient;
export type ApplyOutcome = "applied" | "parked" | "rejected" | "deferred";
/**
 * `persist` defaults to true: every merged op is appended to the IndexedDB doc
 * cache so a browser reload can resume offline. Server-side replicas that never
 * reload from local storage should pass false — the per-op cache writes dominate
 * cold-load time at scale, and the cache only grows for the process lifetime.
 */
export type SyncStatus = "connecting" | "connected" | "disconnected";
export type SyncClientOptions = {
    wsUrl: string;
    docId: string;
    mergeOp: (payload: Uint8Array) => (ApplyOutcome | void);
    getToken: () => Promise<string>;
    onStatus?: (status: SyncStatus) => void;
    onReady?: () => void;
    onSyncStart?: (bytes: number) => void;
    onProgress?: (progress: number) => void;
    onCommentChanged?: (info: {
        comment_id: string;
        op: string;
    }) => void;
    onSuggestionChanged?: (info: {
        suggestion_id: string;
        op: string;
    }) => void;
    onPresence?: (msg: {
        user_id?: string;
        cursor?: {
            start_id: string;
            end_id: string;
        };
        pointer?: {
            x: number;
            y: number;
        };
        visible?: boolean;
    }) => void;
    onDocDeleted?: (docId: string) => void;
    onLimit?: (info: {
        kind: string;
        level: "warning" | "exceeded";
        limit: number;
        used: number;
    }) => void;
    onRejections?: (gids: string[]) => void;
    onSyncState?: (state: any) => void;
    format?: "v2" | "v3";
    replicaId?: number;
    persist?: boolean;
    snapshot?: () => Uint8Array | null;
    restoreSnapshot?: (bytes: Uint8Array) => boolean;
    skipOp?: (payload: Uint8Array) => ApplyOutcome | void;
};
export type SyncClient = {
    send: (payload: Uint8Array) => void;
    reject: (gid: string) => void;
    sendPresence: (payload: {
        cursor?: {
            start_id: string;
            end_id: string;
        };
        pointer?: {
            x: number;
            y: number;
        };
        visible?: boolean;
    }) => void;
    sendDelete: () => void;
    destroy: () => void;
    isReady: () => boolean;
    pendingCount: () => Promise<number>;
    saveSnapshot: () => Promise<import("./v3/snapshots.js").SnapshotMeta | null>;
    snapshotUsed: () => import("./v3/snapshots.js").SnapshotMeta | null;
};

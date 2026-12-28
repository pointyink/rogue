/**
 * @param {SyncClientOptions} options
 * @returns {SyncClient}
 */
export function createSyncClient({ wsUrl, docId, mergeOp, getToken, onStatus, onReady, localFirst, onLocalReady, onSyncStart, onProgress, onCommentChanged, onSuggestionChanged, onPresence, onDocDeleted, onRejections, onLimit, onSyncState, format, replicaId, persist, snapshot, restoreSnapshot, skipOp }: SyncClientOptions): SyncClient;
export type ApplyOutcome = "applied" | "parked" | "rejected" | "deferred";
/**
 * `persist` defaults to true: every merged op is appended to the IndexedDB doc
 * cache so a browser reload can resume offline. Server-side replicas that never
 * reload from local storage should pass false — the per-op cache writes dominate
 * cold-load time at scale, and the cache only grows for the process lifetime.
 */
export type SyncStatus = "connecting" | "connected" | "disconnected";
/**
 * `localFirst` lets a host with a cached doc become usable without waiting for
 * the server: after the local replay (doc cache or restored snapshot) the client
 * calls `onLocalReady` (once per client) and then connects as usual. `onReady`
 * still fires when the socket's initial sync completes; edits made in between
 * go through the outbox and are replayed at `sync_done`, the same path as
 * editing while disconnected.
 *
 * Snapshots are probed only when the local cache is empty (a cold load): a
 * warm cache is replayed directly and the socket streams the tail, so a load
 * that has local content never pays the snapshot REST round trip.
 */
export type SyncClientOptions = {
    wsUrl: string;
    docId: string;
    mergeOp: (payload: Uint8Array) => (ApplyOutcome | void);
    getToken: () => Promise<string>;
    onStatus?: (status: SyncStatus) => void;
    onReady?: () => void;
    localFirst?: boolean;
    onLocalReady?: () => void;
    onSyncStart?: (bytes: number) => void;
    onProgress?: (progress: number) => void;
    onCommentChanged?: (info: {
        comment_id: string;
        op: string;
        thread?: any;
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
    flushPending: () => void;
    isReady: () => boolean;
    pendingCount: () => Promise<number>;
    saveSnapshot: () => Promise<import("./v3/snapshots.js").SnapshotMeta | null>;
    snapshotUsed: () => import("./v3/snapshots.js").SnapshotMeta | null;
};

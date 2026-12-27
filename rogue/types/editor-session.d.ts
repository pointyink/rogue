/**
 * The editor surface a host adapts for the shared session. Host-specific.
 * @typedef {{
 *   element: HTMLElement,
 *   doc: Document,
 *   win: Window,
 *   serializeNode: import('./dom_rope.js').SerializeNode,
 *   omitNode: import('./dom_rope.js').OmitNode,
 *   unwrapNode: import('./dom_rope.js').UnwrapNode,
 *   opaqueNode?: import('./dom_rope.js').OpaqueNode,
 *   setMode: (mode: 'design' | 'readonly') => void,
 *   getCollapsedSelection: () => { node: Node, offset: number } | null,
 *   getSelectionRange: () => import('./comments.js').DomRange | null,
 *   onClick: (handler: () => void) => void,
 * }} EditorSurface
 */
/**
 * @typedef {EditorSurface & {
 *   paste?: false | object,
 *   wsUrl?: string,
 *   docId?: string,
 *   getToken?: () => Promise<string>,
 *   isNewDoc?: boolean,
 *   readOnly?: boolean,
 *   format?: 'v2' | 'v3',
 *   localFirst?: boolean,
 *   onLocalReady?: () => void,
 *   snapshotBootstrap?: boolean,
 *   createEngine?: (options: { replica: number, capacity?: number, onError?: (err: { type: number, name: string }) => void }) => Promise<any> | any,
 *   onSyncState?: (state: any) => void,
 *   onStatus?: (status: import('./sync-client.js').SyncStatus) => void,
 *   onProgress?: (progress: number) => void,
 *   onReady?: () => void,
 *   onCommit?: (payload: Uint8Array) => void,
 *   onOpTooLarge?: (bytes: number, limit: number) => void,
 *   onDocTooLarge?: () => void,
 *   onBadEdit?: (info: { html: string, normalized: string }) => void,
 *   onSyncStart?: (bytes: number) => void,
 *   sizeWarn?: { ops?: number, opBytes?: number, crdtBytes?: number },
 *   onSizeWarning?: (stats: import('./sync.js').NodeStats, key: 'ops' | 'opBytes' | 'crdtBytes') => void,
 *   onError?: (error: import('./crdt_error.js').CrdtError) => void,
 *   presence?: boolean,
 *   onDocDeleted?: (docId: string) => void,
 *   onLimit?: (info: { kind: string, level: 'warning' | 'exceeded', limit: number, used: number }) => void,
 *   comments?: {
 *     render?: (threads: import('./comments.js').ResolvedThread[]) => void,
 *     onClick?: (commentId: string) => void,
 *   },
 *   suggestions?: {
 *     render?: (suggestions: import('./suggestions.js').ResolvedSuggestion[]) => void,
 *     onClick?: (suggestionId: string) => void,
 *   },
 * }} EditorSessionOptions
 */
/**
 * Stand up a collaborative editing session against an editor host. Returns the
 * engine node and (if enabled) the comments/suggestions APIs.
 *
 * @param {EditorSessionOptions} options
 * @returns {Promise<{ node: import('./sync.js').RogueNode, comments: import('./comments.js').Comments | null, suggestions: import('./suggestions.js').Suggestions | null, presence: { subscribe: (fn: (peers: import('./presence.js').Peer[]) => void) => () => void, destroy: () => void } | null, deleteDoc: () => void, pendingCount: () => Promise<number>, saveSnapshot: () => Promise<import('./v3/snapshots.js').SnapshotMeta | null>, snapshotUsed: () => import('./v3/snapshots.js').SnapshotMeta | null }>}
 */
export function createEditorSession({ element, doc, win, serializeNode, omitNode, unwrapNode, opaqueNode, setMode, getCollapsedSelection, getSelectionRange, onClick, paste, wsUrl, docId, getToken, isNewDoc, readOnly, onStatus, onProgress, onReady, onCommit, onOpTooLarge, onDocTooLarge, onBadEdit, onSyncStart, sizeWarn, onSizeWarning, onError, onDocDeleted, onLimit, onSyncState, format, localFirst, onLocalReady, snapshotBootstrap, createEngine, presence: presenceOpt, comments: commentsOpt, suggestions: suggestionsOpt, }: EditorSessionOptions): Promise<{
    node: import("./sync.js").RogueNode;
    comments: import("./comments.js").Comments | null;
    suggestions: import("./suggestions.js").Suggestions | null;
    presence: {
        subscribe: (fn: (peers: import("./presence.js").Peer[]) => void) => () => void;
        destroy: () => void;
    } | null;
    deleteDoc: () => void;
    pendingCount: () => Promise<number>;
    saveSnapshot: () => Promise<import("./v3/snapshots.js").SnapshotMeta | null>;
    snapshotUsed: () => import("./v3/snapshots.js").SnapshotMeta | null;
}>;
/**
 * The editor surface a host adapts for the shared session. Host-specific.
 */
export type EditorSurface = {
    element: HTMLElement;
    doc: Document;
    win: Window;
    serializeNode: import("./dom_rope.js").SerializeNode;
    omitNode: import("./dom_rope.js").OmitNode;
    unwrapNode: import("./dom_rope.js").UnwrapNode;
    opaqueNode?: import("./dom_rope.js").OpaqueNode;
    setMode: (mode: "design" | "readonly") => void;
    getCollapsedSelection: () => {
        node: Node;
        offset: number;
    } | null;
    getSelectionRange: () => import("./comments.js").DomRange | null;
    onClick: (handler: () => void) => void;
};
export type EditorSessionOptions = EditorSurface & {
    paste?: false | object;
    wsUrl?: string;
    docId?: string;
    getToken?: () => Promise<string>;
    isNewDoc?: boolean;
    readOnly?: boolean;
    format?: "v2" | "v3";
    localFirst?: boolean;
    onLocalReady?: () => void;
    snapshotBootstrap?: boolean;
    createEngine?: (options: {
        replica: number;
        capacity?: number;
        onError?: (err: {
            type: number;
            name: string;
        }) => void;
    }) => Promise<any> | any;
    onSyncState?: (state: any) => void;
    onStatus?: (status: import("./sync-client.js").SyncStatus) => void;
    onProgress?: (progress: number) => void;
    onReady?: () => void;
    onCommit?: (payload: Uint8Array) => void;
    onOpTooLarge?: (bytes: number, limit: number) => void;
    onDocTooLarge?: () => void;
    onBadEdit?: (info: {
        html: string;
        normalized: string;
    }) => void;
    onSyncStart?: (bytes: number) => void;
    sizeWarn?: {
        ops?: number;
        opBytes?: number;
        crdtBytes?: number;
    };
    onSizeWarning?: (stats: import("./sync.js").NodeStats, key: "ops" | "opBytes" | "crdtBytes") => void;
    onError?: (error: import("./crdt_error.js").CrdtError) => void;
    presence?: boolean;
    onDocDeleted?: (docId: string) => void;
    onLimit?: (info: {
        kind: string;
        level: "warning" | "exceeded";
        limit: number;
        used: number;
    }) => void;
    comments?: {
        render?: (threads: import("./comments.js").ResolvedThread[]) => void;
        onClick?: (commentId: string) => void;
    };
    suggestions?: {
        render?: (suggestions: import("./suggestions.js").ResolvedSuggestion[]) => void;
        onClick?: (suggestionId: string) => void;
    };
};

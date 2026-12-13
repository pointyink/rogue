/**
 * Where the local caret should be drawn, in the coordinate space the host uses
 * for its overlay (page coordinates, so a scroll does not move it).
 * @param {Window} win
 * @param {{ startNode: Node, startOffset: number, endNode: Node, endOffset: number } | null} range
 * @returns {CaretRect | null}
 */
export function caretRect(win: Window, range: {
    startNode: Node;
    startOffset: number;
    endNode: Node;
    endOffset: number;
} | null): CaretRect | null;
/**
 * @param {{
 *   crdt: import('./comments.js').CrdtSurface,
 *   rope: import('./comments.js').RopeSurface,
 *   element: HTMLElement,
 *   doc: Document,
 *   win: Window,
 *   send: (payload: { cursor?: Cursor, visible?: boolean }) => void,
 * }} options
 */
export function createPresence({ crdt, rope, element, doc, win, send }: {
    crdt: import("./comments.js").CrdtSurface;
    rope: import("./comments.js").RopeSurface;
    element: HTMLElement;
    doc: Document;
    win: Window;
    send: (payload: {
        cursor?: Cursor;
        visible?: boolean;
    }) => void;
}): {
    /** Feed a server-stamped presence envelope in. @param {any} msg */
    receive(msg: any): void;
    /** @param {(peers: Peer[]) => void} fn @returns {() => void} unsubscribe */
    subscribe(fn: (peers: Peer[]) => void): () => void;
    /** Re-emit the current peers (the host calls this on scroll/resize). */
    refresh: () => void;
    destroy(): void;
};
/** @typedef {{ start_id: string, end_id: string, after?: boolean }} Cursor */
/** @typedef {ReturnType<typeof createPresence>} Presence */
/** @typedef {{ left: number, top: number, height: number }} CaretRect */
/**
 * @typedef {{
 *   userId: string,
 *   cursor: Cursor,
 *   range: { startNode: Node, startOffset: number, endNode: Node, endOffset: number } | null,
 *   rect: CaretRect | null,
 *   at: number,
 * }} Peer
 */
/** How long a caret waits after the selection changes before it is sent. */
export const SEND_DEBOUNCE_MS: 120;
/** A peer that has not spoken for this long is gone (closed tab, no frame). */
export const PEER_TTL_MS: 10000;
export type Cursor = {
    start_id: string;
    end_id: string;
    after?: boolean;
};
export type Presence = ReturnType<typeof createPresence>;
export type CaretRect = {
    left: number;
    top: number;
    height: number;
};
export type Peer = {
    userId: string;
    cursor: Cursor;
    range: {
        startNode: Node;
        startOffset: number;
        endNode: Node;
        endOffset: number;
    } | null;
    rect: CaretRect | null;
    at: number;
};

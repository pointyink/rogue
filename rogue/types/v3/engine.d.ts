/**
 * Create and initialize a v3 engine. Same options object as `createV2Engine`.
 *
 * @param {{
 *   replica: number,
 *   capacity?: number,
 *   onError?: (err: { type: number, name: string }) => void,
 * }} options
 */
export function createEngine({ replica, capacity, onError }: {
    replica: number;
    capacity?: number;
    onError?: (err: {
        type: number;
        name: string;
    }) => void;
}): Promise<{
    idAt: (ix: number) => string | null;
    visIx: (id: string) => number | null;
    prevVis: (id: string) => string | null;
    nextVis: (id: string) => string | null;
    renderText(): string;
    beginBatch(): void;
    /** @param {number} byteOffset @param {string} text @returns {number} bytes */
    writeTextAt(byteOffset: number, text: string): number;
    /** @param {number} pos @param {number} bufOff @param {number} byteLen */
    insert(pos: number, bufOff: number, byteLen: number): boolean;
    /** @param {number} pos @param {number} len */
    hide(pos: number, len: number): boolean;
    /** @returns {Uint8Array | -1 | 0} */
    commitBatch(): Uint8Array | -1 | 0;
    readCrdtError(): {
        type: number;
        name: string;
    } | null;
    /**
     * The shell's payload id: the first op's id and the unit rank, read from
     * the fixed unit header. The rank is the serialized order key the shell
     * sorts payloads by. A malformed payload yields zeros; `merge` rejects it.
     * @param {Uint8Array} payload
     */
    payloadGid(payload: Uint8Array): {
        replica: number;
        seq: number;
        rank: number;
    };
    setDebugLogging(): void;
    setAuthor(): never;
    /** @param {number} nodes */
    reserve(nodes: number): void;
    usedBytes(): any;
    deinit(): void;
    dispose(): void;
    /**
     * Undo the newest op of this replica below `cursor` (null = from the top)
     * as a fresh compensating op. Returns its payload and the next cursor, or
     * null when there is nothing to undo.
     * @param {string | null} cursor
     * @returns {{ payload: Uint8Array, nextCa: string | null } | null}
     */
    undo(cursor: string | null): {
        payload: Uint8Array;
        nextCa: string | null;
    } | null;
    /**
     * Redo the op named by `cursor` as a fresh op. Returns its payload and the
     * next cursor, or null when there is nothing to redo.
     * @param {string | null} cursor
     * @returns {{ payload: Uint8Array, nextCa: string | null } | null}
     */
    redo(cursor: string | null): {
        payload: Uint8Array;
        nextCa: string | null;
    } | null;
    /** @param {string} [startId] @param {string} [endId] @returns {string | null} */
    render(startId?: string, endId?: string): string | null;
    /**
     * Read-only historical render at a content address (the JSON string from
     * `addrOf`). Returns null for a stale/unknown range or unknown id, like
     * `render`, and `''` on a real failure.
     * @param {string} addr
     * @param {string} [startId]
     * @param {string} [endId]
     */
    renderAt(addr: string, startId?: string, endId?: string): string | null;
    /** v3 undo cursors are event ids; keep `head` null so undo starts from the top. */
    head(): null;
    /**
     * Content address of the whole doc (or the inclusive range when both ids
     * are given) as JSON `[[replica,seq],...]`.
     * @param {string} [startId]
     * @param {string} [endId]
     * @returns {string | null}
     */
    addrOf(startId?: string, endId?: string): string | null;
    /** @param {Uint8Array} payload @returns {{ minIx: number, maxIx: number } | null} */
    visIxBounds(payload: Uint8Array): {
        minIx: number;
        maxIx: number;
    } | null;
    /** @param {number} ix @returns {string | null} */
    idAtVisIx(ix: number): string | null;
    /** @param {string} id @returns {number | null} */
    visIxOf(id: string): number | null;
    /** @param {string} id @returns {string | null} */
    nextVisId(id: string): string | null;
    /** @param {string} id @returns {string | null} */
    prevVisId(id: string): string | null;
    visLen(): any;
    /** @param {Uint8Array} payload @returns {number} 1 applied, 0 park, -1 drop */
    merge(payload: Uint8Array): number;
    /** Fold a rejected payload as a bookkeeping-only ghost: its event ids and
     *  ranks stay in the fold (deps, canonical order) with no content applied
     *  and no render/validation. Returns true on success (including a
     *  redelivery, where the engine reports 0 events). @param {Uint8Array} payload */
    skip(payload: Uint8Array): boolean;
    /** Full-document snapshot as opaque bytes, or null on failure. */
    snapshot(): Uint8Array<ArrayBufferLike> | null;
    /**
     * Replace the document with a snapshot previously produced by `snapshot`.
     * Keeps the engine's replica id; ledger state resets. @param {Uint8Array} bytes
     * @returns {boolean}
     */
    restore(bytes: Uint8Array): boolean;
    /**
     * Load the restored snapshot's origin ops from concatenated units so
     * `unapply` can cross the snapshot boundary. Returns the loaded event count,
     * or false on failure. @param {Uint8Array} payload
     * @returns {number | false}
     */
    loadHistory(payload: Uint8Array): number | false;
    /** Un-apply exactly `events` applied events (low-level; `revertTail` counts units). @param {number} events @returns {number | false} */
    unapply(events: number): number | false;
    /** @param {number} k @returns {number} payload units reverted */
    revertTail(k: number): number;
    /** @param {{ startCrdtId: (string|null), endCrdtId: (string|null) }} region */
    contentRange(region: {
        startCrdtId: (string | null);
        endCrdtId: (string | null);
    }): {
        startId: string;
        endId: string;
    } | null;
}>;
/** @param {{ replica: number, seq: number }} id */
export function formatId(id: {
    replica: number;
    seq: number;
}): string;
/**
 * @param {string} id
 * @returns {{ replica: number, seq: number } | null}
 */
export function parseId(id: string): {
    replica: number;
    seq: number;
} | null;
/** @param {{ replica: number, seq: number }} id */
export function packId(id: {
    replica: number;
    seq: number;
}): bigint;
/**
 * @param {bigint} packed
 * @returns {{ replica: number, seq: number } | null}
 */
export function unpackId(packed: bigint): {
    replica: number;
    seq: number;
} | null;

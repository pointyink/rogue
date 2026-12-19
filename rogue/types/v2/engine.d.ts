/**
 * Create and initialize a v2 engine. Same options object as the v3 engine, so
 * `createRogueNode({ createEngine })` can be handed either.
 *
 * @param {{ onError?: (err: { type: number, name: string }) => void, replica: number, capacity?: number }} options
 */
export function createV2Engine({ onError, replica, capacity }: {
    onError?: (err: {
        type: number;
        name: string;
    }) => void;
    replica: number;
    capacity?: number;
}): Promise<{
    /** @param {number} ix @returns {string | null} */
    idAt(ix: number): string | null;
    /** @param {string} id @returns {number | null} */
    visIx(id: string): number | null;
    /** @param {string} id @returns {string | null} */
    prevVis(id: string): string | null;
    /** @param {string} id @returns {string | null} */
    nextVis(id: string): string | null;
    /** Render the doc, or the inclusive range between two node ids. Returns
     *  null if a scoped render hits a stale fencepost id (caller should fall
     *  back to a full-doc diff) — an empty string on a real render failure. */
    /** @param {string} [startId] @param {string} [endId] */
    render(startId?: string, endId?: string): string | null;
    /** Render the doc (or a range) at a historical content address. */
    /** @param {string} addr @param {string} [startId] @param {string} [endId] */
    renderAt(addr: string, startId?: string, endId?: string): string | null;
    /** The content address of the doc or a range. */
    /** @param {string} [startId] @param {string} [endId] */
    addrOf(startId?: string, endId?: string): string | null;
    /** The two visible neighbours bracketing a payload's content — valid before
     *  applying and after. @param {Uint8Array} payload */
    visIxBounds(payload: Uint8Array): {
        minIx: number;
        maxIx: number;
    } | null;
    /** The node id at a vis index, as "r:s". @param {number} ix */
    /** @param {number} ix @returns {string | null} */
    idAtVisIx(ix: number): string | null;
    /** The vis index of a node id, or null if not visible. @param {string} id */
    /** @param {string} id @returns {number | null} */
    visIxOf(id: string): number | null;
    /** The visible node id after `id`, or null past the end. */
    /** @param {string} id @returns {string | null} */
    nextVisId(id: string): string | null;
    /** The visible node id before `id`, or null past the start. */
    /** @param {string} id @returns {string | null} */
    prevVisId(id: string): string | null;
    visLen(): any;
    /** @param {Uint8Array} payload
     *  @returns {number} 1 = applied, 0 = parkable, -1 = permanently malformed */
    merge(payload: Uint8Array): number;
    /** @param {number} k @returns {number} groups actually reverted */
    /** @param {number} k @returns {number} */
    revertTail(k: number): number;
    /** Step inward from a captured region's outside brackets to the ids of the
     *  region's *current* content (post-mutation). */
    /** @param {{ startCrdtId: (string|null), endCrdtId: (string|null) }} region */
    contentRange(region: {
        startCrdtId: (string | null);
        endCrdtId: (string | null);
    }): {
        startId: string;
        endId: string;
    } | null;
    deinit(): void;
    /** @param {boolean} on */
    setDebugLogging(on: boolean): void;
    /** @param {number} author @returns {boolean} */
    setAuthor(author: number): boolean;
    /** @param {number} nodes */
    reserve(nodes: number): void;
    usedBytes(): any;
    /** The document head as a content-address JSON string. */
    head: () => string;
    /** Invert the op at `ca`. @param {string | null} ca */
    undo(ca: string | null): {
        payload: Uint8Array<ArrayBufferLike>;
        nextCa: string;
    } | null;
    /** Invert the next op past `ca`. @param {string} ca */
    /** @param {string} ca */
    redo(ca: string): {
        payload: Uint8Array<ArrayBufferLike>;
        nextCa: string;
    } | null;
    beginBatch(): void;
    /** @param {number} pos @param {number} len @returns {boolean} */
    hide(pos: number, len: number): boolean;
    /** Write UTF-16 text into in_buf for the next `insert`. */
    /** @param {number} byteOffset @param {string} text @returns {number} */
    writeTextAt(byteOffset: number, text: string): number;
    /** @param {number} pos @param {number} byteOffset @param {number} byteLen @returns {boolean} */
    insert(pos: number, byteOffset: number, byteLen: number): boolean;
    /** @returns {Uint8Array | -1 | 0} the committed payload, -1 on merge
     *  failure, 0 when nothing was committed (falsy, as the shell expects). */
    commitBatch(): Uint8Array | -1 | 0;
    readCrdtError: () => {
        type: number;
        name: string;
    } | null;
    renderText: () => string;
    /**
     * The shell's payload id: v2's group header (replica u16 + seq u32 at the
     * start of the multi_op envelope).
     * @param {Uint8Array} payload
     */
    payloadGid(payload: Uint8Array): {
        replica: number;
        seq: number;
    };
}>;

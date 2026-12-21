/**
 * @typedef {{ replica: number, startSeq: number, rank: number, opCount: number, depsLen: number }} UnitHeader
 */
/**
 * Read the header of the unit at the start of `bytes`. Returns null when the
 * bytes are not a v3 unit header (wrong magic/version/flags, truncated, or
 * zeros in a required field). Does not decode ops; the engine does that.
 * @param {Uint8Array} bytes
 * @returns {UnitHeader | null}
 */
export function readUnitHeader(bytes: Uint8Array): UnitHeader | null;
/**
 * First op's id and the unit rank; the shell's cache key and sort key.
 * @param {Uint8Array} bytes
 * @returns {{ replica: number, seq: number, rank: number } | null}
 */
export function unitGid(bytes: Uint8Array): {
    replica: number;
    seq: number;
    rank: number;
} | null;
export const MAGIC: 82;
export const VERSION: 2;
export const HEADER_SIZE: 14;
export const MAX_DEPS: 64;
export type UnitHeader = {
    replica: number;
    startSeq: number;
    rank: number;
    opCount: number;
    depsLen: number;
};

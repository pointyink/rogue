/**
 * @typedef {{ replica: number, envSeq: number, epoch?: number, body: Uint8Array }} EnvelopeInput
 * @typedef {{ replica: number, envSeq: number, epoch: number, body: Uint8Array }} Envelope
 */
/**
 * @param {EnvelopeInput} env
 * @returns {Uint8Array}
 */
export function encodeEnvelope({ replica, envSeq, epoch, body }: EnvelopeInput): Uint8Array;
/**
 * @param {Uint8Array} bytes
 * @returns {Envelope | null}
 */
export function decodeEnvelope(bytes: Uint8Array): Envelope | null;
/** @param {{ replica: number, envSeq: number }} env */
export function envelopeAddress(env: {
    replica: number;
    envSeq: number;
}): string;
/** @param {string} addr @returns {{ replica: number, seq: number } | null} */
export function parseAddress(addr: string): {
    replica: number;
    seq: number;
} | null;
export const HEADER_SIZE: 32;
export const MAGIC0: 82;
export const MAGIC1: 51;
export const MAGIC2: 69;
export const MAGIC3: 49;
export const ADDRESSING_BATCH: "batch";
export type EnvelopeInput = {
    replica: number;
    envSeq: number;
    epoch?: number;
    body: Uint8Array;
};
export type Envelope = {
    replica: number;
    envSeq: number;
    epoch: number;
    body: Uint8Array;
};

// @ts-check
import { describe, test, expect } from 'vitest'
import { encodeEnvelope, decodeEnvelope, envelopeAddress, parseAddress, HEADER_SIZE } from './envelope.js'

describe('v3 envelope codec', () => {
  test('round-trips header and opaque body', () => {
    const body = new Uint8Array([1, 2, 3, 4])
    const bytes = encodeEnvelope({ replica: 5, envSeq: 9, body })
    expect(HEADER_SIZE).toBe(12)
    expect([...bytes.slice(0, 4)]).toEqual([0x52, 0x33, 0x45, 0x32]) // R3E2
    expect(bytes.slice(HEADER_SIZE)).toEqual(body)
    const env = decodeEnvelope(bytes)
    expect(env).toEqual({ replica: 5, envSeq: 9, body })
    if (!env) return
    expect(envelopeAddress(env)).toBe('5:9')
    expect(parseAddress('5:9')).toEqual({ replica: 5, seq: 9 })
    expect(parseAddress('0:9')).toBeNull()
    expect(parseAddress('5:0')).toBeNull()
    expect(parseAddress('')).toBeNull()
  })

  test('rejects malformed envelopes', () => {
    const body = new Uint8Array([1, 2, 3])
    const good = encodeEnvelope({ replica: 5, envSeq: 9, body })
    expect(decodeEnvelope(good.slice(0, 10))).toBeNull()
    expect(decodeEnvelope(good.slice(0, HEADER_SIZE))).toBeNull() // empty body
    const badMagic = good.slice(); badMagic[3] = 0x31 // R3E1
    expect(decodeEnvelope(badMagic)).toBeNull()
    const badFlags = good.slice(); new DataView(badFlags.buffer).setUint16(6, 1, true)
    expect(decodeEnvelope(badFlags)).toBeNull()
    expect(decodeEnvelope(new Uint8Array(0))).toBeNull()
    expect(() => encodeEnvelope({ replica: 0, envSeq: 1, body })).toThrow()
    expect(() => encodeEnvelope({ replica: 1, envSeq: 0, body })).toThrow()
    expect(() => encodeEnvelope({ replica: 1, envSeq: 1, body: new Uint8Array() })).toThrow()
  })
})

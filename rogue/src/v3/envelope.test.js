import { describe, test, expect } from 'vitest'
import { encodeEnvelope, decodeEnvelope, envelopeAddress, parseAddress } from './envelope.js'

describe('v3 envelope codec', () => {
  test('round-trips header and opaque body', () => {
    const body = new Uint8Array([1, 2, 3, 255])
    const bytes = encodeEnvelope({ replica: 5, envSeq: 9, epoch: 3, body })
    expect([...bytes.slice(0, 4)]).toEqual([0x52, 0x33, 0x45, 0x31])
    const env = decodeEnvelope(bytes)
    expect(env).toEqual({ replica: 5, envSeq: 9, epoch: 3, body })
    expect(envelopeAddress({ replica: 5, envSeq: 9 })).toBe('5:9')
    expect(parseAddress('5:9')).toEqual({ replica: 5, seq: 9 })
    expect(parseAddress('bad')).toBeNull()
  })

  test('rejects malformed envelopes', () => {
    const body = new Uint8Array([1, 2, 3])
    const good = encodeEnvelope({ replica: 5, envSeq: 9, body })
    expect(decodeEnvelope(good.slice(0, 10))).toBeNull()
    const badMagic = good.slice(); badMagic[0] = 0
    expect(decodeEnvelope(badMagic)).toBeNull()
    const badFlags = good.slice(); new DataView(badFlags.buffer).setUint16(6, 1, true)
    expect(decodeEnvelope(badFlags)).toBeNull()
    const badLen = good.slice(); new DataView(badLen.buffer).setUint32(12, 99, true)
    expect(decodeEnvelope(badLen)).toBeNull()
    expect(decodeEnvelope(new Uint8Array(0))).toBeNull()
    expect(() => encodeEnvelope({ replica: 0, envSeq: 1, body })).toThrow()
    expect(() => encodeEnvelope({ replica: 1, envSeq: 0, body })).toThrow()
    expect(() => encodeEnvelope({ replica: 1, envSeq: 1, body: new Uint8Array() })).toThrow()
  })
})

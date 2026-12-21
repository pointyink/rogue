// @ts-check
import { describe, test, expect } from 'vitest'
import { readUnitHeader, unitGid, MAGIC, VERSION, HEADER_SIZE } from './frame.js'

/**
 * Minimal v3 unit header: 14 fixed bytes + op_count varint.
 * @param {{ replica?: number, seq?: number, rank?: number, opCount?: number, depsLen?: number }} [o]
 */
function header(o = {}) {
  const { replica = 3, seq = 7, rank = 2, opCount = 1, depsLen = 0 } = o
  const b = new Uint8Array(HEADER_SIZE + 5)
  b[0] = MAGIC
  b[1] = VERSION
  b[2] = 0
  b[3] = depsLen
  const v = new DataView(b.buffer)
  v.setUint16(4, replica, true)
  v.setUint32(6, seq, true)
  v.setUint32(10, rank, true)
  let pos = HEADER_SIZE
  let n = opCount
  while (n >= 0x80) {
    b[pos++] = (n & 0x7f) | 0x80
    n >>>= 7
  }
  b[pos++] = n
  return b.slice(0, pos)
}

describe('v3 unit header', () => {
  test('reads the fixed fields and varint op_count', () => {
    expect(readUnitHeader(header())).toEqual({
      replica: 3, startSeq: 7, rank: 2, opCount: 1, depsLen: 0,
    })
    expect(readUnitHeader(header({ replica: 65535, seq: 0xffffffff, rank: 9, opCount: 300, depsLen: 2 }))).toEqual({
      replica: 65535, startSeq: 0xffffffff, rank: 9, opCount: 300, depsLen: 2,
    })
    expect(unitGid(header({ replica: 5, seq: 11, rank: 4 }))).toEqual({ replica: 5, seq: 11, rank: 4 })
  })

  test('rejects non-unit bytes', () => {
    expect(readUnitHeader(new Uint8Array(0))).toBeNull()
    expect(readUnitHeader(new Uint8Array(HEADER_SIZE))).toBeNull()
    const badMagic = header(); badMagic[0] = 0x58
    expect(readUnitHeader(badMagic)).toBeNull()
    const oldVersion = header(); oldVersion[1] = 1 // v1 frame
    expect(readUnitHeader(oldVersion)).toBeNull()
    const badFlags = header(); badFlags[2] = 1
    expect(readUnitHeader(badFlags)).toBeNull()
    const tooManyDeps = header({ depsLen: 65 })
    expect(readUnitHeader(tooManyDeps)).toBeNull()
    expect(readUnitHeader(header({ replica: 0 }))).toBeNull()
    expect(readUnitHeader(header({ seq: 0 }))).toBeNull()
    expect(readUnitHeader(header({ rank: 0 }))).toBeNull()
    expect(readUnitHeader(header({ opCount: 0 }))).toBeNull()
    // Missing op_count varint.
    expect(readUnitHeader(header().slice(0, HEADER_SIZE))).toBeNull()
    // Truncated varint (continuation bit set, no terminator).
    const cut = new Uint8Array(HEADER_SIZE + 1)
    cut.set(header().slice(0, HEADER_SIZE))
    cut[HEADER_SIZE] = 0x80
    expect(readUnitHeader(cut)).toBeNull()
    expect(unitGid(new Uint8Array(3))).toBeNull()
  })
})

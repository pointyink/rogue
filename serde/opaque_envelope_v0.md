# opaque_envelope_v0

Discriminator: **`7`**. Shape: **variable** (length-prefixed when framed).

A top-level wire frame whose payload is an **opaque sync envelope**: clear
routing metadata for the server followed by an opaque body (v3 engine frames
today, ciphertext under end-to-end encryption later). This codec is the
framing/discriminator wrapper only; it treats the payload bytes as opaque and
passes them through verbatim. The transport layer owns the envelope layout.

## Why a separate discriminator

`multi_op_v0` (disc 3) stays the v2 CRDT op payload. v3 payloads are not
multi-ops: they are an envelope with server-visible addressing/cursor metadata
and a body the hub never parses. Giving v3 its own top-level discriminator
keeps the server dispatch honest (`multi_op_v0` vs `opaque_envelope_v0`) and
leaves room for E2EE, where the body is ciphertext but the outer envelope and
discriminator are unchanged.

## Payload layout

The payload is **opaque to this codec**. For the current v3 transport it is the
12-byte `R3E2` clear envelope header plus the opaque body as defined by the
sync transport:

| offset | size | field     | notes                                         |
|--------|------|-----------|-----------------------------------------------|
|   0    | 4    | magic     | `"R3E2"`                                      |
|   4    | 2    | replica   | u16 LE, nonzero                               |
|   6    | 2    | flags     | u16 LE, 0 = batch addressing                  |
|   8    | 4    | env_seq   | u32 LE, dense per-replica, nonzero            |
|  12    | len  | body      | opaque bytes (v3 units or encrypted body)     |

The body runs to the end of the payload (the outer frame already carries the
length). The old `R3E1` header also carried `body_len`, `inner_len`, `reserved`
and a per-envelope `epoch`; none of those earned their bytes: the length is
framed, the reserved fields were always zero, and nothing bumps the document
epoch today (a snapshot's causal version vector is the real fence). The epoch
stays in `sync.docs`/`sync_state`/snapshot metadata for a future explicit
generation boundary.

That layout is parsed/encoded by the transport (`pointy`'s `v3env.go` and
rogue's `src/v3/envelope.js`), not here. This codec only guarantees all
languages agree on discriminator 7 and that the payload is passed through
verbatim.

## Errors

None at this layer. Decoders are pass-through; malformed envelope payloads are
reported by the transport codec that parses them.

## API

Each language exposes:

- `DISC` — `7`.
- `encode(payload)` — returns `payload` (identity). Provided for symmetry with
  other codecs.
- `decode(buf)` — returns `buf` (identity).

## Migrations

None. This is `v0`.

// Emits src/v3/rogue.wasm.js — the v3 engine wasm as a base64 module — so the
// adapter is self-contained, exactly like src/rogue.wasm.js for v2.
//
// Idempotent: only rewrites the file when the wasm actually changed (the output
// sits in a watched directory; rewriting it byte-identically churns mtime).
import { readFileSync, writeFileSync, existsSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { dirname, resolve } from 'node:path'

const here = dirname(fileURLToPath(import.meta.url))
const wasm = readFileSync(resolve(here, '../zig-out/bin/rogue_v3.wasm'))
const out = resolve(here, '../src/v3/rogue.wasm.js')
const content = `/** @type {string} */\nconst wasmBase64 = '${wasm.toString('base64')}';\nexport default wasmBase64;\n`

if (existsSync(out) && readFileSync(out, 'utf8') === content) {
  console.log(`unchanged ${out}`)
} else {
  writeFileSync(out, content)
  console.log(`wrote ${out} (${wasm.length} bytes wasm → ${wasm.toString('base64').length} chars base64)`)
}

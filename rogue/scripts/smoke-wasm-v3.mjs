// Smoke test for the v3 engine wasm module: instantiate it exactly the way the
// browser will (no imports, static buffers, packed u64 ids) and drive a real
// two-replica sync. Run with `make wasm-v3`.
import fs from "node:fs";

const bytes = fs.readFileSync(new URL("../zig-out/bin/rogue_v3.wasm", import.meta.url));

function load() {
  return WebAssembly.instantiate(bytes, {}).then(({ instance }) => {
    const e = instance.exports;
    if (!e.memory) throw new Error("module does not export memory");
    const u8 = () => new Uint8Array(e.memory.buffer);
    const api = {
      e,
      init(replica, cap = 64) {
        const rc = e.v3_init(replica, cap);
        if (rc !== 0) throw new Error(`v3_init -> ${rc}`);
      },
      /** @returns {Uint8Array} the encoded op frame */
      insert(at, text) {
        const view = new Uint16Array(e.memory.buffer, e.v3_in_ptr(), text.length);
        for (let i = 0; i < text.length; i++) view[i] = text.charCodeAt(i);
        const n = e.v3_insert(at, 0, text.length * 2);
        if (n < 0) throw new Error(`v3_insert -> ${n}`);
        return u8().slice(e.v3_out_ptr(), e.v3_out_ptr() + n);
      },
      hide(at, len) {
        const n = e.v3_hide(at, len);
        if (n < 0) throw new Error(`v3_hide -> ${n}`);
        return u8().slice(e.v3_out_ptr(), e.v3_out_ptr() + n);
      },
      apply(frames) {
        u8().set(frames, e.v3_in_ptr());
        const n = e.v3_apply(frames.length);
        if (n < 0) throw new Error(`v3_apply -> ${n}`);
        return n;
      },
      render() {
        const n = e.v3_render();
        if (n < 0) throw new Error(`v3_render -> ${n}`);
        return new TextDecoder("utf-16le").decode(u8().subarray(e.v3_out_ptr(), e.v3_out_ptr() + n));
      },
      visLen() {
        return e.v3_vis_len();
      },
      visIx(id) {
        return e.v3_vis_ix(id);
      },
      idAt(ix) {
        return e.v3_id_at(ix);
      },
      usedBytes() {
        return e.v3_used_bytes();
      },
      snapshot() {
        const n = e.v3_snapshot();
        if (n < 0) throw new Error(`v3_snapshot -> ${n}`);
        return u8().slice(e.v3_out_ptr(), e.v3_out_ptr() + n);
      },
      restore(bytes) {
        u8().set(bytes, e.v3_in_ptr());
        const rc = e.v3_restore(bytes.length);
        if (rc !== 0) throw new Error(`v3_restore -> ${rc}`);
      },
      loadHistory(frames) {
        u8().set(frames, e.v3_in_ptr());
        const rc = e.v3_load_history(frames.length);
        if (rc < 0) throw new Error(`v3_load_history -> ${rc}`);
        return rc;
      },
      addrOf() {
        const n = e.v3_addr_of();
        if (n < 0) throw new Error(`v3_addr_of -> ${n}`);
        return new TextDecoder().decode(u8().subarray(e.v3_out_ptr(), e.v3_out_ptr() + n));
      },
      renderAt(addr) {
        const bytes = new TextEncoder().encode(addr);
        u8().set(bytes, e.v3_in_ptr());
        const n = e.v3_render_at(bytes.length);
        if (n < 0) throw new Error(`v3_render_at -> ${n}`);
        return new TextDecoder("utf-16le").decode(u8().subarray(e.v3_out_ptr(), e.v3_out_ptr() + n));
      },
    };
    return api;
  });
}

function expect(actual, expected, what) {
  if (actual !== expected) throw new Error(`${what}: expected ${JSON.stringify(expected)}, got ${JSON.stringify(actual)}`);
}

const a = await load();
a.init(1, 64);
const f1 = a.insert(0, "hello ");
const f2 = a.insert(6, "world");
expect(a.render(), "hello world", "replica 1 render");
expect(a.visLen(), 11, "replica 1 visLen");

// Cursor-style queries: packed ids, hidden runs skipped.
const id0 = a.idAt(0);
if (id0 === 0n && id0 !== 0) throw new Error("idAt returned nothing");
expect(a.visIx(id0), 0, "visIx of first char");

const b = await load();
b.init(2, 64);
expect(b.apply(f1), 1, "b applies f1");
expect(b.apply(f2), 1, "b applies f2");
expect(b.render(), "hello world", "replica 2 render");

// Capture the pre-comma historical address.
const earlyAddr = a.addrOf();
// A local edit on replica 2 syncs to 1 through the same frames.
const f3 = b.insert(5, ",");
expect(b.render(), "hello, world", "replica 2 after local edit");
expect(a.apply(f3), 1, "a applies f3");
expect(a.render(), "hello, world", "replica 1 converged");
expect(a.render(), b.render(), "replicas agree");

// Hide/show round trip through the wire frames.
const comma = b.idAt(5);
expect(a.visIx(comma), 5, "replica 1 knows the comma's index");
const f4 = b.hide(5, 1); // the comma
expect(b.render(), "hello world", "replica 2 after hide");
expect(a.apply(f4), 1, "a applies hide");
expect(a.render(), "hello world", "replica 1 after hide");

// Re-delivery is a no-op, and unapply is exact.
expect(a.apply(f4), 0, "duplicate payload");
const removed = a.e.v3_unapply(1);
expect(removed, 1, "unapply the hide");
expect(a.render(), "hello, world", "replica 1 after unapply");
expect(a.e.v3_unapply(99), -13, "unapply past the log fails (E_BAD_UNWIND)");

// A fresh replica can be built entirely from the frames.
const c = await load();
c.init(7, 64);
for (const f of [f1, f2, f3]) c.apply(f);
expect(c.render(), "hello, world", "replica 7 from replay");

// Snapshot/restore + history loading crosses the snapshot boundary.
const snap = a.snapshot();
const d = await load();
d.init(8, 64);
d.restore(snap);
expect(d.render(), a.render(), "restored snapshot render");
const noHist = d.e.v3_unapply(1);
if (noHist !== -15) throw new Error(`expected need-history -15, got ${noHist}`);
const log = new Uint8Array(f1.length + f2.length + f3.length);
log.set(f1, 0);
log.set(f2, f1.length);
log.set(f3, f1.length + f2.length);
expect(d.loadHistory(log), 3, "loaded snapshot origin events");
d.e.v3_unapply(1); // remove the comma insert
expect(d.render(), "hello world", "cross-boundary unapply");
expect(a.renderAt(earlyAddr), "hello world", "historical render at early address");

console.log(
  `wasm-v3 smoke ok: ${a.usedBytes()} B in replica 1, ${c.usedBytes()} B in replica 7, module ${(bytes.length / 1024).toFixed(1)} KiB`,
);

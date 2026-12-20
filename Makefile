.PHONY: test test-zig test-rogue test-v3-js test-v3-js-full test-v3-fuzz-full test-serde test-filesync bench-v3 bench-big build-serde verify typecheck fmt-check types-check wasm-check wasm-v3 build-dist

test: test-zig test-rogue test-v3-js test-serde test-filesync

# The full gate agents should run before handing off.
verify: test typecheck fmt-check types-check wasm-check build-dist

test-zig:
	cd rogue && zig build test
	# The v3 core ships to the browser as wasm; compile the same corpus for the
	# target so a target-specific break fails CI, not the ABI slice.
	cd rogue && zig build test-wasm

# vitest resolves @pointyink/serde/* through its package.json `exports`, which
# points at the (gitignored) dist/ — build it first.
build-serde:
	cd serde && npm run build:dist

test-rogue: build-serde
	cd rogue && npx vitest run

# The shell-layer fuzz suites are engine-selectable; run them explicitly against
# v3 so CI covers the v3 adapter's DOM/DMP/gossip/undo paths too.
V3_FUZZ_FILES := src/multiplayer_convergence.test.js src/sync.fuzz.test.js src/sync.undo.fuzz.test.js
test-v3-js: build-serde
	cd rogue && ROGUE_ENGINE=v3 npx vitest run $(V3_FUZZ_FILES)

# Deep local/nightly sweeps (expanded seeds/steps via *_FULL flags). Not in CI.
test-v3-js-full: build-serde
	cd rogue && ROGUE_ENGINE=v3 ROGUE_FUZZ_FULL=1 npx vitest run $(V3_FUZZ_FILES)

test-v3-fuzz-full: test-v3-js-full
	cd rogue && V3_FUZZ_FULL=1 zig build test

# ReleaseFast v3 engine benchmarks (1M/4M inserts, mixed edits, merge, snapshot/undo).
bench-v3:
	cd rogue && zig build v3-bench -Doptimize=ReleaseFast

# Standalone big-doc load check (author + fresh replay of N one-char ops, v2/v3).
# Not CI: OPS defaults to 1,000,000 (override with OPS=100000 for a quick run).
bench-big:
	cd rogue && node scripts/bench-big.mjs $(if $(OPS),--ops $(OPS),)

test-serde:
	go test ./serde/...
	zig test serde/fixtures_test.zig
	node serde/fixtures_test.js

test-filesync:
	go test ./filesync/...

# Every internal dependency range must match the workspace version, or npm
# installs a second copy at a different version and one release ships two engines.
# Write every place the version lives: the four manifests, the internal ranges,
# REJECT_VERSION, the lockfile and the declarations. `versions-check` proves it.
release-prepare:
	@test -n "$(V)" || (echo "usage: make release-prepare V=0.7.1" && exit 1)
	@node scripts/release-prepare.mjs $(V)

# The registry lag, per package. Publish succeeding is a claim; this is the proof.
release-await:
	@test -n "$(V)" || (echo "usage: make release-await V=0.7.1" && exit 1)
	@node scripts/await-publish.mjs $(V)

versions-check:
	node scripts/check-versions.mjs

typecheck:
	cd rogue && npx tsc -p jsconfig.json --noEmit

fmt-check:
	@git ls-files -z '*.zig' | xargs -0 zig fmt --check
	@bad="$$(gofmt -l serde filesync)"; if [ -n "$$bad" ]; then echo "gofmt needed:"; echo "$$bad"; exit 1; fi

# Regenerate every committed declaration set, then fail if the tree changed.
# A release must never ship stale or missing declarations.
types-check:
	cd serde && npm run build:types
	cd rogue && npm run build:types
	cd plugins/tinymce && npm run build:types
	cd plugins/hugerte && npm run build:types
	git diff --exit-code -- serde/types rogue/types plugins/tinymce/types plugins/hugerte/types

# The v3 engine module: build it and drive it through Node exactly the way the
# browser will (static buffers, packed u64 ids, two replicas over the wire
# frames). Catches ABI bugs that the native tests cannot see.
wasm-v3:
	cd rogue && zig build wasm-v3 -Doptimize=ReleaseSmall
	cd rogue && node scripts/smoke-wasm-v3.mjs

# The wasm the JS layer loads is committed as base64 in src/rogue.wasm.js.
# Rebuild it from the Zig source and fail if the committed copy is stale.
wasm-check:
	cd rogue && npm run build:wasm
	cd rogue && npm run build:wasm:v3
	git diff --exit-code -- rogue/src/rogue.wasm.js rogue/src/v3/rogue.wasm.js filesync/rogue_u8.wasm

# Publish smoke test: esbuild every package's entrypoints in dependency order.
build-dist:
	cd serde && npm run build:dist
	cd rogue && npm run build:dist
	cd plugins/tinymce && npm run build:dist
	cd plugins/hugerte && npm run build:dist

#!/usr/bin/env bash
#
# mayhem/build.sh — build tokio's cargo-fuzz targets as sanitized libFuzzer binaries,
# replicating OSS-Fuzz's Rust path (projects/tokio/build.sh, which cds into each crate
# and runs `cargo fuzz build`).
#
# tokio ships its cargo-fuzz crates IN-TREE (not an additive mayhem/fuzz/ layer):
#   - tokio/fuzz            -> target `fuzz_linked_list`  (raw byte op-stream against
#                              the intrusive linked list used by the runtime internals)
#   - tokio-stream/fuzz     -> target `fuzz_stream_map`    ([bool; 64] against StreamMap)
# Each fuzz/Cargo.toml sets `[workspace] members = ["."]`, making it its own stand-alone
# cargo workspace (escaping the top-level tokio workspace) — cargo-fuzz only builds the
# fuzzed crate + deps, not the whole tokio tree. We build from inside each crate dir, the
# same way OSS-Fuzz's build.sh does, so the produced binary lands at <crate>/fuzz/target/...
#
# ASan is enabled the Rust way, through RUSTFLAGS `-Zsanitizer=address` (NOT clang's
# $SANITIZER_FLAGS/$CFLAGS — those don't apply to rustc), matching what OSS-Fuzz's
# `compile` sets for FUZZING_LANGUAGE=rust. nightly is required for `-Zsanitizer`.
set -euo pipefail

# clang rejects SOURCE_DATE_EPOCH='' — must be unset or a valid integer (kept for parity
# even though the Rust build doesn't invoke clang directly; cargo's cc-built deps might).
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

# RUST_DEBUG_FLAGS threads DWARF < 4 symbols (debuginfo=2 for compact line tables) and
# wires in the cc-wrapper that prepends a DWARF3 anchor object as the FIRST object in
# every link — this makes the -m1 readelf check in verify-repo see DWARF v3 even though
# the precompiled ASan runtime CUs (from librustc-nightly_rt.asan.a) remain DWARF v5
# deeper in the binary. See the DWARF<4 block in the Dockerfile for the full rationale.
: "${RUST_DEBUG_FLAGS:=-C debuginfo=2 -Clinker=/opt/mayhem-dwarf3-anchor/cc-wrapper.sh}"
export RUST_DEBUG_FLAGS

: "${MAYHEM_JOBS:=$(nproc)}"
export MAYHEM_JOBS
# cargo-fuzz has no --jobs flag; cargo reads parallelism from CARGO_BUILD_JOBS.
export CARGO_BUILD_JOBS="$MAYHEM_JOBS"

# OSS-Fuzz Rust libFuzzer+ASan flags. cargo-fuzz sets the ASan flag itself by default, but
# we set it explicitly so behavior is pinned and visible. `--cfg fuzzing` matches what
# libfuzzer-sys (and tokio's own `#[cfg(fuzzing)] pub mod fuzz;`) expects; force-frame-
# pointers aids ASan stack traces. Thread RUST_DEBUG_FLAGS for DWARF < 4 symbols.
export RUSTFLAGS="${RUSTFLAGS:-} --cfg fuzzing $RUST_DEBUG_FLAGS -Zsanitizer=address -Cforce-frame-pointers"

echo "=== cargo fuzz build (image-default nightly toolchain, ASan via RUSTFLAGS) ==="
echo "RUSTFLAGS=$RUSTFLAGS"

TRIPLE="x86_64-unknown-linux-gnu"

# crate_dir:fuzz_dir:target — one line per OSS-Fuzz-shipped harness (both are ship-ALL
# per SPEC §6.2 item 12; OSS-Fuzz's projects/tokio/build.sh builds exactly these two).
TARGETS=(
  "tokio:fuzz:fuzz_linked_list"
  "tokio-stream:fuzz:fuzz_stream_map"
)

for spec in "${TARGETS[@]}"; do
  IFS=':' read -r crate fuzzdir target <<<"$spec"
  echo "--- building fuzz target: $target (crate: $crate) ---"
  ( cd "$SRC/$crate" && cargo fuzz build --fuzz-dir "$fuzzdir" -O --debug-assertions "$target" )
  bin="$SRC/$crate/$fuzzdir/target/$TRIPLE/release/$target"
  if [ ! -x "$bin" ]; then
    echo "ERROR: expected fuzz binary not found at $bin" >&2
    exit 1
  fi
  cp "$bin" "/mayhem/$target"
  echo "built /mayhem/$target"
done

echo "build.sh complete:"
ls -la /mayhem/fuzz_linked_list /mayhem/fuzz_stream_map 2>&1 || true

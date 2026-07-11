#!/usr/bin/env bash
#
# mayhem/test.sh — RUN tokio's own assertion-based test suites (`cargo test`) for the
# two crates we fuzz (`tokio`, `tokio-stream`) and emit a CTRF summary. exit 0 iff no
# test failed.
#
# PATCH-grade oracle: tokio ships an extensive suite of `tests/*.rs` integration tests
# plus in-crate unit tests that assert concrete, known-answer behavior (e.g. the linked
# list / StreamMap / channel / time / io tests all assert_eq! specific values, not just
# "didn't crash"). A no-op / "exit(0)" patch to the fuzzed code (linked_list.rs, the
# StreamMap polling logic) CANNOT pass this — the asserted values would no longer match.
# This script only RUNS the suites via `cargo test`; it never builds fuzz targets.
#
# We run with the crates' NORMAL flags (no sanitizer RUSTFLAGS) to keep the oracle honest
# and fast, restricted to lib+integration tests (--tests, no doctests) for build-time
# budget. loom-gated tests (#[cfg(loom)]) are not compiled into a normal test build.
set -uo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

: "${MAYHEM_JOBS:=$(nproc)}"
cd "$SRC"

# emit_ctrf <tool> <passed> <failed> [skipped] [pending] [other]
emit_ctrf() {
  local tool="$1" passed="$2" failed="$3" skipped="${4:-0}" pending="${5:-0}" other="${6:-0}"
  local tests=$(( passed + failed + skipped + pending + other ))
  cat > "${CTRF_REPORT:-$SRC/ctrf-report.json}" <<JSON
{
  "results": {
    "tool": { "name": "$tool" },
    "summary": {
      "tests": $tests,
      "passed": $passed,
      "failed": $failed,
      "pending": $pending,
      "skipped": $skipped,
      "other": $other
    }
  }
}
JSON
  printf 'CTRF {"results":{"tool":{"name":"%s"},"summary":{"tests":%d,"passed":%d,"failed":%d,"pending":%d,"skipped":%d,"other":%d}}}\n' \
    "$tool" "$tests" "$passed" "$failed" "$pending" "$skipped" "$other"
  [ "$failed" -eq 0 ]
}

if ! command -v cargo >/dev/null 2>&1; then
  echo "cargo not available — cannot run the test suite" >&2
  emit_ctrf "cargo-test" 0 1 0; exit 2
fi

PASSED=0; FAILED=0; IGNORED=0
OVERALL_RC=0

run_suite() {
  local pkg="$1"; shift
  echo "=== running cargo test -p $pkg $* ==="
  local out rc
  out="$(cd "$SRC" && RUSTFLAGS="" cargo test -p "$pkg" --tests --no-fail-fast --jobs "$MAYHEM_JOBS" "$@" 2>&1)"
  rc=$?
  echo "$out"
  [ "$rc" -eq 0 ] || OVERALL_RC=1

  # libtest prints one line per test binary:
  #   test result: ok. 12 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; ...
  while read -r p f i; do
    PASSED=$(( PASSED + p )); FAILED=$(( FAILED + f )); IGNORED=$(( IGNORED + i ))
  done < <(printf '%s\n' "$out" \
    | sed -n 's/^test result:.* \([0-9][0-9]*\) passed; \([0-9][0-9]*\) failed; \([0-9][0-9]*\) ignored.*/\1 \2 \3/p')
}

# The two crates whose intrusive/behavioral logic we fuzz.
run_suite tokio --features full
run_suite tokio-stream --all-features

if [ "$(( PASSED + FAILED + IGNORED ))" -eq 0 ]; then
  echo "could not parse any 'test result:' lines; using cargo exit code(s) (overall_rc=$OVERALL_RC)" >&2
  if [ "$OVERALL_RC" -eq 0 ]; then emit_ctrf "cargo-test" 1 0 0; exit 0; fi
  emit_ctrf "cargo-test" 0 1 0; exit 1
fi

emit_ctrf "cargo-test" "$PASSED" "$FAILED" "$IGNORED"

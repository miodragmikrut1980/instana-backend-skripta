#!/usr/bin/env bash
# 'stanctl air-gapped package' on the management machine (run_airgapped_package)
# against a mocked stanctl: temporary image tars go next to the output
# directory instead of /tmp, a retry is not blocked by the stanctl binary a
# failed run left behind, "no space left on device" stops at once with HOW TO
# RESOLVE, and three failures end with HOW TO RESOLVE.
set -euo pipefail
TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR"' EXIT
cp -R "$(dirname "$0")"/*.sh "$(dirname "$0")"/providers "$TEST_DIR/"
mkdir -p "$TEST_DIR/bin"
CALLS="$TEST_DIR/calls"; OUT="$TEST_DIR/out"

fail() { echo "FAIL: $*" >&2; [[ ! -f "$OUT" ]] || sed 's/^/  | /' "$OUT" >&2; exit 1; }

# Mock stanctl: like the real one it refuses an output directory that still
# holds its binary, and records TMPDIR. MODE: eof-once, nospace, always.
cat > "$TEST_DIR/bin/stanctl" <<'MOCK'
#!/usr/bin/env bash
out=""; while (( $# )); do [[ "$1" == --output-dir ]] && out="$2"; shift; done
echo "call TMPDIR=${TMPDIR:-}" >> "$CALLS"
if [[ -e "$out/stanctl" ]]; then
  echo "Error: stanctl binary already exists: $out/stanctl"; exit 1
fi
[[ -n "${TMPDIR:-}" && -d "$TMPDIR" ]] || { echo "Error: TMPDIR missing"; exit 1; }
: > "$out/stanctl"; mkdir -p "$out/airgapped"
case "$MODE" in
  eof-once)
    if [[ ! -f "$out/airgapped/image1" ]]; then : > "$out/airgapped/image1"; echo "Error: unexpected EOF"; exit 1; fi
    : > "$TMPDIR/stanctl-image-1.tar"; : > "$out/instana-airgapped.tar.gz"; exit 0 ;;
  nospace) echo "Error: save Docker tar for x: write $TMPDIR/stanctl-image-2.tar: no space left on device"; exit 1 ;;
  always) echo "Error: connection reset by peer"; exit 1 ;;
esac
MOCK
chmod +x "$TEST_DIR/bin/stanctl"

run_case() {
  : > "$CALLS"; rm -rf "$TEST_DIR/pkg" "$TEST_DIR/pkg.stanctl-tmp"; mkdir -p "$TEST_DIR/pkg"
  set +e
  (
    set -euo pipefail
    cd "$TEST_DIR"
    set --
    source ./install.sh
    export PATH="$TEST_DIR/bin:$PATH" CALLS MODE AIRGAP_RETRY_DELAY=0
    printf 'STANCTL_DOWNLOAD_KEY=x\n' > "$TEST_DIR/env"
    run_airgapped_package "$TEST_DIR/pkg" "$TEST_DIR/env"
  ) > "$OUT" 2>&1
  RC=$?
  set -e
}

MODE=eof-once run_case
[[ $RC == 0 ]] || fail "eof-once: expected success after a retry (rc=$RC)"
[[ $(wc -l < "$CALLS") == 2 ]] || fail "eof-once: expected 2 stanctl runs"
grep -q 'already exists' "$OUT" && fail "eof-once: retry was blocked by the leftover stanctl binary"
grep -q "call TMPDIR=$TEST_DIR/pkg.stanctl-tmp" "$CALLS" || fail "eof-once: TMPDIR not next to the output directory"
[[ ! -e "$TEST_DIR/pkg.stanctl-tmp" ]] || fail "eof-once: temporary directory left behind"
[[ -f "$TEST_DIR/pkg/airgapped/image1" ]] || fail "eof-once: exported images were removed"

MODE=nospace run_case
[[ $RC != 0 ]] || fail "nospace: expected a stop"
[[ $(wc -l < "$CALLS") == 1 ]] || fail "nospace: must not retry"
grep -q 'HOW TO RESOLVE' "$OUT" || fail "nospace: no HOW TO RESOLVE box"
grep -q 'gcloud compute disks resize' "$OUT" || fail "nospace: no resize command"
grep -q 'resize2fs' "$OUT" || fail "nospace: no file system step"
grep -q 'option 2 again' "$OUT" || fail "nospace: no way to continue"

MODE=always run_case
[[ $RC != 0 ]] || fail "always: expected a stop"
[[ $(wc -l < "$CALLS") == 3 ]] || fail "always: expected 3 attempts"
grep -q 'already exists' "$OUT" && fail "always: retries blocked by the leftover stanctl binary"
grep -q 'HOW TO RESOLVE' "$OUT" || fail "always: no HOW TO RESOLVE box"
grep -q 'connection reset by peer' "$OUT" || fail "always: last stanctl output not shown"

echo "PASS: air-gapped package: TMPDIR beside the output, retry not blocked, no-space and repeated failures explained"

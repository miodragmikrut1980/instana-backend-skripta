#!/usr/bin/env bash
# Single-node --resume check of the recorded VM (prov_gcp_resume_check_vm)
# against a mocked gcloud: a stopped VM and a changed machine type stop with
# HOW TO RESOLVE (status found, exact gcloud command, how to continue); a
# running VM of the recorded type passes.
set -euo pipefail
TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR"' EXIT
cp -R "$(dirname "$0")"/*.sh "$(dirname "$0")"/providers "$TEST_DIR/"
mkdir -p "$TEST_DIR/bin"
OUT="$TEST_DIR/out"
cat > "$TEST_DIR/bin/gcloud" <<'MOCK'
#!/usr/bin/env bash
printf '{"status":"%s","machineType":"zones/z/machineTypes/%s"}\n' "$VM_STATUS" "$VM_TYPE"
MOCK
chmod +x "$TEST_DIR/bin/gcloud"

fail() { echo "FAIL: $*" >&2; sed 's/^/  | /' "$OUT" >&2; exit 1; }

run_case() {
  set +e
  (
    set -euo pipefail
    cd "$TEST_DIR"
    set --
    source ./install.sh
    export PATH="$TEST_DIR/bin:$PATH" VM_STATUS VM_TYPE
    GCP_PROJECT=test-project; GCP_ZONE=europe-west6-b; MACHINE_TYPE=n2-standard-16
    prov_gcp_resume_check_vm mikrut-standard1
  ) > "$OUT" 2>&1
  RC=$?
  set -e
}

VM_STATUS=TERMINATED VM_TYPE=n2-standard-16 run_case
[[ $RC != 0 ]] || fail "stopped VM: expected a stop"
grep -q 'is TERMINATED, not RUNNING' "$OUT" || fail "stopped VM: status not shown"
grep -q 'HOW TO RESOLVE' "$OUT" || fail "stopped VM: no HOW TO RESOLVE box"
grep -q 'gcloud compute instances start mikrut-standard1 --project=test-project --zone=europe-west6-b' "$OUT" || fail "stopped VM: no start command"
grep -q './install.sh --resume' "$OUT" || fail "stopped VM: no way to continue"

VM_STATUS=RUNNING VM_TYPE=e2-standard-8 run_case
[[ $RC != 0 ]] || fail "machine type: expected a stop"
grep -q 'has machine type e2-standard-8, but this deployment records n2-standard-16' "$OUT" || fail "machine type: not explained"
grep -q 'set-machine-type mikrut-standard1 --machine-type=n2-standard-16' "$OUT" || fail "machine type: no fix command"

VM_STATUS=RUNNING VM_TYPE=n2-standard-16 run_case
[[ $RC == 0 ]] || fail "running VM of the recorded type must pass"

echo "PASS: resume VM check: stopped VM and changed machine type explained, running VM passes"

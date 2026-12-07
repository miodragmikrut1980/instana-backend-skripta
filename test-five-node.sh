#!/usr/bin/env bash
# Five-node topology (new GCP VMs): node list, roles, disk placement (analytics
# on node 3, the ClickHouse node), machine types and vCPU total (topology.sh);
# a complete --config file runs to the plan without a question; existing hosts
# (provider ssh) refuse five-node with a reason; three-node keeps its layout
# and its saved parameters (no NODE3/NODE4 keys).
set -euo pipefail
SRC="$(cd "$(dirname "$0")" && pwd)"
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT
fail() { echo "FAIL: $*" >&2; [[ -f "${OUT:-}" ]] && tail -30 "$OUT" >&2; exit 1; }

# 1. topology.sh on its own.
out=$(bash -c '
  get_state() { case "$1" in i0_private_ip) echo 10.0.0.10;; i1_private_ip) echo 10.0.0.11;; i2_private_ip) echo 10.0.0.12;; i3_private_ip) echo 10.0.0.13;; i4_private_ip) echo 10.0.0.14;; esac; }
  source "'"$SRC"'/topology.sh"
  NODE0_NAME=i0 NODE1_NAME=i1 NODE2_NAME=i2 NODE3_NAME=i3 NODE4_NAME=i4
  TOPOLOGY=five-node
  echo "count=$(lab_node_count) nodes=$(lab_nodes | paste -sd, -) ips=$(lab_node_ips_csv) vcpus=$(lab_total_vcpus)"
  for i in 0 1 2 3 4; do echo "node$i=$(lab_node_role $i)/$(lab_machine_type $i)"; done
  lab_disk_layout
  TOPOLOGY=three-node
  echo "three: count=$(lab_node_count) nodes=$(lab_nodes | paste -sd, -) vcpus=$(lab_total_vcpus) types=$(lab_machine_type 0),$(lab_machine_type 2)"
  lab_disk_layout | sed "s/^/three: /"
  TOPOLOGY=single-node; is_multi_node && echo single-is-multi || echo "single: count=$(lab_node_count)"
')
diff -u - <(printf '%s\n' "$out") <<'EXPECTED' || fail "topology helpers"
count=5 nodes=i0,i1,i2,i3,i4 ips=10.0.0.10,10.0.0.11,10.0.0.12,10.0.0.13,10.0.0.14 vcpus=48
node0=backend/n2-standard-8
node1=data store/n2-standard-16
node2=other/n2-standard-8
node3=clickhouse/n2-standard-8
node4=agent-other/n2-standard-8
0 objects 1000 /mnt/instana/stanctl/objects
1 data 500 /mnt/instana/stanctl/data
1 metrics 1000 /mnt/instana/stanctl/metrics
3 analytics 1200 /mnt/instana/stanctl/analytics
three: count=3 nodes=i0,i1,i2 vcpus=48 types=n2-standard-16,n2-standard-16
three: 0 objects 1000 /mnt/instana/stanctl/objects
three: 1 data 500 /mnt/instana/stanctl/data
three: 1 metrics 1000 /mnt/instana/stanctl/metrics
three: 1 analytics 1200 /mnt/instana/stanctl/analytics
single: count=0
EXPECTED
echo "PASS: topology helpers (five-node roles, machine types, analytics on node 3; three-node unchanged)"

# Mocked gcloud/curl as in test-dry-run.sh.
mkdir -p "$TEST_ROOT/bin"
cat > "$TEST_ROOT/bin/gcloud" <<'GCLOUD'
#!/usr/bin/env bash
echo "$*" >> "${GCLOUD_LOG:-/dev/null}"
case "$*" in
  *"auth list"*) echo tester@example.com ;;
  *"regions describe"*) printf '%s\n' '{"quotas":[{"metric":"CPUS","limit":999,"usage":0}]}' ;;
  *"instances describe"*) echo "ERROR: The resource was not found" >&2; exit 1 ;;
  *) exit 0 ;;
esac
GCLOUD
printf '#!/usr/bin/env bash\necho 203.0.113.10\n' > "$TEST_ROOT/bin/curl"
chmod +x "$TEST_ROOT/bin"/*

new_case() { CASE="$TEST_ROOT/$1"; mkdir -p "$CASE"; cp -R "$SRC"/*.sh "$SRC/providers" "$SRC/examples" "$CASE/"; chmod 600 "$CASE"/examples/*.json; OUT="$CASE/out.txt"; }
run_installer() {
  local input="$1"; shift; RC=0
  ( cd "$CASE" && GCLOUD_LOG="$CASE/gcloud.log" PATH="$TEST_ROOT/bin:$PATH" bash ./install.sh "$@" <<< "$input" ) > "$OUT.raw" 2>&1 || RC=$?
  sed 's/\x1b\[[0-9;]*m//g' "$OUT.raw" > "$OUT"
}
has() { grep -qF -- "$1" "$OUT" || fail "expected text not found: $1"; }

# 2. Complete five-node file: no question, plan with 5 VMs, full dry run.
new_case five_config
run_installer "y" --config examples/five-gcp-online-full.json --dry-run
[[ "$RC" == 0 ]] || fail "five-node --config dry run exited $RC"
if grep -q '^? ' "$OUT"; then fail "a question was asked: $(grep -m1 '^? ' "$OUT")"; fi
has "Installation Plan: five-node production, online"
has "test-node-0, test-node-1, test-node-2, test-node-3, test-node-4"
has "Creates: 5 VMs (48 vCPUs) + 9 disks"
has "Creating VM: test-node-1 (n2-standard-16"
has "Creating VM: test-node-3 (n2-standard-8"
has "Creating disk test-node-3-analytics"
has "100% complete"
for s in test-download-key-0000 test-agent-key-0000 test-sales-key-0000 Test-Admin-Pass-0000; do
  if grep -qF "$s" "$OUT"; then fail "secret $s shown"; fi
done
echo "PASS: a complete five-node --config file runs to the plan and through the dry run without a question"

# 3. Existing hosts cannot use five-node: refused with the reason.
new_case five_ssh
out=$( cd "$CASE"; set --; bash -c 'source ./install.sh; INSTANA_PROVIDER=ssh; resolve_provider >/dev/null 2>&1 || true; PROVIDER=ssh; provider_name() { echo ssh; }; input_check TOPOLOGY five-node; echo "rc=$?"' 2>&1 || true )
grep -q "five-node is available for new GCP VMs only" <<< "$out" || fail "ssh + five-node: no reason given: $out"
echo "PASS: existing hosts refuse five-node with the reason"

# 4. Saved parameters: five-node keeps NODE3/NODE4, three-node does not get them.
for topo in five-node three-node; do
  new_case "save_$topo"
  ( cd "$CASE"; set --; source ./install.sh >/dev/null 2>&1
    DRY_RUN=false RESUME=false TOPOLOGY=$topo NODE0_NAME=a NODE1_NAME=b NODE2_NAME=c NODE3_NAME=d NODE4_NAME=e
    save_parameters >/dev/null 2>&1 ) || fail "save_parameters ($topo)"
  keys=$(jq -r '.parameters | keys[]' "$CASE/.install-config.json" | grep -c '^NODE[34]_NAME$' || true)
  if [[ "$topo" == five-node ]]; then [[ "$keys" == 2 ]] || fail "five-node must save NODE3/NODE4"
  else [[ "$keys" == 0 ]] || fail "three-node must not save NODE3/NODE4 (would change a running deployment's manifest)"; fi
done
echo "PASS: NODE3/NODE4 are saved only for five-node"

# 5. A folder that records a three-node deployment, new five-node install
#    (reported 2026-12-07): no "parameters differ" stop; the operator is asked
#    what to do with the old deployment; "keep" sets its state AND its saved
#    parameters aside, then the five-node parameters are saved.
new_case old_three
( cd "$CASE"; set --; source ./install.sh >/dev/null 2>&1
  printf '{"schema_version":1,"parameters":{"TOPOLOGY":"three-node","NODE0_NAME":"old-0"}}\n' > .install-config.json
  printf '%s\n' '{"topology":"three-node","gcp_project":"p-test-1","gcp_zone":"z","deployment_id":"0123456789abcdef0123456789abcdef","deployment_manifest":"{\"NODE0_NAME\":\"old-0\",\"TOPOLOGY\":\"three-node\"}","vm_old-0":"created"}' > .install-state.json
  prompt_choice() { printf '%s\n' "keep those resources, set the old state file aside and continue with this NEW deployment"; }
  DRY_RUN=false RESUME=false TOPOLOGY=five-node NODE0_NAME=n0 NODE1_NAME=n1 NODE2_NAME=n2 NODE3_NAME=n3 NODE4_NAME=n4
  save_parameters
  echo "SAVED-OK"
) > "$CASE/out.txt" 2>&1 || true
OUT="$CASE/out.txt"
has "SAVED-OK"
has "This folder already contains .install-state.json from another deployment"
has "It cannot be resumed as a five-node deployment"
has "billed"
if grep -q "The parameters differ" "$OUT"; then fail "old three-node state still stops a new five-node install"; fi
[[ ! -f "$CASE/.install-state.json" ]] || fail "old state not set aside"
ls "$CASE"/.install-state.json.*.old >/dev/null 2>&1 || fail "old state backup missing"
old_cfg=$(ls "$CASE"/.install-config.json.*.old 2>/dev/null | head -1)
[[ -n "$old_cfg" ]] && jq -e '.parameters.NODE0_NAME == "old-0"' "$old_cfg" >/dev/null || fail "old saved parameters not kept aside"
jq -e '.parameters.TOPOLOGY == "five-node" and .parameters.NODE4_NAME == "n4"' "$CASE/.install-config.json" >/dev/null || fail "five-node parameters not saved"
echo "PASS: an old three-node deployment in the folder is asked about (state and parameters set aside), not a dead stop"

# 6. Every data disk is created and mounted, also when the command run for one
#    disk reads stdin (gcloud compute ssh does). Reported 2026-12-07: only the
#    first disk (objects on node 0) was mounted; stanctl preflight then found
#    no data/metrics on node 1 and no analytics on node 3.
new_case stdin_loops
( cd "$CASE"; set --; source ./install.sh >/dev/null 2>&1
  TOPOLOGY=five-node NODE0_NAME=n0 NODE1_NAME=n1 NODE2_NAME=n2 NODE3_NAME=n3 NODE4_NAME=n4
  resume_disk() { cat > /dev/null; echo "DISK $1 $2 $3 $4"; }
  printf 'x\ny\n' | prov_gcp_ensure_disks
) > "$CASE/out.txt" 2>&1 || true
OUT="$CASE/out.txt"
diff -u - <(grep '^DISK' "$OUT") <<'EXPECTED' || fail "phase 4 skipped disks when gcloud read stdin"
DISK n0 n0-objects 1000 disk-objects
DISK n1 n1-data 500 disk-data
DISK n1 n1-metrics 1000 disk-metrics
DISK n3 n3-analytics 1200 disk-analytics
EXPECTED
if grep -n 'done < <(lab_disk_layout)' $(ls "$SRC"/*.sh "$SRC"/providers/*.sh | grep -v '/test-'); then
  fail "a loop over lab_disk_layout reads stdin; a gcloud/ssh call inside it swallows the remaining disks (use read -u 3 ... 3< <(...))"
fi
grep -q 'done 3< <(lab_disk_layout)' "$SRC/multinode-online.sh" || fail "phase 9 mount loop does not read the layout on fd 3"
grep -q 'resume_after_stanctl_up "$NODE0_NAME" "$GCP_ZONE" "$GCP_PROJECT" "$(lab_node_count)"' "$SRC/multinode-resume.sh" ||
  fail "resume after a failed stanctl up must wait for all nodes of the topology (5 for five-node), not a fixed 3"
echo "PASS: all four data disks are created and mounted even when gcloud ssh reads stdin; resume waits for every node"

echo "All five-node tests passed."

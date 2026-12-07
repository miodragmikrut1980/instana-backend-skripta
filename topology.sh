#!/usr/bin/env bash
# Multi-node topologies (three-node, five-node): node count, node names, which
# data disk lives on which node, and the GCP machine type of each node.
#
# IBM docs (Self-Hosted Standard Edition):
#  - three-node: instana-0 backend (objects), instana-1 data store (data,
#    metrics, analytics), instana-2 other; 12 CPU / 48 GB per node.
#  - five-node: instana-0 backend (objects), instana-1 data store (data,
#    metrics), instana-2 other, instana-3 clickhouse (analytics), instana-4
#    agent-other; instana-1 12 CPU / 48 GB, the others 8 CPU / 32 GB.
#    ("Preparing for a five-node deployment" and the migration page put the
#    analytics disk on instana-3, the ClickHouse node.)
# Both: production installation type only; stanctl up --multi-node-enable on
# node0 with the private IPs of all nodes (STANCTL_MULTI_NODE_IPS).

# is_multi_node — 0 for three-node and five-node.
is_multi_node() { [[ "${TOPOLOGY:-}" == three-node || "${TOPOLOGY:-}" == five-node ]]; }

# lab_node_count — 3 or 5 (0 for single-node).
lab_node_count() {
  case "${TOPOLOGY:-}" in
    three-node) echo 3 ;;
    five-node) echo 5 ;;
    *) echo 0 ;;
  esac
}

# lab_node_word — "three" or "five", for messages.
lab_node_word() { case "${TOPOLOGY:-}" in five-node) echo five ;; *) echo three ;; esac; }

# lab_node_vars — NODE0_NAME ... NODE<n-1>_NAME of this topology.
lab_node_vars() {
  local i n; n=$(lab_node_count)
  for (( i = 0; i < n; i++ )); do echo "NODE${i}_NAME"; done
}

# lab_nodes — the node names, in order (node0 first).
lab_nodes() {
  local v
  for v in $(lab_node_vars); do echo "${!v}"; done
}

# lab_node_name INDEX — the name of node INDEX.
lab_node_name() { local v="NODE${1}_NAME"; echo "${!v:-}"; }

# lab_node_ips_csv — private IPs of all nodes from the state file, comma-separated
# (the STANCTL_MULTI_NODE_IPS value).
lab_node_ips_csv() {
  local node out=""
  for node in $(lab_nodes); do out+="${out:+,}$(get_state "${node}_private_ip")"; done
  echo "$out"
}

# lab_node_role INDEX — the node's role (IBM node label node-role.instana.io).
lab_node_role() {
  case "${TOPOLOGY:-}:$1" in
    *:0) echo backend ;;
    *:1) echo "data store" ;;
    *:2) echo other ;;
    five-node:3) echo clickhouse ;;
    five-node:4) echo agent-other ;;
  esac
}

# lab_disk_layout — one line per data disk: "INDEX ROLE SIZE_GB MOUNTPOINT".
lab_disk_layout() {
  echo "0 objects 1000 /mnt/instana/stanctl/objects"
  echo "1 data 500 /mnt/instana/stanctl/data"
  echo "1 metrics 1000 /mnt/instana/stanctl/metrics"
  if [[ "${TOPOLOGY:-}" == five-node ]]; then
    echo "3 analytics 1200 /mnt/instana/stanctl/analytics"
  else
    echo "1 analytics 1200 /mnt/instana/stanctl/analytics"
  fi
}

# lab_node_cpu_ram INDEX — "CPU RAM_GB" documented for node INDEX.
lab_node_cpu_ram() {
  if [[ "${TOPOLOGY:-}" == five-node && "$1" != 1 ]]; then echo "8 32"; else echo "12 48"; fi
}

# lab_machine_type INDEX — the GCP machine type of node INDEX: the smallest
# n2-standard with at least the documented CPU and memory (12/48 -> 16, 8/32 -> 8).
lab_machine_type() {
  local cpu ram; read -r cpu ram <<< "$(lab_node_cpu_ram "$1")"
  if (( cpu <= 8 && ram <= 32 )); then echo n2-standard-8; else echo n2-standard-16; fi
}

# lab_machine_vcpus TYPE — vCPUs of an n2-standard type.
lab_machine_vcpus() { echo "${1##*-}"; }

# lab_total_vcpus — vCPUs of all nodes together (quota check, plan).
lab_total_vcpus() {
  local i n total=0; n=$(lab_node_count)
  for (( i = 0; i < n; i++ )); do (( total += $(lab_machine_vcpus "$(lab_machine_type "$i")") )); done
  echo "$total"
}

# lab_machine_summary — e.g. "3 × n2-standard-16" or
# "1 × n2-standard-16 (node 1) + 4 × n2-standard-8".
lab_machine_summary() {
  if [[ "${TOPOLOGY:-}" == five-node ]]; then
    echo "1 × n2-standard-16 (node 1, data store) + 4 × n2-standard-8"
  else
    echo "3 × n2-standard-16"
  fi
}

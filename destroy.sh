#!/usr/bin/env bash
# =============================================================================
# Instana Standard Edition — Teardown / Destroy Script
# =============================================================================
# Reads state from .install-state.json written by install.sh and removes the
# cloud resources it records in safe reverse order, through the provider that
# created them (providers/<provider>.sh; a state without one is GCP).
#
# Usage:
#   ./destroy.sh [--dry-run]
# =============================================================================

set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly STATE_FILE="${SCRIPT_DIR}/.install-state.json"
readonly LOG_FILE="${SCRIPT_DIR}/destroy-$(date +%Y%m%d-%H%M%S).log"

# Colours only on a terminal without NO_COLOR; the log file stays plain text.
if [[ -t 1 && -t 2 && -z "${NO_COLOR:-}" && "${TERM:-}" != dumb ]]; then
  RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
  CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'; USE_COLOR=1
else
  RED=''; GREEN=''; YELLOW=''; CYAN=''; BOLD=''; RESET=''; USE_COLOR=0
fi
log_tee() {
  if [[ "$USE_COLOR" != 1 ]]; then tee -a "$LOG_FILE"; return; fi
  local line plain re=$'\e''\[[0-9;]*m'
  while IFS= read -r line || [[ -n "$line" ]]; do
    printf '%s\n' "$line"
    plain="$line"
    while [[ "$plain" =~ $re ]]; do plain="${plain/"${BASH_REMATCH[0]}"/}"; done
    printf '%s\n' "$plain" >> "$LOG_FILE"
  done
}

DRY_RUN=false

log()  { echo -e "${CYAN}[INFO]${RESET}  $*" | log_tee; }
ok()   { echo -e "${GREEN}[OK]${RESET}    $*" | log_tee; }
warn() { echo -e "${YELLOW}[WARN]${RESET}  $*" | log_tee; }
err()  { echo -e "${RED}[ERROR]${RESET} $*" | log_tee; }
die()  { err "$*"; exit 1; }
run()  {
  if [[ "$DRY_RUN" == true ]]; then
    { printf "${YELLOW}[DRY-RUN]${RESET} "; printf '%q ' "$@"; printf '\n'; } | log_tee
  else
    printf '>> ' >> "$LOG_FILE"
    printf '%q ' "$@" >> "$LOG_FILE"
    printf '\n' >> "$LOG_FILE"
    "$@"
  fi
}

for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=true; warn "Dry-run mode — no resources will be deleted." ;;
    *) die "Unknown argument: $arg" ;;
  esac
done

[[ -f "$STATE_FILE" ]] || die "State file not found: ${STATE_FILE}\nRun install.sh first."

get_state() {
  jq -r --arg k "$1" '.[$k] // empty' "$STATE_FILE"
}

for _provider_file in common.sh gcp.sh ssh.sh; do
  [[ -f "${SCRIPT_DIR}/providers/${_provider_file}" ]] ||
    die "providers/${_provider_file} is missing from ${SCRIPT_DIR}; restore it from git (git checkout -- . && git pull origin main)."
  source "${SCRIPT_DIR}/providers/${_provider_file}"
done
unset _provider_file
resolve_provider || exit 1

# Where the recorded resources live (GCP: project and zone).
DESTROY_SCOPE="" DESTROY_LOCATION=""
provider_destroy_target

# The state file must actually record resources. A file holding only progress
# checkpoints (an interrupted phase 1) or nothing usable is refused with a
# pointer to the name-based clean-up in install.sh, instead of pretending that
# "all resources were deleted".
recorded=$(jq -r --arg re "$(provider_state_resource_pattern)" 'to_entries[] | select(.key | test($re)) | .key' "$STATE_FILE" 2>/dev/null | wc -l)
if [[ -z "$DESTROY_SCOPE" || -z "$DESTROY_LOCATION" || "$recorded" -eq 0 ]]; then
  err "The state file records no ${PROVIDER_LABEL} resources ($(provider_destroy_target_text), recorded resources: ${recorded})."
  provider_text_or destroy_nothing_hint \
    "  Nothing can be deleted from it. If VMs or disks still exist in ${PROVIDER_LABEL}, remove them by VM name:" \
    "      ./install.sh   ->  'clean up (preview)' / 'clean up'   (asks project, zone and VM name, e.g. instana-0)" >&2
  if [[ "$DRY_RUN" != true ]]; then
    mv -f "$STATE_FILE" "${STATE_FILE}.$(date +%Y%m%d-%H%M%S).empty" 2>/dev/null &&
      warn "The unusable state file was set aside as $(basename "${STATE_FILE}").*.empty."
  fi
  exit 1
fi
provider_destroy_validate_target || exit 1

echo ""
echo -e "${BOLD}${RED}════════════════════════════════════════════════════════════════${RESET}"
echo -e "${BOLD}${RED}  $(provider_text_or destroy_banner "WARNING: This will permanently delete all Instana ${PROVIDER_LABEL} resources")${RESET}"
echo -e "${BOLD}${RED}════════════════════════════════════════════════════════════════${RESET}"
echo ""
echo "  State file: ${STATE_FILE}"
echo "  Log file:   ${LOG_FILE}"
echo ""

# A preview deletes nothing, so it never asks for the destructive phrase.
if [[ "$DRY_RUN" != true ]]; then
  expected="DELETE ${DESTROY_SCOPE}/${DESTROY_LOCATION}"
  read -rp "$(echo -e "${RED}?${RESET} Type '${expected}' to confirm deletion: ")" confirm
  [[ "$confirm" == "$expected" ]] || { log "Aborted."; exit 0; }
fi

echo ""

DELETED=0; MISSING=0; DESTROY_SUMMARY=""; DESTROY_FAILED=()
log "Reading resources from state file..."
provider_destroy_from_state

# The state file goes only when every recorded resource is deleted or really
# gone. Anything that could not be checked or deleted keeps it, so a second
# run (after the cause is fixed) still knows what to delete.
if (( ${#DESTROY_FAILED[@]} > 0 )); then
  echo ""
  err "${#DESTROY_FAILED[@]} recorded resource(s) could not be checked or deleted:"
  printf '         - %s\n' "${DESTROY_FAILED[@]}" | log_tee
  {
    echo ""
    echo -e "${BOLD}  HOW TO RESOLVE${RESET}"
    echo "  The state file was kept (${STATE_FILE}); nothing it records is forgotten."
    echo "  The gcloud message for each resource is above. Usual causes and fixes:"
    echo "    - expired or missing login:      gcloud auth login"
    echo "    - wrong account or project:      gcloud config list   (account and project)"
    echo "    - missing permission:            ask for roles/compute.instanceAdmin.v1 and"
    echo "                                     roles/compute.securityAdmin on project ${DESTROY_SCOPE}"
    echo "  Then run the same command again; resources already deleted are reported as not found:"
    echo "      ./install.sh --destroy"
    echo ""
  } | log_tee
  [[ "$DRY_RUN" == true ]] || { echo -e "  Log: ${LOG_FILE}"; exit 1; }
elif [[ "$DRY_RUN" != true ]]; then
  rm -f "$STATE_FILE"
  ok "State file removed."
fi

echo ""
if [[ -n "$DESTROY_SUMMARY" ]]; then
  ok "$DESTROY_SUMMARY"
elif [[ "$DRY_RUN" == true ]]; then
  ok "Preview finished: ${DELETED} resource(s) would be deleted, ${MISSING} recorded resource(s) no longer exist."
elif (( DELETED > 0 )); then
  ok "Deleted ${DELETED} resource(s); ${MISSING} recorded resource(s) no longer existed."
else
  warn "Nothing was deleted: none of the ${MISSING} recorded resource(s) exist any more."
fi
echo -e "  Log: ${LOG_FILE}"
echo ""

#!/usr/bin/env bash
# Only explicitly allowlisted non-secret values are serialized. Never source JSON.
CONFIG_LOADED=false
PARAMETER_KEYS=(TOPOLOGY INSTALL_MODE INSTALL_TYPE UBUNTU_VERSION GCP_PROJECT
  GCP_REGION GCP_ZONE GCP_NETWORK GCP_SUBNET SSH_SOURCE_CIDR VM_NAME
  NODE0_NAME NODE1_NAME NODE2_NAME NODE3_NAME NODE4_NAME VM_CPUS VM_RAM_GB NODE_CPUS NODE_RAM_GB
  MACHINE_TYPE BASE_DOMAIN TENANT_NAME UNIT_NAME TLS_MODE TLS_CRT_PATH
  TLS_KEY_PATH AIRGAP_ARCHIVE KUBE_USER_ACCESS STANCTL_UP_TIMEOUT)

# Provider parameters saved next to the common ones (none for GCP). The
# provider layer is not loaded when this file is used on its own (tests).
saved_provider_keys() {
  ! declare -F provider_saved_param_keys >/dev/null || provider_saved_param_keys
}

save_parameters() {
  [[ "$DRY_RUN" == true ]] && return 0
  if [[ "${RESUME:-false}" == true ]]; then
    [[ -f "$CONFIG_FILE" ]] || die "Resume requires the original .install-config.json; no parameters were changed."
    log "Resume mode: saved non-secret parameters are locked and were not rewritten."
    return 0
  fi
  [[ ! -L "$CONFIG_FILE" ]] || die "Refusing symlink configuration."
  local key temp json='{}'
  for key in "${PARAMETER_KEYS[@]}" $(saved_provider_keys); do
    json=$(jq --arg k "$key" --arg v "${!key:-}" '.[$k]=$v' <<< "$json")
  done
  # Nodes 3 and 4 exist only in a five-node deployment. Leaving the keys out
  # otherwise keeps saved files (and the manifest of a running three-node
  # deployment) exactly as before five-node existed.
  [[ "${TOPOLOGY:-}" == five-node ]] || json=$(jq 'del(.NODE3_NAME, .NODE4_NAME)' <<< "$json")
  if [[ ( "${TOPOLOGY:-}" == three-node || "${TOPOLOGY:-}" == five-node ) && -f "$STATE_FILE" ]]; then
    local original
    original=$(get_state deployment_manifest)
    if [[ -n "$original" && "$original" != "$(jq -cS . <<< "$json")" ]]; then
      # This folder records another deployment (other topology, other names):
      # a NEW deployment was asked for. The operator decides here, before its
      # saved parameters are overwritten: resume it (same topology only),
      # delete its resources, or set its state and parameters aside.
      if declare -F handle_existing_state_for_new_deployment >/dev/null; then
        handle_existing_state_for_new_deployment
        if [[ "${RESUME:-false}" == true ]]; then
          # Resumed with ITS saved parameters, not the answers just given.
          [[ "${PARAMS_SOURCE:-}" != import ]] ||
            die_with_steps "The deployment recorded in this folder can only be resumed with the parameters it was started with; the values from ${INPUT_LABEL:-the input file} cannot change it." \
              "Continue that deployment without --config (its saved parameters are used):|./install.sh --resume" \
              "*To install the deployment from the file instead, run it in a new folder, or choose 'set the old state file aside' when asked."
          for key in "${PARAMETER_KEYS[@]}" $(saved_provider_keys); do
            printf -v "$key" '%s' "$(jq -r --arg k "$key" '.parameters[$k] // empty' "$CONFIG_FILE")"
          done
          log "Resuming the recorded ${TOPOLOGY} deployment with its saved parameters (the answers just given are not used)."
          return 0
        fi
      else
        die_with_steps "The parameters differ from the ones the ${TOPOLOGY} deployment recorded in this folder was started with (original configuration preserved)." \
          "Continue the recorded deployment with its saved parameters (choose 'reuse saved parameters'):|./install.sh --resume" \
          "*Or remove that deployment first and then start a new one: ./install.sh --destroy"
      fi
    fi
  fi
  temp=$(mktemp "${CONFIG_FILE}.XXXXXX")
  chmod 600 "$temp"
  jq -n --argjson parameters "$json" \
    '{schema_version:1,parameters:$parameters}' > "$temp"
  mv -f "$temp" "$CONFIG_FILE"
  log "Non-secret parameters saved (permissions 600)."
}

# Secrets are re-entered on every run. An empty or invalid value re-asks; the
# run stops only when the operator confirms the cancellation (confirm_cancel
# from install.sh) or when input is closed.
reask_secret() {
  local var_name="$1" prompt_text="$2" label="$3" value
  while true; do
    value=$(prompt_secret "$var_name" "$prompt_text") || die "Input ended; installation cancelled. Nothing was created."
    if validate_secret "$value" "$label"; then
      printf -v "$var_name" '%s' "$value"
      return 0
    fi
    if declare -F confirm_cancel >/dev/null; then confirm_cancel; else die "${label} is required."; fi
  done
}

# offer_saved_parameters [CHOICE] — CHOICE ("reuse saved parameters" or
# "edit parameters (saved text values as defaults)") was already made in the
# parameter-source menu; without it the question is asked here.
offer_saved_parameters() {
  local preset="${1:-}"
  if [[ ! -f "$CONFIG_FILE" ]]; then
    [[ "${RESUME:-false}" != true ]] || die "Resume requires the original .install-config.json alongside install.sh."
    return 1
  fi
  [[ ! -L "$CONFIG_FILE" && -O "$CONFIG_FILE" ]] || die "Unsafe config ownership or symlink."
  jq -e 'type=="object" and .schema_version==1 and
    (.parameters|type)=="object" and
    (.parameters|all(.[]; type=="string"))' "$CONFIG_FILE" >/dev/null || die "Invalid saved configuration."
  chmod 600 "$CONFIG_FILE"
  local key choice
  # A readable table instead of raw JSON (empty values left out).
  echo "Saved parameters of this deployment (keys and the admin password are never saved):" >&2
  jq -r '.parameters | to_entries[] | select(.value != "") | "  \(.key)\t\(.value)"' "$CONFIG_FILE" 2>/dev/null |
    awk -F'\t' '{printf "%-24s %s\n", $1, $2}' >&2
  if [[ "${RESUME:-false}" == true ]]; then
    echo "Resume mode: automatically reusing locked saved parameters; editing is disabled." >&2
    choice="reuse saved parameters"
  elif [[ -n "$preset" ]]; then
    choice="$preset"
  else
    choice=$(prompt_choice "Previous configuration found:" \
      "reuse saved parameters" "edit parameters (saved text values as defaults)")
  fi
  CONFIG_LOADED=true
  [[ "$choice" == "reuse saved parameters" ]] || return 1
  for key in "${PARAMETER_KEYS[@]}" $(saved_provider_keys); do
    printf -v "$key" '%s' "$(jq -r --arg k "$key" '.parameters[$k] // empty' "$CONFIG_FILE")"
  done
  ! declare -F provider_check_saved_params >/dev/null || provider_check_saved_params
  [[ "$TOPOLOGY" == single-node || "$TOPOLOGY" == three-node || "$TOPOLOGY" == five-node ]] || die "Invalid saved topology."
  [[ "$INSTALL_MODE" == online || "$INSTALL_MODE" == air-gapped ]] || die "Invalid saved connectivity."
  [[ "$INSTALL_TYPE" == demo || "$INSTALL_TYPE" == production ]] || die "Invalid saved installation type."
  validate_fqdn "$BASE_DOMAIN" || die "Saved base domain is invalid."
  validate_tenant_unit_name "$TENANT_NAME" Tenant || die "Saved tenant name is invalid."
  validate_tenant_unit_name "$UNIT_NAME" Unit || die "Saved unit name is invalid."
  ! provider_uses_param SSH_SOURCE_CIDR || validate_cidr "$SSH_SOURCE_CIDR" || die "Saved SSH CIDR is invalid."
  declare -F hint >/dev/null && hint "The admin password and the three Instana keys are never saved; type them again (hidden, • per character)." \
    "Use the same ones as when this deployment was started: download key = software repository, agent key = agents," \
    "sales key = license."
  reask_secret ADMIN_PASSWORD "Instana admin password" "Admin password"
  reask_secret DOWNLOAD_KEY "Instana download key" "Download key"
  reask_secret AGENT_KEY "Instana agent key" "Agent key"
  reask_secret SALES_KEY "Instana sales key" "Sales key"
  declare -F select_versions_upfront >/dev/null && select_versions_upfront
  if [[ "$TLS_MODE" == "provide custom certificate files" ]]; then
    [[ -f "$TLS_CRT_PATH" && -f "$TLS_KEY_PATH" ]] || die "Custom TLS files missing."
  else
    [[ "$TLS_MODE" == "auto-generate (self-signed)" ]] || die "Invalid TLS mode."
  fi
  if [[ "$INSTALL_MODE" == air-gapped ]]; then
    # Re-inspect the saved archive so versions come from the file, not from config.
    inspect_airgapped_archive "$AIRGAP_ARCHIVE" ||
      die_with_steps "The saved air-gapped package is missing or invalid: ${AIRGAP_ARCHIVE}" \
        "Put the package this deployment was started with back at that path:|ls -l ${AIRGAP_ARCHIVE}" \
        "Then rerun (add --resume to continue a started deployment):|./install.sh"
    verify_airgap_archive_matches_state
  fi
  return 0
}

# Resume must continue with the package the deployment was started with: once
# an import is recorded, a replaced archive (other stanctl/backend) stops here.
verify_airgap_archive_matches_state() {
  [[ "${RESUME:-false}" == true ]] || return 0
  local recorded_backend recorded_cli
  recorded_backend=$(get_state backend_version); recorded_cli=$(get_state stanctl_cli_version)
  [[ -n "$recorded_backend" ]] || return 0
  if [[ "$recorded_backend" != "$BACKEND_VERSION" || ( -n "$recorded_cli" && "$recorded_cli" != "$STANCTL_CLI_VERSION" ) ]]; then
    die_with_steps "${AIRGAP_ARCHIVE} now holds stanctl ${STANCTL_CLI_VERSION} / backend ${BACKEND_VERSION}, but this deployment imported stanctl ${recorded_cli:-?} / backend ${recorded_backend}." \
      "Put the original package back at ${AIRGAP_ARCHIVE}, then continue:|./install.sh --resume" \
      "*Or remove this deployment and start a new one with the new package: ./install.sh --destroy"
  fi
}

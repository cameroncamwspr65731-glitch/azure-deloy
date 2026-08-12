#!/usr/bin/env bash
set -Eeuo pipefail

# Optional overrides:
#   AZURE_SUBSCRIPTION_ID, FOUNDRY_PROJECT_NAME, FOUNDRY_RESOURCE_GROUP,
#   FOUNDRY_ACCOUNT_NAME, DEPLOYMENT_SKU, TEXT_MODEL_TPM,
#   TPM_PER_CAPACITY_UNIT, DRY_RUN

TEXT_MODEL_TPM="${TEXT_MODEL_TPM:-100000}"
TPM_PER_CAPACITY_UNIT="${TPM_PER_CAPACITY_UNIT:-1000}"
DRY_RUN="${DRY_RUN:-0}"

log() {
  printf '[foundry-deploy] %s\n' "$*" >&2
}

die() {
  log "ERROR: $*"
  exit 1
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

run() {
  if [[ "$DRY_RUN" == "1" ]]; then
    printf '[dry-run]'
    printf ' %q' "$@"
    printf '\n'
    return 0
  fi

  "$@"
}

require_positive_integer() {
  local name="$1"
  local value="$2"

  [[ "$value" =~ ^[1-9][0-9]*$ ]] || die "$name must be a positive integer, got: $value"
}

select_subscription() {
  local subscription_id="${AZURE_SUBSCRIPTION_ID:-}"

  if [[ -n "$subscription_id" ]]; then
    az account set --subscription "$subscription_id"
  else
    subscription_id="$(az account show --query id -o tsv 2>/dev/null)" ||
      die "Azure CLI is not logged in. Run: az login"
  fi

  [[ -n "$subscription_id" ]] || die "No active Azure subscription found"
  printf '%s\n' "$subscription_id"
}

project_matches_filters() {
  local project_name="$1"
  local resource_group="$2"
  local wanted_project="${FOUNDRY_PROJECT_NAME:-}"
  local wanted_rg="${FOUNDRY_RESOURCE_GROUP:-}"

  project_name="${project_name##*/}"
  [[ -z "$wanted_project" || "$project_name" == "$wanted_project" ]] || return 1
  [[ -z "$wanted_rg" || "$resource_group" == "$wanted_rg" ]] || return 1
}

resource_group_from_id() {
  local resource_id="$1"

  if [[ "$resource_id" =~ /resourceGroups/([^/]+) ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
  fi
}

discover_new_foundry_projects() {
  local subscription_id="$1"
  local rows
  local project_id project_name resource_group
  local account_id account_name

  rows="$(az resource list \
    --subscription "$subscription_id" \
    --resource-type 'Microsoft.CognitiveServices/accounts/projects' \
    --query '[].[id,name,resourceGroup]' \
    -o tsv 2>/dev/null || true)"

  while IFS=$'\t' read -r project_id project_name resource_group; do
    [[ -n "$project_id" ]] || continue
    [[ -n "$resource_group" ]] || resource_group="$(resource_group_from_id "$project_id")"
    project_matches_filters "$project_name" "$resource_group" || continue
    account_id="${project_id%/projects/*}"
    account_name="${account_id##*/}"
    [[ -z "${FOUNDRY_ACCOUNT_NAME:-}" || "$account_name" == "$FOUNDRY_ACCOUNT_NAME" ]] || continue
    printf '%s\t%s\t%s\t%s\n' "$project_id" "${project_name##*/}" "$resource_group" "$account_name"
  done <<< "$rows"
}

latest_projects_api_version() {
  local versions version first_version=""

  versions="$(az provider show \
    --namespace Microsoft.CognitiveServices \
    --query "resourceTypes[?resourceType=='accounts/projects'].apiVersions[]" \
    -o tsv 2>/dev/null || true)"

  while IFS= read -r version; do
    [[ -n "$version" ]] || continue
    [[ -n "$first_version" ]] || first_version="$version"
    if [[ "$version" != *preview* ]]; then
      printf '%s\n' "$version"
      return 0
    fi
  done <<< "$versions"

  [[ -n "$first_version" ]] && printf '%s\n' "$first_version"
}

discover_projects_via_accounts() {
  local subscription_id="$1"
  local api_version account_rows
  local account_id account_name resource_group project_rows
  local project_id project_name

  api_version="$(latest_projects_api_version)"
  [[ -n "$api_version" ]] || return 0

  account_rows="$(az resource list \
    --subscription "$subscription_id" \
    --resource-type 'Microsoft.CognitiveServices/accounts' \
    --query "[?kind=='AIServices'].[id,name,resourceGroup]" \
    -o tsv 2>/dev/null || true)"

  while IFS=$'\t' read -r account_id account_name resource_group; do
    [[ -n "$account_id" ]] || continue
    [[ -z "${FOUNDRY_ACCOUNT_NAME:-}" || "$account_name" == "$FOUNDRY_ACCOUNT_NAME" ]] || continue
    [[ -z "${FOUNDRY_RESOURCE_GROUP:-}" || "$resource_group" == "$FOUNDRY_RESOURCE_GROUP" ]] || continue

    project_rows="$(az rest \
      --method get \
      --url "https://management.azure.com${account_id}/projects?api-version=${api_version}" \
      --query 'value[].[id,name]' \
      -o tsv 2>/dev/null || true)"

    while IFS=$'\t' read -r project_id project_name; do
      [[ -n "$project_id" ]] || continue
      project_matches_filters "$project_name" "$resource_group" || continue
      printf '%s\t%s\t%s\t%s\n' "$project_id" "${project_name##*/}" "$resource_group" "$account_name"
    done <<< "$project_rows"
  done <<< "$account_rows"
}

discover_legacy_foundry_projects() {
  local subscription_id="$1"
  local rows project_id project_name resource_group account_rows
  local account_id account_name account_rg

  rows="$(az resource list \
    --subscription "$subscription_id" \
    --resource-type 'Microsoft.MachineLearningServices/workspaces' \
    --query "[?kind=='Project'].[id,name,resourceGroup]" \
    -o tsv 2>/dev/null || true)"

  while IFS=$'\t' read -r project_id project_name resource_group; do
    [[ -n "$project_id" ]] || continue
    project_matches_filters "$project_name" "$resource_group" || continue

    account_rows="$(az resource list \
      --subscription "$subscription_id" \
      --resource-group "$resource_group" \
      --resource-type 'Microsoft.CognitiveServices/accounts' \
      --query "[?kind=='AIServices'].[id,name,resourceGroup]" \
      -o tsv 2>/dev/null || true)"

    while IFS=$'\t' read -r account_id account_name account_rg; do
      [[ -n "$account_id" ]] || continue
      [[ -z "${FOUNDRY_ACCOUNT_NAME:-}" || "$account_name" == "$FOUNDRY_ACCOUNT_NAME" ]] || continue
      printf '%s\t%s\t%s\t%s\n' "$project_id" "$project_name" "$account_rg" "$account_name"
    done <<< "$account_rows"
  done <<< "$rows"
}

select_foundry_target() {
  local subscription_id="$1"
  local matches=""
  local count

  if [[ -n "${FOUNDRY_ACCOUNT_NAME:-}" && -n "${FOUNDRY_RESOURCE_GROUP:-}" ]]; then
    printf '%s\t%s\t%s\t%s\n' \
      '(account override)' "${FOUNDRY_PROJECT_NAME:-(not selected)}" \
      "$FOUNDRY_RESOURCE_GROUP" "$FOUNDRY_ACCOUNT_NAME"
    return 0
  fi

  matches="$(discover_new_foundry_projects "$subscription_id")"
  [[ -n "$matches" ]] || matches="$(discover_projects_via_accounts "$subscription_id")"
  [[ -n "$matches" ]] || matches="$(discover_legacy_foundry_projects "$subscription_id")"

  [[ -n "$matches" ]] || die "No matching Foundry project found. Set FOUNDRY_PROJECT_NAME, or set both FOUNDRY_ACCOUNT_NAME and FOUNDRY_RESOURCE_GROUP."

  count="$(printf '%s\n' "$matches" | awk 'NF { count++ } END { print count + 0 }')"
  if (( count > 1 )); then
    log "More than one Foundry target matched:"
    printf '%s\n' "$matches" | awk -F '\t' '{ printf "  project=%s  resource-group=%s  account=%s\n", $2, $3, $4 }' >&2
    die "Set FOUNDRY_PROJECT_NAME (and FOUNDRY_RESOURCE_GROUP if needed) to select one project"
  fi

  printf '%s\n' "$matches"
}

model_metadata() {
  local resource_group="$1"
  local account_name="$2"
  local model_name="$3"
  local default_row rows

  default_row="$(az cognitiveservices account list-models \
    --resource-group "$resource_group" \
    --name "$account_name" \
    --query "[?name=='${model_name}' && isDefaultVersion==\`true\`] | [0].[format,version]" \
    -o tsv 2>/dev/null || true)"

  if [[ -n "$default_row" ]]; then
    printf '%s\n' "$default_row"
    return 0
  fi

  rows="$(az cognitiveservices account list-models \
    --resource-group "$resource_group" \
    --name "$account_name" \
    --query "[?name=='${model_name}'].[format,version]" \
    -o tsv 2>/dev/null || true)"

  [[ -n "$rows" ]] || return 1
  printf '%s\n' "$rows" | sort -t $'\t' -k2,2 | tail -n 1
}

available_skus() {
  local resource_group="$1"
  local account_name="$2"
  local model_name="$3"
  local model_version="$4"

  az cognitiveservices account list-models \
    --resource-group "$resource_group" \
    --name "$account_name" \
    --query "[?name=='${model_name}' && version=='${model_version}'].skus[].name" \
    -o tsv 2>/dev/null || true
}

choose_sku() {
  local resource_group="$1"
  local account_name="$2"
  local model_name="$3"
  local model_version="$4"
  local skus preferred sku

  if [[ -n "${DEPLOYMENT_SKU:-}" ]]; then
    printf '%s\n' "$DEPLOYMENT_SKU"
    return 0
  fi

  skus="$(available_skus "$resource_group" "$account_name" "$model_name" "$model_version")"
  for preferred in GlobalStandard Standard DataZoneStandard; do
    while IFS= read -r sku; do
      [[ "$sku" == "$preferred" ]] && printf '%s\n' "$sku" && return 0
    done <<< "$skus"
  done

  sku="$(printf '%s\n' "$skus" | awk 'NF { print; exit }')"
  printf '%s\n' "${sku:-GlobalStandard}"
}

deploy_model() {
  local resource_group="$1"
  local account_name="$2"
  local model_name="$3"
  local capacity="${4:-}"
  local metadata model_format model_version sku
  local -a command

  metadata="$(model_metadata "$resource_group" "$account_name" "$model_name")" ||
    die "Model '$model_name' is not available for account '$account_name' in its current region"
  IFS=$'\t' read -r model_format model_version <<< "$metadata"
  [[ -n "$model_format" && -n "$model_version" ]] || die "Could not resolve format/version for model '$model_name'"

  sku="$(choose_sku "$resource_group" "$account_name" "$model_name" "$model_version")"
  command=(
    az cognitiveservices account deployment create
    --resource-group "$resource_group"
    --name "$account_name"
    --deployment-name "$model_name"
    --model-name "$model_name"
    --model-format "$model_format"
    --model-version "$model_version"
    --sku-name "$sku"
  )

  if [[ -n "$capacity" ]]; then
    command+=(--sku-capacity "$capacity")
  fi

  log "Deploying $model_name (version=$model_version, sku=$sku${capacity:+, capacity=$capacity})"
  run "${command[@]}" --only-show-errors -o none
}

main() {
  local subscription_id target
  local project_id project_name resource_group account_name
  local text_capacity

  require_command az
  require_command awk
  require_command sort
  require_positive_integer TEXT_MODEL_TPM "$TEXT_MODEL_TPM"
  require_positive_integer TPM_PER_CAPACITY_UNIT "$TPM_PER_CAPACITY_UNIT"
  (( TEXT_MODEL_TPM % TPM_PER_CAPACITY_UNIT == 0 )) ||
    die "TEXT_MODEL_TPM must be divisible by TPM_PER_CAPACITY_UNIT"
  text_capacity=$((TEXT_MODEL_TPM / TPM_PER_CAPACITY_UNIT))

  subscription_id="$(select_subscription)"
  target="$(select_foundry_target "$subscription_id")"
  IFS=$'\t' read -r project_id project_name resource_group account_name <<< "$target"

  log "Subscription: $subscription_id"
  log "Foundry project: $project_name"
  log "AI Services account: $account_name (resource group: $resource_group)"
  log "Text-model target: $TEXT_MODEL_TPM TPM -> Azure capacity $text_capacity"

  deploy_model "$resource_group" "$account_name" 'gpt-5.6-sol' "$text_capacity"
  deploy_model "$resource_group" "$account_name" 'gpt-5.6-luna' "$text_capacity"
  deploy_model "$resource_group" "$account_name" 'gpt-image-2'

  log "All deployments completed"
}

main "$@"

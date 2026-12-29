#!/usr/bin/env bash
set -Eeuo pipefail

export AWS_PAGER=""
export AWS_CLI_AUTO_PROMPT=off

info() {
  printf 'INFO: %s\n' "$*" >&2
}

warn() {
  printf 'WARN: %s\n' "$*" >&2
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

require_aws() {
  local version
  require_command aws
  version="$(aws --version 2>&1)"
  case "$version" in
    aws-cli/2.*) ;;
    *) die "AWS CLI v2 is required (found: $version)" ;;
  esac
  aws sts get-caller-identity --output json >/dev/null \
    || die "AWS identity check failed. Verify credentials, network access, and the STS endpoint."
}

require_jq() {
  require_command jq
}

configured_region() {
  local region
  region="${AWS_REGION:-${AWS_DEFAULT_REGION:-}}"
  if [[ -z "$region" ]]; then
    region="$(aws configure get region 2>/dev/null || true)"
  fi
  printf '%s\n' "$region"
}

require_region() {
  local region
  region="$(configured_region)"
  [[ -n "$region" ]] || die \
    "No AWS region configured. Set AWS_REGION, AWS_DEFAULT_REGION, or a profile region."
  printf '%s\n' "$region"
}

cloudwatch_log_group() {
  local name="$1" region="$2"
  aws logs describe-log-groups --region "$region" --log-group-name-prefix="$name" \
    --output json | jq -ce --arg name "$name" '.logGroups[] | select(.logGroupName == $name)'
}

require_logs_retention_metadata() {
  if ! aws logs describe-log-groups --generate-cli-skeleton output --output json |
    jq -e '.logGroups[0] | has("retentionPolicyName")' >/dev/null; then
    die "Update AWS CLI v2 to a release that supports CloudWatch account-level retention metadata."
  fi
}

confirm() {
  local prompt="$1"
  local answer
  if [[ "${ASSUME_YES:-false}" == "true" ]]; then
    return 0
  fi
  if [[ ! -t 0 ]]; then
    die "Confirmation requires a terminal. Re-run with --yes after reviewing the preview."
  fi
  read -r -p "$prompt [y/N] " answer
  case "$answer" in
    y | Y | yes | YES | Yes) return 0 ;;
    *) die "Cancelled" ;;
  esac
}

usage() {
  cat <<'EOF'
Usage: set-log-retention.sh --log-group NAME --days N [--execute] [--yes]

Preview a retention change for one CloudWatch Logs group. N must be a retention value
accepted by CloudWatch Logs. Nothing changes without --execute; --yes skips the
interactive confirmation.
EOF
}

log_group=""
days=""
execute=false
ASSUME_YES=false
while (( $# > 0 )); do
  case "$1" in
    --log-group) [[ $# -ge 2 ]] || die "--log-group requires a name"; log_group="$2"; shift 2 ;;
    --days) [[ $# -ge 2 ]] || die "--days requires a value"; days="$2"; shift 2 ;;
    --execute) execute=true; shift ;;
    --yes) ASSUME_YES=true; shift ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "Unknown argument: $1" ;;
  esac
done

[[ -n "$log_group" ]] || die "--log-group is required"
case "$days" in
  1 | 3 | 5 | 7 | 14 | 30 | 60 | 90 | 120 | 150 | 180 | 365 | 400 | 545 | 731 | 1096 | \
    1827 | 2192 | 2557 | 2922 | 3288 | 3653) ;;
  *) die "--days must be one of: 1 3 5 7 14 30 60 90 120 150 180 365 400 545 731 1096 1827 2192 2557 2922 3288 3653" ;;
esac

require_aws
region="$(require_region)"

require_jq
require_logs_retention_metadata
current="$(cloudwatch_log_group "$log_group" "$region")" || die "Could not find log group: $log_group"
printf 'LOG_GROUP\tRETENTION_DAYS\tACCOUNT_POLICY\tCLASS\tSTORED_BYTES\n'
jq -r '[.logGroupName, (.retentionInDays // "-"), (.retentionPolicyName // "-"),
         (.logGroupClass // "STANDARD"), .storedBytes] | @tsv' <<<"$current"
info "Proposed retention: ${days} days"

if jq -e '.logGroupClass == "DELIVERY" or .retentionPolicyName != null' <<<"$current" >/dev/null; then
  die "This group uses fixed Delivery retention or an account retention policy. Group-level changes cannot set its effective retention."
fi

if [[ "$execute" != "true" ]]; then
  warn "Preview only. Re-run with --execute to set retention."
  exit 0
fi

confirm "Set retention on ${log_group} to ${days} days?"
current="$(cloudwatch_log_group "$log_group" "$region")" || die "Could not recheck log group: $log_group"
if jq -e '.logGroupClass == "DELIVERY" or .retentionPolicyName != null' <<<"$current" >/dev/null; then
  die "The group is now governed by fixed Delivery retention or an account policy."
fi
aws logs put-retention-policy --region "$region" \
  --log-group-name="$log_group" --retention-in-days "$days"
info "CloudWatch Logs accepted the group-level retention setting for ${log_group}."

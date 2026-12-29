#!/usr/bin/env bash
set -Eeuo pipefail

export AWS_PAGER=""
export AWS_CLI_AUTO_PROMPT=off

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

validate_output() {
  case "$1" in
    table | json | text) ;;
    *) die "Unsupported output format '$1' (expected table, json, or text)" ;;
  esac
}

require_logs_retention_metadata() {
  if ! aws logs describe-log-groups --generate-cli-skeleton output --output json |
    jq -e '.logGroups[0] | has("retentionPolicyName")' >/dev/null; then
    die "Update AWS CLI v2 to a release that supports CloudWatch account-level retention metadata."
  fi
}

usage() {
  cat <<'EOF'
Usage: log-groups-without-retention.sh [--output table|json|text]

List CloudWatch Logs groups in the configured region without a group or account
retention policy. Fixed-retention Delivery groups are excluded. Default output: table.
EOF
}

output=table
while (( $# > 0 )); do
  case "$1" in
    --output) [[ $# -ge 2 ]] || die "--output requires a value"; output="$2"; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "Unknown argument: $1" ;;
  esac
done

validate_output "$output"
require_aws
require_jq
region="$(require_region)"
require_logs_retention_metadata

# Backticks are literal JMESPath syntax.
# shellcheck disable=SC2016
aws logs describe-log-groups \
  --region "$region" \
  --query 'logGroups[?retentionInDays==null && retentionPolicyName==null && logGroupClass!=`DELIVERY`].{LogGroup:logGroupName,StoredBytes:storedBytes,CreatedMillis:creationTime,Class:logGroupClass}' \
  --output "$output"

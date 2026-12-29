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

usage() {
  cat <<'EOF'
Usage: inventory.sh [--output table|json|text]

List EC2 instances in the configured region. The default output is a table.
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
region="$(require_region)"

# Backticks are literal JMESPath syntax.
# shellcheck disable=SC2016
aws ec2 describe-instances \
  --region "$region" \
  --page-size 100 \
  --include-managed-resources \
  --query 'Reservations[].Instances[].{Name:Tags[?Key==`Name`]|[0].Value,InstanceId:InstanceId,State:State.Name,Type:InstanceType,AZ:Placement.AvailabilityZone,PrivateIP:PrivateIpAddress,PublicIP:PublicIpAddress,IPv6:join(`,`,NetworkInterfaces[].Ipv6Addresses[].Ipv6Address || `[]`),LaunchTime:LaunchTime}' \
  --output "$output"

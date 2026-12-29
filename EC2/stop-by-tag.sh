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
Usage: stop-by-tag.sh --tag KEY=VALUE [--execute] [--yes]

Preview running EC2 instances selected by an exact tag, then optionally stop them.
Without --execute, no instances are changed. --yes skips the interactive confirmation
and is intended only for reviewed automation.
EOF
}

tag=""
execute=false
ASSUME_YES=false
while (( $# > 0 )); do
  case "$1" in
    --tag) [[ $# -ge 2 ]] || die "--tag requires KEY=VALUE"; tag="$2"; shift 2 ;;
    --execute) execute=true; shift ;;
    --yes) ASSUME_YES=true; shift ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "Unknown argument: $1" ;;
  esac
done

[[ "$tag" == *=* ]] || die "--tag KEY=VALUE is required"
tag_key="${tag%%=*}"
tag_value="${tag#*=}"
[[ -n "$tag_key" ]] || die "The tag key must be non-empty"

require_aws
require_jq
region="$(require_region)"
filter_value="${tag_value//\\/\\\\}"
filter_value="${filter_value//\*/\\*}"
filter_value="${filter_value//\?/\\?}"
filters="$(jq -nc \
  --arg tag_name "tag:${tag_key}" \
  --arg tag_value "$filter_value" \
  '[{Name: $tag_name, Values: [$tag_value]},
    {Name: "instance-state-name", Values: ["running"]}]')"

instances="$(aws ec2 describe-instances \
  --region "$region" \
  --page-size 100 \
  --filters "$filters" \
  --output json \
  | jq --arg key "$tag_key" --arg value "$tag_value" '[
      .Reservations[].Instances[]
      | select(.State.Name == "running")
      | select(any(.Tags[]?; .Key == $key and .Value == $value))
      | {InstanceId, Name: ([.Tags[]? | select(.Key == "Name") | .Value][0]),
         Type: .InstanceType, AZ: .Placement.AvailabilityZone, PrivateIP: .PrivateIpAddress}
    ]')"

count="$(jq 'length' <<<"$instances")"
if (( count == 0 )); then
  info "No running instances matched ${tag_key}=${tag_value} in ${region}."
  exit 0
fi

info "Matched ${count} running instance(s) in ${region}:"
jq -r '.[] | [.InstanceId, (.Name // "-"), .Type, .AZ, (.PrivateIP // "-")] | @tsv' \
  <<<"$instances" | awk 'BEGIN {print "INSTANCE_ID\tNAME\tTYPE\tAZ\tPRIVATE_IP"} {print}'

if [[ "$execute" != "true" ]]; then
  warn "Preview only. Re-run with --execute to stop these instances."
  exit 0
fi

confirm "Stop these ${count} instance(s)?"
instance_ids=()
while IFS= read -r instance_id; do
  instance_ids+=("$instance_id")
done < <(jq -r '.[].InstanceId' <<<"$instances")

aws ec2 stop-instances --region "$region" --instance-ids "${instance_ids[@]}" \
  --query 'StoppingInstances[].{InstanceId:InstanceId,Previous:PreviousState.Name,Current:CurrentState.Name}' \
  --output table

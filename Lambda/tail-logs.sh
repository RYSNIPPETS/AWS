#!/usr/bin/env bash
set -Eeuo pipefail

export AWS_PAGER=""
export AWS_CLI_AUTO_PROMPT=off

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

validate_positive_integer() {
  local LC_ALL=C
  local digits
  [[ "$2" =~ ^0*([1-9][0-9]*)$ ]] || die "$1 must be a positive integer"
  digits="${BASH_REMATCH[1]}"
  # Compare equal-length digit strings lexically to avoid signed integer overflow.
  # shellcheck disable=SC2071
  if (( ${#digits} > 19 )) ||
    { (( ${#digits} == 19 )) && [[ "$digits" > 9223372036854775807 ]]; }; then
    die "$1 is too large"
  fi
  printf '%s\n' "$digits"
}

cloudwatch_log_group() {
  local name="$1" region="$2"
  aws logs describe-log-groups --region "$region" --log-group-name-prefix="$name" \
    --output json | jq -ce --arg name "$name" '.logGroups[] | select(.logGroupName == $name)'
}

tail_cloudwatch_log_group() {
  local name="$1" region="$2" since="$3" follow="$4"
  local group class amount unit seconds start end query_id result status
  local -a args
  group="$(cloudwatch_log_group "$name" "$region")" || die "Could not find log group: $name"
  class="$(jq -r '.logGroupClass // "STANDARD"' <<<"$group")"
  case "$class" in
    STANDARD)
      args=(--region "$region" --since "$since" --format short)
      if [[ "$follow" == true ]]; then
        args+=(--follow)
      fi
      aws logs tail "${args[@]}" -- "$name"
      return
      ;;
    DELIVERY) die "Delivery-class logs are read at their configured destination." ;;
    ESSENTIALS | INFREQUENT_ACCESS) ;;
    *) die "Unsupported CloudWatch Logs class: $class" ;;
  esac

  [[ "$follow" == false ]] || die "--follow requires a Standard log group. Omit it to query recent events with Logs Insights."
  [[ "$since" =~ ^([0-9]+)([smhdw])$ ]] || die "--since must be a duration such as 30s, 10m, or 2h."
  unit="${BASH_REMATCH[2]}"
  amount="$(validate_positive_integer "--since" "${BASH_REMATCH[1]}")"
  case "$unit" in
    s) seconds=1 ;;
    m) seconds=60 ;;
    h) seconds=3600 ;;
    d) seconds=86400 ;;
    w) seconds=604800 ;;
  esac
  end="$(date -u +%s)"
  start=0
  if (( amount <= end / seconds )); then
    start=$((end - amount * seconds))
  fi
  query_id="$(aws logs start-query --region "$region" --log-group-name="$name" \
    --start-time "$start" --end-time "$end" --limit 10000 \
    --query-string 'fields @timestamp, @message | sort @timestamp desc' \
    --query queryId --output text)"
  while :; do
    result="$(aws logs get-query-results --region "$region" --query-id "$query_id" --output json)"
    status="$(jq -er '.status' <<<"$result")"
    case "$status" in
      Complete) break ;;
      Scheduled | Running) sleep 1 ;;
      *) die "Logs Insights query $query_id ended with status $status." ;;
    esac
  done
  if jq -e '(.results | length) >= 10000 or (.nextToken != null)' <<<"$result" >/dev/null; then
    warn "Showing the latest 10,000 matching events. Use a shorter --since window for a complete result."
  fi
  jq -r '.results | reverse[] | map({key: .field, value}) | from_entries
    | .["@timestamp"] + " " + .["@message"]' <<<"$result"
}

usage() {
  cat <<'EOF'
Usage: tail-logs.sh --function NAME [--since DURATION] [--follow]

Print recent events from the function's configured CloudWatch log group. The default
duration is 10m. --follow is available for Standard groups. Essentials groups
use a Logs Insights query for recent events.
EOF
}

function_name=""
since="10m"
follow=false
while (( $# > 0 )); do
  case "$1" in
    --function) [[ $# -ge 2 ]] || die "--function requires a name"; function_name="$2"; shift 2 ;;
    --since) [[ $# -ge 2 ]] || die "--since requires a duration"; since="$2"; shift 2 ;;
    --follow) follow=true; shift ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "Unknown argument: $1" ;;
  esac
done

[[ -n "$function_name" ]] || die "--function is required"
require_aws
require_jq
region="$(require_region)"

configuration="$(aws lambda get-function-configuration --region "$region" \
  --function-name="$function_name" --output json)"
log_group="$(jq -er '.LoggingConfig.LogGroup // ("/aws/lambda/" + .FunctionName)' <<<"$configuration")"
tail_cloudwatch_log_group "$log_group" "$region" "$since" "$follow"

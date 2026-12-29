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

# AWS timestamps can include a UTC offset or fractional seconds.
aws_timestamp_jq='
  def aws_timestamp:
    if type == "number" then .
    else
      capture("^(?<time>[0-9T:-]+)(?<fraction>\\.[0-9]+)?(?<zone>Z|[+-][0-9]{2}:[0-9]{2})$")
      | (((.time + "Z") | fromdateiso8601)
         + (("0" + (.fraction // "")) | tonumber)
         - (if .zone == "Z" then 0
            else (if .zone[0:1] == "+" then 1 else -1 end)
                 * ((.zone[1:3] | tonumber) * 3600 + (.zone[4:6] | tonumber) * 60)
            end))
    end;
'

usage() {
  cat <<'EOF'
Usage: audit-access-keys.sh [--days N]

List IAM user access keys, their age, status, and last use. Active keys at least N
days old are marked STALE. The default threshold is 90 days. Output is TSV.

This does not include temporary role credentials or the root user's access keys.
EOF
}

days=90
while (( $# > 0 )); do
  case "$1" in
    --days) [[ $# -ge 2 ]] || die "--days requires a value"; days="$2"; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "Unknown argument: $1" ;;
  esac
done

days="$(validate_positive_integer "--days" "$days")"
require_aws
require_jq

printf 'USER\tACCESS_KEY_ID\tSTATUS\tCREATED\tAGE_DAYS\tLAST_USED\tLAST_SERVICE\tASSESSMENT\n'

users="$(aws iam list-users --output json | jq -r '.Users[].UserName')"

while IFS= read -r user; do
  [[ -n "$user" ]] || continue
  keys="$(aws iam list-access-keys --user-name="$user" --output json \
    | jq -r '.AccessKeyMetadata[] | [.AccessKeyId, .Status, .CreateDate] | @tsv')"
  while IFS=$'\t' read -r key_id status created; do
    [[ -n "$key_id" ]] || continue
    age_days="$(jq -ner --arg value "$created" \
      "$aws_timestamp_jq"'((now - ($value | aws_timestamp)) / 86400) | floor')"
    last_used_json="$(aws iam get-access-key-last-used --access-key-id "$key_id" --output json)"
    last_used="$(jq -r '.AccessKeyLastUsed.LastUsedDate // "NEVER"' <<<"$last_used_json")"
    last_service="$(jq -r '.AccessKeyLastUsed.ServiceName // "-"' <<<"$last_used_json")"
    assessment="OK"
    if [[ "$status" == "Active" ]] && (( age_days >= days )); then
      assessment="STALE"
    elif [[ "$status" == "Inactive" ]]; then
      assessment="INACTIVE"
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$user" "$key_id" "$status" "$created" "$age_days" "$last_used" \
      "$last_service" "$assessment"
  done <<<"$keys"
done <<<"$users"

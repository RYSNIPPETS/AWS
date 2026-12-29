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

cost_explorer_periods() {
  local token="" next page
  local -a args
  while :; do
    args=("$@")
    if [[ -n "$token" ]]; then
      args+=(--next-page-token "$token")
    fi
    page="$(aws ce get-cost-and-usage --region us-east-1 --output json "${args[@]}")" || return
    jq -c '.ResultsByTime[]' <<<"$page" || return
    next="$(jq -r '.NextPageToken // empty' <<<"$page")" || return
    [[ -n "$next" ]] || break
    [[ "$next" != "$token" ]] || die "Cost Explorer repeated a continuation token."
    token="$next"
  done
}

utc_date() {
  date -u '+%Y-%m-%d'
}

utc_days_ago() {
  local days="$1"
  if date -u -d "$days days ago" '+%Y-%m-%d' >/dev/null 2>&1; then
    date -u -d "$days days ago" '+%Y-%m-%d'
  else
    date -u -v-"${days}"d '+%Y-%m-%d'
  fi
}

usage() {
  cat <<'EOF'
Usage: daily-costs.sh [--days N] [--billing-view-arn ARN]

Show daily unblended cost totals for the last N completed UTC days. The default is
14 days. Cost Explorer data can lag behind current usage. Output is TSV.
EOF
}

days=14
billing_view=""
while (( $# > 0 )); do
  case "$1" in
    --days) [[ $# -ge 2 ]] || die "--days requires a value"; days="$2"; shift 2 ;;
    --billing-view-arn) [[ -n "${2:-}" ]] || die "--billing-view-arn requires an ARN"; billing_view="$2"; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "Unknown argument: $1" ;;
  esac
done

days="$(validate_positive_integer "--days" "$days")"
require_aws
require_jq
start="$(utc_days_ago "$days")"
end="$(utc_date)"

args=(--time-period "Start=${start},End=${end}" --granularity DAILY --metrics UnblendedCost)
if [[ -n "$billing_view" ]]; then
  args+=(--billing-view-arn "$billing_view")
fi
costs="$(cost_explorer_periods "${args[@]}" | jq -s 'sort_by(.TimePeriod.Start)')"

printf 'DATE\tAMOUNT\tUNIT\tESTIMATED\n'
jq -r '.[]
  | [.TimePeriod.Start, .Total.UnblendedCost.Amount,
     .Total.UnblendedCost.Unit, .Estimated]
  | @tsv' <<<"$costs"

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
Usage: find-old-manual-snapshots.sh [--days N] [--type instance|cluster|all]

List manual RDS instance and cluster snapshots created at least N days ago in the
configured region. The defaults are 90 days and both snapshot types. Output is TSV.
EOF
}

days=90
type=all
while (( $# > 0 )); do
  case "$1" in
    --days) [[ $# -ge 2 ]] || die "--days requires a value"; days="$2"; shift 2 ;;
    --type) [[ $# -ge 2 ]] || die "--type requires a value"; type="$2"; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "Unknown argument: $1" ;;
  esac
done

case "$type" in
  all | instance | cluster) ;;
  *) die "--type must be instance, cluster, or all" ;;
esac
days="$(validate_positive_integer "--days" "$days")"
require_aws
require_jq
region="$(require_region)"
snapshots="$(
  if [[ "$type" != cluster ]]; then
    aws rds describe-db-snapshots --region "$region" --snapshot-type manual --output json || exit
  fi
  if [[ "$type" != instance ]]; then
    aws rds describe-db-cluster-snapshots --region "$region" --snapshot-type manual --output json || exit
  fi
)"
rows="$(jq -sr --arg days "$days" "$aws_timestamp_jq"'
  (now - (($days | tonumber) * 86400)) as $cutoff
  | .[]
  | ((.DBSnapshots[]? | [.DBSnapshotIdentifier, .DBInstanceIdentifier,
        .SnapshotCreateTime, .Engine, .AllocatedStorage, .Encrypted, "instance"]),
     (.DBClusterSnapshots[]? | [.DBClusterSnapshotIdentifier, .DBClusterIdentifier,
        .SnapshotCreateTime, .Engine, .AllocatedStorage, .StorageEncrypted, "cluster"]))
  | select(.[2] != null and ((.[2] | aws_timestamp) <= $cutoff))
  | @tsv
' <<<"$snapshots")"
printf 'SNAPSHOT_ID\tDB_IDENTIFIER\tCREATED\tENGINE\tSIZE_GIB\tENCRYPTED\tTYPE\n'
if [[ -n "$rows" ]]; then
  printf '%s\n' "$rows"
fi

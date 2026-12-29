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

usage() {
  cat <<'EOF'
Usage: list-admin-attachments.sh

List users, groups, and roles directly attached to AWS's managed
AdministratorAccess policy. Output is TSV.

Important: this is a narrow, useful signal—not a complete privilege-escalation or
effective-permissions analysis. Inline and custom managed policies are not inspected.
EOF
}

case "${1:-}" in
  -h | --help) usage; exit 0 ;;
  '') ;;
  *) usage >&2; die "Unknown argument: $1" ;;
esac

require_aws
require_jq

caller_arn="$(aws sts get-caller-identity --query Arn --output text)"
partition="${caller_arn#arn:}"
partition="${partition%%:*}"
policy_arn="arn:${partition}:iam::aws:policy/AdministratorAccess"

entities="$(aws iam list-entities-for-policy --policy-arn "$policy_arn" \
  --policy-usage-filter PermissionsPolicy --output json)"
printf 'ENTITY_TYPE\tENTITY_NAME\tPOLICY_ARN\n'
jq -r --arg policy "$policy_arn" '
  ((.PolicyUsers[]? | ["USER", .UserName, $policy]),
   (.PolicyGroups[]? | ["GROUP", .GroupName, $policy]),
   (.PolicyRoles[]? | ["ROLE", .RoleName, $policy]))
  | @tsv
' <<<"$entities"

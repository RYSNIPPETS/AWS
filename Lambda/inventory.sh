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

usage() {
  cat <<'EOF'
Usage: inventory.sh [--output table|json|text]

List Lambda functions in the configured region. The default output is a table.
Requires lambda:ListFunctions and lambda:GetFunctionConfiguration.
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

names="$(aws lambda list-functions --region "$region" --query 'Functions[].FunctionName' \
  --output json | jq -r '.[]')"
inventory="$(
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    # Backticks are literal JMESPath syntax.
    # shellcheck disable=SC2016
    aws lambda get-function-configuration --region "$region" --function-name="$name" \
      --query '{Function:FunctionName,Runtime:Runtime,Architectures:join(`,`,Architectures || `[]`),MemoryMiB:MemorySize,TimeoutSeconds:Timeout,CodeSizeBytes:CodeSize,Modified:LastModified,State:State,PackageType:PackageType}' \
      --output json || exit
  done <<<"$names" | jq -s '.'
)"

if [[ "$output" == json ]]; then
  printf '%s\n' "$inventory"
  exit 0
fi
rows="$(jq -r '.[] | [.Architectures, .CodeSizeBytes, .Function, .MemoryMiB, .Modified,
          .PackageType, .Runtime, .State, .TimeoutSeconds] | map(. // "-") | @tsv' <<<"$inventory")"
[[ -n "$rows" ]] || exit 0
if [[ "$output" == text ]]; then
  printf '%s\n' "$rows"
else
  {
    printf 'Architectures\tCodeSizeBytes\tFunction\tMemoryMiB\tModified\tPackageType\tRuntime\tState\tTimeoutSeconds\n'
    printf '%s\n' "$rows"
  } | awk -F '\t' '
    {
      lines[NR] = $0
      for (i = 1; i <= NF; i++) if (length($i) > widths[i]) widths[i] = length($i)
    }
    END {
      for (row = 1; row <= NR; row++) {
        count = split(lines[row], fields, FS)
        for (i = 1; i < count; i++) printf "%-*s  ", widths[i], fields[i]
        print fields[count]
      }
    }'
fi

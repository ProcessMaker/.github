#!/usr/bin/env bash
# Wait for a Harbor-replicated ECR image to finish Inspector2 scanning, then
# emit severity counts as markdown (and optional JSON).
#
# Required env:
#   IMAGE_TAG          ECR/Harbor tag (e.g. processmaker-scan-test-1)
#   EXPECTED_DIGEST    sha256:... digest from the Harbor push for this build
# Optional env:
#   ECR_REPOSITORY     default: processmaker/enterprise
#   AWS_REGION         default: us-east-1
#   POLL_SECONDS       default: 20
#   TIMEOUT_SECONDS    default: 1200
#   CONSISTENCY_POLLS  consecutive identical counts required (default: 2)
#   OUT_MD             markdown output path (default: inspector-report.md)
#   OUT_JSON           json output path (default: inspector-report.json)
set -euo pipefail

ECR_REPOSITORY="${ECR_REPOSITORY:-processmaker/enterprise}"
AWS_REGION="${AWS_REGION:-us-east-1}"
POLL_SECONDS="${POLL_SECONDS:-20}"
TIMEOUT_SECONDS="${TIMEOUT_SECONDS:-1200}"
CONSISTENCY_POLLS="${CONSISTENCY_POLLS:-2}"
OUT_MD="${OUT_MD:-inspector-report.md}"
OUT_JSON="${OUT_JSON:-inspector-report.json}"

if [[ -z "${IMAGE_TAG:-}" ]]; then
  echo "IMAGE_TAG is required" >&2
  exit 1
fi
if [[ -z "${EXPECTED_DIGEST:-}" || "$EXPECTED_DIGEST" != sha256:* ]]; then
  echo "EXPECTED_DIGEST is required (sha256:... from the Harbor push)" >&2
  exit 1
fi

IMAGE_DIGEST="$EXPECTED_DIGEST"
deadline=$((SECONDS + TIMEOUT_SECONDS))
tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT

log() {
  echo "[inspector-ecr-report] $*" >&2
}

jq_filter_coverage_by_tag() {
  jq -nc \
    --arg repo "$ECR_REPOSITORY" \
    --arg tag "$IMAGE_TAG" \
    '{ecrRepositoryName:[{comparison:"EQUALS",value:$repo}],ecrImageTags:[{comparison:"EQUALS",value:$tag}]}'
}

jq_filter_findings() {
  jq -nc \
    --arg repo "$ECR_REPOSITORY" \
    --arg digest "$IMAGE_DIGEST" \
    '{
      ecrImageRepositoryName:[{comparison:"EQUALS",value:$repo}],
      ecrImageHash:[{comparison:"EQUALS",value:$digest}],
      findingStatus:[{comparison:"EQUALS",value:"ACTIVE"}]
    }'
}

wait_for_ecr_image() {
  local digest
  log "Waiting for ECR ${ECR_REPOSITORY}:${IMAGE_TAG} to point at ${EXPECTED_DIGEST}"
  while (( SECONDS < deadline )); do
    if aws ecr describe-images \
      --region "$AWS_REGION" \
      --repository-name "$ECR_REPOSITORY" \
      --image-ids "imageTag=${IMAGE_TAG}" \
      --output json >"$tmpdir/ecr.json" 2>/dev/null; then
      digest="$(jq -r '.imageDetails[0].imageDigest // empty' "$tmpdir/ecr.json")"
      if [[ "$digest" == "$EXPECTED_DIGEST" ]]; then
        log "ECR tag now points at expected digest ${IMAGE_DIGEST}"
        return 0
      fi
      if [[ -n "$digest" ]]; then
        log "ECR tag still at ${digest}; waiting for Harbor replication of ${EXPECTED_DIGEST}"
      else
        log "ECR tag present but digest empty; sleeping ${POLL_SECONDS}s"
      fi
    else
      log "Image tag not in ECR yet; sleeping ${POLL_SECONDS}s"
    fi
    sleep "$POLL_SECONDS"
  done
  echo "Timed out waiting for ECR ${ECR_REPOSITORY}:${IMAGE_TAG} @ ${EXPECTED_DIGEST}" >&2
  exit 1
}

wait_for_inspector_active() {
  local filter status reason
  filter="$(jq_filter_coverage_by_tag)"

  log "Waiting for Inspector coverage ACTIVE on ${IMAGE_DIGEST}"
  while (( SECONDS < deadline )); do
    if ! aws inspector2 list-coverage \
      --region "$AWS_REGION" \
      --filter-criteria "$filter" \
      --output json >"$tmpdir/coverage.json" 2>/dev/null; then
      echo '{}' >"$tmpdir/coverage.json"
    fi
    # Tag filter can still return an older image briefly; require resourceId to end with our digest.
    status="$(jq -r --arg d "$IMAGE_DIGEST" '
      [.coveredResources[]?
        | select(.resourceId != null and (.resourceId | endswith($d)))
        | .scanStatus.statusCode][0] // "NONE"
      ' "$tmpdir/coverage.json")"
    reason="$(jq -r --arg d "$IMAGE_DIGEST" '
      [.coveredResources[]?
        | select(.resourceId != null and (.resourceId | endswith($d)))
        | .scanStatus.reason][0] // "NONE"
      ' "$tmpdir/coverage.json")"
    log "Coverage status=${status} reason=${reason}"

    if [[ "$status" == "ACTIVE" ]]; then
      return 0
    fi
    if [[ "$status" == "INACTIVE" && "$reason" == "UNSUPPORTED_OS" ]]; then
      echo "Inspector cannot scan this image OS (UNSUPPORTED_OS)" >&2
      exit 1
    fi
    sleep "$POLL_SECONDS"
  done
  echo "Timed out waiting for Inspector ACTIVE on ${IMAGE_DIGEST}" >&2
  exit 1
}

# Writes severity-count JSON to $1
count_findings() {
  local out_file="$1"
  local filter token counts
  filter="$(jq_filter_findings)"
  counts='{"CRITICAL":0,"HIGH":0,"MEDIUM":0,"LOW":0,"INFORMATIONAL":0,"UNTRIAGED":0}'
  token=""

  while true; do
    if [[ -n "$token" ]]; then
      aws inspector2 list-findings \
        --region "$AWS_REGION" \
        --filter-criteria "$filter" \
        --max-results 100 \
        --next-token "$token" \
        --output json >"$tmpdir/findings-page.json"
    else
      aws inspector2 list-findings \
        --region "$AWS_REGION" \
        --filter-criteria "$filter" \
        --max-results 100 \
        --output json >"$tmpdir/findings-page.json"
    fi

    counts="$(jq -c --argjson c "$counts" '
      reduce (.findings // [] | .[].severity) as $s ($c;
        if has($s) then .[$s] += 1 else .UNTRIAGED += 1 end
      )
    ' "$tmpdir/findings-page.json")"

    token="$(jq -r '.nextToken // empty' "$tmpdir/findings-page.json")"
    [[ -z "$token" ]] && break
  done

  printf '%s\n' "$counts" >"$out_file"
}

stable_counts() {
  local previous="" current identical=0
  log "Collecting finding counts (need ${CONSISTENCY_POLLS} identical polls)"
  while (( SECONDS < deadline )); do
    count_findings "$tmpdir/counts.json"
    current="$(cat "$tmpdir/counts.json")"
    log "Counts: ${current}"
    if [[ "$current" == "$previous" ]]; then
      identical=$((identical + 1))
      if (( identical >= CONSISTENCY_POLLS )); then
        cp "$tmpdir/counts.json" "$tmpdir/final-counts.json"
        return 0
      fi
    else
      identical=1
      previous="$current"
    fi
    sleep "$POLL_SECONDS"
  done
  echo "Timed out waiting for stable Inspector finding counts" >&2
  exit 1
}

write_outputs() {
  local counts total
  counts="$(cat "$tmpdir/final-counts.json")"
  total="$(jq '[.CRITICAL,.HIGH,.MEDIUM,.LOW,.INFORMATIONAL,.UNTRIAGED] | add' "$tmpdir/final-counts.json")"

  jq -nc \
    --arg repo "$ECR_REPOSITORY" \
    --arg tag "$IMAGE_TAG" \
    --arg digest "$IMAGE_DIGEST" \
    --argjson counts "$counts" \
    --argjson total "$total" \
    '{
      repository: $repo,
      imageTag: $tag,
      imageDigest: $digest,
      findingSeverityCounts: $counts,
      total: $total
    }' >"$OUT_JSON"

  {
    echo "<!-- inspector-ecr-scan -->"
    echo "## Amazon Inspector ECR scan"
    echo
    echo "| | |"
    echo "|---|---|"
    echo "| **Image** | \`${ECR_REPOSITORY}:${IMAGE_TAG}\` |"
    echo "| **Digest** | \`${IMAGE_DIGEST}\` |"
    echo
    echo "| Severity | Count |"
    echo "|---|---:|"
    echo "| CRITICAL | $(jq '.CRITICAL' "$tmpdir/final-counts.json") |"
    echo "| HIGH | $(jq '.HIGH' "$tmpdir/final-counts.json") |"
    echo "| MEDIUM | $(jq '.MEDIUM' "$tmpdir/final-counts.json") |"
    echo "| LOW | $(jq '.LOW' "$tmpdir/final-counts.json") |"
    echo "| INFORMATIONAL | $(jq '.INFORMATIONAL' "$tmpdir/final-counts.json") |"
    echo "| UNTRIAGED | $(jq '.UNTRIAGED' "$tmpdir/final-counts.json") |"
    echo "| **Total** | **${total}** |"
  } >"$OUT_MD"

  log "Wrote ${OUT_MD} and ${OUT_JSON}"
}

wait_for_ecr_image
wait_for_inspector_active
stable_counts
write_outputs

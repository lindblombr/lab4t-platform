#!/bin/bash
# bump-pr.sh — open a PR in lab4t-platform that bumps the published-image record
# (clusters/dev/apps/<image>/image.yaml), carrying the build/publish change
# description forward. SPEC decision 21: the bump is ALWAYS a PR — never a direct
# push — so human review/merge of it is the deploy confirmation (GOVMAP-2).
#
# Auth: `gh api` with GH_TOKEN from the environment — a fine-grained PAT scoped to
# lab4t-platform (Contents: write, Pull requests: write), stored as a secret in the
# caller repo. The token never appears in argv, files, or logs.
#
# Required env:
#   GH_TOKEN        PAT for PLATFORM_REPO (environment-scoped)
#   PLATFORM_REPO   e.g. lindblombr/lab4t-platform
#   IMAGE_PATH      e.g. clusters/dev/apps/lab4t-web
#   IMAGE           e.g. lab4t-web
#   TAG_NEW         e.g. v17
#   DIGEST          sha256:... of the pushed manifest
#   SOURCE_REPO     e.g. lindblombr/lab4t-web
#   SOURCE_SHA      full commit SHA the image was built from
#   RUN_URL         publish run URL
#   BODY_FILE       markdown file with the change carry-over (PR body)
# Optional env:
#   TAG_OLD         previous tag from the record (empty on first bump)
#
# bash 3.2 compatible (macOS). Idempotent per run: a fresh unique branch each run;
# re-running opens a new PR rather than clobbering.

set -euo pipefail

: "${GH_TOKEN:?GH_TOKEN (fine-grained PAT for PLATFORM_REPO) must be set in the environment}"
: "${PLATFORM_REPO:?}" "${IMAGE_PATH:?}" "${IMAGE:?}" "${TAG_NEW:?}" "${DIGEST:?}"
: "${SOURCE_REPO:?}" "${SOURCE_SHA:?}" "${RUN_URL:?}" "${BODY_FILE:?}"
[ -f "$BODY_FILE" ] || { echo "bump-pr: BODY_FILE '$BODY_FILE' not found" >&2; exit 1; }

BRANCH="bump/${IMAGE}-${TAG_NEW}-$(date +%Y%m%d%H%M%S)"
PATH_YAML="$IMAGE_PATH/image.yaml"

# image.yaml record content (the single file the bump edits)
RECORD=$(cat <<EOF
# Published image record for $IMAGE — kept current by the publish pipeline's
# bump PRs (lab4t-platform SPEC decision 21). Never edit by hand except to roll
# back: merge a revert PR instead. At M2 the Flux HelmRelease consumes these
# values; the bump target then switches to the HelmRelease values file (same
# single-file edit path, recorded in the decision log).
image: ${REGISTRY:-registry.lab4t.xyz}/$IMAGE
tag: $TAG_NEW
previous_tag: ${TAG_OLD:-none}
digest: $DIGEST
source: $SOURCE_REPO@$SOURCE_SHA
published: $(date -u +%Y-%m-%dT%H:%M:%SZ)
run: $RUN_URL
EOF
)

B64=$(printf '%s\n' "$RECORD" | base64 | tr -d '\n')

# 1. Branch off main
BASE_SHA=$(gh api "repos/$PLATFORM_REPO/git/ref/heads/main" --jq .object.sha)
gh api -X POST "repos/$PLATFORM_REPO/git/refs" \
  -f "ref=refs/heads/$BRANCH" -f "sha=$BASE_SHA" > /dev/null
echo "bump-pr: created branch $BRANCH"

# 2. Update-or-create the record on the branch
EXISTING_SHA=$(gh api "repos/$PLATFORM_REPO/contents/$PATH_YAML?ref=main" --jq .sha 2>/dev/null || true)
MSG="bump: $IMAGE ${TAG_OLD:+$TAG_OLD → }$TAG_NEW"
if [ -n "$EXISTING_SHA" ]; then
  gh api -X PUT "repos/$PLATFORM_REPO/contents/$PATH_YAML" \
    -f message="$MSG" -f content="$B64" -f branch="$BRANCH" -f sha="$EXISTING_SHA" > /dev/null
else
  gh api -X PUT "repos/$PLATFORM_REPO/contents/$PATH_YAML" \
    -f message="$MSG" -f content="$B64" -f branch="$BRANCH" > /dev/null
fi
echo "bump-pr: wrote $PATH_YAML"

# 3. Open the PR (body = change carry-over from the build/publish; JSON via jq
#    --rawfile so the body never transits argv)
PR_URL=$(jq -n --arg title "$MSG" --arg head "$BRANCH" --rawfile body "$BODY_FILE" \
  '{title: $title, head: $head, base: "main", body: $body}' \
  | gh api -X POST "repos/$PLATFORM_REPO/pulls" --input - --jq .html_url)
echo "bump-pr: $PR_URL"
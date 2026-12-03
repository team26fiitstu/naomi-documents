#!/usr/bin/env bash
set -euo pipefail

website=${1:?Usage: publish_site.sh WEBSITE_CHECKOUT}
repo=team26fiitstu/team26fiitstu.github.io
branch=automation/document-publication
ref=refs/heads/$branch
title='Publish team documents'

# Match the same-repository head and the base, including draft PRs.
pr=$(gh api "repos/$repo/pulls" -X GET -f state=open -f base=main \
  -f head="${repo%/*}:$branch" | jq -ce --arg publisher "$PUBLISHER" '
    if length == 0 then {}
    elif length == 1 and .[0].user.login == $publisher then .[0]
    else error("Unexpected open PR on the publication branch") end')
number=$(jq -r '.number // empty' <<< "$pr")

python3 scripts/sync_site.py "$website"
git -C "$website" add -A -- public/documents.json public/docs/
if git -C "$website" diff --cached --quiet; then
  if [[ -n "$number" ]]; then
    gh pr close "$number" --repo "$repo" --comment 'The generated documents already match main.'
  fi
  echo 'Website documents are already current.'
  exit 0
fi

remote=$(git -C "$website" ls-remote --heads origin "$ref" | cut -f1)
if [[ -n "$remote" ]]; then
  git -C "$website" fetch --no-tags origin "$remote"
fi
tree=$(git -C "$website" write-tree)
if [[ -z "$remote" ]] || [[ "$(git -C "$website" rev-parse "$remote^{tree}")" != "$tree" ]]; then
  git -C "$website" -c "user.name=$PUBLISHER" \
    -c "user.email=$PUBLISHER@users.noreply.github.com" \
    commit -m "Update documents from $SOURCE_SHA"
  # This dedicated branch is rebuilt from website main. The lease protects concurrent edits.
  git -C "$website" push --force-with-lease="$ref:$remote" origin "HEAD:$ref"
  remote=$(git -C "$website" rev-parse HEAD)
fi

body=$(cat <<BODY
## Source

- Merged PR: $SOURCE_PR
- Source PR author: @$SOURCE_AUTHOR
- Source commit: \`$SOURCE_SHA\`

## Changes

Update the generated PDFs and document index.

The author of the latest merged source PR listed above merges this PR after **Validate website / build** passes.
BODY
)

if [[ -z "$number" ]]; then
  number=$(gh api "repos/$repo/pulls" -X POST -f base=main -f head="$branch" \
    -f title="$title" -f body="$body" --jq .number)
elif [[ "$(jq -r .body <<< "$pr")" != "$body" ]]; then
  gh api "repos/$repo/pulls/$number" -X PATCH -f body="$body" --silent
fi

url="https://github.com/$repo/pull/$number"
echo "Publication PR: $url"
if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  printf 'Publication PR: [%s](%s)\n' "#$number" "$url" >> "$GITHUB_STEP_SUMMARY"
fi

# Match the pull_request run for the commit just published, including on retries.
for ((attempt = 0; attempt < 90; attempt++)); do
  run=$(gh api "repos/$repo/actions/workflows/validate.yml/runs" -X GET \
    -f event=pull_request -f branch="$branch" -f head_sha="$remote" --jq '.workflow_runs[0] // {}')
  if [[ "$(jq -r .status <<< "$run")" == completed ]]; then
    if [[ "$(jq -r .conclusion <<< "$run")" == success ]]; then
      echo 'Validate website / build passed.'
      exit 0
    fi
    echo "Website validation failed: $(jq -r .html_url <<< "$run")" >&2
    exit 1
  fi
  sleep 10
done

echo 'Timed out waiting for website validation.' >&2
exit 1

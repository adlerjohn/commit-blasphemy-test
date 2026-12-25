#!/usr/bin/env bash
# Fails unless every commit message in the pull request contains the string of at
# least one of $KEYS, or all of the strings if $KEYS is empty. strings.json maps
# each key to its string. See action.yml for where the environment variables come
# from.
set -euo pipefail

die() {
  echo "::error::$1"
  exit 1
}

if [[ -z "$BASE_REF" || -z "$HEAD_SHA" ]]; then
  die "This action only works on pull request events."
fi

mapping=$(dirname "$0")/strings.json
available=$(jq -r 'keys_unsorted | join(", ")' "$mapping")
# `read` returns non-zero at the end of its input, which is expected here.
read -rd '' -a keys <<< "${KEYS//,/ }" || true
if (( ${#keys[@]} > 0 )); then
  require="at least one"
  for key in "${keys[@]}"; do
    jq -e --arg key "$key" 'has($key)' "$mapping" > /dev/null ||
      die "Unknown key '$key' in the 'keys' input. Available keys: $available."
  done
  strings=$(jq -c '. as $all | [$ARGS.positional[] | {(.): $all[.]}] | add' "$mapping" --args "${keys[@]}")
else
  require="all"
  strings=$(jq -c . "$mapping")
fi

# Fetch commits only (no files) into a throwaway repository, so that callers
# don't need a checkout and an existing one is left alone.
GIT_DIR=$(mktemp -d)
export GIT_DIR
trap 'rm -rf "$GIT_DIR"' EXIT
git init -q --bare
git remote add origin "$GITHUB_SERVER_URL/$GITHUB_REPOSITORY"
# Pass the token through the environment to keep it out of process arguments.
GIT_CONFIG_COUNT=1 \
GIT_CONFIG_KEY_0="http.$GITHUB_SERVER_URL/.extraheader" \
GIT_CONFIG_VALUE_0="Authorization: Basic $(printf 'x-access-token:%s' "$TOKEN" | base64 | tr -d '\n')" \
  git fetch -q --no-tags --filter=tree:0 origin "+refs/heads/$BASE_REF:refs/heads/base" "$HEAD_SHA" ||
  die "Could not fetch the pull request's commits. The workflow needs 'contents: read' permission."

# Compare with the base branch itself, not the event's base SHA, which can be out
# of date and so include commits merged in from the base branch.
commits=$(git rev-list --reverse "refs/heads/base..$HEAD_SHA")
[[ -n "$commits" ]] || die "Found no commits to check between $BASE_REF and $HEAD_SHA."

failed=()
for sha in $commits; do
  summary=$(git log -1 --format='%h %s' "$sha")
  result=$(git log -1 --format=%B "$sha" |
    jq -Rrs --argjson strings "$strings" --arg require "$require" --arg summary "$summary" '
      . as $message
      | [$strings | to_entries[] | select(.value as $s | $message | contains($s)) | .key] as $found
      | (($strings | keys_unsorted) - $found) as $missing
      | if $require == "all" and $missing != [] then
          "FAIL  \($summary)  [missing: \($missing | join(", "))]"
        elif $found == [] then
          "FAIL  \($summary)"
        else
          "ok    \($summary)  [\($found | join(", "))]"
        end
    ')
  echo "$result"
  [[ "$result" == "ok "* ]] || failed+=("${sha:0:7}")
done

if (( ${#failed[@]} > 0 )); then
  echo
  echo "Each commit message must contain $require of:"
  jq -r 'to_entries[] | "  \(.value)  (\(.key))"' <<< "$strings"
  die "Commits without the required strings in their message: ${failed[*]}"
fi

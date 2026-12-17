#!/usr/bin/env bash
#
# Implements the `/cherry-pick <branch>` command on merged pull requests.
#
# It mirrors the behaviour of OpenShift's `openshift-cherrypick-robot` (the
# Prow external `cherrypicker` plugin): the patch of the merged PR is applied
# on top of the target branch with `git am`, the resulting branch is pushed and
# a cherry-pick pull request is opened, assigned to the requester.
#
# Required environment:
#   GH_TOKEN             token used by `gh` and for the GitHub API
#   REPO                 owner/repo
#   PR_NUMBER            pull request number
#   EVENT_NAME           "issue_comment" (default) or "pull_request"; when
#                        "pull_request" all comments/reviews of the merged PR
#                        are scanned, so pre-merge commands are honoured
#
# Required for EVENT_NAME=issue_comment:
#   COMMENT_BODY         full body of the triggering comment
#   COMMENT_AUTHOR       login of the comment author
#   COMMENT_AUTHOR_TYPE  "User" or "Bot"
#   AUTHOR_ASSOCIATION   GitHub author association (OWNER/MEMBER/COLLABORATOR/...)
#
# Optional environment:
#   COMMAND_NAME         command to look for (default: cherry-pick)

set -euo pipefail

COMMAND_NAME="${COMMAND_NAME:-cherry-pick}"
COMMAND_RE="^/(${COMMAND_NAME}|cherrypick)[[:space:]]+(.+)$"
MAX_BRANCH_LENGTH=200

reply() {
  gh pr comment "$PR_NUMBER" --repo "$REPO" --body "$1"
}

# Print every branch named in a `/cherry-pick <branch>...` line. Only lines
# starting with the command are considered, which is what Prow's cherrypicker
# does as well.
parse_branches() {
  local body="$1" line word
  local -a words
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    if [[ "$line" =~ $COMMAND_RE ]]; then
      read -r -a words <<< "${BASH_REMATCH[2]}"
      for word in "${words[@]}"; do
        [[ -n "$word" ]] && printf '%s\n' "$word"
      done
    fi
  done <<< "$body"
}

valid_branch() {
  local b="$1"
  (( ${#b} <= MAX_BRANCH_LENGTH )) || return 1
  [[ "$b" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] || return 1
  [[ "$b" != *..* && "$b" != */ && "$b" != *.lock && "$b" != *//* ]] || return 1
  return 0
}

is_authorized() {
  case "${AUTHOR_ASSOCIATION^^}" in
    OWNER|MEMBER|COLLABORATOR) return 0 ;;
    *) return 1 ;;
  esac
}

# Copy a ```` ```release-note ```` block out of the original PR body.
extract_release_note() {
  awk '
    /^[[:space:]]*```release-note[[:space:]]*$/ { inside = 1; next }
    inside && /^[[:space:]]*```[[:space:]]*$/ { exit }
    inside { print }
  ' <<< "$1"
}

cherry_pick_branch() {
  local branch="$1" requester="$2"
  local new_branch="cherry-pick-${PR_NUMBER}-to-${branch}"
  local patch_file log_file existing new_url note body

  if ! valid_branch "$branch"; then
    reply "⚠️ \`${branch}\` is not a valid branch name."
    return 0
  fi

  if [[ "$branch" == "$base_branch" ]]; then
    reply "⚠️ \`${branch}\` is the base branch of #${PR_NUMBER}; there is nothing to cherry-pick."
    return 0
  fi

  if ! git ls-remote --exit-code --heads origin "refs/heads/${branch}" >/dev/null 2>&1; then
    reply "⚠️ Branch \`${branch}\` does not exist in \`${REPO}\`."
    return 0
  fi

  # A deterministic branch name makes retries idempotent. If a cherry-pick PR
  # already exists for this target branch, point at it instead of creating a
  # duplicate.
  existing="$(gh pr list --repo "$REPO" --head "$new_branch" --state all \
    --limit 10 --json number,url,state --jq '.[0] // empty')"
  if [[ -n "$existing" ]]; then
    if [[ "${event:-issue_comment}" == "pull_request" ]]; then
      # The command was most likely already handled by a comment-triggered run;
      # do not add a duplicate comment to the pull request.
      echo "Already cherry-picked in $(jq -r '.url' <<< "$existing")"
    else
      reply "ℹ️ A cherry-pick of #${PR_NUMBER} to \`${branch}\` already exists: #$(jq -r '.number' <<< "$existing") ($(jq -r '.state' <<< "$existing")) — $(jq -r '.url' <<< "$existing")"
    fi
    return 0
  fi

  patch_file="$(mktemp)"
  log_file="$(mktemp)"
  # shellcheck disable=SC2064
  trap "rm -f '$patch_file' '$log_file'" RETURN

  echo "Downloading patch for ${REPO}#${PR_NUMBER}"
  if ! curl -fsSL \
      -H "Authorization: Bearer ${GH_TOKEN}" \
      -H "Accept: application/vnd.github.v3.patch" \
      "https://api.github.com/repos/${REPO}/pulls/${PR_NUMBER}" \
      -o "$patch_file"; then
    reply "❌ Could not download the patch for #${PR_NUMBER} from GitHub."
    return 1
  fi

  echo "Fetching ${branch} and the PR head"
  if ! git fetch --no-tags origin \
      "+refs/heads/${branch}:refs/remotes/origin/${branch}" \
      "+refs/pull/${PR_NUMBER}/head:refs/remotes/origin/pr-${PR_NUMBER}"; then
    reply "❌ Could not fetch \`${branch}\` from \`${REPO}\`."
    return 1
  fi

  if ! git checkout -B "$new_branch" "origin/${branch}"; then
    reply "❌ Could not check out \`${branch}\`."
    return 1
  fi

  echo "Applying the patch on top of ${branch}"
  if ! git am --3way --empty=drop "$patch_file" >"$log_file" 2>&1; then
    local err
    err="$(head -40 "$log_file")"
    git am --abort >/dev/null 2>&1 || true
    reply "❌ Cherry-pick of #${PR_NUMBER} onto \`${branch}\` failed:

<details><summary>git am output</summary>

\`\`\`
${err}
\`\`\`

</details>

Please cherry-pick manually."
    return 1
  fi

  if [[ "$(git rev-list --count "origin/${branch}..HEAD")" -eq 0 ]]; then
    reply "ℹ️ \`${branch}\` already contains all commits from #${PR_NUMBER}; no pull request is needed."
    return 0
  fi

  echo "Pushing ${new_branch}"
  if ! git push origin "HEAD:refs/heads/${new_branch}" --force; then
    reply "❌ Could not push \`${new_branch}\` to \`${REPO}\`."
    return 1
  fi

  body="This is an automated cherry-pick of #${PR_NUMBER}."
  note="$(extract_release_note "$pr_body")"
  if [[ -n "$note" ]]; then
    body+=$'\n\n```release-note\n'"${note}"$'\n```'
  fi

  echo "Opening the cherry-pick pull request"
  if ! new_url="$(gh pr create --repo "$REPO" --base "$branch" --head "$new_branch" \
      --title "[${branch}] ${pr_title}" --body "$body")"; then
    reply "❌ Failed to open the cherry-pick pull request for \`${branch}\`."
    return 1
  fi
  new_url="$(printf '%s' "$new_url" | tail -n1)"

  # Assigning is best effort: the requester may not be assignable.
  gh pr edit "${new_url##*/}" --repo "$REPO" --add-assignee "$requester" \
    >/dev/null 2>&1 || true

  reply "✅ Cherry-picked #${PR_NUMBER} to \`${branch}\`: ${new_url}"
  return 0
}

# Print `branch<TAB>login` for every command found in the PR's comments and
# review bodies. This is used when a PR is merged, so commands posted *before*
# the merge are picked up at that point, like OpenShift's bot does.
collect_pr_requests() {
  local endpoint login type assoc body body64 branch
  for endpoint in "issues/${PR_NUMBER}/comments" "pulls/${PR_NUMBER}/reviews"; do
    if ! gh api "repos/${REPO}/${endpoint}" --paginate \
        --jq '.[] | [(.user.login // ""), (.user.type // ""), (.author_association // "NONE"), (.body // "" | @base64)] | @tsv' \
      | while IFS=$'\t' read -r login type assoc body64; do
          [[ -z "$login" ]] && continue
          [[ "$type" == "Bot" || "$login" == *'[bot]' ]] && continue
          case "${assoc^^}" in
            OWNER|MEMBER|COLLABORATOR) ;;
            *) continue ;;
          esac
          body="$(printf '%s' "$body64" | base64 -d)"
          parse_branches "$body" | while IFS= read -r branch; do
            printf '%s\t%s\n' "$branch" "$login"
          done
        done; then
      echo "Failed to read ${REPO}#${PR_NUMBER} ${endpoint}" >&2
      return 1
    fi
  done
}

main() {
  local org="${REPO%%/*}" pr_json requests=() req branch requester status=0
  local merged_at state base_branch pr_title pr_body head_repo
  local event="${EVENT_NAME:-issue_comment}"

  pr_json="$(gh api "repos/${REPO}/pulls/${PR_NUMBER}")"
  merged_at="$(jq -r '.merged_at // ""' <<< "$pr_json")"
  state="$(jq -r '.state' <<< "$pr_json")"
  base_branch="$(jq -r '.base.ref' <<< "$pr_json")"
  pr_title="$(jq -r '.title' <<< "$pr_json")"
  pr_body="$(jq -r '.body // ""' <<< "$pr_json")"
  head_repo="$(jq -r '.head.repo.full_name // ""' <<< "$pr_json")"

  if [[ -z "$merged_at" ]]; then
    if [[ "$event" == "issue_comment" ]]; then
      if [[ "$state" == "closed" ]]; then
        reply "ℹ️ #${PR_NUMBER} was closed without being merged; there is nothing to cherry-pick."
      elif [[ "$head_repo" == "$REPO" ]]; then
        reply "⏳ #${PR_NUMBER} is not merged yet. If you leave this command here, I will pick it up once the PR is merged; you can also comment again after merging."
      else
        reply "⏳ #${PR_NUMBER} is not merged yet. Merge it, then post \`/${COMMAND_NAME} <branch>\` again. Commands on pull requests from forks are only processed after merge."
      fi
    fi
    return 0
  fi

  if [[ "$event" == "pull_request" ]]; then
    # Commands may be spread over several comments or review bodies. The first
    # requester of a given target branch is used for the assignment.
    local collected
    if ! collected="$(collect_pr_requests)"; then
      return 1
    fi
    mapfile -t requests < <(printf '%s\n' "$collected" | awk -F'\t' 'NF && !seen[$1]++')
  else
    # Never react to other bots.
    if [[ "${COMMENT_AUTHOR_TYPE:-}" == "Bot" || "$COMMENT_AUTHOR" == *'[bot]' ]]; then
      echo "Ignoring comment from a bot."
      return 0
    fi

    local branches=()
    mapfile -t branches < <(parse_branches "$COMMENT_BODY" | awk 'NF && !seen[$0]++')
    if (( ${#branches[@]} == 0 )); then
      echo "No cherry-pick command found."
      return 0
    fi

    if ! is_authorized; then
      reply "Sorry, only [${org}](https://github.com/orgs/${org}/people) members and collaborators may request cherry-picks. You can still cherry-pick manually."
      return 0
    fi

    for branch in "${branches[@]}"; do
      requests+=("${branch}"$'\t'"${COMMENT_AUTHOR}")
    done
  fi

  if (( ${#requests[@]} == 0 )); then
    echo "No cherry-pick command found."
    return 0
  fi

  git config user.name "github-actions[bot]"
  git config user.email "41898282+github-actions[bot]@users.noreply.github.com"

  for req in "${requests[@]}"; do
    branch="${req%%$'\t'*}"
    requester="${req#*$'\t'}"
    cherry_pick_branch "$branch" "$requester" || status=1
  done
  return "$status"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi

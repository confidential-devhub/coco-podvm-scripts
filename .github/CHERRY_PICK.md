# Cherry-picking pull requests

This repository supports the same workflow command as OpenShift's
`openshift-cherrypick-robot`:

```
/cherry-pick <branch>
```

Post it as a comment on a pull request, and the bot will apply the pull
request's commits on top of `<branch>`, push a new branch and open a
cherry-pick pull request assigned to you.

The command may be posted before or after the pull request is merged. Commands
posted before the merge are collected when the pull request merges (this works
for pull requests whose branch is in this repository; for pull requests opened
from a fork, post the command after the merge instead).

```
/cherry-pick osc-release-v1.14
/cherry-pick release-1.0 release-1.1
```

`/cherrypick` is accepted as an alias, matching the Prow plugin. Multiple
branches can be given on one line; one pull request is opened per branch. Branches
whose name starts with `/` or contains `..` are rejected.

## What it does

The implementation is [`.github/workflows/cherry-pick.yaml`](workflows/cherry-pick.yaml)
backed by [`scripts/cherry-pick.sh`](scripts/cherry-pick.sh). For every target
branch it:

1. downloads the merged pull request's patch from the GitHub API;
2. checks out the target branch;
3. applies the patch with `git am --3way`, preserving the original commits and
   authorship;
4. pushes `cherry-pick-<pr-number>-to-<branch>`;
5. opens `[<branch>] <original title>` against `<branch>`, copies a
   `` ```release-note `` block from the original pull request, and assigns the
   requester (best effort);
6. comments on the original pull request with the result.

The branch name is deterministic, so repeating the command is safe: if a
cherry-pick pull request already exists for that target branch, the bot links to
it instead of opening a duplicate. A conflict is reported as a comment on the
original pull request and the workflow run fails; nothing is pushed.

## Requirements

The workflow uses the repository's `GITHUB_TOKEN` unless a
`CHERRY_PICK_TOKEN` secret is configured. To enable the default setup:

1. **Settings → Actions → General → Workflow permissions**: allow read and
   write permissions (the workflow requests the permissions it needs, but the
   repository/org policy must permit them).
2. **Settings → Actions → General**: enable *Allow GitHub Actions to create and
   approve pull requests*. Without this, `gh pr create` fails.

Only comments from users with `OWNER`, `MEMBER` or `COLLABORATOR` association
are acted on, mirroring the Prow bot's "org members only" rule. Other users get
a reply explaining that they can cherry-pick manually.

### Optional: make CI run on cherry-pick PRs

Pull requests created with the repository's `GITHUB_TOKEN` do **not** trigger
other workflows: GitHub suppresses events caused by `GITHUB_TOKEN` to prevent
recursion. If this repository runs CI on `pull_request`/`push`, add a
`CHERRY_PICK_TOKEN` repository secret containing a token that may push and open
pull requests:

- a classic PAT with `repo` scope, or
- a fine-grained PAT with **Contents: read and write** and **Pull requests: read
  and write** (plus **Issues: read and write** to comment and assign, and
  **Workflows: read and write** if a cherry-pick may touch files under
  `.github/workflows/`). A classic PAT needs the `repo` and `workflow` scopes.

The workflow automatically prefers it over `GITHUB_TOKEN` for both `gh` and the
git push. OpenShift avoids this problem because its bot pushes from a separate
user account.

## Differences from OpenShift's bot

| | OpenShift (`openshift-cherrypick-robot`) | This workflow |
|---|---|---|
| Implementation | Prow external plugin (`sigs.k8s.io/prow/cmd/external-plugins/cherrypicker`) run as a webhook service | GitHub Actions workflow in this repository |
| Trigger | `/cherry-pick` on open or merged PRs; queued until merge | `/cherry-pick` on merged PRs, or on open PRs from a branch in this repository (picked up at merge). On an open fork PR the bot asks you to comment again after merging |
| Push target | a fork owned by the bot account | a branch in this repository |
| Multiple branches | first PR now, remaining branches chained from it | one independent PR per branch |
| Label trigger (`cherrypick/<branch>`) | supported | not supported |
| Org membership check | token's `read:org` scope | comment `author_association` |
| CI on the cherry-pick PR | runs normally (separate bot account) | needs `CHERRY_PICK_TOKEN` (see above) |

## Notes and limitations

- Commands are recognised only at the start of a line, in an issue comment or a
  submitted pull request review body.
- Cherry-picks are applied with `git am`, which keeps the original commits and
  their `Signed-off-by` trailers, but the new commits are not GPG-signed. If
  branch protection requires signed commits, merge manually or add a signing
  key step.
- If a cherry-pick pull request for the same target branch was already opened
  and closed without merging, the bot links to it instead of recreating it.

## Why not run the real OpenShift bot?

The bot is not a file that can be copied into a repository. It is a
[Prow external plugin](https://github.com/kubernetes-sigs/prow/blob/main/site/content/en/docs/components/external-plugins/cherrypicker.md):
a long-running Go webhook server plus a GitHub token. To deploy it you need:

1. A host with a stable public HTTPS endpoint for the plugin (a container,
   VM or cluster).
2. A GitHub account or classic PAT with `repo` and `read:org` scopes. The
   plugin creates a fork under that account. (GitHub App auth is supported for
   API access, but the plugin's push model assumes a user account that can own
   the fork, so a user token is the simplest choice.)
3. A webhook on this repository pointing at the plugin, with a secret and the
   `Issue comments` and `Pull requests` events (`Pull request reviews` optional).
4. Build and run the plugin:

   ```bash
   go install sigs.k8s.io/prow/cmd/external-plugins/cherrypicker@latest

   cherrypicker \
     --dry-run=false \
     --github-token-path=/etc/cherrypicker/token \
     --hmac-secret-file=/etc/cherrypicker/hmac \
     --use-prow-assignments=false \
     --allow-all=false \
     --port=8888
   ```

   `--use-prow-assignments=false` keeps the plugin from writing `/assign` (and
   from assigning the new pull request), which only makes sense with a Prow
   `assign` plugin present. `--allow-all=false` keeps the org-membership check.

That is a reasonable option if other repositories in the org also want the bot,
or if you specifically need label triggers or the fork-based flow. For a single
repository, the workflow here has no hosting cost and is versioned and
reviewable alongside the code.

A third option is the maintained
[`korthout/backport-action`](https://github.com/korthout/backport-action)
action, which already implements comment-triggered backports with `/backport`.
It would require either accepting that command name or adding a small parser
job in front of it.

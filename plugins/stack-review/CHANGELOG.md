# Changelog

## 1.2.2 — 2026-12-18

- Review layers that have no pull request yet instead of skipping them. Only merged and unpushed
  layers are skipped now. Finding the stack over REST still follows open pull requests, so a
  layer with no PR is reached through `gh stack` or `--branches`.

## 1.2.1 — 2026-12-18

- Name the combined review by the command you type, `/stack-review:review-stack`, in the plugin
  description. It said `/review-stack`, which is not a command.

## 1.2.0 — 2026-12-18

- Add the `/stack-review:review-stack` skill: the stack review, then a Codex review of the whole
  stack against its trunk, then one artifact with both sets of findings combined and
  de-duplicated. A review that fails is reported in the artifact and does not stop the other.
- Add the `stack-codex-reconciler` agent, which matches Codex's findings to the adjudicated ones
  and verifies the rest.
- Find the stack without `gh stack`: `--from-pr <number>` and `--source rest` follow the pull
  requests' base and head branches over the GitHub REST API, and `--branches` with `--trunk`
  names the layers outright. Over REST the stack is the whole chain of open pull requests, which
  can be longer than one gh stack; `--to-pr <number>` names the top layer. `gh stack view` is still used first when it works. This is what
  lets the review run in Claude Code cloud sessions, where GraphQL is blocked.
- Read a merged layer's commits over REST instead of `gh pr view`, for the same reason.
- Record how the stack was found as `discovered_by` in the manifest.
- Add `scripts/preflight.sh`, which reports which of the two reviews can run on this machine.

## 1.1.0 — 2026-09-30

- Skip layers that have no pull request yet or whose branch was never pushed, as well as merged
  layers, and list each skipped layer with its reason.
- Diff each layer at its pushed tip rather than at the SHAs `gh stack view` reports, which are
  missing for merged layers and go stale after a rebase.
- With `--include-merged`, diff merged layers at the base and head their PR recorded when it
  merged.
- Flag a layer as needing a rebase when its base is not an ancestor of its head, and mark layers
  whose local branch differs from what was pushed.

## 1.0.0 — 2026-09-10

- First release.

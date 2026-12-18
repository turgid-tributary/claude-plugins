# stack-review

Reviews a stack of pull requests the way the stack is meant to be read: one layer at a time.

`/stack-review` enumerates the stack that is checked out, or the one a pull request belongs to, runs a reviewer agent against each
layer's own `base...head` diff, shows you every agent's findings untouched, and then hands all of
it to one adjudicator that rates the findings against the whole change.

## Why the two passes

A per-layer reviewer is blind on purpose. It sees what the reviewer of that one pull request sees,
so it cannot excuse a defect by pointing at code three branches up. That blindness also means some
of what it reports is scaffolding the stack resolves later: a function added before its caller, a
table nothing reads yet.

The adjudicator holds the whole diff and sorts that out. It marks each finding confirmed, resolved
further up the stack, duplicate, pre-existing, or a false positive, with the evidence it checked.
For anything resolved further up, it says whether merging the originating layer on its own would
still break trunk, which is the call no single-layer reviewer can make. It also reports defects
that only appear across layers, such as a contract changed at the bottom whose callers are updated
in some upper layers but not all.

`/stack-review:review-stack` runs that review, then a Codex review of the whole stack against its
trunk, and publishes both as one artifact. See [The combined review](#the-combined-review).

## Requirements

- `gh` and `jq`
- A stack: either one checked out with the `gh-stack` extension
  (`gh extension install github/gh-stack`), or a pull request number passed as `--from-pr`. The
  plugin never changes branches.
- For `/stack-review:review-stack`, the `codex` CLI, signed in: `npm install -g @openai/codex`

## Usage

```
/stack-review
/stack-review --from-pr 527
/stack-review --from-pr 527 --to-pr 531
/stack-review --branches feat/thing-1,feat/thing-2 --trunk main
/stack-review --layers 3,527,feat/thing-6
/stack-review --focus "row-level security and tenant isolation"
/stack-review --include-merged
/stack-review --no-rate
/stack-review --dir .git/stack-review/20260910-233702
```

| Flag | Effect |
|---|---|
| `--from-pr <n\|url>` | Review the stack that pull request is part of, found over the GitHub REST API |
| `--to-pr <n\|url>` | The top layer, when the chain of pull requests runs on past it |
| `--source auto\|gh-stack\|rest` | How the stack is found. `auto` uses `gh stack view` when it works, REST otherwise |
| `--branches <a,b,c>` `--trunk <branch>` | Name the layers outright, bottom first |
| `--layers <spec>` | Review only these layers, by layer number, PR number, or branch name |
| `--focus "<text>"` | Extra instruction passed to every layer reviewer |
| `--include-merged` | Include layers whose PR has already merged (skipped by default) |
| `--no-rate` | Stop after the per-layer findings |
| `--dir <run>` | Re-run adjudication over an existing run directory |

Layers whose branch was never pushed are always skipped. A layer with no PR yet is reviewed like
any other. The rest are
diffed at their pushed tips, which is what each pull request shows, so `git fetch` first if the
stack was pushed from another machine. Merged layers, when included, are diffed at the base and
head their PR recorded when it merged.

## Finding the stack

`gh stack view` describes the stack that is checked out. Where it is missing or fails, and
whenever `--from-pr` is given, the stack is found from the pull requests themselves: from the
starting pull request, down through each one whose head is the base of the one above, and up
through each one based on the head below. The trunk is the base of the bottom one. This uses REST
calls only (`gh api`), so it works where GraphQL is blocked, as in Claude Code cloud sessions.

Two things differ from `gh stack`:

- The chain is every open pull request linked that way. If you keep a long change as several
  stacks one on top of another, REST sees one stack; pass `--to-pr` to stop at the top of yours.
- Two open pull requests based on the same branch stop it with an error that lists them. Name the
  layers with `--branches` instead.

In this mode the script runs `git fetch` for the trunk and the layer branches, which updates
remote-tracking refs and nothing else.

## The combined review

```
/stack-review:review-stack
/stack-review:review-stack 527 --focus "tenant isolation"
```

It takes a pull request number or URL and the same flags as `/stack-review`, and runs:

1. `scripts/preflight.sh`, which says which of the two reviews can run here;
2. `/stack-review`;
3. `codex review --base origin/<trunk>`, in a temporary detached worktree at the top of the stack
   as pushed, so Codex reviews the same commits whatever is checked out;
4. the `stack-codex-reconciler` agent, which matches each Codex finding to the adjudicated finding
   that describes the same defect and verifies the ones that match nothing;
5. one private artifact: the verdict, what must be fixed, the other confirmed findings, what was
   dismissed and why, and both reviews' raw output. Each finding appears once, with a badge for
   each reviewer that found it.

If one review fails, the artifact carries the other's findings under a banner that says what
failed. If both fail, nothing is published.

### In a Claude Code cloud session

Environment setup script:

```bash
#!/bin/bash
set -euo pipefail
command -v jq >/dev/null || { apt-get update -qq && apt-get install -y -qq jq; }
command -v gh >/dev/null || apt-get install -y -qq gh
npm install -g @openai/codex
```

Give the OpenAI key to the environment as a network secret for `api.openai.com`. The `gh-stack`
extension is not needed: it cannot work there.

Project instruction:

```
When I give you a pull request number or URL, run /stack-review:review-stack <pr> and reply with the artifact link. Do not fix anything.
```

Not yet tried in a cloud session, so check these in the first thread:

- that `/stack-review:review-stack` is listed. If the marketplace cannot be enabled at
  claude.ai/customize/plugins, add
  `claude plugin marketplace add turgid-tributary/claude-plugins && claude plugin install stack-review@turgid-plugins`
  to the setup script;
- `${CLAUDE_PLUGIN_ROOT}/scripts/preflight.sh --pr <n>` without `--skip-codex-call`, which shows
  whether Codex starts with no `OPENAI_API_KEY` in the environment;
- that an artifact publishes.

## What it writes

Everything lands in `.git/stack-review/<timestamp>/`, with a `latest` symlink:

```
manifest.json        the stack, layer by layer, with SHAs and paths
stack.diff           trunk base to top head
layer-NN.diff        one layer's isolated diff
findings/layer-NN.json   one reviewer's structured findings
findings/all.json    merged and validated
adjudication.json    the rated findings
codex/review.md      Codex's review, as it printed it        (review-stack only)
combined.json        Codex's findings matched and rated      (review-stack only)
```

Nothing outside that directory is touched. Both agents are barred from `checkout`, `switch`,
`stash`, `rebase`, `merge`, and every `gh stack` subcommand, and they read source with
`git show <rev>:<path>` rather than from the working tree, which sits at one branch and would
otherwise have them reviewing the wrong revision. Your uncommitted work is safe and irrelevant to
the review, since every diff comes from commit SHAs.

Delete old runs with `rm -rf .git/stack-review`.

## Components

- `skills/review-stack/SKILL.md` — stack review, Codex review, one artifact
- `commands/stack-review.md` — the orchestrator
- `agents/stack-layer-reviewer.md` — one instance per layer, isolated
- `agents/stack-finding-rater.md` — one instance per run, adjudicates
- `scripts/stack-layers.sh` — enumerates the stack and materialises the diffs
- `agents/stack-codex-reconciler.md` — one instance per combined review, matches Codex's findings
- `scripts/merge-findings.sh` — validates and merges the layer reports
- `scripts/preflight.sh` — reports which reviews can run on this machine

Both scripts run standalone if you want the diffs without the review:

```bash
scripts/stack-layers.sh --layers 3,4
```

## Cost

One agent per layer plus one adjudicator. A nine-layer stack is ten agents, so scope large stacks
with `--layers` when you only need part of it.

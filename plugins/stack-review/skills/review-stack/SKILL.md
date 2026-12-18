---
name: review-stack
description: Runs the full review of a stack of pull requests the same way every time - the per-layer stack review, then a Codex review of the whole stack against its trunk, then one published artifact that combines and de-duplicates both sets of findings. Use when asked to review a stack, given a stacked pull request number or URL to review, or asked for the combined stack and Codex review.
argument-hint: "[pr-number-or-url] [--focus \"what to look for\"] [--to-pr number] [--layers 1,510,branch] [--branches bottom,...,top --trunk main]"
---

# Review a stack: stack review, Codex review, one artifact

Run three steps in this order, every time, and finish with a link to one artifact. You are
reporting what two reviewers found. Do not fix anything, and do not offer to.

Arguments given: $ARGUMENTS

A leading pull request number or URL names the stack to review; without one, the stack is the one
checked out. Named that way, the stack is every open pull request chained below and above it;
`--to-pr <number>` names the top layer when the chain runs on past the part to review. Every other
argument is passed to the stack review unchanged.

## Ground rules

Never change the repository state: no `git checkout`, `switch`, `stash`, `rebase`, `merge` or
`gh stack` subcommand, and no file written outside the run directory. The one exception is the
temporary detached worktree in step 3, which lives inside the run directory and is removed in the
same step.

A step that fails does not stop the run. Record what failed and the error text, carry on, and say
so in the artifact. Never invent findings for a review that did not report.

## Step 0: Preflight

```bash
${CLAUDE_PLUGIN_ROOT}/scripts/preflight.sh --skip-codex-call
```

Show its output. If it says a review cannot run, skip that review's step and record the reason.
If it exits non-zero, neither can run: report that and stop.

## Step 1: Stack review

Invoke the `stack-review:stack-review` command through the Skill tool with the remaining
arguments, adding `--from-pr <number>` when a pull request was named. Follow it to the end of its
step 5, then come back here: its close-out is not the end of this run.

Then read `.git/stack-review/latest/manifest.json` (resolve `.git` with
`git rev-parse --absolute-git-dir`) and note which of these exist: the manifest, each layer's
`findings_file`, and `<out_dir>/adjudication.json`. `<out_dir>` is the run directory for the rest
of this run. If enumeration failed there is no manifest: make a run directory yourself at
`<git-dir>/stack-review/<YYYYmmdd-HHMMSS>` and keep the error text.

## Step 2: Find the trunk

Use the first that gives an answer, and remember which one it was:

1. `trunk` in the manifest.
2. `--trunk <branch>` from the arguments.
3. `gh api repos/{owner}/{repo} --jq .default_branch`. This one is a guess; label it as a guess
   in the artifact.

## Step 3: Codex review

Codex reviews the whole stack against the trunk, at the same pushed commit the stack review used.
With a manifest:

```bash
git worktree add --detach <out_dir>/codex-wt <stack_head>
mkdir -p <out_dir>/codex
(cd <out_dir>/codex-wt && codex review --base origin/<trunk>) \
  ><out_dir>/codex/review.md 2><out_dir>/codex/review.err </dev/null
```

Use `<trunk>` instead of `origin/<trunk>` when `refs/remotes/origin/<trunk>` does not exist. Run
the review as a background Bash task and wait for it to finish; it can take many minutes. When it
exits, pass or fail, always run:

```bash
git worktree remove --force <out_dir>/codex-wt
```

Without a manifest, run `codex review --base origin/<trunk>` from the repository root instead,
which reviews whatever is checked out, and say in the artifact that it did.

The review failed if the command exited non-zero or `review.md` is empty. Keep the last 20 lines
of `review.err` for the artifact.

## Step 4: Reconcile the two reviews

Only when both `adjudication.json` and a non-empty `codex/review.md` exist. Launch exactly one
`stack-codex-reconciler` agent:

```
Reconcile a Codex review with the adjudicated findings of a stack review of the same change.

Manifest: <manifest_path>
Adjudication: <out_dir>/adjudication.json
Codex review: <out_dir>/codex/review.md
Whole-stack diff: <stack_diff>
Stack base: <stack_base>
Stack head: <stack_head>
Trunk: <trunk>
Repository root: <repo_root>
Write your JSON to: <out_dir>/combined.json

Read code with `git show <rev>:<path>`, not from the working tree. Run no command that changes
repository state.
```

If it fails or `combined.json` is not valid JSON, carry on without it.

## Step 5: Publish the artifact

Publish one artifact, private to the user, titled `Stack review: <repo name> <top layer branch>`.
If this conversation already published one for this stack, publish a new version of that one
instead of a second artifact. Build it from the files, not from memory: `manifest.json`,
`adjudication.json`, `combined.json`, the per-layer findings files and `codex/review.md`.

Sections, in this order, leaving out any with nothing in it:

1. **Header.** Trunk and top branch, the layers with their pull request links,
   `stack_base..stack_head` as short SHAs, the date, and a status line for each review: ran,
   failed or skipped, with the reason. Say how the stack was found (`discovered_by`), and which
   layers were skipped and why.
2. **Banners.** One for each thing that failed, from the table below, with the error text.
3. **Verdict.** The adjudicator's `stack.verdict` and `stack.layer_order_assessment`, verbatim.
4. **Must fix.** Every confirmed finding rated blocker or major, one card each: title, `file:line`,
   the layer to fix it in, what breaks, the suggested fix, the evidence, and a badge for each
   reviewer that found it: `stack-review L<n>`, `Codex`, or both.
5. **Other confirmed findings.** Minor and nit, as a table with the same badges.
6. **Real at the layer, fixed further up.** The `resolved_upstack` findings, leading with any
   where `blocks_layer_merge` is true.
7. **Dismissed.** Duplicates, pre-existing and false positives from either reviewer, one line
   each with the reason and the source.
8. **Raw output.** Collapsed: Codex's review verbatim, and each layer's findings.

How the two sets combine:

- The adjudicated findings are the spine. A Codex finding whose `matches` names one of them is a
  `Codex` badge on that finding, never a second entry.
- A Codex finding with `matches: null` is its own entry, placed in section 4, 5 or 7 by the
  verdict and severity the reconciler gave it.
- Every finding from both reviews appears exactly once. Two reviewers agreeing is shown by the
  badges and changes no severity.

When something failed:

| What failed | What the artifact shows |
|---|---|
| Stack enumeration | Codex findings only, under a "stack-review did not run" banner |
| Some layer reviewers | Those layers listed in the header as not reviewed |
| The adjudicator | Each layer's findings as written, marked "unrated", and Codex's findings beside them, marked "not de-duplicated" |
| Codex | The stack review's findings only, under a "Codex review did not run" banner |
| The reconciler | Both sets in full, Codex's in its own section, marked "not de-duplicated" |
| Both reviews | Publish nothing. Report both errors in your reply and stop |

If publishing fails, or no artifact tool is available, write the same content as Markdown to
`<out_dir>/report.md` and give its full path.

## Close out

Reply with the artifact link and three lines, no more: the verdict in one sentence, the count of
must-fix and other confirmed findings, and which reviews ran. Do not offer to fix anything.

#!/usr/bin/env bash
# Enumerate a stack of pull requests and materialise one isolated diff per layer.
#
# Writes a manifest plus per-layer diffs under .git/stack-review/<timestamp>/ and
# prints the manifest path on the last line of stdout. Each layer is diffed at its
# pushed tip; layers that have merged or were never pushed are skipped. A layer with no PR yet
# is reviewed like any other.
#
# The stack comes from `gh stack view --json` when that works, and otherwise from the
# pull requests' base/head chain over the REST API, which needs no gh-stack extension.
#
# Usage: stack-layers.sh [--include-merged] [--layers <branch|pr,...>] [--out <dir>]
#                        [--source auto|gh-stack|rest] [--from-pr <number|url>]
#                        [--to-pr <number|url>] [--branches <bottom,...,top>] [--trunk <branch>]
#
# Over REST the stack is every open pull request chained below and above the starting one,
# which can be more than one gh-stack. --to-pr names the top layer and stops the walk there.

set -euo pipefail

include_merged=0
layers_filter=""
out_dir=""
source_mode="auto"
from_pr=""
to_pr=""
branches_arg=""
trunk_arg=""

while [ $# -gt 0 ]; do
  case "$1" in
    --include-merged) include_merged=1; shift ;;
    --layers) layers_filter="${2:-}"; shift 2 ;;
    --out) out_dir="${2:-}"; shift 2 ;;
    --source) source_mode="${2:-}"; shift 2 ;;
    --from-pr) from_pr="${2:-}"; shift 2 ;;
    --to-pr) to_pr="${2:-}"; shift 2 ;;
    --branches) branches_arg="${2:-}"; shift 2 ;;
    --trunk) trunk_arg="${2:-}"; shift 2 ;;
    -h|--help) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "stack-layers.sh: unknown argument '$1'" >&2; exit 2 ;;
  esac
done

case "$source_mode" in
  auto|gh-stack|rest) ;;
  *) echo "stack-layers.sh: --source must be auto, gh-stack or rest" >&2; exit 2 ;;
esac
if [ "$source_mode" = "gh-stack" ] && { [ -n "$from_pr" ] || [ -n "$to_pr" ] || [ -n "$branches_arg" ]; }; then
  echo "stack-layers.sh: --from-pr, --to-pr and --branches do not apply to --source gh-stack" >&2; exit 2
fi
# A PR URL holds its number, possibly followed by a tab such as /files.
pr_number() { echo "$1" | sed -E 's#^.*/pull/([0-9]+).*$#\1#; s/^#//'; }
from_pr=$(pr_number "$from_pr")
to_pr=$(pr_number "$to_pr")
for n in "$from_pr" "$to_pr"; do
  if [ -n "$n" ] && ! [[ "$n" =~ ^[0-9]+$ ]]; then
    echo "stack-layers.sh: --from-pr and --to-pr take a pull request number or URL" >&2; exit 2
  fi
done
[ -n "$from_pr" ] || from_pr=$to_pr

for bin in git gh jq; do
  command -v "$bin" >/dev/null 2>&1 || { echo "stack-layers.sh: '$bin' is required but not installed" >&2; exit 127; }
done

repo_root=$(git rev-parse --show-toplevel 2>/dev/null) || {
  echo "stack-layers.sh: not inside a git repository" >&2; exit 1
}
git_dir=$(git rev-parse --absolute-git-dir)

if [ -z "$out_dir" ]; then
  out_dir="$git_dir/stack-review/$(date +%Y%m%d-%H%M%S)"
fi
mkdir -p "$out_dir/findings"

raw="$out_dir/stack.json"

pulls() { gh api -X GET "repos/{owner}/{repo}/pulls" -f per_page=100 "$@"; }

# Writes $raw in the shape `gh stack view --json` uses, from one PR JSON per line, bottom first.
write_raw() {
  local trunk_name=$1 current
  current=$(git -C "$repo_root" symbolic-ref --short -q HEAD || true)
  jq -s --arg trunk "$trunk_name" --arg current "$current" '{
    trunk: $trunk, currentBranch: $current,
    branches: map({
      name: .head.ref, isMerged: (.merged_at != null), needsRebase: false,
      isCurrent: (.head.ref == $current),
      pr: (if .number then {
        number, url: .html_url,
        state: (if .merged_at != null then "MERGED" else (.state | ascii_upcase) end)
      } else null end)
    })
  }' >"$raw"
}

# The remote-tracking refs are what every SHA is read from, and a fresh clone may lack them.
fetch_refs() {
  local ref
  if [ "$(git -C "$repo_root" rev-parse --is-shallow-repository)" = "true" ]; then
    git -C "$repo_root" fetch -q --unshallow origin 2>/dev/null || true
  fi
  for ref in "$@"; do
    git -C "$repo_root" fetch -q origin "+refs/heads/$ref:refs/remotes/origin/$ref" 2>/dev/null ||
      echo "stack-layers.sh: could not fetch '$ref' from origin" >&2
  done
}

discover_explicit() {
  local owner trunk_name branch pr_json names=()
  owner=$(gh api "repos/{owner}/{repo}" --jq .owner.login)
  trunk_name=${trunk_arg:-$(gh api "repos/{owner}/{repo}" --jq .default_branch)}
  : >"$out_dir/prs.jsonl"
  IFS=',' read -r -a names <<<"$branches_arg"
  for branch in "${names[@]}"; do
    branch=$(echo "$branch" | tr -d '[:space:]')
    [ -n "$branch" ] || continue
    pr_json=$(pulls -f head="$owner:$branch" -f state=all |
      jq -c '(map(select(.state == "open")) + .)[0] // empty')
    [ -n "$pr_json" ] || pr_json=$(jq -nc --arg ref "$branch" '{head: {ref: $ref}}')
    echo "$pr_json" >>"$out_dir/prs.jsonl"
  done
  write_raw "$trunk_name" <"$out_dir/prs.jsonl"
  fetch_refs "$trunk_name" $(jq -r '.head.ref' "$out_dir/prs.jsonl")
}

discover_rest() {
  local owner default_branch start current pr_json below above base_ref head_ref n chain=() hops=0
  owner=$(gh api "repos/{owner}/{repo}" --jq .owner.login) || {
    echo "stack-layers.sh: 'gh api' could not reach this repository on GitHub" >&2; exit 1
  }
  default_branch=$(gh api "repos/{owner}/{repo}" --jq .default_branch)
  start=$from_pr
  if [ -z "$start" ]; then
    current=$(git -C "$repo_root" symbolic-ref --short -q HEAD || true)
    [ -n "$current" ] && start=$(pulls -f head="$owner:$current" -f state=open | jq -r '.[0].number // empty')
    if [ -z "$start" ]; then
      echo "stack-layers.sh: the checked-out branch has no open pull request. Pass --from-pr <number>." >&2
      exit 1
    fi
  fi
  pr_json=$(gh api "repos/{owner}/{repo}/pulls/$start" 2>"$out_dir/stack.err" | jq -ce .) || {
    echo "stack-layers.sh: pull request #$start was not found" >&2; exit 1
  }
  chain=("$pr_json")

  # Down: the PR whose head is this PR's base, until a base that no open PR is the head of.
  base_ref=$(jq -r '.base.ref' <<<"$pr_json")
  while [ "$hops" -lt 50 ]; do
    hops=$((hops + 1))
    if [ "$base_ref" = "$default_branch" ] || [ "$base_ref" = "$trunk_arg" ]; then break; fi
    below=$(pulls -f head="$owner:$base_ref" -f state=open | jq -c '.[0] // empty')
    [ -n "$below" ] || break
    chain=("$below" "${chain[@]}")
    base_ref=$(jq -r '.base.ref' <<<"$below")
  done

  # Up: the one open PR based on this PR's head. Two would be a fork, which a stack is not.
  head_ref=$(jq -r '.head.ref' <<<"$pr_json")
  while [ "$hops" -lt 100 ]; do
    hops=$((hops + 1))
    [ "$(jq -r '.number' <<<"${chain[${#chain[@]}-1]}")" != "$to_pr" ] || break
    above=$(pulls -f base="$head_ref" -f state=open | jq -c '.')
    n=$(jq 'length' <<<"$above")
    [ "$n" -gt 0 ] || break
    if [ "$n" -gt 1 ]; then
      echo "stack-layers.sh: more than one open pull request is based on '$head_ref':" >&2
      jq -r '.[] | "  #\(.number) \(.head.ref)"' <<<"$above" >&2
      echo "Name the layers yourself: --branches <bottom,...,top> --trunk ${trunk_arg:-$base_ref}" >&2
      exit 1
    fi
    chain=("${chain[@]}" "$(jq -c '.[0]' <<<"$above")")
    head_ref=$(jq -r '.[0].head.ref' <<<"$above")
  done

  printf '%s\n' "${chain[@]}" >"$out_dir/prs.jsonl"
  write_raw "${trunk_arg:-$base_ref}" <"$out_dir/prs.jsonl"
  fetch_refs "${trunk_arg:-$base_ref}" $(jq -r '.head.ref' "$out_dir/prs.jsonl")
}

discovered_by=""
if [ -n "$branches_arg" ]; then
  discover_explicit
  discovered_by=explicit
elif [ "$source_mode" != "rest" ] && [ -z "$from_pr" ]; then  # --to-pr sets from_pr too
  if ! gh stack --help >/dev/null 2>&1; then
    if [ "$source_mode" = "gh-stack" ]; then
      echo "stack-layers.sh: the gh-stack extension is not installed. Run: gh extension install github/gh-stack" >&2
      exit 127
    fi
  elif gh stack view --json >"$raw" 2>"$out_dir/stack.err"; then
    discovered_by=gh-stack
  elif [ "$source_mode" = "gh-stack" ]; then
    echo "stack-layers.sh: 'gh stack view --json' failed:" >&2
    sed 's/^/  /' "$out_dir/stack.err" >&2
    echo "Check out a stack first, e.g. 'gh stack checkout <pr-number>', or pass --from-pr <number>." >&2
    exit 1
  fi
fi
if [ -z "$discovered_by" ]; then
  discover_rest
  discovered_by=rest
fi

count=$(jq '.branches | length' "$raw")
if [ "$count" -eq 0 ]; then
  echo "stack-layers.sh: the stack has no branches" >&2; exit 1
fi

trunk=$(jq -r '.trunk // ""' "$raw")
current_branch=$(jq -r '.currentBranch // ""' "$raw")
if [ -z "$trunk" ]; then
  echo "stack-layers.sh: no trunk branch was found for the stack" >&2; exit 1
fi

# `gh stack view` omits base/head for merged layers and can report SHAs from before the last
# rebase, so every SHA below comes from the branch refs instead. A layer's head is its pushed
# tip, which is what its pull request shows.
ref_sha() { git -C "$repo_root" rev-parse -q --verify "$1^{commit}" 2>/dev/null || true; }
pushed_sha() {
  local sha
  sha=$(ref_sha "$1@{upstream}")
  [ -n "$sha" ] || sha=$(ref_sha "refs/remotes/origin/$1")
  echo "$sha"
}

trunk_sha=$(pushed_sha "$trunk")
[ -n "$trunk_sha" ] || trunk_sha=$(ref_sha "refs/heads/$trunk")
if [ -z "$trunk_sha" ]; then
  echo "stack-layers.sh: trunk '$trunk' is missing locally. Run 'git fetch' and retry." >&2; exit 1
fi

# Per-layer records, emitted as JSON lines and assembled at the end.
: >"$out_dir/layers.jsonl"
skipped=""
stack_base=""
stack_head=""
prev_head=""
prev_merged=false

i=0
while [ "$i" -lt "$count" ]; do
  idx=$((i + 1))
  branch=$(jq -r ".branches[$i].name" "$raw")
  merged=$(jq -r ".branches[$i].isMerged // false" "$raw")
  needs_rebase=$(jq -r ".branches[$i].needsRebase // false" "$raw")
  is_current=$(jq -r ".branches[$i].isCurrent // false" "$raw")
  pr=$(jq -r ".branches[$i].pr.number // empty" "$raw")
  pr_url=$(jq -r ".branches[$i].pr.url // empty" "$raw")
  pr_state=$(jq -r ".branches[$i].pr.state // empty" "$raw")
  i=$((i + 1))
  [ "$pr_state" = "MERGED" ] && merged=true

  pushed=""
  local_head=""
  base=""
  head=""
  if [ "$merged" = "true" ]; then
    # A merged branch ref may have moved since the merge; the PR records what actually merged.
    if [ "$include_merged" -eq 1 ] && [ -n "$pr" ]; then
      shas=$(gh api "repos/{owner}/{repo}/pulls/$pr" --jq '"\(.base.sha) \(.head.sha)"' 2>/dev/null || true)
      base=$(ref_sha "${shas% *}")
      head=$(ref_sha "${shas#* }")
    fi
  else
    pushed=$(pushed_sha "$branch")
    local_head=$(ref_sha "refs/heads/$branch")
    head=${pushed:-$local_head}
    # An open layer whose parent has merged sits directly on trunk.
    if [ "$prev_merged" = "true" ]; then base=$trunk_sha; else base=${prev_head:-$trunk_sha}; fi
    [ -z "$head" ] || prev_head=$head
  fi
  prev_merged=$merged

  reason=""
  if [ "$merged" = "true" ] && [ "$include_merged" -eq 0 ]; then reason=merged
  elif [ "$merged" = "true" ] && { [ -z "$base" ] || [ -z "$head" ]; }; then reason=merged-commits-missing
  elif [ "$merged" != "true" ] && [ -z "$pushed" ]; then reason=unpushed
  fi
  if [ -n "$reason" ]; then
    skipped="$skipped $branch($reason)"
    continue
  fi

  # The whole-stack range spans every reviewable layer, whatever --layers selects.
  [ -n "$stack_base" ] || stack_base=$base
  stack_head=$head

  local_differs=false
  if [ "$merged" != "true" ]; then
    git -C "$repo_root" merge-base --is-ancestor "$base" "$head" || needs_rebase=true
    [ -n "$local_head" ] && [ "$local_head" != "$head" ] && local_differs=true
  fi

  if [ -n "$layers_filter" ]; then
    keep=0
    IFS=',' read -r -a wanted <<<"$layers_filter"
    for w in "${wanted[@]}"; do
      w=$(echo "$w" | tr -d '[:space:]' | sed 's/^#//')
      [ -z "$w" ] && continue
      if [ "$w" = "$branch" ] || [ "$w" = "$pr" ] || [ "$w" = "$idx" ]; then keep=1; fi
    done
    if [ "$keep" -eq 0 ]; then skipped="$skipped $branch(filtered)"; continue; fi
  fi

  padded=$(printf '%02d' "$idx")
  diff_file="$out_dir/layer-$padded.diff"
  stat_file="$out_dir/layer-$padded.stat"
  findings_file="$out_dir/findings/layer-$padded.json"

  git -C "$repo_root" diff --no-color "$base...$head" >"$diff_file"
  git -C "$repo_root" diff --stat --no-color "$base...$head" >"$stat_file"
  diff_bytes=$(wc -c <"$diff_file" | tr -d ' ')

  jq -nc \
    --argjson index "$idx" \
    --arg branch "$branch" \
    --arg base "$base" \
    --arg head "$head" \
    --argjson is_merged "$merged" \
    --argjson needs_rebase "$needs_rebase" \
    --argjson is_current "$is_current" \
    --argjson local_differs "$local_differs" \
    --arg pr "$pr" \
    --arg pr_url "$pr_url" \
    --arg pr_state "$pr_state" \
    --argjson diff_bytes "$diff_bytes" \
    --arg diff_file "$diff_file" \
    --arg stat_file "$stat_file" \
    --arg findings_file "$findings_file" \
    --arg shortstat "$(git -C "$repo_root" diff --shortstat --no-color "$base...$head" | sed 's/^ *//')" \
    --rawfile files <(git -C "$repo_root" diff --name-only "$base...$head") \
    --rawfile commits <(git -C "$repo_root" log --no-color --format='%h %s' "$base..$head") \
    '{
       index: $index, branch: $branch, base: $base, head: $head,
       is_merged: $is_merged, needs_rebase: $needs_rebase, is_current: $is_current,
       local_differs: $local_differs,
       pr: (if $pr == "" then null else ($pr | tonumber) end),
       pr_url: (if $pr_url == "" then null else $pr_url end),
       pr_state: (if $pr_state == "" then null else $pr_state end),
       shortstat: $shortstat,
       diff_bytes: $diff_bytes, diff_is_large: ($diff_bytes > 300000),
       files: ($files | split("\n") | map(select(length > 0))),
       commits: ($commits | split("\n") | map(select(length > 0))),
       diff_file: $diff_file, stat_file: $stat_file, findings_file: $findings_file
     }' >>"$out_dir/layers.jsonl"
done

reviewed=$(wc -l <"$out_dir/layers.jsonl" | tr -d ' ')
if [ "$reviewed" -eq 0 ]; then
  echo "stack-layers.sh: no layers left to review (skipped:${skipped:- none})" >&2
  exit 1
fi

git -C "$repo_root" diff --no-color "$stack_base...$stack_head" >"$out_dir/stack.diff"
git -C "$repo_root" diff --stat --no-color "$stack_base...$stack_head" >"$out_dir/stack.stat"

manifest="$out_dir/manifest.json"
jq -s \
  --arg generated_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --arg repo_root "$repo_root" \
  --arg trunk "$trunk" \
  --arg discovered_by "$discovered_by" \
  --arg current_branch "$current_branch" \
  --arg stack_base "$stack_base" \
  --arg stack_head "$stack_head" \
  --arg out_dir "$out_dir" \
  --arg skipped "${skipped# }" \
  --arg dirty "$(git -C "$repo_root" status --porcelain | head -20)" \
  '{
     generated_at: $generated_at, repo_root: $repo_root, trunk: $trunk,
     discovered_by: $discovered_by,
     current_branch: $current_branch, stack_base: $stack_base, stack_head: $stack_head,
     out_dir: $out_dir,
     stack_diff: ($out_dir + "/stack.diff"),
     stack_stat: ($out_dir + "/stack.stat"),
     findings_dir: ($out_dir + "/findings"),
     skipped: (if $skipped == "" then [] else ($skipped | split(" ")) end),
     working_tree_dirty: ($dirty | length > 0),
     layer_count: length,
     layers: .
   }' "$out_dir/layers.jsonl" >"$manifest"

ln -sfn "$out_dir" "$git_dir/stack-review/latest"

echo "Stack: trunk '$trunk' -> $(jq -r '.layers[-1].branch' "$manifest")  ($reviewed layer(s) to review, found by $discovered_by)"
[ -n "$skipped" ] && echo "Skipped:${skipped}"
jq -r '.layers[] | "  L\(.index) \(.branch)  PR \(.pr // "-")  \(.shortstat // "no changes")\(if .needs_rebase then "  [NEEDS REBASE]" else "" end)\(if .local_differs then "  [LOCAL DIFFERS FROM PUSHED]" else "" end)\(if .diff_is_large then "  [LARGE DIFF]" else "" end)"' "$manifest"
jq -r 'if .working_tree_dirty then "Note: working tree is dirty; layer diffs come from commits and are unaffected." else empty end' "$manifest"
echo "$manifest"

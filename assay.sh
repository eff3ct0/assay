#!/usr/bin/env bash
# assay: a repo's named checks, declared in its devenv through assay's devenv module (devenv/) and run the same way
# from pre-commit, `devenv test` and an agent's `devenv shell`. The module hands the checks over as one JSON file
# whose path is ASSAY_CONFIG.
# A function called as a condition (the git wrapper below, and each predicate) runs without set -e: every one of them
# reports its own failure, through die or its status, and none relies on set -e.
# shellcheck disable=SC2310
set -euo pipefail

# The package sets assay_tools (git, jq, gawk, coreutils, flock, ast-grep, yq) on the line before this script. assay's own
# commands find them first; each check runs with the PATH assay was called with, so it sees the devenv's tools, not
# assay's.
caller_path=$PATH
if [ -n "${assay_tools:-}" ]; then PATH=$assay_tools:$PATH; fi

# The whole fast set's budget, in seconds, with a warm cache. Going over it fails nothing.
fast_budget=5
# How long a checks-fast stop rule lets `assay check --fast` run through the repo's devenv, in seconds, unless the rule
# sets its own timeout: a warm run fits, a cold devenv shell does not, and the turn then ends unchecked.
fast_timeout=30
# This script, which the guard runs again as `assay check --fast`; absolute, since the guard enters the event's cwd.
assay_self=${BASH_SOURCE[0]}
if [[ $assay_self != /* ]]; then assay_self=$PWD/$assay_self; fi
# Check names become log file names.
name_re='^[A-Za-z0-9][A-Za-z0-9._-]*$'
# qlty's smells, which the configuration's findings.smells may set.
IFS= read -r -d '' smell_kinds <<'JSON' || true
["boolean_logic", "file_complexity", "function_complexity", "function_parameters", "identical_code",
  "nested_control_flow", "return_statements", "similar_code"]
JSON

usage_text() {
	cat <<'EOF'
usage: assay check [--fast] [--base <rev>] [<check>...]    run the repo's checks
       assay check --list                                  list them, fast and off ones marked
       assay preset [<language>...]                        write the languages' presets into the repo, or merge
                                                           newer versions in
       assay builtin agents-md [<commit>]                  one of the built-in checks that are assay's own code
       assay builtin ast-grep
       assay builtin commit-trailers [--base <rev>]
       assay builtin gitleaks
       assay builtin preset
       assay builtin suppressions [--base <rev>]
       assay builtin findings [--base <rev>]
       assay builtin tla
       assay builtin lean
       assay builtin osv-scanner [--base <rev>] <lockfile>...  the advisory comparison, shared by language checks
       assay builtin cargo-deny-advisories [--base <rev>]  Rust's advisories on the change
       assay builtin mutation [--base <rev>] <language>...  mutation testing on the change: rust, typescript
       assay findings [--base <rev>] [--sarif]             the analyzer's findings on the change
       assay measure                                       the tree's snapshot metrics, as JSON
       assay collect --db <file>                           collect the configured owners' metrics
       assay new-code [--base <rev>]                       the change's new code, as JSON
       assay rule new <kebab-name> [--lang <lang>] [--from <file>:<line>[-<line>]]
                                                           scaffold an ast-grep rule and its tests
       assay guard --rules <file>                          the agent guard: one hook event on stdin
       assay git-hook --rules <file> <hook> [<git's arguments>]
                                                           a global git hook: commit-msg or pre-push

Outside the repo's devenv (ASSAY_CONFIG unset), check, preset, builtin, findings, measure, new-code and rule
run themselves inside it: devenv shell -- assay <command>, so the version the repo pins decides.
guard and git-hook run where they are called, over the rule list given with --rules.
The base of the change: --base, else ASSAY_BASE, else GitHub's event (GITHUB_EVENT_PATH), else the
fork point of HEAD from the default branch, else their merge base. assay never fetches.
Exit codes: 0 every selected check passed, 1 at least one failed, 2 assay could not run;
assay preset exits 1 on a conflict or on a kept file that differs from the preset;
assay builtin exits 127 when the tool its check runs is missing, and assay rule new 1 when a rule of
that name already exists; assay findings and measure exit 0 whenever they ran, regardless of findings or
failing checks. assay guard exits 0 with its answer on stdout, and 1 on its own error, which lets the call through; assay
git-hook exits 1 when a rule is violated or cannot be evaluated.
EOF
}

# The procedure a repo follows to adopt assay, named by the error for a repo that has not.
adoption_doc=https://github.com/eff3ct0/assay/blob/main/docs/adoption.md

# Every exit goes through these, so that any other exit (an unexpected failure under `set -e`) becomes exit 2 and
# never passes for a run's 0 or 1. The machine-level subcommands exit 1 instead (error_exit), and git-hook prefixes
# every error with what failing means for it (die_prefix).
exiting=
error_exit=2
die_prefix=
finish() {
	exiting=1
	log_run "$1"
	exit "$1"
}
die() {
	echo "assay: $die_prefix$*" >&2
	finish "$error_exit"
}
usage() {
	usage_text >&2
	finish "$error_exit"
}
usage_error() {
	echo "assay: $die_prefix$*" >&2
	usage
}
# Temporary files and directories, removed on exit.
tmp_paths=()
snapshot_gitfile=
snapshot_qlty_files=()
snapshot_qlty_dirs=()
# tmp_file <var> [-d] [<template>]: a new temporary file (or directory, with -d), removed on exit, its path in <var>.
tmp_file() {
	local -n tmp_var=$1
	shift
	tmp_var=$(mktemp "$@") || die "cannot create a temporary file"
	tmp_paths+=("$tmp_var")
}
# shellcheck disable=SC2329 # invoked by the EXIT trap
on_exit() {
	local rc=$?
	if [ ${#snapshot_qlty_files[@]} -gt 0 ]; then rm -f -- "${snapshot_qlty_files[@]}" || true; fi
	if [ ${#snapshot_qlty_dirs[@]} -gt 0 ]; then rmdir -- "${snapshot_qlty_dirs[@]}" 2>/dev/null || true; fi
	if [ -n "$snapshot_gitfile" ]; then rm -f -- "$snapshot_gitfile" || true; fi
	if [ ${#tmp_paths[@]} -gt 0 ]; then rm -rf -- "${tmp_paths[@]}"; fi
	if [ -z "$exiting" ] && [ "$rc" -ne 0 ]; then
		echo "assay: ${die_prefix}unexpected failure (exit $rc)" >&2
		finish "$error_exit"
	fi
}
trap on_exit EXIT
trap 'echo >&2; finish 130' INT TERM

# assay's own git calls never fetch, not even the missing objects of a partial clone. Checks don't see this function.
git() { GIT_NO_LAZY_FETCH=1 command git "$@"; }

# hits_in_roots <path>: whether a hit at <path> belongs in the log: ASSAY_HITS_ROOTS is unset or empty, or <path> is
# one of its colon-separated absolute roots or under one. Both sides are compared with symlinks resolved; an entry
# that is empty or not absolute is no root.
hits_in_roots() {
	local path root
	local -a roots=()
	[ -n "${ASSAY_HITS_ROOTS:-}" ] || return 0
	path=$(realpath -m -- "$1") || return 1
	IFS=: read -r -a roots <<<"$ASSAY_HITS_ROOTS"
	for root in "${roots[@]}"; do
		[[ $root == /* ]] || continue
		root=$(realpath -m -- "$root") || continue
		if [[ $path == "$root" || $path == "${root%/}/"* ]]; then return 0; fi
	done
	return 1
}

# The hits log: one JSON object per line, appended to ASSAY_HITS_LOG only when it is set, and, when ASSAY_HITS_ROOTS
# is set, only for a repo under one of its roots (outside any repo, the working directory stands for it): a
# throwaway repo in a temporary directory writes nothing. Every source writes through
# log_hit <source> <filter> [<jq option>...]: the fields every line has (v, time, source, repo, agent), then the
# source's own, which the jq filter builds from the jq options given. Best-effort: a failure writes nothing, prints
# nothing and changes no exit code.
log_hit() {
	local source=$1 filter=$2 common repo="" line
	shift 2
	[ -n "${ASSAY_HITS_LOG:-}" ] || return 0
	{
		# The main checkout, the same from any of its worktrees: the parent of the common git directory.
		if common=$(git rev-parse --path-format=absolute --git-common-dir); then repo=${common%/.git}; fi
		hits_in_roots "${repo:-$PWD}" || return 0
		line=$(jq -nc --arg source "$source" --arg repo "$repo" --arg agent "${ASSAY_AGENT:-}" "$@" '
      def text_or_null: if . == "" then null else . end;
      {v: 1, time: (now | todate), source: $source, repo: ($repo | text_or_null), agent: ($agent | text_or_null)}
      + ('"$filter"')') &&
			mkdir -p "$(dirname "$ASSAY_HITS_LOG")" &&
			# The line is written holding flock on the log itself: lines never interleave however long, and
			# `assay collect` takes the same lock to cut what it imported. Without flock, an unlocked append.
			{
				if command -v flock >/dev/null; then flock -x -w 10 8; fi &&
					printf '%s\n' "$line" >&8
			} 8>>"$ASSAY_HITS_LOG"
	} 2>/dev/null || true
}

# When `assay check` started a run: set once its arguments parsed into one (not --list). A run, passing or not,
# writes one check line to the hits log when it exits, whatever its exit code.
run_start=
log_run() {
	[ -n "$run_start" ] || return 0
	local now secs mode=full i
	local -a args=()
	now_us
	fmt_secs secs $((now - run_start))
	run_start=
	if [ "$opt_fast" = 1 ]; then mode=fast; fi
	args=(--arg mode "$mode" --arg seconds "${secs%s}" --arg exit "$1")
	# Each name goes in an option of its own, only<i> or failed<i>: the names given may hold any character.
	for i in "${!wanted[@]}"; do args+=(--arg "only$i" "${wanted[$i]}"); done
	for i in "${!failed[@]}"; do args+=(--arg "failed$i" "${failed[$i]}"); done
	# shellcheck disable=SC2016 # jq's $variables, not the shell's
	log_hit check '
    def names($list):
      [$ARGS.named | to_entries[] | {i: (.key | capture("^\($list)(?<i>[0-9]+)$").i | tonumber), value}]
      | sort_by(.i) | map(.value);
    {mode: $mode, only: names("only"), seconds: ($seconds | tonumber), failed: names("failed"), exit: ($exit | tonumber)}
  ' "${args[@]}"
}

# The configuration, validated whole before anything is printed, and emitted as shell assignments (strings quoted
# with @sh) that end with config_loaded=1.
IFS= read -r -d '' config_jq <<'JQ' || true
def fail($m): "\($m)\n" | halt_error(1);
def text: type == "string" and length > 0;
def percent: type == "number" and . == floor and . >= 0 and . <= 100;
def check_ok($n):
  if type != "object" then fail("check \($n): not an object")
  elif (.exec | text | not) then fail("check \($n): exec must be a non-empty string")
  elif (.fast | type) != "boolean" then fail("check \($n): fast must be true or false")
  elif (.enable | type) != "boolean" then fail("check \($n): enable must be true or false")
  elif .requires != null and (.requires | text | not) then fail("check \($n): requires must be null or a non-empty string")
  elif .coverage != null and (.coverage | text | not) then fail("check \($n): coverage must be null or a non-empty string")
  else . end;
def loosening_ok($checks):
  if type != "object" then fail("a loosening is not an object")
  elif .kind == "new-code" then
    if (.newCode | percent | not) or (.default | percent | not) then fail("loosening of new code: newCode and default must be integers from 0 to 100")
    elif (.reason | text | not) then fail("loosening of new code has no reason")
    else . end
  elif .kind == "setting" then
    # A setting of the analyzer, which names the check it feeds; a hand-written configuration may leave it out.
    if (.check | text | not) then fail("a loosening of a setting names no check")
    elif (.what | text | not) then fail("loosening of a setting of \(.check) does not say what it is")
    elif (.reason | text | not) then fail("loosening of \(.check) has no reason")
    else . end
  elif (.check | type) != "string" or (.check as $k | $checks | has($k) | not) then fail("loosening of an unknown check \(.check | tojson)")
  elif (.kind | IN("off", "exec", "coverage") | not) then fail("loosening of \(.check): unknown kind \(.kind | tojson)")
  elif (.reason | text | not) then fail("loosening of \(.check) has no reason")
  else . end;
def positive: type == "number" and . >= 1 and . == floor;
def smell_ok:
  type == "object" and (.enable | type) == "boolean" and (.threshold | positive);
def findings_ok:
  if . == null then .
  elif type != "object" then fail("findings must be an object")
  elif (.radarlint // [] | type != "array" or any(.[]; IN("python", "scala") | not)) then
    fail("findings.radarlint must list python or scala")
  elif (.rules // {} | type != "object" or any(to_entries[]; (.key | test("^[a-z]+:[A-Za-z0-9_-]+$") | not) or (.value | type) != "boolean")) then
    fail("findings.rules must map Sonar rule keys (python:S3776) to true or false")
  elif (.smells // {} | type != "object" or any(to_entries[]; (.key | IN($smells[]) | not) or (.value | smell_ok | not))) then
    fail("findings.smells must map qlty smells (\($smells | join(", "))) to {enable, threshold}, a positive integer")
  elif .duplication != null and (.duplication | type != "object" or (.nodes_threshold | positive | not)) then
    fail("findings.duplication.nodes_threshold must be a positive integer")
  else . end;
def validate:
  if type != "object" then fail("not a JSON object")
  elif .version != 1 then fail("unknown version \(.version | tojson)")
  elif (.checks | type) != "object" then fail("checks must be an object")
  elif (.coverage != null or any(.checks[]; .coverage? != null))
    and ((.coverage | type) != "object" or (.coverage.newCode | percent | not))
  then fail("coverage.newCode must be an integer from 0 to 100")
  elif (.loosenings | type) != "array" then fail("loosenings must be an array")
  elif .languages != null and ((.languages | type) != "array" or
    any(.languages[]; if type == "string" then test("^[a-z][a-z0-9_-]*$") | not else true end)) then
    fail("languages must be an array of language names")
  elif .rulePacks != null and ((.rulePacks | type) != "object" or
    any(.rulePacks | to_entries[]; (.key | test($name_re) | not) or (.value | text | not))) then
    fail("rulePacks must map pack names to directories")
  elif .presetDirectories != null and ((.presetDirectories | type) != "object" or
    any(.presetDirectories | to_entries[]; (.key | test($name_re) | not) or (.value | text | not)
      or (.value | startswith("/")) or (.value | split("/") | any(IN("", ".", ".."))))) then
    fail("presetDirectories must map preset names to directories under the repo root")
  else
    . as $c
    | reduce ($c.checks | keys[]) as $n (null;
        if ($n | test($name_re) | not) then fail("bad check name \($n | tojson)")
        else ($c.checks[$n] | check_ok($n)) | null end)
    | reduce $c.loosenings[] as $l (null; ($l | loosening_ok($c.checks)) | null)
    | ($c.findings | findings_ok)
    | $c
  end;
[inputs]
| if length != 1 then fail("expected one JSON document, found \(length)") else .[0] end
| validate
| (.checks | keys[] as $n | .[$n] as $c
    | "names+=(\($n | @sh))",
      "c_exec[\($n | @sh)]=\($c.exec | @sh)",
      "c_fast[\($n | @sh)]=\(if $c.fast then 1 else 0 end)",
      "c_enable[\($n | @sh)]=\(if $c.enable then 1 else 0 end)",
      "c_requires[\($n | @sh)]=\($c.requires // "" | @sh)",
      "c_coverage[\($n | @sh)]=\($c.coverage // "" | @sh)"),
  "new_code=\(.coverage.newCode // "")",
  (.loosenings[]
    | "loose_check+=(\(.check // "" | @sh)) loose_kind+=(\(.kind | @sh)) loose_reason+=(\(.reason | @sh))",
      "loose_value+=(\(if .kind == "new-code" then "\(.newCode) \(.default)" elif .kind == "setting" then .what
        else "" end | @sh))"),
  ((.languages // [])[] | "cfg_languages+=(\(@sh))"),
  ((.rulePacks // {}) | to_entries | sort_by(.key)[] | "pack_names+=(\(.key | @sh)) pack_dirs+=(\(.value | @sh))"),
  ((.presetDirectories // {}) | to_entries[] | "preset_dirs[\(.key | @sh)]=\(.value | @sh)"),
  "config_loaded=1"
JQ

names=()
declare -A c_exec=() c_fast=() c_enable=() c_requires=() c_coverage=()
# The percentage of the new lines a coverage report can cover that must be covered.
new_code=
loose_check=()
loose_kind=()
loose_reason=()
# A new-code loosening's threshold and assay's default, "<newCode> <default>"; a setting's, what it is; empty for the
# others.
loose_value=()
# The languages the repo enables, and the rule packs it turns on with their directories, in name order.
cfg_languages=()
pack_names=()
pack_dirs=()
# The directory, from the repo root, of a preset whose project is not at the root: typescript's is
# languages.javascript.directory.
declare -A preset_dirs=()
config_loaded=0

# Only ever called with ASSAY_CONFIG set: without it, main delegates.
load_config() {
	local cfg=$ASSAY_CONFIG out
	if [ ! -f "$cfg" ] || [ ! -r "$cfg" ]; then die "cannot read the configuration $cfg (ASSAY_CONFIG)"; fi
	if ! out=$(jq -n -r --arg name_re "$name_re" --argjson smells "$smell_kinds" "$config_jq" "$cfg" 2>&1); then
		die "invalid configuration $cfg: $out"
	fi
	eval "$out"
	[ "$config_loaded" = 1 ] || die "invalid configuration $cfg: incomplete"
}

# Every check, in name order, the fast ones and the off ones marked: "<name>", "<name> (fast)", "<name> (off)" or
# "<name> (fast, off)".
list_checks() {
	local n marks
	for n in "${names[@]}"; do
		marks=
		if [ "${c_fast[$n]}" = 1 ]; then marks=fast; fi
		if [ "${c_enable[$n]}" != 1 ]; then marks+="${marks:+, }off"; fi
		echo "$n${marks:+ ($marks)}"
	done
}

opt_fast=0
opt_list=0
opt_base=
opt_base_set=0
wanted=()
selected=()
failed=()

# The checks to run, in name order: the named ones, or every enabled one; with --fast, only fast ones.
select_checks() {
	local n w
	declare -A want=()
	for w in "${wanted[@]}"; do
		if ! [[ $w =~ $name_re ]] || [ -z "${c_exec[$w]+set}" ]; then
			die "no check named '$w' (assay check --list shows them)"
		fi
		if [ "${c_enable[$w]}" != 1 ]; then die "check '$w' is off in this repo"; fi
		if [ "$opt_fast" = 1 ] && [ "${c_fast[$w]}" != 1 ]; then die "check '$w' is not fast"; fi
		want[$w]=1
	done
	for n in "${names[@]}"; do
		if [ ${#wanted[@]} -gt 0 ]; then
			if [ -z "${want[$n]:-}" ]; then continue; fi
		else
			if [ "${c_enable[$n]}" != 1 ]; then continue; fi
			if [ "$opt_fast" = 1 ] && [ "${c_fast[$n]}" != 1 ]; then continue; fi
		fi
		selected+=("$n")
	done
}

root=
gitdir=
find_repo() {
	root=$(git rev-parse --show-toplevel 2>/dev/null) || die "not in a git working tree"
	gitdir=$(git rev-parse --absolute-git-dir) || die "cannot find the git directory"
	cd "$root"
}

base_sha=
base_label=
base_source=
event_rev=

# The default branch: origin/HEAD's target, else origin/main, origin/master, main, master.
default_ref() {
	local r
	if r=$(git symbolic-ref -q refs/remotes/origin/HEAD) && git rev-parse -q --verify "$r^{commit}" >/dev/null; then
		echo "$r"
		return 0
	fi
	for r in refs/remotes/origin/main refs/remotes/origin/master refs/heads/main refs/heads/master; do
		if git rev-parse -q --verify "$r^{commit}" >/dev/null; then
			echo "$r"
			return 0
		fi
	done
	return 1
}

# GitHub's event: the pull request's base, or the commit before a push. Returns 1 when the event gives none (another
# event, or a push that created the branch, whose `before` is all zeros).
github_event_base() {
	local ev=$GITHUB_EVENT_PATH out
	if [ ! -f "$ev" ] || [ ! -r "$ev" ]; then die "cannot read GitHub's event $ev (GITHUB_EVENT_PATH)"; fi
	if ! out=$(jq -n -r 'input
      | (try .pull_request.base.sha catch null) as $pr
      | (try .before catch null) as $before
      | if ($pr | type) == "string" then "pull_request \($pr)"
        elif ($before | type) == "string" then "push \($before)"
        else "none" end' "$ev" 2>&1); then
		die "cannot read GitHub's event $ev: $out"
	fi
	case $out in
	"pull_request "*)
		event_rev=${out#* }
		base_source="pull_request event"
		;;
	"push "*)
		event_rev=${out#* }
		if [[ $event_rev =~ ^0+$ ]]; then return 1; fi
		base_source="push event"
		;;
	*) return 1 ;;
	esac
}

resolve_base() {
	local rev="" ref
	if [ "$opt_base_set" = 1 ]; then
		rev=$opt_base base_label=$opt_base base_source=--base
	elif [ -n "${ASSAY_BASE:-}" ]; then
		rev=$ASSAY_BASE base_label=$ASSAY_BASE base_source=ASSAY_BASE
	elif [ -n "${GITHUB_EVENT_PATH:-}" ] && github_event_base; then
		rev=$event_rev base_label=$event_rev
	fi
	if [ -n "$rev" ]; then
		base_sha=$(git rev-parse -q --verify --end-of-options "$rev^{commit}") ||
			die "base '$rev' (from $base_source) is not a commit in this clone, and assay never fetches:" \
				"fetch it first (in CI, actions/checkout with fetch-depth: 0)"
		return 0
	fi
	ref=$(default_ref) ||
		die "no base for the change: none of origin/HEAD, origin/main, origin/master, main or master exists;" \
			"pass --base <rev>"
	base_label=${ref#refs/remotes/}
	base_label=${base_label#refs/heads/}
	if base_sha=$(git merge-base --fork-point "$ref" HEAD 2>/dev/null); then
		base_source=fork-point
	elif base_sha=$(git merge-base "$ref" HEAD 2>/dev/null); then
		base_source=merge-base
	else
		die "no base for the change: HEAD shares no commit with $base_label; pass --base <rev>"
	fi
}

# requires_met <glob>: some file git sees in the working tree (tracked or untracked, not ignored) matches the glob,
# relative to the repo root.
requires_met() {
	local f list=${2:-$gitdir/assay/requires.tmp}
	git ls-files -z --cached --others --exclude-standard -- ":(top,glob)$1" >"$list" ||
		die "cannot match '$1' against the working tree"
	while IFS= read -r -d '' f; do
		if [ -e "$f" ] || [ -L "$f" ]; then return 0; fi
	done <"$list"
	return 1
}

# New code: the lines a change adds or modifies, from the base's tree to the working tree, untracked files included.
# `suppressions` reads it here, and the `findings` check reuses it.

# change_diff <base>: the change as `git diff -U0` prints it, through a copy of the index that adds the untracked
# files (not the ignored ones) as intent-to-add, so that they count as added. Renames are followed; binary files and
# submodules show no lines. Every option that a user's configuration could change is fixed (renames are looked for
# without git's limit on their number), so that the same tree and base give the same diff anywhere. A path is
# quoted, C-style, only when it holds a control character, `"` or `\`.
change_diff() {
	local index untracked objects store index_path
	tmp_file index
	tmp_file untracked
	# Intent-to-add writes the empty blob: objects git writes go to a throwaway store, the repo's own an alternate.
	tmp_file objects -d
	store=$(git rev-parse --path-format=absolute --git-path objects) || die "cannot find the object store"
	index_path=$(git rev-parse --git-path index) || die "cannot find the index"
	cp -- "$index_path" "$index" 2>/dev/null || rm -f -- "$index"
	git ls-files -z --others --exclude-standard >"$untracked" || die "cannot list the untracked files"
	if [ -s "$untracked" ]; then
		GIT_INDEX_FILE=$index GIT_OBJECT_DIRECTORY=$objects GIT_ALTERNATE_OBJECT_DIRECTORIES=$store \
			git --literal-pathspecs add --intent-to-add --pathspec-from-file="$untracked" --pathspec-file-nul ||
			die "cannot add the untracked files to a copy of the index"
	fi
	GIT_INDEX_FILE=$index GIT_OBJECT_DIRECTORY=$objects GIT_ALTERNATE_OBJECT_DIRECTORIES=$store \
		git -c core.quotePath=false diff -U0 --inter-hunk-context=0 --histogram -M -l0 -O/dev/null --no-relative \
		--no-color --no-ext-diff --no-textconv --ignore-submodules=all --src-prefix=a/ --dst-prefix=b/ "$1" ||
		die "cannot diff the working tree against the base $1"
}

# Reads change_diff's output. Prints "<first>\t<last>\t<path>" for each hunk that adds lines (the path as git prints
# it, quoted or not). With the variable `removed` set to a file name, also writes "<path>\t<text>" there for each line
# the change removes, under the file's new path (its old one when the file is deleted). With the variable `renames`
# set to a file name, writes "<old path>\t<new path>" there for each renamed file, the paths as git prints them.
IFS= read -r -d '' diff_awk <<'AWK' || true
function path_of(p, prefix) {
  sub(/\t$/, "", p)
  if (p == "/dev/null") return ""
  if (substr(p, 1, 1) == "\"") return "\"" substr(p, 2 + length(prefix))
  return substr(p, 1 + length(prefix))
}
old > 0 || new > 0 {
  c = substr($0, 1, 1)
  if (c == "-") { old--; if (removed != "") print path "\t" substr($0, 2) > removed; next }
  if (c == "+") { new--; next }
  if (c == "\\") next
  old = 0; new = 0
}
/^diff --git / { from = ""; path = ""; to = ""; next }
/^rename from / { renamed = substr($0, 13); next }
/^rename to / { if (renames != "") print renamed "\t" substr($0, 11) > renames; next }
/^--- / { from = path_of(substr($0, 5), "a/"); next }
/^\+\+\+ / { to = path_of(substr($0, 5), "b/"); path = (to == "") ? from : to; next }
/^@@ / {
  split($0, f, " ")
  n = split(substr(f[2], 2), o, ","); old = (n > 1) ? o[2] + 0 : 1
  n = split(substr(f[3], 2), w, ","); new = (n > 1) ? w[2] + 0 : 1
  if (new > 0 && to != "") printf "%d\t%d\t%s\n", w[1], w[1] + new - 1, to
}
AWK

# git_unquote <var>: the path in <var>, as git prints it, with git's C-style quoting undone.
git_unquote() {
	local -n unquote_var=$1
	if [[ $unquote_var == \"*\" ]]; then
		unquote_var=${unquote_var:1:${#unquote_var}-2}
		unquote_var=${unquote_var//%/%%}
		# shellcheck disable=SC2059 # the format decodes git's C-style quoting
		printf -v unquote_var -- "$unquote_var"
	fi
}

# new_code <diff file> [<removed file>]: the new code in a diff from change_diff, as NUL-terminated records: a path,
# then the first and the last line of one of its ranges. A file's ranges come in order. With a second file, the
# lines the change removes are written there too, as diff_awk writes them.
new_code() {
	local first last path
	LC_ALL=C awk -v removed="${2:-}" "$diff_awk" "$1" | while IFS=$'\t' read -r first last path; do
		git_unquote path
		printf '%s\0%s\0%s\0' "$path" "$first" "$last"
	done
}

# new_code_json <diff file>: the new code in a diff from change_diff, as one JSON object, {"<path>": [[first, last],
# ...]}, keys sorted.
IFS= read -r -d '' new_code_jq <<'JQ' || true
split("\u0000") | .[:-1] as $f
| reduce range(0; $f | length; 3) as $i ({}; .[$f[$i]] += [[($f[$i + 1] | tonumber), ($f[$i + 2] | tonumber)]])
JQ
new_code_json() {
	new_code "$1" | jq -S -R -s "$new_code_jq"
}

# renames_json <diff file>: the files a diff from change_diff renames, as one JSON object, {"<new path>": "<old path>"}.
renames_json() {
	local list from to
	tmp_file list
	LC_ALL=C awk -v renames="$list" "$diff_awk" "$1" >/dev/null
	while IFS=$'\t' read -r from to; do
		git_unquote from
		git_unquote to
		printf '%s\0%s\0' "$to" "$from"
	done <"$list" | jq -R -s 'split("\u0000") | .[:-1] as $f | reduce range(0; $f | length; 2) as $i ({}; .[$f[$i]] = $f[$i + 1])'
}

# A theorem's statement is part of the contract of a Lean proof: a change that edits the statement of a theorem in
# lean/ that exists at the base, or removes that theorem, is reported (`assay check`'s header, `assay new-code`'s
# JSON), and fails nothing. A statement is compared as text: a module's `theorem <name>` (or `lemma`) up to its first
# `:=` or `where`; with no `:=` before the next declaration (or `where`), an equation-style theorem, up to its first
# line that starts with `|`. Comments are left out and whitespace collapsed, and the theorem goes by the name Lean
# gives it (the namespaces open around it; a `section` or `mutual` block names none), after its module unless the name
# already starts with it. A new theorem, or a change to a proof alone, is not reported; a change to the alternatives of
# an equation-style theorem before a `:=` of theirs (`have h := …`) is.

# Prints "<module>.<name>\t<statement>" for each theorem in a Lean file, its module in the variable module.
IFS= read -r -d '' statements_awk <<'AWK' || true
{ text = text $0 "\n" }
END {
  # Comments out: nested block comments /- ... -/ (doc comments too) and line comments.
  out = ""; depth = 0; n = length(text)
  for (i = 1; i <= n; i++) {
    two = substr(text, i, 2)
    if (two == "/-") { depth++; i++; continue }
    if (depth > 0 && two == "-/") { depth--; i++; continue }
    if (depth > 0) continue
    if (two == "--") { while (i <= n && substr(text, i, 1) != "\n") i++; out = out "\n"; continue }
    out = out substr(text, i, 1)
  }
  # A line that starts with |, marked \001 before it: it ends an equation-style statement (`theorem t : ∀ n, … | 0 =>
  # …`). The mark is dropped from a statement that goes on past it, so that `:\n  |a| ≤ b` and `: |a| ≤ b` compare equal.
  gsub(/\n[ \t]*\|/, "\n\001|", out)
  # A # that starts a line, after any indentation, marked \002 before it: only there can it be one of Lean's commands
  # (#eval, #check, …), which end a statement. Elsewhere it is a term's, as with a prefix notation over a variable
  # named as a command (`h : #time ≤ #t`).
  gsub(/\n[ \t]*#/, "\n\002#", out)
  gsub(/[[:space:]]+/, " ", out)
  out = " " out " "
  # The blocks open at each point, each closed by its own end: a namespace names its theorems, a section or a mutual
  # block names none. So a theorem's name is the one Lean gives it.
  depth = 0
  while (match(out, / (namespace|section|mutual|end|theorem|lemma) /)) {
    kw = substr(out, RSTART + 1, RLENGTH - 2)
    out = substr(out, RSTART + RLENGTH - 1)
    if (kw == "end") { if (depth > 0) depth--; continue }
    if (kw == "section" || kw == "mutual") { ns[++depth] = ""; continue }
    if (!match(out, /^ [^ ]+/)) break
    name = substr(out, 2, RLENGTH - 1)
    out = substr(out, RLENGTH + 1)
    if (kw == "namespace") { ns[++depth] = name; continue }
    prefix = ""
    for (k = 1; k <= depth; k++) if (ns[k] != "") prefix = prefix ns[k] "."
    if (substr(name, 1, 7) == "_root_.") { name = substr(name, 8); prefix = "" }
    full = prefix name
    # The statement: up to the first := or where, else up to an equation's first |, else up to the next declaration
    # or command. A # stops it only as one of Lean's commands (#eval, #check, …) that starts a line, not as a prefix
    # notation (#s, #time).
    stop = length(out) + 1
    if (match(out, / (where|theorem|lemma|def|abbrev|instance|example|axiom|structure|inductive|class|namespace|section|mutual|end|open|variable|universe|set_option|attribute|noncomputable|private|protected|opaque|irreducible_def|partial|unsafe|macro|macro_rules|syntax|notation|infix|infixl|infixr|elab|termination_by|decreasing_by|\002#(eval!?|check|check_failure|print|reduce|synth|exit|guard|guard_expr|guard_msgs|help|where|version|simp|conv|norm_num|find|lint|time)|@\[)( |$)/)) stop = RSTART
    p = index(out, ":=")
    if (p > 0 && p < stop) stop = p
    else { p = index(out, "\001"); if (p > 0 && p < stop) stop = p }
    statement = substr(out, 1, stop - 1)
    gsub(/[\001\002]/, "", statement)
    gsub(/^ +| +$/, "", statement)
    # <Module>.<name>, without repeating the module when the namespace already names it.
    key = (substr(full, 1, length(module) + 1) == module ".") ? full : module "." full
    print key "\t" statement
    out = substr(out, stop)
  }
}
AWK

# lean_statements <rev>: "<Module>.<name>\t<statement>" for each theorem of the modules under lean/, of a commit's
# tree, or of the working tree (the files git sees) when <rev> is empty, in name order.
lean_statements() {
	local rev=$1 f list text module
	tmp_file list
	tmp_file text
	if [ -n "$rev" ]; then
		git ls-tree -r -z --name-only "$rev" -- lean/ >"$list" || return 1
	else
		git ls-files -z --cached --others --exclude-standard --deduplicate -- ':(top,glob)lean/**/*.lean' >"$list" ||
			return 1
	fi
	while IFS= read -r -d '' f; do
		[[ $f == *.lean ]] || continue
		if [ -n "$rev" ]; then
			git cat-file blob "$rev:$f" >"$text" || return 1
		elif [ -f "$f" ]; then
			cp -- "$f" "$text" || return 1
		else
			continue
		fi
		module=$(lean_module "$f")
		LC_ALL=C awk -v module="$module" "$statements_awk" "$text" || return 1
	done <"$list" >"$text.all"
	LC_ALL=C sort "$text.all"
	rm -f -- "$text.all"
}

# base_has_lean <base>: the base's tree has a module under lean/. Asks git alone, so that a repo without Lean needs
# no other tool for the report.
base_has_lean() {
	local files
	files=$(git ls-tree -r --name-only "$1" -- lean/) || die "cannot read the tree of $1"
	[[ $'\n'$files$'\n' == *.lean$'\n'* ]]
}

# statements_changed <base> <file>: the theorems under lean/ whose statement the change edits or removes, one per
# line, in name order, into <file>. None when the base has no lean/ module.
statements_changed() {
	local before after
	tmp_file before
	tmp_file after
	: >"$2"
	lean_statements "$1" >"$before" || die "cannot read the theorems of $1"
	[ -s "$before" ] || return 0
	lean_statements "" >"$after" || die "cannot read the theorems of the working tree"
	LC_ALL=C awk -F '\t' -v after="$after" 'FILENAME == after { now[$1] = $2; seen[$1] = 1; next }
		!($1 in seen) || now[$1] != $2 { print $1 }' "$after" "$before" >"$2" || die "cannot compare the theorems"
	LC_ALL=C sort -u -o "$2" "$2" || die "cannot sort $2"
}

cmd_new_code() {
	parse_base_option new-code "$@"
	find_repo
	resolve_base
	local diff statements
	tmp_file diff
	tmp_file statements
	change_diff "$base_sha" >"$diff"
	if base_has_lean "$base_sha"; then statements_changed "$base_sha" "$statements"; fi
	new_code_json "$diff" | jq -S --rawfile s "$statements" \
		'($s | split("\n") | .[:-1]) as $s | if $s == [] then . else . + {statements_changed: $s} end'
	finish 0
}

# The built-in checks that are assay's own code, run as `assay builtin <check>`.

# root_entry <commit> <name>: one entry at the repo root, from the working tree (<commit> empty) or from a commit's
# tree. Sets entry_type (missing, file, symlink or other) and entry_content (a file's bytes, a symlink's target).
root_entry() {
	local rev=$1 name=$2 line mode oid
	entry_type=missing entry_content=
	if [ -z "$rev" ]; then
		if [ -L "$name" ]; then
			entry_type=symlink
			entry_content=$(readlink -- "$name") || die "cannot read the symlink $name"
		elif [ -f "$name" ]; then
			entry_type="file"
			entry_content=$(cat -- "$name" && echo .) || die "cannot read $name"
			entry_content=${entry_content%.}
		elif [ -e "$name" ]; then
			entry_type=other
		fi
		return 0
	fi
	line=$(git ls-tree --full-tree "$rev" -- "$name") || die "cannot read the tree of $rev"
	[ -n "$line" ] || return 0
	mode=${line%% *}
	oid=${line#* * }
	oid=${oid%%$'\t'*}
	case $mode in
	100644 | 100755)
		entry_type="file"
		entry_content=$(git cat-file blob "$oid" && echo .) || die "cannot read $name in $rev"
		entry_content=${entry_content%.}
		;;
	120000)
		entry_type=symlink
		entry_content=$(git cat-file blob "$oid") || die "cannot read $name in $rev"
		;;
	*) entry_type=other ;;
	esac
}

# has_related_repos <markdown>: the text has a "Related repos" heading, of any level and case, outside fenced code.
has_related_repos() {
	local line fenced=0
	while IFS= read -r line; do
		if [[ $line =~ ^\ {0,3}('```'|'~~~') ]]; then fenced=$((1 - fenced)); fi
		if [ "$fenced" = 0 ] && [[ ${line,,} =~ ^#{1,6}[[:space:]]+related[[:space:]]+repos[[:space:]#]*$ ]]; then return 0; fi
	done <<<"$1"
	return 1
}

# agents_md_problems [<commit>]: the AGENTS.md / CLAUDE.md shape at the repo root (the current directory), in the
# working tree or in a commit's tree, which the global pre-push hook reads for each pushed tip. AGENTS.md holds the
# instructions, with a "Related repos" section, and CLAUDE.md is the single line @AGENTS.md; or either file is a
# symlink to the other, which holds them. Prints one line per problem and returns 1 when there is any.
agents_md_problems() {
	local rev=${1:-} a_type a_content c_type c_content a_to_c=0 c_to_a=0 instructions="" text
	local -a problems=()
	root_entry "$rev" AGENTS.md
	a_type=$entry_type a_content=$entry_content
	root_entry "$rev" CLAUDE.md
	c_type=$entry_type c_content=$entry_content
	if [ "$a_type" = symlink ]; then case $a_content in CLAUDE.md | ./CLAUDE.md) a_to_c=1 ;; esac fi
	if [ "$c_type" = symlink ]; then case $c_content in AGENTS.md | ./AGENTS.md) c_to_a=1 ;; esac fi

	case $a_type in
	missing) problems+=("AGENTS.md is missing: it holds the repo's instructions for every agent") ;;
	other) problems+=("AGENTS.md is not a file: it holds the repo's instructions for every agent") ;;
	esac
	case $c_type in
	missing) problems+=("CLAUDE.md is missing: make it the single line @AGENTS.md") ;;
	other) problems+=("CLAUDE.md is not a file: make it the single line @AGENTS.md") ;;
	esac
	if [ "$a_to_c" = 1 ] && [ "$c_to_a" = 1 ]; then
		problems+=("AGENTS.md and CLAUDE.md are symlinks to each other: AGENTS.md holds the instructions, and CLAUDE.md is the single line @AGENTS.md")
	elif [ "$a_to_c" = 1 ]; then
		case $c_type in
		file) instructions=CLAUDE.md text=$c_content ;;
		symlink) problems+=("CLAUDE.md is a symlink to $c_content, and AGENTS.md a symlink to CLAUDE.md: CLAUDE.md holds the instructions itself") ;;
		esac
	elif [ "$a_type" = symlink ]; then
		problems+=("AGENTS.md is a symlink to $a_content: it holds the instructions itself, or is a symlink to CLAUDE.md")
	elif [ "$a_type" = file ]; then
		instructions=AGENTS.md text=$a_content
		if [ "$c_type" = symlink ] && [ "$c_to_a" = 0 ]; then
			problems+=("CLAUDE.md is a symlink to $c_content: make it the single line @AGENTS.md, or a symlink to AGENTS.md")
		elif [ "$c_type" = file ] && [ "$c_content" != @AGENTS.md ] && [ "$c_content" != $'@AGENTS.md\n' ] &&
			[ "$c_content" != $'@AGENTS.md\r\n' ]; then
			if [ "$c_content" = "$a_content" ]; then
				problems+=("CLAUDE.md copies AGENTS.md: a copy falls short, even an identical one; make CLAUDE.md the single line @AGENTS.md")
			else
				problems+=("CLAUDE.md is neither the single line @AGENTS.md nor a symlink to AGENTS.md: move its instructions into AGENTS.md, then make it the single line @AGENTS.md")
			fi
		fi
	fi
	if [ -n "$instructions" ] && ! has_related_repos "$text"; then
		problems+=("$instructions has no \"Related repos\" section: add one naming the repos this one depends on and the repos that depend on it, with what passes between them, or saying there are none")
	fi
	[ ${#problems[@]} -gt 0 ] || return 0
	printf '%s\n' "${problems[@]}"
	return 1
}

builtin_agents_md() {
	local rev=
	[ $# -le 1 ] || usage_error "agents-md takes at most one commit"
	find_repo
	if [ $# -eq 1 ]; then
		rev=$(git rev-parse -q --verify --end-of-options "$1^{commit}") || die "agents-md: '$1' is not a commit"
	fi
	if agents_md_problems "$rev"; then finish 0; fi
	finish 1
}

# commit-trailers: no commit in base..HEAD carries a Co-Authored-By trailer, matched case-insensitively on any line
# of its message, as GitHub reads one.
builtin_commit_trailers() {
	local re='^[[:space:]]*co-authored-by[[:space:]]*:' list commit subject line base_short message
	parse_base_option commit-trailers "$@"
	find_repo
	resolve_base
	list=$(git log --no-show-signature -i -E --grep="$re" --format='%H %h %s' "$base_sha..HEAD") ||
		die "cannot read the commits in $base_sha..HEAD"
	[ -n "$list" ] || finish 0
	base_short=$(git rev-parse --short "$base_sha")
	echo "Co-Authored-By trailers in $base_short..HEAD:"
	while IFS=' ' read -r commit subject; do
		echo "  $subject"
		message=$(git log -1 --no-show-signature --format=%B "$commit") || die "cannot read the commit $commit"
		while IFS= read -r line; do
			if [[ ${line,,} =~ $re ]]; then echo "      ${line#"${line%%[![:space:]]*}"}"; fi
		done <<<"$message"
	done <<<"$list"
	echo "A commit names no co-author: reword each of these without its trailer (git rebase -i $base_short)," \
		"and push with --force-with-lease where they were pushed."
	finish 1
}

# gitleaks: gitleaks over the files git sees in the working tree (tracked, or untracked but not ignored), not over
# history. `gitleaks dir` reads ignored files too (.devenv/, a local .env), so it scans a hard-linked copy of the
# files git sees (a plain copy where hard links fail), from that copy's root: the paths it reports, the fingerprints
# in .gitleaksignore and the repo's .gitleaks.toml work as from the repo root. Secrets are redacted.
builtin_gitleaks() {
	local copy list report f i rc=0 count
	local -a files=()
	[ $# -eq 0 ] || usage_error "gitleaks takes no argument"
	find_repo
	if ! command -v gitleaks >/dev/null; then
		echo "assay: cannot find gitleaks on the PATH" >&2
		finish 127
	fi
	mkdir -p "$gitdir/assay" || die "cannot create $gitdir/assay"
	tmp_file copy -d "$gitdir/assay/gitleaks.XXXXXX"
	tmp_file list
	tmp_file report
	git ls-files -z --cached --others --exclude-standard --deduplicate >"$list" || die "cannot list the working tree"
	while IFS= read -r -d '' f; do
		# A deleted tracked file is gone, and a directory is a submodule or a nested repo.
		if [ -L "$f" ] || [ -f "$f" ]; then files+=("$root/$f"); fi
	done <"$list"
	[ ${#files[@]} -gt 0 ] || finish 0
	# copy_files <cp option>...: every file at its absolute path under the copy, symlinks as symlinks.
	copy_files() {
		for ((i = 0; i < ${#files[@]}; i += 1000)); do
			cp "$@" -P --parents -t "$copy" -- "${files[@]:i:1000}" || return 1
		done
	}
	if ! copy_files --link 2>/dev/null; then
		{ rm -rf "$copy" && mkdir "$copy"; } || die "cannot recreate $copy"
		copy_files --reflink=auto || die "cannot copy the working tree's files to $copy"
	fi
	(cd "$copy$root" && gitleaks dir --no-banner --no-color --redact --log-level error --exit-code 0 \
		--report-format json --report-path "$report" .) || rc=$?
	if [ "$rc" -ne 0 ]; then
		die "gitleaks failed (exit $rc)"
	fi
	count=$(jq length "$report") || die "cannot read gitleaks's report"
	[ "$count" -gt 0 ] || finish 0
	jq -r 'sort_by(.File, .StartLine, .RuleID)[] | "\(.File):\(.StartLine): \(.RuleID) (fingerprint \(.Fingerprint))"' \
		"$report"
	if [ "$count" -eq 1 ]; then echo -n "gitleaks found 1 secret"; else echo -n "gitleaks found $count secrets"; fi
	echo " in the working tree: remove each one, and rotate it if it ever left this machine; a false positive's" \
		"fingerprint goes in .gitleaksignore."
	finish 1
}

# suppressions: a new suppression on new code names the rule it silences and gives a reason. The markers are known
# per language, which a file's extension gives (a shell script's shebang too, when it has none). A marker with a
# reason field must give the reason there; one without takes a comment on the same line or a comment line just
# above. A suppression the change also removes from the same file (the same marker and rules on a removed line: a
# modified or a moved line) is not new.
#
# Inputs, in this order: the removed lines ("<path>\t<text>", from diff_awk), the new code ("<n>\t<first>\t<last>",
# <n> being the position of the file among those that follow) and the files that hold new code, each as ./<path>.
# Prints each new suppression that falls short as "<path>:<line>: <problem>" with the line under it, then a count;
# exits 1 when there is any.
# shellcheck disable=SC2016 # awk's $0, not the shell's
suppressions_awk='
BEGIN {
  for (i = 3; i < ARGC; i++) position[ARGV[i]] = i - 2
  form["noqa"] = "# noqa: E501  # <why>"
  form["ruff: noqa"] = "# ruff: noqa: E501  # <why>"
  form["flake8: noqa"] = "# flake8: noqa: E501  # <why>"
  form["type: ignore"] = "# type: ignore[attr-defined]  # <why>"
  form["pyright: ignore"] = "# pyright: ignore[reportAttributeAccessIssue]  # <why>"
  form["pragma: no cover"] = "# pragma: no cover  # <why>"
  form["pragma: no branch"] = "# pragma: no branch  # <why>"
  form["shellcheck disable"] = "# shellcheck disable=SC2086 # <why>"
  form["@ts-expect-error"] = "// @ts-expect-error TS2345: <why>"
  form["Stryker disable"] = "// Stryker disable next-line EqualityOperator: <why>"
  form["#[allow]"] = "#[allow(clippy::too_many_lines, reason = \"<why>\")]"
  form["#![allow]"] = "#![allow(dead_code, reason = \"<why>\")]"
  form["#[expect]"] = "#[expect(clippy::too_many_lines, reason = \"<why>\")]"
  form["#![expect]"] = "#![expect(dead_code, reason = \"<why>\")]"
  form["#[mutants::skip]"] = "#[mutants::skip] // <why>"
  form["@nowarn"] = "@nowarn(\"cat=deprecation\") // <why>"
  form["@SuppressWarnings"] = "@SuppressWarnings(Array(\"org.wartremover.warts.Var\")) // <why>"
  form["scalafix:off"] = "// scalafix:off DisableSyntax.var; <why>"
  form["scalafix:ok"] = "// scalafix:ok DisableSyntax.var; <why>"
  split("a b t n v f r", names, " ")
  for (i = 1; i <= 7; i++) escaped[names[i]] = sprintf("%c", i + 6)
  escaped["\""] = "\""; escaped["\\"] = "\\"
  # The JavaScript and TypeScript files ast-grep parsed, and what it found in them:
  # "<path>\t<line>\t<column>\t<kind>\t<label>", kind chain, call, described or comment.
  while ((getline l < parsed_list) > 0) parsed_set[l] = 1
  close(parsed_list)
  while ((getline l < parsed_marks) > 0) {
    split(l, pf, "\t"); k = "./" pf[1]
    if (pf[4] == "comment") { pm_comment[k, pf[2]] = 1; continue }
    if (pf[4] == "described") { pm_described[k, pf[2], pf[3]] = 1; continue }
    j = ++pm_n[k, pf[2]]; pm_kind[k, pf[2], j] = pf[4]; pm_label[k, pf[2], j] = pf[5]; pm_col[k, pf[2], j] = pf[3]
  }
  close(parsed_marks)
  # What a line with a test marker holds, which spares the others a code view.
  test_hint["py"] = "skip|xfail|expectedfailure"
  test_hint["js"] = "only|skip|todo|fixme|fit|fdescribe|x(it|describe|test|context|specify)"
  test_hint["rs"] = "ignore"
  test_hint["scala"] = "only|ignore"
  test_hint["bats"] = "skip"
  opener = "\\/\\*|\"\"\"|\047\047\047|`"
  py_call = "(mark\\.(skipif|skip|xfail)|pytest\\.(skip|xfail)|unittest\\.(skipif|skipunless|skip)|\\.skiptest)[ \t]*\\("
  bad = 0
}

# The language of a file, by its extension; "none" for a file that has none.
function ext_lang(p,   b, e) {
  b = p
  sub(/.*\//, "", b)
  if (!match(b, /.\.[^.]+$/)) return "none"
  e = tolower(substr(b, RSTART + 2))
  if (e ~ /^(js|jsx|mjs|cjs|ts|tsx|mts|cts|vue|svelte)$/) return "js"
  if (e ~ /^(py|pyi)$/) return "py"
  if (e == "rs") return "rs"
  if (e ~ /^(scala|sc|sbt)$/) return "scala"
  if (e ~ /^(sh|bash)$/) return "sh"
  if (e == "bats") return "bats"
  return ""
}
# The language of a shell script by its shebang: "bats" for a bats file, shell with test markers of its own.
function shebang_lang(first) {
  if (first !~ /^#![ \t]*[^ \t]*\/(env[ \t]+(-[^ \t]+[ \t]+)*)?((ba|da|k)?sh|bats)([ \t]|$)/) return ""
  return (first ~ /\/(env[ \t]+(-[^ \t]+[ \t]+)*)?bats([ \t]|$)/) ? "bats" : "sh"
}
function hash_lang(lang) { return lang == "py" || lang == "sh" || lang == "bats" }
# A path as diff_awk gives it, which git quotes C-style when it holds a control character, `"` or `\`.
function unquote(p,   out, i, c) {
  if (p !~ /^".*"$/) return p
  p = substr(p, 2, length(p) - 2)
  out = ""
  for (i = 1; i <= length(p); i++) {
    c = substr(p, i, 1)
    if (c == "\\") {
      c = substr(p, ++i, 1)
      if (c ~ /[0-7]/) {
        c = sprintf("%c", substr(p, i, 1) * 64 + substr(p, i + 1, 1) * 8 + substr(p, i + 2, 1))
        i += 2
      } else if (c in escaped) c = escaped[c]
    }
    out = out c
  }
  return out
}
# The language of a removed line, by the path of its file.
function removed_lang(p,   l, first) {
  l = ext_lang(p)
  if (l != "none") return l
  if (!(p in shebang_of)) {
    first = ""
    if ((getline first < p) > 0) shebang_of[p] = shebang_lang(first); else shebang_of[p] = ""
    close(p)
  }
  return shebang_of[p]
}

function has_text(s) { return s ~ /[^[:space:][:punct:]]/ }
# A comment line with text, in the language.
function comment_line(lang, s) {
  if (hash_lang(lang)) {
    if (s !~ /^[ \t]*#/ || s ~ /^[ \t]*#!/) return 0
    match(s, /#/)
  } else if (!match(s, /^[ \t]*(\/\/|\/\*|\*)/)) return 0
  return has_text(substr(s, RSTART + RLENGTH))
}
# A comment with text in what is left of a line once its markers are cut out.
function trailing_comment(lang, w) {
  if (hash_lang(lang)) { if (!match(w, /#/)) return 0 }
  else if (!match(w, /\/\/|\/\*/)) return 0
  return has_text(substr(w, RSTART + RLENGTH))
}
function squeeze(s) { gsub(/[ \t:]+/, "", s); return s }
# The body of a comment that starts at the end of the match: up to its "*/", or the end.
function body(w, from,   s) {
  s = substr(w, from)
  if (match(s, /\*\//)) s = substr(s, 1, RSTART - 1)
  return s
}

# add(M, label, key, named, reason, field): one marker found by scan. reason: given in its field, or (without a field)
# in a comment on the same line, which scan settles once every marker of the line is cut out.
function add(M, label, key, named, reason, field,   j) {
  j = ++M["n"]
  M[j, "label"] = label; M[j, "key"] = label ":" key; M[j, "named"] = named
  M[j, "reason"] = reason; M[j, "field"] = field; M[j, "banned"] = ""; M[j, "form"] = ""
}
# cut(w): w with the last match blanked out, so that it is not found again and is no comment of its own.
function cut(w, len) { return substr(w, 1, RSTART - 1) " " substr(w, RSTART + (len ? len : RLENGTH)) }

# qlty-ignore, in the comment syntax of the language: qlty-ignore: <tool:rule>..., or qlty-ignore(<tool:rule>...):
# <why>. Specs that all start with "-" end a region and are no suppression.
function scan_qlty(M, w, delim,   s, specs, why, at, len, named) {
  while (match(w, "(" delim ")[ \t]*qlty-ignore")) {
    at = RSTART; len = RLENGTH
    s = body(w, at + len)
    why = ""
    if (match(s, /^[ \t]*\([^)]*\)/)) {
      specs = substr(s, RSTART, RLENGTH); why = substr(s, RSTART + RLENGTH)
      gsub(/[()]/, "", specs)
      if (!sub(/^[ \t]*:/, "", why)) why = ""
    } else {
      specs = s; sub(/^[ \t]*:/, "", specs)
    }
    RSTART = at
    w = cut(w, len + length(s))
    if (specs ~ /^[ \t,]*(-[^ \t,]+[ \t,]*)+$/) continue
    named = (specs ~ /(^|[ \t,])[+>]?[a-z0-9_.-]+[:\/][^ \t,]/)
    add(M, "qlty-ignore", squeeze(specs), named, has_text(why), 1)
  }
  return w
}

# code_view(lang, s, keep, st): s with the contents of its string literals turned to "x" (blanks kept) and, unless keep,
# its comments to blanks; as long as s, so that a match in it is a match in s. Test markers are code: they are looked
# for in it, never in a string or a comment. st: what the lines before left open, which s starts in; what s leaves
# open is in cv_end. That is a block comment ("*/", followed in JavaScript by the templates around it), a
# triple-quoted string, or in JavaScript a stack of templates: "`" for the text of a template, "$" for a ${ in it and
# "{" for a brace in that. Other strings end with their line. It is a lexer, not a parser: code written to look like
# an open comment or template to it hides what follows, in plain sight of a reviewer.
function code_view(lang, s, keep, st,   out, n, i, c, q, p, e, t, stk, top) {
  out = ""; n = length(s); q = ""; stk = ""
  if (substr(st, 1, 2) == "*/") { q = "*/"; stk = substr(st, 3) }
  else if (st == "\"\"\"" || st == "\047\047\047") q = st
  else stk = st
  for (i = 1; i <= n; i++) {
    c = substr(s, i, 1)
    if (q == "*/") {
      p = index(substr(s, i), "*/")
      e = p ? i + p : n
      t = substr(s, i, e - i + 1)
      if (!keep) gsub(/./, " ", t)
      out = out t; i = e
      if (p) q = ""
      continue
    }
    if (q != "") {
      if (substr(s, i, length(q)) == q) { out = out q; i += length(q) - 1; q = ""; continue }
      if (c == "\\" && i < n && !(q == "\047" && (lang == "sh" || lang == "bats"))) { c = "xx"; i++ }
      else if (c !~ /[ \t]/) c = "x"
      out = out c
      continue
    }
    top = substr(stk, length(stk), 1)
    if (top == "`") {
      # The text of a template: it ends at a backtick, and holds code in ${ }.
      if (c == "`") { stk = substr(stk, 1, length(stk) - 1); out = out c }
      else if (c == "$" && substr(s, i + 1, 1) == "{") { stk = stk "$"; out = out "${"; i++ }
      else if (c == "\\" && i < n) { out = out "xx"; i++ }
      else out = out (c ~ /[ \t]/ ? c : "x")
      continue
    }
    if (lang == "js" && c == "`") { stk = stk "`"; out = out c; continue }
    if (stk != "" && c == "{") { stk = stk "{"; out = out c; continue }
    # A brace that closes a ${ goes back to the text of its template.
    if (stk != "" && c == "}") { stk = substr(stk, 1, length(stk) - 1); out = out c; continue }
    if ((lang == "py" || lang == "scala") && (substr(s, i, 3) == "\"\"\"" || (lang == "py" && substr(s, i, 3) == "\047\047\047"))) {
      q = substr(s, i, 3); out = out q; i += 2
      continue
    }
    if (c == "\"" || (c == "\047" && lang != "rs" && lang != "scala")) { q = c; out = out c; continue }
    # A character literal in Rust and Scala, where a lone quote is a lifetime or a symbol.
    if (c == "\047" && match(substr(s, i), /^\047(\\.|[^\\\047])\047/)) {
      out = out "\047" substr("xx", 1, RLENGTH - 2) "\047"; i += RLENGTH - 1
      continue
    }
    if (!hash_lang(lang) && c == "/" && substr(s, i + 1, 1) == "*") {
      out = out (keep ? "/*" : "  "); i++; q = "*/"
      continue
    }
    # A JavaScript regex literal, blanked as a string, so that a "/*" or a backtick in it opens nothing.
    if (lang == "js" && c == "/" && substr(s, i + 1, 1) != "/" && regex_start(out) && (e = regex_end(s, i))) {
      t = substr(s, i + 1, e - i - 1)
      gsub(/[^ \t]/, "x", t)
      out = out "/" t "/"; i = e
      continue
    }
    e = 0
    if (hash_lang(lang)) {
      if (c == "#" && (lang == "py" || i == 1 || substr(s, i - 1, 1) ~ /[ \t;&|(]/)) e = n
    } else if (c == "/" && substr(s, i + 1, 1) == "/") e = n
    if (!e) { out = out c; continue }
    t = substr(s, i, e - i + 1)
    if (!keep) gsub(/./, " ", t)
    out = out t; i = e
  }
  cv_end = (q == "*/") ? q stk : (length(q) == 3) ? q : stk
  return out
}
# regex_start(out): a "/" after out, the code view so far, starts an operand, and so a regex literal rather than a
# division: at the start of the line; after an opening bracket, a comma, an assignment, a colon, a logical operator,
# "?", "!", "=>", a brace or ";"; after a keyword such as return; or after the condition of if, while or for.
function regex_start(out,   d, i, ch) {
  sub(/[ \t]+$/, "", out)
  if (out == "" || out ~ /[(,=:[!&|?{};]$/ || out ~ /=>$/) return 1
  if (out ~ /(^|[^a-z0-9_$])(return|typeof|instanceof|case|default|do|else|in|of|new|delete|void|throw|yield|await)$/) return 1
  if (out !~ /\)$/) return 0
  d = 0
  for (i = length(out); i > 0; i--) {
    ch = substr(out, i, 1)
    if (ch == ")") d++
    else if (ch == "(" && --d == 0) return substr(out, 1, i - 1) ~ /(^|[^a-z0-9_$])(if|while|for|with)[ \t]*$/
  }
  return 0
}
# regex_end(s, i): where the regex literal that starts at position i of s ends, at its closing "/" outside a
# character class; 0 when the line has none, and so the "/" is no regex literal.
function regex_end(s, i,   j, ch, class) {
  class = 0
  for (j = i + 1; j <= length(s); j++) {
    ch = substr(s, j, 1)
    if (ch == "\\") j++
    else if (ch == "[") class = 1
    else if (ch == "]") class = 0
    else if (ch == "/" && !class) return j
  }
  return 0
}
# depth(c): how many more brackets c opens than it closes.
function depth(c,   o) {
  o = gsub(/[([{]/, "&", c)
  return o - gsub(/[])}]/, "&", c)
}
# call_args(c, from): what the brackets that open at position from of c hold, up to the one that closes them (or the
# end of c).
function call_args(c, from,   d, i, ch) {
  d = 0
  for (i = from; i <= length(c); i++) {
    ch = substr(c, i, 1)
    if (ch ~ /[([{]/) d++
    else if (ch ~ /[])}]/ && --d == 0) return substr(c, from + 1, i - from - 1)
  }
  return substr(c, from + 1)
}
# given(v): an argument that gives a reason: it has text, and is not None.
function given(v) {
  v = trim(v)
  # A string prefix (f"", r"") is no text.
  if (match(v, /^[rbuf]+["\047]/)) v = substr(v, RLENGTH)
  return has_text(v) && v != "none"
}
# arg_given(a, pos, kw): whether the arguments a (a code view) give a reason as their positional argument number pos
# (none when 0) or as the keyword argument kw.
function arg_given(a, pos, kw,   d, i, ch, cur, k, name) {
  k = 0; d = 0; cur = ""; a = a ","
  for (i = 1; i <= length(a); i++) {
    ch = substr(a, i, 1)
    if (ch ~ /[([{]/) d++
    else if (ch ~ /[])}]/) d--
    if (ch != "," || d != 0) { cur = cur ch; continue }
    if (cur ~ /^[ \t]*[a-z_][a-z0-9_]*[ \t]*=([^=]|$)/) {
      name = cur; sub(/^[ \t]*/, "", name); sub(/[ \t]*=.*/, "", name)
      if (name == kw) { sub(/^[^=]*=/, "", cur); return given(cur) }
    } else if (++k == pos) return given(cur)
    cur = ""
  }
  return 0
}
# js_string(v): an argument that is a string literal.
function js_string(v) { return trim(v) ~ /^["\047`]/ }
# test_marker(M, label, reason, field, form, banned): one test marker, into M (see add). Test markers name no rule.
function test_marker(M, label, reason, field, form, banned,   j) {
  add(M, label, "", 1, reason, field)
  j = M["n"]; M[j, "form"] = form; M[j, "banned"] = banned
}
function spaces(n) { return sprintf("%" n "s", "") }
function focus_ban(label) {
  return label " is not allowed: it runs this test or suite alone and silently drops the rest; remove it"
}

# js_chain(M, label, nf, described): a chain of it, test, describe, suite, context or specify, such as it.skip,
# describe.only.each or test.describe.skip: a focus marker with .only anywhere in it, a skip with .skip, .skipIf, .todo
# or .fixme, and no marker otherwise. nf: a comment gives a reason; described: the description of a Playwright skip
# does.
function js_chain(M, label, nf, described,   segs, nseg, i, focus, skip, form) {
  nseg = split(tolower(label), segs, ".")
  focus = 0; skip = ""
  for (i = 2; i <= nseg; i++) {
    if (segs[i] == "only") focus = 1
    else if (segs[i] ~ /^(skip|skipif|todo|fixme)$/ && skip == "") skip = segs[i]
  }
  if (focus) { test_marker(M, label, 0, 1, "", focus_ban(label)); return }
  if (skip == "") return
  form = label "(\"…\", …) // <why>"
  if (skip == "skipif") form = label "(process.platform === \"win32\")(\"…\", …) // <why>"
  if (skip == "todo") form = label "(\"…\") // <why>"
  test_marker(M, label, nf || described, 0, form)
}
# js_call(M, label, nf): a call of fit or fdescribe, focus markers, or of xit, xdescribe, xtest, xcontext or xspecify.
function js_call(M, label, nf) {
  if (tolower(label) ~ /^f/) test_marker(M, label, 0, 1, "", focus_ban(label))
  else test_marker(M, label, nf, 0, label "(\"…\", …) // <why>")
}

# scan_tests(lang, c, s, M, nf): the test markers in c, the code view of s, into M (see add): skips, which give a
# reason, and focus markers, which never pass. nf: a comment on the line gives a reason, for a skip without a field.
# Each marker found is blanked out of c, so that it is not found again.
function scan_tests(lang, c, s, M, nf,   at, len, t, label, kind, a, i, l, why, segs, form) {
  # A blank in front, so that the left edge of a marker is always a character.
  c = " " c; s = " " s
  if (lang == "py") {
    while (match(c, /[^a-z0-9_.](pytest\.)?mark\.(skipif|skip|xfail)|[^a-z0-9_.]pytest\.(skip|xfail)|[^a-z0-9_.]unittest\.(skipif|skipunless|skip|expectedfailure)|[]a-z0-9_)]\.skiptest/)) {
      at = RSTART + 1; len = RLENGTH - 1
      t = substr(c, at, len)
      c = substr(c, 1, at - 1) spaces(len) substr(c, at + len)
      if (substr(c, at + len, 1) ~ /[a-z0-9_.]/) continue
      if (t ~ /skiptest$/) { at += 1; len = 8; t = "skiptest" }
      label = substr(s, at, len)
      if (substr(c, at - 1, 1) == "@") label = "@" label
      kind = t; sub(/^pytest\./, "", kind)
      a = ""
      if (match(substr(c, at + len), /^[ \t]*\(/)) a = call_args(c, at + len + RLENGTH - 1)
      if (kind == "mark.skip") test_marker(M, label, arg_given(a, 1, "reason"), 1, "@pytest.mark.skip(reason=\"<why>\")")
      else if (kind == "mark.skipif") test_marker(M, label, arg_given(a, 0, "reason"), 1, "@pytest.mark.skipif(sys.platform == \"win32\", reason=\"<why>\")")
      else if (kind == "mark.xfail") test_marker(M, label, arg_given(a, 0, "reason"), 1, "@pytest.mark.xfail(reason=\"<why>\")")
      else if (kind == "skip" || kind == "xfail") test_marker(M, label, arg_given(a, 1, "reason"), 1, "pytest." kind "(\"<why>\")")
      else if (kind == "unittest.skip") test_marker(M, label, arg_given(a, 1, "reason"), 1, "@unittest.skip(\"<why>\")")
      else if (kind == "unittest.skipif" || kind == "unittest.skipunless") test_marker(M, label, arg_given(a, 2, "reason"), 1, "@" substr(s, at, len) "(sys.platform == \"win32\", \"<why>\")")
      else if (kind == "unittest.expectedfailure") test_marker(M, label, nf, 0, "@unittest.expectedFailure  # <why>")
      else test_marker(M, label, arg_given(a, 1, "reason"), 1, "self.skipTest(\"<why>\")")
    }
  } else if (lang == "js" && use_parsed) {
    # A file ast-grep parsed: its markers on these lines, as ast-grep found them, and a reason in a comment that
    # ast-grep found on the line.
    for (l = cur_from; l <= cur_to; l++) {
      why = scan_same && ((cur_file, l) in pm_comment)
      for (i = 1; i <= pm_n[cur_file, l]; i++) {
        kind = pm_kind[cur_file, l, i]; label = pm_label[cur_file, l, i]
        if (kind == "chain") js_chain(M, label, why, ((cur_file, l, pm_col[cur_file, l, i]) in pm_described))
        else if (kind == "call") js_call(M, label, why)
      }
    }
  } else if (lang == "js") {
    # A file of a kind ast-grep does not parse (vue, svelte), or a removed line: the code view.
    # A chain such as it.skip, describe.only.each or test.describe.skip.
    while (match(c, /[^a-z0-9_$.](it|test|describe|suite|context|specify)([ \t]*\.[ \t]*[a-z_$][a-z0-9_$]*)+/)) {
      at = RSTART + 1; len = RLENGTH - 1
      c = substr(c, 1, at - 1) spaces(len) substr(c, at + len)
      label = substr(s, at, len); gsub(/[ \t]/, "", label)
      why = 0
      # test.skip(condition, "<why>") in Playwright: a description after a first argument that is no test name.
      if (match(substr(c, at + len), /^[ \t]*\(/)) {
        a = call_args(c, at + len + RLENGTH - 1)
        if (split(a, segs, ",") >= 2 && !js_string(segs[1]) && js_string(segs[2]) && given(segs[2])) why = 1
      }
      js_chain(M, label, nf, why)
    }
    while (match(c, /[^a-z0-9_$.](fit|fdescribe|xit|xdescribe|xtest|xcontext|xspecify)[ \t]*\(/)) {
      at = RSTART + 1; t = substr(c, at, RLENGTH - 1); sub(/[ \t]*\($/, "", t); len = length(t)
      c = substr(c, 1, at - 1) spaces(len) substr(c, at + len)
      js_call(M, substr(s, at, len), nf)
    }
  } else if (lang == "rs") {
    while (match(c, /#\[[ \t]*ignore[ \t]*(=[ \t]*"[^"]*")?[ \t]*\]/)) {
      t = substr(c, RSTART, RLENGTH); why = ""
      c = substr(c, 1, RSTART - 1) spaces(RLENGTH) substr(c, RSTART + RLENGTH)
      if (match(t, /"[^"]*"/)) why = substr(t, RSTART + 1, RLENGTH - 2)
      test_marker(M, "#[ignore]", has_text(why), 1, "#[ignore = \"<why>\"]")
    }
    # A conditional one: #[cfg_attr(<condition>, ignore = "<why>")].
    while (match(c, /#\[[ \t]*cfg_attr[ \t]*\(([^()]|\([^()]*\))*\)[ \t]*\]/)) {
      t = substr(c, RSTART, RLENGTH)
      c = substr(c, 1, RSTART - 1) spaces(RLENGTH) substr(c, RSTART + RLENGTH)
      if (!match(t, /[(,][ \t]*ignore[ \t]*(=[ \t]*"[^"]*")?[ \t]*[,)]/)) continue
      t = substr(t, RSTART, RLENGTH); why = ""
      if (match(t, /"[^"]*"/)) why = substr(t, RSTART + 1, RLENGTH - 2)
      test_marker(M, "#[cfg_attr(…, ignore)]", has_text(why), 1, "#[cfg_attr(miri, ignore = \"<why>\")]")
    }
  } else if (lang == "scala") {
    # "<name>".only and "<name>".ignore in munit, options of a string literal, after other options too
    # ("<name>".tag(Slow).only), or of new TestOptions("<name>").
    while (match(c, /("[ \t]*(\.[ \t]*[a-z_][a-z0-9_]*[ \t]*\(([^()]|\([^()]*\))*\)[ \t]*)*|testoptions[ \t]*\([^()]*\)[ \t]*)\.[ \t]*(only|ignore)/)) {
      at = RSTART; len = RLENGTH; t = substr(c, at, len)
      c = substr(c, 1, at) spaces(len - 1) substr(c, at + len)
      if (substr(c, at + len, 1) ~ /[a-z0-9_]/) continue
      if (t ~ /only$/) test_marker(M, ".only", 0, 1, "", focus_ban("test(\"…\".only)"))
      else test_marker(M, ".ignore", nf, 0, "test(\"…\".ignore) // <why>")
    }
    # In ScalaTest, ignore("<name>") { … }, ignore should …, "<name>" ignore { … }, and the @Ignore annotation.
    while (match(c, /[^a-z0-9_.]@?ignore([ \t]*\(|[ \t]+(should|must|can|in)([^a-z0-9_]|$)|[^a-z0-9_]|$)/)) {
      at = RSTART + 1; t = substr(c, at)
      match(t, /^@?ignore/); len = RLENGTH
      c = substr(c, 1, at - 1) spaces(len) substr(c, at + len)
      if (t ~ /^@/) test_marker(M, "@Ignore", nf, 0, "@Ignore // <why>")
      else if (t ~ /^ignore([ \t]*[({]|[ \t]+(should|must|can|in)([^a-z0-9_]|$))/) test_marker(M, "ignore", nf, 0, "ignore(\"…\") { … } // <why>")
    }
  } else if (lang == "bats") {
    # skip where a command starts, with its argument: the reason bats prints.
    while (match(c, /(^[ \t]*|[;&|({][ \t]*|[ \t](then|do|else)[ \t]+)skip([ \t;&|]|$)/)) {
      t = substr(c, RSTART, RLENGTH); at = RSTART + index(t, "skip") - 1
      why = substr(c, at + 4)
      if (match(why, /[;&|)]/)) why = substr(why, 1, RSTART - 1)
      c = substr(c, 1, at - 1) "    " substr(c, at + 4)
      test_marker(M, "skip", has_text(why), 1, "skip \"<why>\"")
    }
  }
}

# scan(lang, s, M, cv, tv): the suppressions in s, into M (see add), test markers included. Returns how many. cv and
# tv: the code views of s, without and with its comments (see code_view), when s joins several lines; computed otherwise.
function scan(lang, s, M, cv, tv,   w, t, at, len, rules, why, label, j, k, same, c) {
  M["n"] = 0
  w = tolower(s)
  if (lang == "py") {
    while (match(w, /#[ \t]*((ruff|flake8)[ \t]*:[ \t]*)?noqa([ \t]*:[ \t]*[a-z]+[0-9]+([ \t]*,?[ \t]*[a-z]+[0-9]+)*)?/)) {
      t = substr(w, RSTART, RLENGTH); w = cut(w)
      label = (t ~ /ruff[ \t]*:/) ? "ruff: noqa" : (t ~ /flake8[ \t]*:/) ? "flake8: noqa" : "noqa"
      rules = t; sub(/.*noqa/, "", rules)
      add(M, label, squeeze(rules), squeeze(rules) != "", 0, 0)
    }
    while (match(w, /#[ \t]*(type|pyright):[ \t]*ignore(\[[^]]*\])?/)) {
      t = substr(w, RSTART, RLENGTH); w = cut(w)
      label = (t ~ /pyright/) ? "pyright: ignore" : "type: ignore"
      rules = t; sub(/^[^[]*/, "", rules); gsub(/[][]/, "", rules)
      add(M, label, squeeze(rules), has_text(rules), 0, 0)
    }
    while (match(w, /#[ \t]*pragma:[ \t]*no[ \t]+(cover|branch)/)) {
      t = substr(w, RSTART, RLENGTH); w = cut(w)
      label = (t ~ /cover/) ? "pragma: no cover" : "pragma: no branch"
      add(M, label, "", 1, 0, 0)
    }
    w = scan_qlty(M, w, "#")
  } else if (lang == "sh" || lang == "bats") {
    while (match(w, /#[ \t]*shellcheck[ \t]+([a-z]+=[^ \t]*[ \t]+)*disable=[^ \t]*/)) {
      t = substr(w, RSTART, RLENGTH); w = cut(w)
      rules = t; sub(/.*disable=/, "", rules)
      add(M, "shellcheck disable", rules, has_text(rules) && ("," rules ",") !~ /,all,/, 0, 0)
    }
  } else if (lang == "js") {
    while (match(w, /(\/\/|\/\*)[ \t]*(eslint|oxlint)-disable(-next-line|-line)?/)) {
      at = RSTART; len = RLENGTH
      t = substr(w, at, len); label = t; sub(/^[^a-z]*/, "", label)
      c = substr(w, at + len, 1)
      if (c != "" && c != " " && c != "\t" && c != "*") { w = cut(w); continue }
      rules = body(w, at + len); RSTART = at; w = cut(w, len + length(rules))
      why = ""
      if (match(rules, /--+/)) { why = substr(rules, RSTART + RLENGTH); rules = substr(rules, 1, RSTART - 1) }
      add(M, label, squeeze(rules), rules ~ /[a-z0-9@]/, has_text(why), 1)
    }
    while (match(w, /(\/\/|\/\*)[ \t]*@ts-(ignore|nocheck|expect-error)/)) {
      at = RSTART; len = RLENGTH
      t = substr(w, at, len); label = t; sub(/^[^@]*/, "", label)
      why = body(w, at + len); RSTART = at; w = cut(w, len + length(why))
      if (label == "@ts-expect-error") {
        rules = ""
        while (match(why, /ts[0-9]+/)) { rules = rules "," substr(why, RSTART, RLENGTH); why = cut(why) }
        add(M, label, rules, rules != "", has_text(why), 1)
        continue
      }
      add(M, label, "", 0, 0, 1)
      j = M["n"]
      if (label == "@ts-ignore")
        M[j, "banned"] = "@ts-ignore is not allowed; use @ts-expect-error, which fails once the error is gone, like: " form["@ts-expect-error"]
      else
        M[j, "banned"] = "@ts-nocheck silences the whole file; fix its errors, or silence each one like: " form["@ts-expect-error"]
    }
    while (match(w, /(\/\/|\/\*)[ \t]*stryker[ \t]+disable/)) {
      at = RSTART; len = RLENGTH
      rules = body(w, at + len); RSTART = at; w = cut(w, len + length(rules))
      why = ""
      if (match(rules, /:/)) { why = substr(rules, RSTART + 1); rules = substr(rules, 1, RSTART - 1) }
      sub(/^[ \t]*(next-line|line)([ \t]|$)/, "", rules)
      add(M, "Stryker disable", squeeze(rules), has_text(rules) && (" " rules " ") !~ /[ \t,]all[ \t,]/, has_text(why), 1)
    }
    w = scan_qlty(M, w, "\\/\\/|\\/\\*")
  } else if (lang == "rs") {
    while (match(w, /#!?\[[ \t]*(allow|expect)[ \t]*\(/)) {
      at = RSTART; len = RLENGTH
      t = substr(w, at, len); label = (t ~ /!/ ? "#![" : "#[") (t ~ /allow/ ? "allow" : "expect") "]"
      rules = substr(w, at + len)
      if (match(rules, /\)[ \t]*\]/)) rules = substr(rules, 1, RSTART - 1)
      RSTART = at; w = cut(w, len + length(rules))
      why = ""
      if (match(rules, /reason[ \t]*=[ \t]*"[^"]*"/)) {
        why = substr(rules, RSTART, RLENGTH); sub(/^[^"]*"/, "", why)
        rules = cut(rules)
      }
      add(M, label, squeeze(rules), rules ~ /[a-z_]/, has_text(why), 1)
    }
    while (match(w, /#\[[ \t]*mutants::skip[ \t]*\]/)) {
      w = cut(w)
      add(M, "#[mutants::skip]", "", 1, 0, 0)
    }
    w = scan_qlty(M, w, "\\/\\/|\\/\\*")
  } else if (lang == "scala") {
    while (match(w, /@nowarn([ \t]*\([^)]*\))?/)) {
      t = substr(w, RSTART, RLENGTH); w = cut(w)
      rules = t; sub(/^@nowarn/, "", rules)
      add(M, "@nowarn", squeeze(rules), rules ~ /"[^"]*[^"[:space:]][^"]*"/, 0, 0)
    }
    while (match(w, /@suppresswarnings[ \t]*(\(([^()]|\([^()]*\))*\))?/)) {
      t = substr(w, RSTART, RLENGTH); w = cut(w)
      rules = t; sub(/^@suppresswarnings/, "", rules)
      add(M, "@SuppressWarnings", squeeze(rules), rules ~ /"[^"]*[^"[:space:]][^"]*"/, 0, 0)
    }
    while (match(w, /\/\/[ \t]*scalafix:(off|ok)/)) {
      at = RSTART; len = RLENGTH
      t = substr(w, at, len); label = t; sub(/^[^s]*/, "", label)
      rules = substr(w, at + len); RSTART = at; w = cut(w, len + length(rules))
      why = ""
      if (match(rules, /;/)) { why = substr(rules, RSTART + 1); rules = substr(rules, 1, RSTART - 1) }
      add(M, label, squeeze(rules), has_text(rules), has_text(why), 1)
    }
    w = scan_qlty(M, w, "\\/\\/|\\/\\*")
  }
  # A marker without a reason field takes its reason from a comment left on the line.
  same = trailing_comment(lang, w)
  for (k = 1; k <= M["n"]; k++) if (!M[k, "field"]) M[k, "reason"] = same
  if ((use_parsed && lang == "js") || tolower(s) ~ test_hint[lang]) {
    if (cv == "") { cv = code_view(lang, tolower(s), 0); tv = code_view(lang, tolower(s), 1) }
    scan_same = same
    scan_tests(lang, cv, s, M, same && trailing_comment(lang, tv))
  }
  return M["n"]
}

function isnew(n, ln) {
  while (ptr <= count[n] && last[n, ptr] + 0 < ln) ptr++
  return ptr <= count[n] && first[n, ptr] + 0 <= ln
}
function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }

FILENAME == ARGV[1] {
  use_parsed = 0
  t = index($0, "\t")
  path = unquote(substr($0, 1, t - 1))
  lang = removed_lang(path)
  if (lang != "") for (k = scan(lang, substr($0, t + 1), R); k > 0; k--) base[path, R[k, "key"]]++
  next
}
FILENAME == ARGV[2] {
  split($0, r, "\t")
  n = r[1]; count[n]++; first[n, count[n]] = r[2]; last[n, count[n]] = r[3]
  next
}
FNR == 1 {
  n = position[FILENAME]; name = substr(FILENAME, 3); ptr = 1; prev = ""; state = ""
  lang = ext_lang(name)
  # JavaScript and TypeScript that ast-grep parses: its test markers come from ast-grep.
  parsed = (FILENAME in parsed_set)
  if (lang == "none") lang = shebang_lang($0)
  # A Python file is also held whole, so that the call of a skip is read over the lines that follow.
  split("", buf)
  if (lang == "py") { nb = 0; while ((getline l < FILENAME) > 0) buf[++nb] = l; close(FILENAME) }
}
lang == "" { next }
{
  line = $0; at = FNR; text = $0; fresh = isnew(n, FNR); w = tolower($0); cv = ""; tv = ""
  # The code view of a line starts in what the lines before left open: a block comment, a multi-line string.
  if (state != "" || w ~ opener) { tv = code_view(lang, w, 1, state); cv = code_view(lang, w, 0, state); state = cv_end }
  # An attribute or a block comment over several lines is read whole; it is new when any of its lines is.
  if ((lang == "rs" && w ~ /#!?\[[ \t]*(allow|expect)[ \t]*\(/ && w !~ /\)[ \t]*\]/) ||
      (lang == "js" && w ~ /\/\*[ \t]*(eslint|oxlint)-disable/ && w !~ /\/\*[ \t]*(eslint|oxlint)-disable.*\*\//)) {
    if (cv == "") { tv = code_view(lang, w, 1, ""); cv = code_view(lang, w, 0, "") }
    nxt = $0
    for (j = 0; j < 50 && (getline nxt) > 0; j++) {
      text = text " " nxt
      tv = tv " " code_view(lang, tolower(nxt), 1, state)
      cv = cv " " code_view(lang, tolower(nxt), 0, state); state = cv_end
      if (isnew(n, FNR)) fresh = 1
      if ((lang == "rs" && nxt ~ /\)[ \t]*\]/) || (lang == "js" && nxt ~ /\*\//)) break
    }
    $0 = nxt
  } else if (fresh && lang == "py" && w ~ py_call) {
    # The call of a Python skip over several lines: its arguments are read from the lines that follow, one at a time
    # for every other marker; the skip is new when its own line is.
    if (cv == "") { tv = code_view(lang, w, 1, ""); cv = code_view(lang, w, 0, "") }
    st = state
    for (j = FNR + 1; (d = depth(cv)) > 0 && j in buf && j <= FNR + 50; j++) {
      cv = cv " " code_view(lang, tolower(buf[j]), 0, st); st = cv_end
    }
  }
  above = prev
  prev = $0
  use_parsed = parsed; cur_file = FILENAME; cur_from = at; cur_to = FNR
  if (!fresh || scan(lang, text, M, cv, tv) == 0) next
  use_parsed = 0
  checked_above = 0
  for (k = 1; k <= M["n"]; k++) {
    reason = M[k, "reason"]
    if (!reason && !M[k, "field"]) {
      if (!checked_above) { above_ok = comment_line(lang, above) && scan(lang, above, A) == 0; checked_above = 1 }
      reason = above_ok
    }
    if (M[k, "banned"] == "" && M[k, "named"] && reason) continue
    if (base[name, M[k, "key"]] > 0) { base[name, M[k, "key"]]--; continue }
    label = M[k, "label"]
    f = (M[k, "form"] != "") ? M[k, "form"] : form_of(label)
    if (M[k, "banned"] != "") msg = M[k, "banned"]
    else if (!M[k, "named"] && !reason) msg = label " names no rule and gives no reason; write it like: " f (M[k, "field"] ? "" : " (or with the reason in a comment on the line above)")
    else if (!M[k, "named"]) msg = label " names no rule; name the one it silences, like: " f
    else msg = label " gives no reason; give one, like: " f (M[k, "field"] ? "" : " (or in a comment on the line above)")
    printf "%s:%d: %s\n    %s\n", name, at, msg, trim(line)
    bad++
  }
}
function form_of(label) {
  if (label in form) return form[label]
  if (label == "qlty-ignore") return (lang == "py" ? "# " : "// ") "qlty-ignore(eslint:camelcase): <why>"
  return "// " label " no-console -- <why>"
}
END {
  if (bad == 0) exit 0
  printf "%d new suppression%s short: each one names the rule it silences and gives a reason.\n", bad, (bad == 1 ? " falls" : "s fall")
  exit 1
}
'

# The test markers of JavaScript and TypeScript, as ast-grep rules for each language it parses them as (LANG): a chain
# of it, test, describe, suite, context or specify (the awk script tells skips and focus markers apart by its names),
# a skip whose description gives its reason (Playwright's test.skip(<condition>, "<why>")), and the comments, which
# give a skip its reason.
IFS= read -r -d '' test_marker_rules <<'YAML' || true
id: chain
language: LANG
rule:
  kind: member_expression
  regex: '^(it|test|describe|suite|context|specify)(\s*\.\s*[A-Za-z_$][\w$]*)+$'
  not:
    inside:
      kind: member_expression
      field: object
---
id: described
language: LANG
rule:
  kind: member_expression
  regex: '\.\s*(skip|fixme)$'
  inside:
    kind: call_expression
    field: function
    has:
      field: arguments
      all:
        - has:
            nthChild: 1
            not:
              any:
                - kind: string
                - kind: template_string
        - has:
            nthChild: 2
            any:
              - kind: string
              - kind: template_string
            regex: '[^\s"''`]'
---
id: comment
language: LANG
rule:
  kind: comment
YAML
# A call of one of Jasmine's and Jest's global functions (NAME), alone or through .each or .failing; any other use of
# the name (fit.width) is not one. A function or variable of the file's own with that name is no exception: each call
# of it is a marker.
IFS= read -r -d '' test_call_rule <<'YAML' || true
id: call
language: LANG
rule:
  kind: identifier
  regex: '^NAME$'
  any:
    - inside:
        kind: call_expression
        field: function
    - inside:
        kind: member_expression
        field: object
        has:
          field: property
          regex: '^(each|failing)$'
YAML

builtin_suppressions() {
	local diff removed ranges records path first last marks found parsed_list lang name rules="" n=0 rc=0
	local -a files=() parsed=()
	local -A position=()
	parse_base_option suppressions "$@"
	find_repo
	resolve_base
	tmp_file diff
	tmp_file removed
	tmp_file ranges
	tmp_file records
	change_diff "$base_sha" >"$diff"
	new_code "$diff" "$removed" >"$records" || die "cannot read the change's new code"
	while IFS= read -r -d '' path && IFS= read -r -d '' first && IFS= read -r -d '' last; do
		if [ -z "${position[$path]+set}" ]; then
			if [ -L "$path" ] || [ ! -f "$path" ]; then continue; fi
			n=$((n + 1))
			position[$path]=$n
			files+=("./$path")
		fi
		printf '%s\t%s\t%s\n' "${position[$path]}" "$first" "$last"
	done <"$records" >"$ranges"
	[ "$n" -gt 0 ] || finish 0
	# The test markers of JavaScript and TypeScript come from ast-grep's parser, which tells code from strings,
	# comments, regex literals, templates and JSX. It runs from / with absolute paths, so that no sgconfig.yml of the
	# repo applies.
	tmp_file marks
	tmp_file parsed_list
	for path in "${files[@]}"; do
		case ${path##*/} in
		?*.js | ?*.jsx | ?*.mjs | ?*.cjs | ?*.ts | ?*.tsx | ?*.mts | ?*.cts) ;;
		*) continue ;;
		esac
		# ast-grep skips a file that is not UTF-8 without a word and stops on a name that is not, and a tab, a newline
		# or a backslash in a name would not come back through the TSV below: those files keep the lexer.
		case $path in *[$'\t\n\r\\']*) continue ;; esac
		if printf '%s\n' "$path" | LC_ALL=C.UTF-8 grep -qaxv '.*' || LC_ALL=C.UTF-8 grep -qaxv '.*' -- "$path"; then
			continue
		fi
		parsed+=("$PWD/${path#./}")
		printf '%s\n' "$path" >>"$parsed_list"
	done
	if [ ${#parsed[@]} -gt 0 ]; then
		if ! command -v ast-grep >/dev/null; then
			echo "assay: cannot find ast-grep on the PATH, which reads the test markers of JavaScript and TypeScript" >&2
			finish 127
		fi
		for lang in JavaScript TypeScript Tsx; do
			rules+="${rules:+$'\n---\n'}${test_marker_rules//LANG/$lang}"
			for name in fit fdescribe xit xdescribe xtest xcontext xspecify; do
				rules+=$'\n---\n'"${test_call_rule//LANG/$lang}"
				rules=${rules//NAME/$name}
			done
		done
		tmp_file found
		(cd / && ast-grep scan --inline-rules "$rules" --json=stream "${parsed[@]}") >"$found" ||
			die "ast-grep cannot read the JavaScript and TypeScript files that hold new code"
		jq -r --arg root "$PWD/" '[(.file | ltrimstr($root)), .range.start.line + 1, .range.start.column, .ruleId,
			(if .ruleId == "comment" then "" else .text | gsub("\\s"; "") end)] | @tsv' \
			"$found" >"$marks" || die "cannot read ast-grep's test markers"
	fi
	LC_ALL=C awk -v parsed_marks="$marks" -v parsed_list="$parsed_list" "$suppressions_awk" "$removed" "$ranges" "${files[@]}" || rc=$?
	case $rc in
	0 | 1) finish "$rc" ;;
	*) die "cannot read the files that hold new code (awk exit $rc)" ;;
	esac
}

# osv-scanner: the advisories on the dependency versions the change adds or changes, in the lockfiles given (paths
# from the repo root), which the languages' osv-scanner checks run. The advisory database changes without the code,
# so the check holds on the change: one osv-scanner run scans each lockfile as the working tree has it and its copy at
# the base, which keeps the file's name (osv-scanner picks its parser by name), and an advisory (with its aliases) is
# new when the base's copy has none of its ids on the same package version (ecosystem, name, version). A lockfile the
# working tree lacks has nothing to check; one the base lacks makes all of its advisories new. Advisories on untouched
# dependencies reach the user through GitHub's Dependabot, not assay.
IFS= read -r -d '' osv_jq <<'JQ' || true
def key: "\(.package.ecosystem)\u0000\(.package.name)\u0000\(.package.version)";
def lower: ascii_downcase;
(reduce (.results // [])[] as $r ({}; .[$r.source.path] += ($r.packages // []))) as $by
| [$pairs[] as $p
  | ([($by[$p.base] // [])[] | key as $k | (.vulnerabilities // [])[] | "\($k)\u0000\(.id)"] | INDEX(.)) as $seen
  | ($by[$p.current] // [])[] as $pkg
  | ($pkg | key) as $k
  | ($pkg.groups // [])[] as $g
  | select(all($g.ids[]; $seen["\($k)\u0000\(.)"] == null))
  | [($pkg.vulnerabilities // [])[] | select(.id as $id | $g.ids | index($id))] as $vulns
  | ([$vulns[] | .summary // empty | select(. != "")] | first // "no summary") as $summary
  | ([$vulns[] | (.affected // [])[] | select((.package.name // "" | lower) == ($pkg.package.name | lower))
      | (.ranges // [])[] | (.events // [])[] | .fixed // empty] | unique) as $fixed
  | "\($p.lockfile): \($pkg.package.name) \($pkg.package.version) (\($pkg.package.ecosystem)): \($g.ids | join(", ")):"
    + " \($summary)\(if $fixed == [] then "" else "; fixed in \($fixed | join(", "))" end)"]
| unique[]
JQ
builtin_osv_scanner() {
	local copies json log pairs lockfile current copy kind i=0 rc=0 found count base_arg_count
	local -a lockfiles=() args=()
	while [ $# -gt 0 ]; do
		if parse_base_arg "$@"; then
			shift "$base_arg_count"
			continue
		fi
		case $1 in
		-*) usage_error "osv-scanner: unknown option '$1'" ;;
		/*) usage_error "osv-scanner: a lockfile is a path from the repo root, not '$1'" ;;
		*) lockfiles+=("${1#./}") ;;
		esac
		shift
	done
	validate_base_option
	[ ${#lockfiles[@]} -gt 0 ] || usage_error "osv-scanner needs the lockfiles to scan"
	find_repo
	resolve_base
	if ! command -v osv-scanner >/dev/null; then
		echo "assay: cannot find osv-scanner on the PATH" >&2
		finish 127
	fi
	tmp_file copies -d
	copies=$(realpath -- "$copies") || die "cannot find the temporary directory"
	tmp_file json
	tmp_file log
	tmp_file pairs
	for lockfile in "${lockfiles[@]}"; do
		current=$root/$lockfile
		[ -f "$current" ] || continue
		args+=(-L "$current")
		copy=
		kind=$(git cat-file -t "$base_sha:$lockfile" 2>/dev/null) || kind=
		if [ "$kind" = blob ]; then
			i=$((i + 1))
			mkdir -- "$copies/$i" || die "cannot create $copies/$i"
			copy=$copies/$i/${lockfile##*/}
			git cat-file blob "$base_sha:$lockfile" >"$copy" || die "cannot read $lockfile at the base"
			args+=(-L "$copy")
		fi
		jq -nc --arg lockfile "$lockfile" --arg current "$current" --arg base "$copy" \
			'{lockfile: $lockfile, current: $current, base: $base}' >>"$pairs" || die "cannot list the lockfiles"
	done
	[ ${#args[@]} -gt 0 ] || finish 0
	osv-scanner scan source --format json "${args[@]}" >"$json" 2>"$log" </dev/null || rc=$?
	case $rc in
	0 | 1) ;;
	# No package in any lockfile.
	128) finish 0 ;;
	*)
		cat -- "$log" >&2
		die "osv-scanner failed (exit $rc)"
		;;
	esac
	found=$(jq -r --slurpfile pairs "$pairs" "$osv_jq" "$json") || die "cannot read osv-scanner's report"
	[ -n "$found" ] || finish 0
	printf '%s\n' "$found"
	count=$(wc -l <<<"$found")
	if [ "$count" -eq 1 ]; then echo -n "1 advisory"; else echo -n "$count advisories"; fi
	echo " on dependency versions this change adds or changes: move each package to a version that fixes it, or" \
		"leave it out of the change; an advisory that does not apply goes in osv-scanner.toml, with its reason."
	finish 1
}

# cargo-deny-advisories: cargo-deny's advisories on the crate versions the change adds or changes, the rule the
# osv-scanner checks follow: an advisory on a crate version that Cargo.lock already held at the base fails nothing,
# while licenses, bans and sources, the cargo-deny check's, hold on the whole tree. Runs from the repo root, where
# Cargo.toml is. Without Cargo.lock at the base, every locked version is one the change adds.

# Cargo.lock's packages, as "<name>\t<version>" lines.
IFS= read -r -d '' cargo_lock_awk <<'AWK' || true
/^\[\[package\]\][ \t]*$/ { inpkg = 1; name = ""; version = ""; next }
/^\[/ { inpkg = 0; next }
inpkg && match($0, /^name[ \t]*=[ \t]*"[^"]*"/) { name = $0; sub(/^name[ \t]*=[ \t]*"/, "", name); sub(/".*/, "", name) }
inpkg && match($0, /^version[ \t]*=[ \t]*"[^"]*"/) { version = $0; sub(/^version[ \t]*=[ \t]*"/, "", version); sub(/".*/, "", version) }
inpkg && name != "" && version != "" { print name "\t" version; inpkg = 0 }
AWK

# cargo-deny's JSON lines (--format json, on stderr), with $base the base's "<name>\t<version>" lines: for each
# diagnostic at severity error, a line "advisory\t<text>" for an advisory on a crate version the base did not lock,
# or "other\t<text>" for an error that carries no advisory.
# shellcheck disable=SC2016 # jq's $variables, not the shell's
cargo_deny_jq='
($base | split("\n") | map(select(. != "")) | INDEX(.)) as $locked
| inputs | fromjson? // empty
| select(.type == "diagnostic" and .fields.severity == "error") | .fields
| if .advisory then
    .advisory as $a
    | ([.notes[]? | select(startswith("Solution: ")) | ltrimstr("Solution: ")] | first) as $solution
    | .graphs[]?.Krate | select($locked["\(.name)\t\(.version)"] == null)
    | "advisory\tCargo.lock: \(.name) \(.version): \($a.id): \($a.title // "no title")\(if $solution then "; \($solution)" else "" end)"
  else
    "other\t\(.code // "error"): \(.message)"
  end
'
builtin_cargo_deny_advisories() {
	local base_arg_count log base found advisories others count kind rc=0
	while [ $# -gt 0 ]; do
		parse_base_arg "$@" || usage_error "cargo-deny-advisories: unexpected argument '$1'"
		shift "$base_arg_count"
	done
	validate_base_option
	find_repo
	resolve_base
	if ! command -v cargo-deny >/dev/null; then
		echo "assay: cannot find cargo-deny on the PATH" >&2
		finish 127
	fi
	tmp_file log
	tmp_file base
	kind=$(git cat-file -t "$base_sha:Cargo.lock" 2>/dev/null) || kind=
	if [ "$kind" = blob ]; then
		git cat-file blob "$base_sha:Cargo.lock" | LC_ALL=C awk "$cargo_lock_awk" >"$base" ||
			die "cannot read Cargo.lock at the base"
	fi
	cargo-deny --format json check advisories </dev/null 2>"$log" || rc=$?
	case $rc in
	0) finish 0 ;;
	1) ;;
	*)
		cat -- "$log" >&2
		die "cargo-deny failed (exit $rc)"
		;;
	esac
	found=$(jq -n -R -r --rawfile base "$base" "$cargo_deny_jq" "$log") || die "cannot read cargo-deny's report"
	advisories=$(sed -n 's/^advisory\t//p' <<<"$found" | sort -u)
	others=$(sed -n 's/^other\t//p' <<<"$found" | sort -u)
	if [ -z "$advisories" ] && [ -z "$others" ]; then
		if jq -n -R -e '[inputs | fromjson? // empty | select(.type == "diagnostic" and .fields.severity == "error")]
			| length > 0' "$log" >/dev/null; then
			finish 0
		fi
		cat -- "$log" >&2
		die "cargo-deny failed (exit $rc) and reported no error"
	fi
	if [ -n "$others" ]; then
		printf '%s\n' "$others"
	fi
	if [ -n "$advisories" ]; then
		printf '%s\n' "$advisories"
		count=$(wc -l <<<"$advisories")
		if [ "$count" -eq 1 ]; then echo -n "1 advisory"; else echo -n "$count advisories"; fi
		echo " on crate versions this change adds or changes: move each crate to a version that fixes it, or leave" \
			"it out of the change; an advisory that does not apply goes in deny.toml's [advisories] ignore, with its" \
			"reason."
	fi
	finish 1
}

# mutation: mutation testing on the change, each language named with its own command, against the base: Rust's
# cargo-mutants over the change's diff (--in-diff), TypeScript's StrykerJS over the change's line ranges. It fails when
# a mutant on new code survives; one that times out counts as caught, and one that does not build (cargo-mutants'
# unviable, StrykerJS's compile and runtime errors) does not count. A language whose project is missing is skipped.
# Each language's command stays apart, so that one whose tool has no diff mode filters its mutants by the change's
# lines. Exceptions are the tools' own suppressions (#[mutants::skip], // Stryker disable), which the suppressions
# check holds.
mutation_languages=(rust typescript)
mutation_diff=
mutation_dir=
builtin_mutation() {
	local base_arg_count lang rc=0 lang_rc
	local -a langs=()
	while [ $# -gt 0 ]; do
		if parse_base_arg "$@"; then
			shift "$base_arg_count"
			continue
		fi
		case $1 in
		-*) usage_error "mutation: unknown option '$1'" ;;
		rust | typescript) langs+=("$1") ;;
		*) usage_error "mutation: no language '$1'; it takes ${mutation_languages[*]}" ;;
		esac
		shift
	done
	validate_base_option
	[ ${#langs[@]} -gt 0 ] || usage_error "mutation needs the languages to mutate: ${mutation_languages[*]}"
	load_config
	find_repo
	resolve_base
	tmp_file mutation_diff
	change_diff "$base_sha" >"$mutation_diff"
	mutation_dir=$gitdir/assay/mutation
	rm -rf -- "${mutation_dir:?}"
	mkdir -p -- "$mutation_dir" || die "cannot create $mutation_dir"
	for lang in "${langs[@]}"; do
		cd -- "$root" || die "cannot go back to the repo root"
		lang_rc=0
		"mutation_$lang" || lang_rc=$?
		# A missing tool decides the exit code, as for any built-in check.
		if [ "$lang_rc" -ne 0 ] && [ "$rc" -ne 127 ]; then rc=$lang_rc; fi
	done
	finish "$rc"
}

# mutation_rust: cargo-mutants over the whole workspace (it follows default-members otherwise), only the mutants that
# overlap the change's diff, its output under assay's directory. Returns 1 when a mutant on new code is missed, 127
# when cargo-mutants is missing.
mutation_rust() {
	local out=$mutation_dir/rust log rc=0 outcomes summary
	if ! sees_file Cargo.toml; then
		echo "rust: skipped (no Cargo.toml)"
		return 0
	fi
	if ! command -v cargo-mutants >/dev/null; then
		echo "rust: cannot find cargo-mutants on the PATH: the mutation check brings it once it is on"
		return 127
	fi
	mkdir -p -- "$out" || die "cannot create $out"
	log=$out/cargo-mutants.log
	echo "\$ cargo mutants --workspace --in-diff <the change's diff> --output $out"
	# Called as cargo calls it: its first argument is the subcommand's name.
	PATH=$caller_path cargo-mutants mutants --workspace --no-shuffle --colors never --in-diff "$mutation_diff" \
		--output "$out" </dev/null >"$log" 2>&1 || rc=$?
	cat -- "$log"
	outcomes=$out/mutants.out/outcomes.json
	case $rc in
	0 | 2 | 3) ;;
	4)
		echo "rust: the tests fail before any mutant is applied: make them pass first"
		return 1
		;;
	*)
		echo "rust: cargo-mutants failed (exit $rc)"
		return 1
		;;
	esac
	if [ ! -f "$outcomes" ]; then
		echo "rust: no mutant on new code"
		return 0
	fi
	summary=$(jq -r '
		[.outcomes[] | select(.scenario | type == "object")] as $m
		| ($m | map(select(.summary == "MissedMutant") | "rust: survived: \(.scenario.Mutant.name)"))[],
		  "rust: \($m | length) mutants on new code: \(.caught) caught, \(.timeout) timed out (caught), \(.unviable)"
		  + " unviable (not counted), \(.missed) survived"' "$outcomes") || die "cannot read $outcomes"
	printf '%s\n' "$summary"
	if jq -e '.missed > 0' "$outcomes" >/dev/null; then return 1; fi
}

# ts_mutable <path>: a JavaScript or TypeScript source that StrykerJS mutates: not a test, a declaration file or a
# configuration file, nor under node_modules.
ts_mutable() {
	local name=${1##*/}
	case $name in
	*.js | *.jsx | *.mjs | *.cjs | *.ts | *.tsx | *.mts | *.cts) ;;
	*) return 1 ;;
	esac
	case $name in
	*.d.ts | *.d.mts | *.d.cts | *.test.* | *.spec.* | *.config.* | vitest.setup.*) return 1 ;;
	*) ;;
	esac
	case /$1 in
	*/node_modules/* | */test/* | */tests/* | */__tests__/*) return 1 ;;
	*) return 0 ;;
	esac
}

# mutation_typescript: StrykerJS from the project's directory, with the Vitest runner, over the line ranges the change
# adds to the project's sources, its configuration and its reports under assay's directory, so that the run writes
# nothing into the project. Returns 1 when a mutant on new code survives (Survived, or NoCoverage: no test runs it), 127
# when StrykerJS is missing.
mutation_typescript() {
	local out=$mutation_dir/typescript path first last rel rc=0 summary list ignored
	local -a mutate=()
	preset_here typescript
	if ! sees_file "${here}package.json"; then
		echo "typescript: skipped (no ${here}package.json)"
		return 0
	fi
	tmp_file list
	new_code "$mutation_diff" >"$list"
	while IFS= read -r -d '' path && IFS= read -r -d '' first && IFS= read -r -d '' last; do
		[[ $path == "$here"* ]] || continue
		rel=${path#"$here"}
		if ts_mutable "$rel"; then mutate+=("$rel:$first-$last"); fi
	done <"$list"
	if [ ${#mutate[@]} -eq 0 ]; then
		echo "typescript: no mutant on new code"
		return 0
	fi
	if ! PATH=$caller_path command -v stryker >/dev/null; then
		echo "typescript: stryker is not on the PATH: assay preset typescript adds @stryker-mutator/core and" \
			"@stryker-mutator/vitest-runner to the project's development dependencies while the mutation check is on," \
			"which pnpm install puts in node_modules"
		return 127
	fi
	mkdir -p -- "$out" || die "cannot create $out"
	# StrykerJS copies the project into a sandbox, reading no .gitignore: what git ignores (.devenv/, build output)
	# stays out, each path anchored and escaped as a gitignore pattern. node_modules is linked into the sandbox anyway.
	tmp_file ignored
	git -C "$root/$here" ls-files -z --others --ignored --exclude-standard --directory >"$ignored" ||
		die "cannot list the files git ignores in ${here:-.}"
	jq -n --arg out "$out" --rawfile ignored "$ignored" --args '{
		testRunner: "vitest",
		plugins: ["@stryker-mutator/vitest-runner"],
		reporters: ["json", "clear-text"],
		jsonReporter: {fileName: "\($out)/mutation.json"},
		tempDirName: "\($out)/tmp",
		cleanTempDir: "always",
		incremental: false,
		ignorePatterns: [$ignored | split("\u0000")[] | select(. != "") | "/" + gsub("(?<c>[\\\\*?\\[\\]!#])"; "\\\(.c)")],
		mutate: $ARGS.positional
	}' "${mutate[@]}" >"$out/stryker.config.json" || die "cannot write $out/stryker.config.json"
	echo "\$ stryker run $out/stryker.config.json (mutate: ${mutate[*]})"
	(cd -- "$root/$here" && PATH=$caller_path stryker run "$out/stryker.config.json" </dev/null) 2>&1 || rc=$?
	if [ "$rc" -ne 0 ] || [ ! -f "$out/mutation.json" ]; then
		echo "typescript: StrykerJS failed (exit $rc)"
		return 1
	fi
	summary=$(jq -r --arg here "$here" '
		[.files | to_entries[] | .key as $f | .value.mutants[] | . + {file: $f}] as $m
		| def count($s): [$m[] | select(.status | IN($s[]))] | length;
		($m[] | select(.status == "Survived" or .status == "NoCoverage")
		  | "typescript: survived: \($here)\(.file):\(.location.start.line):\(.location.start.column): \(.mutatorName)"
		    + " (\(.status))\(if .replacement then ": \(.replacement | split("\n") | first)" else "" end)"),
		"typescript: \($m | length) mutants on new code: \(count(["Killed"])) caught, \(count(["Timeout"])) timed out"
		+ " (caught), \(count(["CompileError", "RuntimeError"])) unviable (not counted), \(count(["Ignored"])) ignored,"
		+ " \(count(["Survived", "NoCoverage"])) survived"' "$out/mutation.json") || die "cannot read $out/mutation.json"
	printf '%s\n' "$summary"
	if jq -e '[.files[].mutants[] | select(.status == "Survived" or .status == "NoCoverage")] | length > 0' \
		"$out/mutation.json" >/dev/null; then
		return 1
	fi
}

# Presets: the configuration files a language's default checks need in a repo. assay holds every version of each
# language's preset, under preset/<language>/<version>/ (the files at the paths they take in the repo); its highest
# version is the one the repo pins. `assay preset` writes it into the repo, which owns the files from then on, and
# records the version it took in .assay-preset.json at the root: {"<language>": <version>}.
record_file=.assay-preset.json

# find_presets: sets presets to the directory that holds assay's presets. The package sets assay_presets on the line
# before this script; run from a checkout, it is preset/ beside the script.
presets=
find_presets() {
	local self
	if [ -n "${assay_presets:-}" ]; then
		presets=$assay_presets
	else
		self=$(realpath -- "${BASH_SOURCE[0]}") || die "cannot find where assay's script is"
		presets=${self%/*}/preset
	fi
	[ -d "$presets" ] || die "cannot find assay's presets at $presets"
}

# preset_pinned <language>: sets pinned to the highest version of the language's preset, 0 when assay has none.
pinned=0
preset_pinned() {
	local d v
	pinned=0
	[[ $1 =~ $name_re ]] || return 0
	for d in "$presets/$1"/*/; do
		v=${d%/}
		v=${v##*/}
		if [[ $v =~ ^[1-9][0-9]{0,8}$ ]] && [ "$v" -gt "$pinned" ]; then pinned=$v; fi
	done
}

# preset_of <language>: sets preset_name to the preset of a language the repo's devenv enables, empty for none.
# JavaScript's is typescript's, whose checks languages.javascript.enable turns on; languages.typescript alone turns on
# none, and takes no preset.
preset_name=
preset_of() {
	case $1 in
	javascript) preset_name=typescript ;;
	typescript) preset_name= ;;
	*) preset_name=$1 ;;
	esac
}

# preset_here <language>: sets here to the directory, from the root, that the language's preset writes into and whose
# project it takes, with a trailing slash; empty for the root. typescript's is languages.javascript.directory.
here=
preset_here() {
	here=${preset_dirs[$1]:-}
	here=${here:+$here/}
}

# preset_applies <language>: whether the language's preset applies to the repo (the current directory, its root),
# with applies_why set to what makes it apply. bash's applies once the repo tracks a shell script; python's once
# pyproject.toml is at the root; rust's once Cargo.toml is; scala's once build.sbt is; typescript's once package.json
# is in its directory.
applies_why=
preset_applies() {
	case $1 in
	bash) has_shell_script ;;
	python)
		sees_file pyproject.toml || return 1
		applies_why="the repo has pyproject.toml"
		;;
	rust)
		sees_file Cargo.toml || return 1
		applies_why="the repo has Cargo.toml"
		;;
	scala)
		sees_file build.sbt || return 1
		applies_why="the repo has build.sbt"
		;;
	typescript)
		preset_here typescript
		sees_file "${here}package.json" || return 1
		applies_why="the repo has ${here}package.json"
		;;
	*) return 1 ;;
	esac
}

# sees_file <path>: a file at the path, from the root, that git sees in the working tree (tracked, or untracked and
# not ignored), as a check's `requires` finds one.
sees_file() {
	local list
	tmp_file list
	git ls-files -z --cached --others --exclude-standard -- ":(top,literal)$1" >"$list" ||
		die "cannot look for $1 in the working tree"
	[ -s "$list" ] && [ -f "$1" ]
}

# has_shell_script: the repo tracks a shell script that is in the working tree, as shfmt -f finds them (by extension
# or shebang, .bats files included), the way bash's checks find the files they run on. Without shfmt it exits
# missing_tool_exit: 2, or 127 for `assay builtin preset`, as for any built-in check whose tool is missing.
missing_tool_exit=2
has_shell_script() {
	local list found f i
	local -a files=()
	tmp_file list
	tmp_file found
	git ls-files -z --cached --deduplicate >"$list" || die "cannot list the files git tracks"
	while IFS= read -r -d '' f; do
		if [ -f "$f" ]; then files+=("./$f"); fi
	done <"$list"
	[ ${#files[@]} -gt 0 ] || return 1
	if ! command -v shfmt >/dev/null; then
		echo "assay: cannot find shfmt on the PATH, which tells shell scripts apart" >&2
		finish "$missing_tool_exit"
	fi
	for ((i = 0; i < ${#files[@]}; i += 1000)); do
		shfmt -f "${files[@]:i:1000}" >"$found" || die "shfmt -f failed on the tracked files"
		if IFS= read -r f <"$found"; then
			applies_why="the repo tracks the shell script ${f#./}"
			return 0
		fi
	done
	return 1
}

# absent <path>: nothing is at the path, not even a dangling symlink.
absent() { [ ! -e "$1" ] && [ ! -L "$1" ]; }

# has_markers <file> <language>: the file holds the closing marker of a conflict with the language's preset, which
# apply_preset leaves for a person to resolve.
has_markers() {
	awk -v closing=">>>>>>> $2's preset " 'index($0, closing) == 1 { found = 1; exit } END { exit !found }' "$1"
}

# load_record: the record at the repo root (the current directory) into recorded, <language> => <version>; empty
# when the repo has none. Returns 1, with record_error set, when it is not one JSON object whose values are positive
# integers.
declare -A recorded=()
record_error=
# shellcheck disable=SC2016 # jq's $variables, not the shell's
record_jq='
def fail($m): "\($m)\n" | halt_error(1);
[inputs]
| if length != 1 then fail("expected one JSON document, found \(length)") else .[0] end
| if type != "object" then fail("not a JSON object") else . end
| to_entries[]
| if (.key | test($name_re) | not) then fail("bad language name \(.key | tojson)")
  elif (.value | type) != "number" or .value != (.value | floor) or .value < 1 or .value > 999999999 then
    fail("\(.key): the version must be a positive integer, not \(.value | tojson)")
  else "recorded[\(.key | @sh)]=\(.value | floor)" end
'
load_record() {
	local out
	recorded=()
	if absent "$record_file"; then return 0; fi
	if ! out=$(jq -n -r --arg name_re "$name_re" "$record_jq" "$record_file" 2>&1); then
		record_error=$out
		return 1
	fi
	eval "$out"
}
# read_record: load_record, dying when the record cannot be read.
read_record() {
	load_record || die "cannot read $record_file: $record_error"
}

# presets_behind: the header line of `assay check` for each language whose recorded preset version is behind the
# pinned one. A version behind fails nothing. A record that cannot be read adds no line: the preset check fails on it.
presets_behind() {
	local d lang
	load_record || return 0
	if [ ${#recorded[@]} -eq 0 ]; then return 0; fi
	find_presets
	for d in "$presets"/*/; do
		lang=${d%/}
		lang=${lang##*/}
		[ -n "${recorded[$lang]+set}" ] || continue
		preset_pinned "$lang"
		if [ "${recorded[$lang]}" -lt "$pinned" ]; then
			echo "  preset behind: $lang ${recorded[$lang]} → $pinned (assay preset $lang)"
		fi
	done
}

# preset: every enabled language whose preset applies is in the record. Its last line is the command that fixes it.
builtin_preset() {
	local lang
	local -a missing=()
	[ $# -eq 0 ] || usage_error "preset takes no argument"
	missing_tool_exit=127
	load_config
	find_repo
	find_presets
	read_record
	for lang in "${cfg_languages[@]}"; do
		preset_of "$lang"
		lang=$preset_name
		preset_pinned "$lang"
		if [ "$pinned" -eq 0 ] || [ -n "${recorded[$lang]+set}" ]; then continue; fi
		if preset_applies "$lang"; then
			missing+=("$lang")
			echo "$lang's preset applies ($applies_why), and $record_file does not list $lang"
		fi
	done
	[ ${#missing[@]} -gt 0 ] || finish 0
	echo "run: assay preset ${missing[*]}"
	finish 1
}

# preset_reads <language> <file>: sets reads to where the tool of a preset file reads its configuration, in the
# tool's order, and section_reads to explicit (file, section) pairs checked after the alternate files.
reads=()
section_reads=()
preset_reads() {
	section_reads=()
	case $1/$2 in
	bash/.shellcheckrc) reads=(.shellcheckrc shellcheckrc) ;;
	python/ruff.toml)
		reads=(.ruff.toml ruff.toml)
		section_reads=(pyproject.toml tool.ruff)
		;;
	python/pyrightconfig.json)
		reads=(pyrightconfig.json)
		section_reads=(pyproject.toml tool.pyright)
		;;
	# coverage.py reads the first of these that configures it.
	python/.coveragerc)
		reads=(.coveragerc)
		section_reads=(setup.cfg 'coverage:*' tox.ini 'coverage:*' pyproject.toml tool.coverage)
		;;
	# cargo-deny reads the first of these in a directory; cargo reads .cargo/config in place of .cargo/config.toml when
	# both exist.
	rust/deny.toml) reads=(deny.toml .deny.toml .cargo/deny.toml) ;;
	rust/.cargo/config.toml) reads=(.cargo/config .cargo/config.toml) ;;
	# oxlint, oxfmt and Vitest each read the first of their files that exists; Vitest reads vite.config.* when there is
	# no vitest.config.*, so a Vite project's configuration keeps its plugins.
	typescript/.oxlintrc.json) reads=(.oxlintrc.json .oxlintrc.jsonc oxlint.config.ts oxlint.config.mts) ;;
	typescript/.oxfmtrc.json) reads=(.oxfmtrc.json .oxfmtrc.jsonc oxfmt.config.ts oxfmt.config.mts) ;;
	typescript/vitest.config.ts)
		reads=()
		local name ext
		for name in vitest.config vite.config; do
			for ext in ts mts cts js mjs cjs; do reads+=("$name.$ext"); done
		done
		;;
	*) reads=("$2") ;;
	esac
}

# has_section <file> <section>: the repo has a TOML table or a family of INI sections.
has_section() {
	local file=$1 section=$2 json found
	[ -f "$file" ] || return 1
	if [[ $section == *:\* ]]; then
		grep -q "^[[:space:]]*\[${section%\*}" -- "$file"
		return
	fi
	toml_json json "$file"
	found=$(jq -r --arg s "$section" '(try getpath($s | split(".")) catch null) != null' <<<"$json") ||
		die "cannot read $file"
	[ "$found" = true ]
}

# toml_json <var> <file>: a TOML file as JSON, in <var>. Dies when yq cannot read it.
toml_json() {
	local -n toml_var=$1
	toml_var=$(yq -p toml -o json . "$2" 2>&1) || die "cannot read $2 as TOML: ${toml_var//$'\n'/ }"
}

# preset_files <dir>: the files under a version's directory, relative to it, NUL-terminated, in byte order.
preset_files() (
	LC_ALL=C
	shopt -s globstar dotglob nullglob
	cd -- "$1" || exit 1
	for f in **; do
		if [ -f "$f" ]; then printf '%s\0' "$f"; fi
	done
)

# same_content <file> <file>: the two files hold the same text.
same_content() {
	local a b
	a=$(cat -- "$1" && echo .) || die "cannot read $1"
	b=$(cat -- "$2" && echo .) || die "cannot read $2"
	[ "$a" = "$b" ]
}

# What `assay preset` did: lines for files, kept sections and dependency changes; diffs and instructions for manual
# changes; whether a recorded preset version changed; the files the language being applied wrote where the repo had
# none, from the root, which its package manager's failure removes again.
preset_lines=()
preset_shown=
preset_todo=()
record_changed=0
preset_written=()

# scalafmt_cli: the version of the scalafmt on the PATH, which fills .scalafmt.conf's `version` and its stamp, read by
# read_scalafmt before any file of any preset is written, so that a missing scalafmt leaves the repo as it was.
scalafmt_cli=
read_scalafmt() {
	local out
	command -v scalafmt >/dev/null ||
		die "scala's preset fills .scalafmt.conf's version from scalafmt, which is not on the PATH: enable languages.scala in the devenv"
	out=$(scalafmt --version) || die "cannot read scalafmt's version"
	[[ $out =~ ^scalafmt\ ([0-9]+(\.[0-9]+)+)$ ]] || die "unexpected scalafmt version: $out"
	scalafmt_cli=${BASH_REMATCH[1]}
}

# .scalafmt.conf's template names the version as @SCALAFMT_VERSION@ twice: on the editable `version = ...` line and on
# the stamp, `# assay preset base: scalafmt ...`, which records the version assay last filled in.
scalafmt_version_line='version = @SCALAFMT_VERSION@'
scalafmt_stamp_line='# assay preset base: scalafmt @SCALAFMT_VERSION@'

# render_scalafmt <template> <out>: the template with today's scalafmt version in both places.
render_scalafmt() {
	sed "s/@SCALAFMT_VERSION@/$scalafmt_cli/g" "$1" >"$2" || die "cannot render $1"
}

# merge_scalafmt <target> <base-template> <their-template> <out> <base-label> <their-label>: the three-way merge of
# .scalafmt.conf into <out>, exiting as git merge-file. Its version lines stay out of the text merge, so that they
# never conflict with the project's edits next to them: the repo's `version` line and stamp go back to the template's
# placeholders, the two templates merge as they are, and the result takes today's scalafmt on the stamp and, on the
# `version` line, today's scalafmt when the repo's `version` is still the one its stamp records, else the repo's own,
# which the scalafmt check then judges.
merge_scalafmt() {
	local version stamp result ours raw rc=0
	version=$(awk 'index($0, "version = ") == 1 { print substr($0, 11); exit }' "$1") || die "cannot read $1"
	stamp=$(awk 'index($0, "# assay preset base: scalafmt ") == 1 { print substr($0, 31); exit }' "$1") ||
		die "cannot read $1"
	result=$version
	if [ -z "$version" ] || [ "$version" = "$stamp" ]; then result=$scalafmt_cli; fi
	tmp_file ours
	tmp_file raw
	awk -v v="version = $version" -v s="# assay preset base: scalafmt $stamp" -v pv="$scalafmt_version_line" \
		-v ps="$scalafmt_stamp_line" -v stamped="$stamp" '
		!dv && $0 == v { print pv; dv = 1; next }
		!ds && stamped != "" && $0 == s { print ps; ds = 1; next }
		{ print }' "$1" >"$ours" || die "cannot read $1"
	git merge-file -p --diff3 -L "$1" -L "$5" -L "$6" "$ours" "$2" "$3" >"$raw" || rc=$?
	if [ "$rc" -ge 128 ]; then return "$rc"; fi
	awk -v pv="$scalafmt_version_line" -v v="version = $result" -v c="$scalafmt_cli" '
		$0 == pv { print v; next }
		{ gsub(/@SCALAFMT_VERSION@/, c); print }' "$raw" >"$4" || die "cannot write the merge of $1"
	return "$rc"
}

# preset_diff <old> <new> <scratch> <description>: print only the hunks of a known difference.
preset_diff() {
	local rc=0
	git -c core.quotePath=false diff --no-index --no-color --no-ext-diff --no-textconv -U3 -- "$1" "$2" \
		>"$3" || rc=$?
	[ "$rc" -eq 1 ] || die "cannot compare $4 (git diff exit $rc)"
	awk '/^@@/ { on = 1 } on' "$3" || die "cannot read the comparison of $4"
}

# apply_preset <language>: apply the pinned files from the preset's directory (preset_here: the repo root, or
# typescript's languages.javascript.directory) and update the in-memory version record. A
# missing file is written. On adoption, an existing file is kept and shown against the preset if they differ.
# A section in another format is kept and shown the preset's contents or the changes to them. With an older version,
# a file is merged three ways (git merge-file): the base is the recorded version's file, theirs the pinned one's, ours the
# repo's; a conflict leaves its markers in the file, and every later run reports them until they are resolved. The
# version is recorded whatever the outcome, so that a conflict once resolved, or a kept file once extended, is not
# merged again.
apply_preset() {
	local lang=$1 from to f target entry i kept_section theirs base merged files diff rc todo changed=0 scalafmt_conf
	preset_span "$lang"
	from=$span_from to=$span_to
	tmp_file files
	tmp_file merged
	tmp_file diff
	tmp_file base
	preset_files "$presets/$lang/$to" >"$files" || die "cannot list $presets/$lang/$to"
	while IFS= read -r -d '' f; do
		theirs=$presets/$lang/$to/$f
		scalafmt_conf=
		if [[ $lang/$f == scala/.scalafmt.conf ]]; then
			scalafmt_conf=1
			tmp_file theirs
			render_scalafmt "$presets/$lang/$to/$f" "$theirs"
		fi
		target=$f
		kept_section=
		preset_reads "$lang" "$f"
		for entry in "${reads[@]}"; do
			if ! absent "$entry"; then
				target=$entry
				break
			fi
		done
		if absent "$target"; then
			for ((i = 0; i < ${#section_reads[@]}; i += 2)); do
				if has_section "${section_reads[i]}" "${section_reads[i + 1]}"; then
					kept_section="${section_reads[i]} [${section_reads[i + 1]}]"
					break
				fi
			done
		fi
		if [ -n "$kept_section" ]; then
			target=$kept_section
			if [ "$from" = "$to" ]; then continue; fi
			: >"$base"
			if [ -n "$from" ] && [ -f "$presets/$lang/$from/$f" ]; then
				cat -- "$presets/$lang/$from/$f" >"$base" || die "cannot read $lang's preset $from"
			fi
			if [ -n "$from" ] && same_content "$base" "$theirs"; then continue; fi
			preset_lines+=("kept $here$target")
			changed=1
			todo="$here$target holds what $lang's preset puts in $here$f, which it therefore does not write:"
			if [ -z "$from" ]; then
				preset_shown+=$'\n'"--- $here$target, kept, against $lang's preset $to's $f (the + lines are the preset's)"$'\n'
				preset_shown+=$(sed 's/^/+/' -- "$theirs") || die "cannot read $theirs"
				preset_todo+=("$todo extend it by hand to hold what $f holds (the + lines above), in its own syntax")
			else
				preset_shown+=$'\n'"--- $f, from $lang's preset $from to $to, for $here$target (the + lines are $to's)"$'\n'
				preset_shown+=$(preset_diff "$base" "$theirs" "$diff" "$lang's preset $from with $to") || finish 2
				preset_todo+=("$todo make the change above to it by hand, in its own syntax")
			fi
			preset_shown+=$'\n'
			continue
		fi
		if absent "$target"; then
			if [[ $target == */* ]]; then mkdir -p -- "${target%/*}" || die "cannot create $here${target%/*}"; fi
			cat -- "$theirs" >"$target" || die "cannot write $here$target"
			preset_lines+=("wrote $here$target")
			preset_written+=("$here$target")
			changed=1
			continue
		fi
		[ -f "$target" ] || die "$here$target is not a file, and $lang's preset has one there"
		if [ -z "$from" ]; then
			preset_lines+=("kept $here$target")
			changed=1
			if same_content "$target" "$theirs"; then continue; fi
			preset_shown+=$'\n'"--- $here$target, kept, against $lang's preset $to (the + lines are the preset's)"$'\n'
			preset_shown+=$(preset_diff "$target" "$theirs" "$diff" "$here$target with $lang's preset") || finish 2
			preset_shown+=$'\n'
			todo="$here$target differs from $lang's preset $to: extend it by hand to hold what the preset holds (the + lines"
			preset_todo+=("$todo above), keeping what the repo needs of its own")
			continue
		fi
		if [ "$from" = "$to" ]; then
			if has_markers "$target" "$lang"; then
				preset_lines+=("conflict $here$target")
				changed=1
				preset_todo+=("$here$target holds the markers of a conflict with $lang's preset: resolve them")
			fi
			continue
		fi
		if [ -f "$presets/$lang/$from/$f" ]; then
			cat -- "$presets/$lang/$from/$f" >"$base" || die "cannot read $lang's preset $from"
		else
			: >"$base"
		fi
		# The preset did not change the file between the two versions.
		if [ -n "$scalafmt_conf" ]; then
			if same_content "$base" "$presets/$lang/$to/$f"; then continue; fi
		elif same_content "$base" "$theirs"; then continue; fi
		rc=0
		if [ -n "$scalafmt_conf" ]; then
			merge_scalafmt "$target" "$base" "$presets/$lang/$to/$f" "$merged" "$lang's preset $from" \
				"$lang's preset $to" || rc=$?
		else
			git merge-file -p --diff3 -L "$target" -L "$lang's preset $from" -L "$lang's preset $to" \
				"$target" "$base" "$theirs" >"$merged" || rc=$?
		fi
		if [ "$rc" -eq 0 ] && same_content "$merged" "$target"; then continue; fi
		if [ "$rc" -ge 128 ]; then die "git merge-file failed on $here$target (exit $rc)"; fi
		cat -- "$merged" >"$target" || die "cannot write $here$target"
		changed=1
		if [ "$rc" -eq 0 ]; then
			preset_lines+=("merged $here$target")
		else
			preset_lines+=("conflict $here$target")
			todo="$here$target conflicts with $lang's preset $to: resolve its markers (<<<<<<< the repo's lines, ||||||| $lang's"
			preset_todo+=("$todo preset $from, >>>>>>> $lang's preset $to)")
		fi
	done <"$files"
	if [ -n "${settings_lines[$lang]:-}" ]; then
		mapfile -t -O "${#preset_lines[@]}" preset_lines <<<"${settings_lines[$lang]%$'\n'}"
		changed=1
	fi
	if [ -n "${plan_lines[$lang]:-}" ]; then
		mapfile -t -O "${#preset_lines[@]}" preset_lines <<<"${plan_lines[$lang]}"
		changed=1
	fi
	if [ "$from" != "$to" ]; then
		recorded[$lang]=$to
		record_changed=1
	elif [ "$changed" = 0 ]; then
		preset_lines+=("$lang's preset $to: up to date")
	fi
}

# preset_span <language>: sets span_from to the version of the language's preset the record holds (empty when it holds
# none) and span_to to the pinned one. Dies when the record's is newer, or one assay does not hold.
span_from=
span_to=
preset_span() {
	span_from=${recorded[$1]:-}
	preset_pinned "$1"
	span_to=$pinned
	if [ -n "$span_from" ] && [ "$span_from" -gt "$span_to" ]; then
		die "$record_file records $1's preset $span_from, newer than this assay's $span_to: update assay" \
			"(devenv update assay)"
	fi
	if [ -n "$span_from" ] && [ ! -d "$presets/$1/$span_from" ]; then
		die "$record_file records $1's preset $span_from, which this assay does not hold"
	fi
}

# Development dependencies. A version of a language's preset may declare the ones its default checks need, in
# preset/<language>/<version>.dependencies: one per line, as the language's package manager adds it, followed by
# "when <check> is on" for one that only that check needs; a line starting with # is a comment. `assay preset` adds
# them to the project's manifest and lockfile with that package manager, never by editing a file itself.

# preset_manager <language>: sets the manager (empty for languages without managed dependencies), its manifest,
# initialization command, and the file at the root it reads its settings from in place of the manifest's table
# (uv reads uv.toml in place of pyproject.toml's [tool.uv]), with that table's path as JSON.
manager=
manifest=
manager_init=
manager_config=
manager_table=
preset_manager() {
	case $1 in
	python) manager=uv ;;
	typescript) manager=pnpm ;;
	*) manager= ;;
	esac
	case $manager in
	uv) manifest=pyproject.toml manager_init="uv init" manager_config=uv.toml manager_table='["tool","uv"]' ;;
	pnpm) manifest=package.json manager_init="pnpm init" manager_config='' manager_table='' ;;
	*) manifest='' manager_init='' manager_config='' manager_table='' ;;
	esac
}

# dependency_name <spec>: sets dep_raw to the package a spec names, as written, and dep_name to it normalized as the
# package manager compares names (uv: PEP 503, lowercase with runs of - _ . as one -; pnpm: npm's, scope included, as
# written). Returns 1 when it names none.
dep_raw=
dep_name=
dependency_name() {
	case $manager in
	pnpm)
		local re='^((@[a-z0-9][a-z0-9._~-]*/)?[a-z0-9][a-z0-9._~-]*)(@.+)?$'
		[[ $1 =~ $re ]] || return 1
		dep_raw=${BASH_REMATCH[1]}
		dep_name=$dep_raw
		;;
	uv)
		local re='^([A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?)'
		[[ $1 =~ $re ]] || return 1
		dep_raw=${BASH_REMATCH[1]}
		dep_name=${dep_raw,,}
		dep_name=${dep_name//[._]/-}
		while [[ $dep_name == *--* ]]; do dep_name=${dep_name//--/-}; done
		;;
	esac
}

# read_dependencies <language> <version> <out>: the development dependencies a version of the language's preset
# declares, in their order, as "<name>\t<spec>\t<check>" lines into <out>: the name normalized (dependency_name), the
# check empty for one that holds whatever the checks. Nothing when the version declares none.
read_dependencies() {
	local file=$presets/$1/$2.dependencies line n=0 spec check
	local re='^[[:space:]]*([^[:space:]]+)([[:space:]]+when[[:space:]]+([^[:space:]]+)[[:space:]]+is[[:space:]]+on)?[[:space:]]*$'
	: >"$3"
	[ -f "$file" ] || return 0
	while IFS= read -r line || [ -n "$line" ]; do
		n=$((n + 1))
		# case keeps comment text out of Bash's regex trace, where a quote can confuse kcov.
		case ${line#"${line%%[![:space:]]*}"} in
		'' | \#*) continue ;;
		esac
		[[ $line =~ $re ]] || die "cannot read line $n of $file: $line"
		spec=${BASH_REMATCH[1]} check=${BASH_REMATCH[3]}
		dependency_name "$spec" || die "line $n of $file names no package: $line"
		if [ -n "$check" ] && ! [[ $check =~ $name_re ]]; then die "line $n of $file names no check: $line"; fi
		printf '%s\t%s\t%s\n' "$dep_name" "$spec" "$check"
	done <"$file" >"$3"
}

# project_dependencies <out>: rows of origin (direct, included through an include-group of the dev group, or legacy
# for [tool.uv] dev-dependencies), normalized name and requirement, tab-separated. A requirement's runs of whitespace,
# a TOML multiline string's newlines included, read as one space, and its ends trimmed.
project_dependencies() {
	local json origin spec specs
	tmp_file specs
	case $manager in
	uv)
		toml_json json "$manifest"
		jq -r '
			def requirements($groups; $name; $origin; $seen):
				if $seen | index($name) then error("cyclic dependency groups")
				else ($groups[$name] // [])[] |
					if type == "string" then [$origin, .]
					elif has("include-group") then
						requirements($groups; ."include-group"; "included"; $seen + [$name])
					else empty end
				end;
			(requirements(."dependency-groups" // {}; "dev"; "direct"; []),
			 ((.tool?.uv?."dev-dependencies"? // [])[] | ["legacy", .]))
			# uv reads a requirement with its whitespace, newlines and tabs included, as PEP 508 does.
			| .[1] |= (gsub("\\s+"; " ") | sub("^ "; "") | sub(" $"; ""))
			| join("\t")' \
			<<<"$json" >"$specs" || die "cannot read the development dependencies in $manifest"
		;;
	# pnpm: devDependencies are the direct ones; peerDependencies, then dependencies and optionalDependencies, hold
	# the package too, for the project's own use. Each as "<name>@<range>".
	pnpm)
		jq -r '
			def specs($origin): to_entries[] | [$origin, "\(.key)@\(.value)"];
			if type != "object" then error("not a JSON object") else . end
			| ((.devDependencies // {} | specs("direct")), (.peerDependencies // {} | specs("peer")),
			   (.dependencies // {}, .optionalDependencies // {} | specs("other")))
			| join("\t")' \
			"$manifest" >"$specs" 2>/dev/null || die "cannot read the dependencies in $here$manifest"
		;;
	esac
	while IFS=$'\t' read -r origin spec; do
		spec=${spec#"${spec%%[![:space:]]*}"}
		if dependency_name "$spec"; then printf '%s\t%s\t%s\n' "$origin" "$dep_name" "$spec"; fi
	done <"$specs" >"$1"
}

# intersect_uv_requirement <existing> <preset>: keep the existing extras and intersect simple PEP 508 version
# clauses. uv resolves the combined requirement; markers, URLs and changes to preset extras need manual resolution.
intersect_uv_requirement() {
	local current=$1 required=$2 extras old new
	local head='^([a-zA-Z0-9][a-zA-Z0-9._-]*)(\[[a-zA-Z0-9._, -]+\])?(.*)$'
	local clause='(===|~=|==|!=|<=|>=|<|>)[[:blank:]]*[a-zA-Z0-9.!+*_-]+'
	local versions="^[[:blank:]]*($clause([[:blank:]]*,[[:blank:]]*$clause)*)?[[:blank:]]*$"
	[[ $current =~ $head ]] || return 1
	extras=${BASH_REMATCH[2]} old=${BASH_REMATCH[3]}
	[[ $required =~ $head && -z ${BASH_REMATCH[2]} ]] || return 1
	new=${BASH_REMATCH[3]}
	[[ $old =~ $versions && $new =~ $versions ]] || return 1
	old=${old//[[:blank:]]/} new=${new//[[:blank:]]/}
	dependency_name "$required" || return 1
	combined=$dep_raw$extras$old
	if [ -n "$new" ]; then combined+=${old:+,}$new; fi
}

dependency_conflict() {
	die "cannot apply preset requirement '$1' over '$2' in $here$manifest: $3;" \
		"resolve the dev dependency in $here$manifest and retry assay preset"
}

# pnpm_major_holds <existing> <preset spec>: the project's range for a package already keeps the major version a
# preset spec `<name>@<major>` asks for (`^7.0.2`, `~7.1`, `7`, `7.x`), so that nothing is to upgrade. Returns 1 for
# any other spec or range.
pnpm_major_holds() {
	local major range
	[[ $2 =~ @([0-9]+)$ ]] || return 1
	major=${BASH_REMATCH[1]}
	dependency_name "$1" || return 1
	range=${1#"$dep_raw@"}
	[[ $range =~ ^[~^]?$major(\.[0-9x*]+)*$ ]]
}

# What plan_dependencies found to do for each language: the specs to add (one per line), the names to remove, and the
# lines `assay preset` prints for them.
declare -A plan_add=() plan_remove=() plan_lines=()

# plan_dependencies <language>: what the development dependencies of the language's pinned preset change in the
# project, worked out before anything is written. A dependency the project lacks is added; one whose spec the preset
# changed since the recorded version is upgraded, added again with its new spec; one the preset dropped since the
# recorded version is removed, when the project has it. One that only a check needs is added while that check is on,
# and never removed. Dies when the package manager or its manifest is missing, and something is to change.
plan_dependencies() {
	local lang=$1 from to theirs base present name spec check origin existing combined
	local -A have=() before=() declared=() unconditional=() sources=() multiple=() removable=()
	preset_manager "$lang"
	[ -n "$manager" ] || return 0
	preset_span "$lang"
	from=$span_from to=$span_to
	tmp_file theirs
	tmp_file base
	tmp_file present
	read_dependencies "$lang" "$to" "$theirs"
	: >"$base"
	if [ -n "$from" ] && [ "$from" != "$to" ]; then read_dependencies "$lang" "$from" "$base"; fi
	if [ ! -s "$theirs" ] && [ ! -s "$base" ]; then return 0; fi
	[ -f "$manifest" ] || die "$lang's preset adds development dependencies to $here$manifest, which the repo" \
		"does not have: create the project first ($manager_init)"
	project_dependencies "$present"
	while IFS=$'\t' read -r origin name existing; do
		if [ -n "${have[$name]+set}" ]; then multiple[$name]=1; fi
		# pnpm: pnpm remove would remove a package from every list that holds it, so one any list but
		# devDependencies holds is never removed. The devDependencies range, which pnpm add -D changes and leaves a
		# peer range beside, stands for the package; a dependencies or optionalDependencies range, which pnpm add -D
		# would remove, comes last and stands for it then.
		if [ "$origin" = peer ] || [ "$origin" = other ]; then unset 'removable[$name]'; fi
		if [ "$manager" = pnpm ] && [ "${sources[$name]:-}" = direct ] && [ "$origin" = peer ]; then continue; fi
		have[$name]=$existing sources[$name]=$origin
		# uv remove --dev removes from the dev group and the legacy list, never from a group the dev group includes.
		if [ "$origin" = direct ] || [ "$origin" = legacy ]; then removable[$name]=1; fi
		if [[ $existing != *';'* ]]; then unconditional[$name]=1; fi
	done <"$present"
	while IFS=$'\t' read -r name spec check; do before[$name]=$spec; done <"$base"
	while IFS=$'\t' read -r name spec check; do
		declared[$name]=1
		if [ -n "$check" ] && [ "${c_enable[$check]:-0}" != 1 ]; then continue; fi
		if [ -z "${have[$name]:-}" ]; then
			plan_add[$lang]+=$spec$'\n'
			plan_lines[$lang]+="added dependency $spec"$'\n'
		elif [ -z "${unconditional[$name]:-}" ]; then
			dependency_conflict "$spec" "${have[$name]}" "the check needs an unconditional dependency"
		elif { [ -n "${before[$name]+set}" ] && [ "${before[$name]}" != "$spec" ]; } ||
			{ [ -z "$from" ] && { dependency_name "$spec" && [ "$dep_raw" != "$spec" ]; }; }; then
			existing=${have[$name]}
			case $manager in
			uv)
				if [ "${sources[$name]}" != direct ] || [ -n "${multiple[$name]:-}" ] ||
					! intersect_uv_requirement "$existing" "$spec"; then
					dependency_conflict "$spec" "$existing" "cannot safely combine the existing requirements"
				fi
				;;
			# pnpm add -D replaces the range, and would move a package out of the project's own dependencies.
			pnpm)
				if pnpm_major_holds "$existing" "$spec"; then continue; fi
				if [ "${sources[$name]}" != direct ]; then
					dependency_conflict "$spec" "$existing" "the project depends on it outside devDependencies"
				fi
				combined=$spec
				;;
			esac
			plan_add[$lang]+=$combined$'\n'
			plan_lines[$lang]+="upgraded dependency $combined"$'\n'
		fi
	done <"$theirs"
	while IFS=$'\t' read -r name spec check; do
		if [ -n "${declared[$name]:-}" ] || [ -n "$check" ] || [ -z "${removable[$name]:-}" ]; then continue; fi
		dependency_name "$spec"
		plan_remove[$lang]+=$dep_raw$'\n'
		plan_lines[$lang]+="removed dependency $dep_raw"$'\n'
	done <"$base"
	plan_lines[$lang]=${plan_lines[$lang]:-}
	plan_lines[$lang]=${plan_lines[$lang]%$'\n'}
	if [ -n "${plan_lines[$lang]}" ] && ! PATH=$caller_path command -v "$manager" >/dev/null; then
		local language=$lang
		if [ "$lang" = typescript ]; then language=javascript; fi
		die "cannot find $manager on the PATH, which adds $lang's development dependencies: turn on" \
			"languages.$language.$manager.enable in devenv.nix"
	fi
}

# apply_dependencies <language>: the changes plan_dependencies found, made with the package manager from the root,
# with the PATH assay was called with. Its output is shown only when it fails, which ends the run with exit 2.
apply_dependencies() {
	local lang=$1 log add=${plan_add[$1]:-} remove=${plan_remove[$1]:-}
	local -a specs names
	[ -n "${plan_lines[$1]:-}" ] || return 0
	preset_manager "$lang"
	tmp_file log
	if [ -n "$add" ]; then
		mapfile -t specs <<<"${add%$'\n'}"
		run_manager "$log" add "${specs[@]}"
	fi
	if [ -n "$remove" ]; then
		mapfile -t names <<<"${remove%$'\n'}"
		run_manager "$log" remove "${names[@]}"
	fi
}

# run_manager <log> <add|remove> <argument>...: one command of the package manager; exit 2 with its output when it
# fails.
run_manager() {
	local log=$1 what=$2 rc=0
	local -a argv
	shift 2
	case $manager in
	uv) argv=(uv "$what" --dev "$@") ;;
	# pnpm add -D and pnpm remove, as devenv runs pnpm install: without a terminal to confirm a purge of node_modules.
	pnpm)
		argv=(pnpm "$what")
		if [ "$what" = add ]; then argv+=(-D); fi
		argv+=(--config.confirmModulesPurge=false "$@")
		;;
	esac
	PATH=$caller_path "${argv[@]}" </dev/null >"$log" 2>&1 || rc=$?
	[ "$rc" -eq 0 ] && return 0
	cat -- "$log" >&2
	unwrite_preset
	if [ "$what" = add ]; then
		die "${argv[*]} failed (exit $rc): check the dependency constraints in $here$manifest and retry assay preset"
	fi
	die "${argv[*]} failed (exit $rc)"
}

# Settings. A version of a language's preset may set keys in the project's manifest, in
# preset/<language>/<version>.manifest.toml: a TOML fragment whose every value that is not a table is one setting
# (Python's: [tool.uv] exclude-newer, the release-age cooldown). `assay preset` merges each one three ways: the base is
# the recorded version's value, theirs the pinned one's, ours the manifest's. A key the repo lacks, or holds at the
# base's value, is set; one the repo set otherwise is kept and shown; one a later version drops stays.

# read_settings <language> <version> <out>: the settings a version's fragment holds, one compact JSON object per line,
# {"path": [<key>...], "value": <value>}. Nothing when the version has no fragment.
read_settings() {
	local file=$presets/$1/$2.manifest.toml json
	: >"$3"
	[ -f "$file" ] || return 0
	toml_json json "$file"
	jq -c 'def leaves($p): to_entries[] | ($p + [.key]) as $q
		| if (.value | type) == "object" then .value | leaves($q) else {path: $q, value} end; leaves([])' \
		<<<"$json" >"$3" || die "cannot read $file"
}

# What plan_settings found to do for each language, one tab-separated line per setting: set or kept, the key's path
# and value as JSON, its table's header line and its own line as TOML, and the repo's line for a kept one (empty when
# it has none); and the lines `assay preset` prints for them.
declare -A settings_plan=() settings_lines=()
# toml_key_jq: jq's key, a TOML key as TOML writes it: bare, or quoted.
toml_key_jq='def key: if test("^[A-Za-z0-9_-]+$") then . else tojson end;'
# shellcheck disable=SC2016 # jq's $variables, not the shell's
settings_jq=$toml_key_jq'
def line($k; $v): ($k | key) + " = " + ($v | tojson);
inputs as $t
| (first($base[] | select(.path == $t.path)) // null) as $b
| (try ($m | getpath($t.path)) catch null) as $ours
| if ($b != null and $b.value == $t.value) or $ours == $t.value then empty
  elif ($b == null and $ours == null) or ($b != null and $ours == $b.value) then "set"
  else "kept" end
| [., ($t.path | tojson), ($t.value | tojson), "[" + ($t.path[:-1] | map(key) | join(".")) + "]",
   line($t.path[-1]; $t.value), if $ours == null then "" else line($t.path[-1]; $ours) end]
| join("\t")'

# plan_settings <language>: what the settings of the language's pinned preset change in the project's manifest,
# worked out before anything is written. Nothing when the recorded version is the pinned one. When the manager reads
# its settings from its own file (uv.toml), that file stands for the manifest's table, and every setting it lacks is to
# set there by hand. Dies when one is to be written and the package manager, which then locks the project, is missing.
plan_settings() {
	local lang=$1 theirs base json config
	preset_manager "$lang"
	[ -n "$manager" ] || return 0
	preset_span "$lang"
	[ "$span_from" != "$span_to" ] || return 0
	tmp_file theirs
	tmp_file base
	read_settings "$lang" "$span_to" "$theirs"
	[ -s "$theirs" ] || return 0
	: >"$base"
	if [ -n "$span_from" ]; then read_settings "$lang" "$span_from" "$base"; fi
	if absent "$manager_config"; then
		toml_json json "$manifest"
	else
		toml_json config "$manager_config"
		json=$(jq -n --argjson c "$config" --argjson t "$manager_table" 'null | setpath($t; $c)') ||
			die "cannot read $manager_config"
	fi
	settings_plan[$lang]=$(jq -n -r --argjson m "$json" --slurpfile base "$base" "$settings_jq" "$theirs") ||
		die "cannot compare $manifest with $lang's preset $span_to"
	if [[ $'\n'${settings_plan[$lang]} == *$'\nset\t'* ]] && absent "$manager_config" &&
		! PATH=$caller_path command -v "$manager" >/dev/null; then
		die "cannot find $manager on the PATH, which locks the project with the settings $lang's preset puts in" \
			"$manifest: turn on languages.$lang.$manager.enable in devenv.nix"
	fi
}

# setting_shown <target> <todo> <ours> <table> <line>: a setting left for a person: its line of output, the repo's
# line (when it has one) and the preset's, and what is left to do.
setting_shown() {
	settings_lines[$lang]+="kept $1"$'\n'
	preset_shown+=$'\n'"--- $1, kept, against $lang's preset $span_to (the + lines are the preset's)"$'\n'
	if [ -n "$3" ]; then preset_shown+="-$3"$'\n'; fi
	preset_shown+="+$4"$'\n'"+$5"$'\n'
	preset_todo+=("$2")
}

# write_setting <table> <line> <path> <value>: the line in place of the key's own line when the manifest's table holds
# the key, under the table's header line when the table lacks it, or with the table at the manifest's end when the
# manifest has none of it, or has it only through the headers of its subtables ([tool.uv.sources], [[tool.uv.index]]).
# Returns 1, leaving the manifest as it was, unless the manifest then reads as before with that one key set.
write_setting() {
	local before after next mode children out
	local -a found
	tmp_file next
	toml_json before "$manifest"
	# The mode, then for a table with no such key the table's own keys, as TOML writes them.
	out=$(jq -r --argjson p "$3" "$toml_key_jq"'
		(try getpath($p[:-1]) catch 0) as $t
		| if $t == null then "append"
		  elif (try getpath($p) catch null) != null then "replace"
		  elif ($t | type) == "object" then "insert", ($t | keys_unsorted[] | key)
		  else "insert" end' <<<"$before") || die "cannot read $manifest"
	mapfile -t found <<<"$out"
	mode=${found[0]}
	children=$(printf '%s\n' "${found[@]:1}")
	# Lines compare without their blanks, and a header line without its comment; a line written takes the CRLF ending
	# of the line it goes beside. The values go through the environment, where awk leaves their backslashes alone.
	table=$1 line=$2 key="${2%% = *}=" mode=$mode children=$children awk '
		BEGIN {
			table = ENVIRON["table"]; line = ENVIRON["line"]; key = ENVIRON["key"]; mode = ENVIRON["mode"]
			n = split(ENVIRON["children"], kids, "\n"); body = substr(table, 2, length(table) - 2)
		}
		{ h = $0; gsub(/[ \t\r]/, "", h); cr = $0 ~ /\r$/ ? "\r" : "" }
		h ~ /^\[/ {
			sub(/#.*/, "", h); inside = (h == table); s = h; sub(/^\[\[?/, "", s)
			for (i = 1; i <= n; i++) {
				if (index(s, body "." kids[i]) == 1 && substr(s, length(body) + length(kids[i]) + 2, 1) ~ /[.\]]/) seen[i] = 1
			}
		}
		!done && inside && mode == "insert" && h == table { print; print line cr; done = 1; next }
		!done && inside && mode == "replace" && index(h, key) == 1 { print line cr; done = 1; next }
		{ print }
		END {
			# A table that only its subtables declare takes a header of its own after them.
			if (mode == "insert" && !done && n > 0) {
				for (i = 1; i <= n; i++) if (!seen[i]) exit
				mode = "append"
			}
			if (mode == "append") { print ""; print table; print line }
		}' "$manifest" >"$next" || die "cannot read $manifest"
	after=$(yq -p toml -o json . "$next" 2>/dev/null) || return 1
	jq -e -n --argjson b "$before" --argjson a "$after" --argjson p "$3" --argjson v "$4" \
		'($b | setpath($p; $v)) == $a' >/dev/null || return 1
	cat -- "$next" >"$manifest" || die "cannot write $manifest"
}

# apply_settings <language>: the settings plan_settings found, from the repo root. Each one to set is written into the
# manifest; when one was, the package manager locks the project with them (uv lock), and its failing puts the manifest
# back as it was and exits 2 with its output. One the repo sets otherwise, one assay cannot write, and every one while
# the manager reads its own file (uv.toml), is shown for a person to set by hand.
apply_settings() {
	local lang=$1 action path value table line ours backup log written='' rc=0 key todo
	[ -n "${settings_plan[$lang]:-}" ] || return 0
	preset_manager "$lang"
	preset_span "$lang"
	tmp_file backup
	cat -- "$manifest" >"$backup" || die "cannot read $manifest"
	while IFS=$'\t' read -r action path value table line ours; do
		key="$manifest $table ${line%% = *}"
		if ! absent "$manager_config"; then
			todo="$manager_config holds $manager's settings, which it reads in place of $manifest's $table: set the + lines"
			setting_shown "$manager_config" "$todo above in it by hand, in its own syntax" "$ours" "$table" "$line"
		elif [ "$action" = kept ]; then
			todo="$key differs from $lang's preset $span_to: set it by hand to the preset's (the + line above), or keep"
			setting_shown "$key" "$todo the repo's" "$ours" "$table" "$line"
		elif write_setting "$table" "$line" "$path" "$value"; then
			settings_lines[$lang]+="set $key = ${line#* = }"$'\n'
			written=1
		else
			todo="assay cannot write $line into $manifest $table, as it writes only under the table's own header line:"
			setting_shown "$manifest $table" "$todo set it by hand" "" "$table" "$line"
		fi
	done <<<"${settings_plan[$lang]}"
	[ -n "$written" ] || return 0
	tmp_file log
	PATH=$caller_path "$manager" lock </dev/null >"$log" 2>&1 || rc=$?
	[ "$rc" -ne 0 ] || return 0
	cat -- "$log" >&2
	cat -- "$backup" >"$manifest" || die "cannot put $manifest back"
	die "$manager lock failed (exit $rc) with the settings $lang's preset $span_to sets in $manifest, so assay put it back" \
		"as it was: make the project lock with them, as $manager's output says, and retry assay preset"
}

# unwrite_preset: remove the files this run wrote where the repo had none, so that a package manager's failure leaves
# the repo without the preset's files, as before the run; a file it merged into stays merged.
unwrite_preset() {
	local f
	for f in "${preset_written[@]}"; do rm -f -- "${root:?}/$f"; done
}

# write_record: recorded into the record, its keys sorted, as jq prints it (which is how oxfmt formats JSON).
write_record() {
	local lang json
	json=$(for lang in "${!recorded[@]}"; do printf '%s\t%s\n' "$lang" "${recorded[$lang]}"; done |
		jq -n -R -S '[inputs | split("\t") | {key: .[0], value: (.[1] | tonumber)}] | from_entries') ||
		die "cannot build $record_file"
	printf '%s\n' "$json" >"$record_file" || die "cannot write $record_file"
}

# enter_preset <language>: the preset's directory (preset_here) as the current directory. Dies when it does not exist.
enter_preset() {
	preset_here "$1"
	[ -d "$root/$here" ] || die "$1's preset writes into ${here%/}, which the repo does not have: create the project" \
		"there first (languages.javascript.directory)"
	cd -- "$root/$here" || die "cannot enter ${here%/}"
}

# assay preset [<language>...]: the pinned preset of each language named, or of every enabled language whose preset
# applies, into the repo: its settings in the manifest (apply_settings), its files (apply_preset), then its development
# dependencies (apply_dependencies), then the versions taken into the record. Exits 0 when everything applied, 1 on a
# conflict, on a kept file or section that differs from the preset, or on a setting left to set by hand.
cmd_preset() {
	local arg lang d
	local -a langs=() known=()
	local -A seen=()
	for arg; do
		case $arg in
		-h | --help)
			usage_text
			finish 0
			;;
		-*) usage_error "unknown option '$arg'" ;;
		*) ;;
		esac
	done
	load_config
	find_repo
	find_presets
	read_record
	for d in "$presets"/*/; do
		d=${d%/}
		d=${d##*/}
		preset_pinned "$d"
		if [ "$pinned" -gt 0 ]; then known+=("$d"); fi
	done
	if [ $# -gt 0 ]; then
		for lang; do
			preset_pinned "$lang"
			[ "$pinned" -gt 0 ] || usage_error "assay has no preset for '$lang'; it has one for: ${known[*]}"
			if [ -z "${seen[$lang]:-}" ]; then langs+=("$lang"); fi
			seen[$lang]=1
		done
	else
		for lang in "${cfg_languages[@]}"; do
			preset_of "$lang"
			lang=$preset_name
			preset_pinned "$lang"
			if [ "$pinned" -eq 0 ] || [ -n "${seen[$lang]:-}" ]; then continue; fi
			seen[$lang]=1
			if preset_applies "$lang"; then langs+=("$lang"); fi
		done
	fi
	if [ ${#langs[@]} -eq 0 ]; then
		echo "no preset to apply: no language this repo's devenv enables has a preset that applies"
		finish 0
	fi
	# Plan before writing: a missing manager or manifest, or a missing scalafmt, leaves the repo untouched. Execution is
	# not transactional. Settings come first, so that the dependencies resolve under them; then a language's files, so
	# that the package manager adds its dependencies under the preset's own configuration of it (pnpm-workspace.yaml's
	# release-age cooldown); its failing removes the files this run wrote (unwrite_preset).
	for lang in "${langs[@]}"; do
		enter_preset "$lang"
		plan_dependencies "$lang"
		plan_settings "$lang"
	done
	cd -- "$root" || die "cannot go back to the repo root"
	for lang in "${langs[@]}"; do
		if [ "$lang" = scala ]; then read_scalafmt; fi
	done
	for lang in "${langs[@]}"; do
		enter_preset "$lang"
		preset_written=()
		apply_settings "$lang"
		apply_preset "$lang"
		apply_dependencies "$lang"
	done
	cd -- "$root" || die "cannot go back to the repo root"
	if [ "$record_changed" = 1 ]; then
		write_record
		preset_lines+=("wrote $record_file")
	fi
	printf '%s\n' "${preset_lines[@]}"
	[ ${#preset_todo[@]} -gt 0 ] || finish 0
	printf '%s' "$preset_shown"
	echo
	printf '%s\n' "${preset_todo[@]}"
	finish 1
}

# The analyzer. `assay findings` runs qlty in the repo itself, with no server: `qlty check`, whose findings qlty keeps to
# the changed lines, and `qlty smells`, which reports every smell of a changed file. qlty runs only what no other
# check runs: radarlint's plugins, for Python and Scala, and smells, for TypeScript, Rust, Python and Scala. The
# built-in `findings` check fails on the new findings among those `assay findings` shows.

# .qlty/qlty.toml, from the configuration's `findings` settings (qlty's own defaults for what it leaves out), with
# radarlint's plugins pointed at $radarlint, an absolute path: qlty runs plugins with an empty PATH, and would
# download its own tools for its own plugin definitions. The rules end the plugin's script as a shell comment: qlty
# keys its cache of radarlint's results by the script, not by radarlint.properties.
IFS= read -r -d '' findings_toml_jq <<'JQ' || true
(.findings // {}) as $f
| (($f.rules // {}) | to_entries | map("\(.key)=\(.value)") | join(" ")) as $rules
| "# Written by assay on every run, from assay.findings: an edit here does not last.",
  "config_version = \"0\"",
  (($f.smells // {}) | to_entries[] | "", "[smells.\(.key)]", "enabled = \(.value.enable)", "threshold = \(.value.threshold)"),
  # One value per repo, not per language: Rust has its own in qlty's defaults.
  (if $f.duplication then "", "[smells.duplication]", "nodes_threshold = \($f.duplication.nodes_threshold)",
     "", "[language.rust]", "smells.duplication.nodes_threshold = \($f.duplication.nodes_threshold)" else empty end),
  (($f.radarlint // [])[] as $language | "radarlint-\($language)" as $plugin
    | "", "[plugins.definitions.\($plugin)]", "file_types = [\($language | tojson)]",
      "config_files = [\"radarlint.properties\"]", "latest_version = \"assay\"", "known_good_version = \"assay\"",
      "", "[plugins.definitions.\($plugin).drivers.lint]",
      "script = \("\($radarlint | @sh) \($language) ${target} # rules: \($rules)" | tojson)",
      "success_codes = [0, 1]", "output = \"stdout\"",
      "output_format = \"sarif\"", "output_missing = \"error\"", "batch = true", "cache_results = true"),
  (($f.radarlint // [])[] | "", "[[plugin]]", "name = \("radarlint-\(.)" | tojson)", "version = \"assay\"")
JQ

# .qlty/configs/radarlint.properties, which radarlint reads from the directory it runs in: qlty links it into the repo
# root while radarlint runs. A rule python:S3776 is radarlint.rules.python.S3776.
radarlint_properties_jq='(.findings.rules // {}) | to_entries[] | "radarlint.rules.\(.key | sub(":"; "."))=\(.value)"'

# What both programs over qlty's SARIF need. A path is a URI there, percent-encoded, non-ASCII characters included.
IFS= read -r -d '' sarif_defs <<'JQ' || true
def utf8_string:
  . as $b | length as $n
  | def code($i):
      if $i >= $n then empty
      else $b[$i] as $c
        | if $c < 128 then $c, code($i + 1)
          elif $c >= 240 then ($c % 8) * 262144 + ($b[$i + 1] % 64) * 4096 + ($b[$i + 2] % 64) * 64 + $b[$i + 3] % 64, code($i + 4)
          elif $c >= 224 then ($c % 16) * 4096 + ($b[$i + 1] % 64) * 64 + $b[$i + 2] % 64, code($i + 3)
          elif $c >= 192 then ($c % 32) * 64 + $b[$i + 1] % 64, code($i + 2)
          else $c, code($i + 1) end
      end;
    [code(0)] | implode;
def hex: ascii_downcase | explode | map(if . >= 97 then . - 87 else . - 48 end) | .[0] * 16 + .[1];
def uri_path:
  if test("%") then [match("%[0-9A-Fa-f]{2}|[^%]|%"; "g").string | if length == 3 then .[1:] | hex else explode[0] end] | utf8_string
  else . end;
def place: .locations[0].physicalLocation;
def path: place.artifactLocation.uri // "" | uri_path;
def line: place.region.startLine // 0;
def last_line: [line, place.region.endLine // 0] | max;
# A linter's finding is about a place in the code; a smell, about a piece of it: a function, a file, a block, an
# expression or a clone.
def about_a_place($run): $run == "lint";
def clone: .ruleId | IN("qlty:identical-code", "qlty:similar-code");
JQ

# The findings on the change as one SARIF log, {"runs": [lint, smells]}, each result marked new or not with SARIF's
# baselineState. A linter'"'"'s finding is new when any of its lines is new code, as qlty keeps them to changed lines. A
# smell is new when the base has no counterpart: the same rule, file (through renames) and function; for a clone'"'"'s
# place, a clone'"'"'s place in the same file, between the same files. So a smell the base has, grown or edited, is not
# new. A nested block or an expression has no function to tell it from another of the file: it is also new when it
# starts on new code. qlty'"'"'s hash of a clone is no identity: a clone grows or
# shrinks to the largest piece of code its places share, so an unrelated edit next to one changes it. With more of one
# counterpart now than at the base, the ones that do not start on new code take the base'"'"'s first.
IFS= read -r -d '' findings_jq <<'JQ' || true
($config[0].findings.rules // {}) as $rules
| $new_code[0] as $new_code | $renames[0] as $renames
| def in_smell_languages: (place.region.sourceLanguage // "") | IN("python", "rust", "scala", "tsx", "typescript");
  def rule_on: ($rules[.ruleId // "" | sub("^[^:]*:"; "")]) != false;
  def new_code($from; $to): path as $p | any($new_code[$p][]?; .[0] <= $to and $from <= .[1]);
  def on_new_code($run): if about_a_place($run) then new_code(line; last_line) else new_code(line; line) end;
  def without_function: .ruleId | IN("qlty:nested-control-flow", "qlty:boolean-logic");
  def function: .message.text // "" | capture("\\(count = [0-9]+\\): (?<name>.*)$").name // "";
  def counterpart($paths):
    path as $p
    | if clone then ["clone", ($paths[$p] // $p),
        ([place, .relatedLocations[]?.physicalLocation] | map(.artifactLocation.uri // "" | uri_path | $paths[.] // .) | unique)]
      else [.ruleId, ($paths[$p] // $p), function] end
    | tojson;
  def results: [.[0].runs[]?.results[]?];
  ($lint | results | map(select(rule_on) | . + {baselineState: (if on_new_code("lint") then "new" else "unchanged" end)}))
    as $lint_results
| ($base | results | map(select(in_smell_languages) | counterpart({}))
    | reduce .[] as $k ({}; .[$k] += 1)) as $base_counts
| ($smells | results | map(select(in_smell_languages)) | to_entries
    | map({i: .key, result: .value, on_new_code: (.value | on_new_code("smells")),
        key: (.value | counterpart($renames))})) as $entries
| (reduce ($entries | group_by(.key)[]) as $group ({};
      ($base_counts[$group[0].key] // 0) as $at_base
      | reduce ($group | sort_by(.on_new_code, (.result | line)) | to_entries[]) as $e (.;
          .[$e.value.i | tostring] = (if $e.key < $at_base then "unchanged" else "new" end)))) as $states
| ($entries
    | map(.result + {baselineState:
        (if .on_new_code and (.result | without_function) then "new" else $states[.i | tostring] end)}))
    as $smells_results
| {"$schema": "https://docs.oasis-open.org/sarif/sarif/v2.1.0/errata01/os/schemas/sarif-schema-2.1.0.json",
   version: "2.1.0",
   runs: [($lint[0].runs[0] + {results: $lint_results}), ($smells[0].runs[0] + {results: $smells_results})]}
JQ

# The text of a findings log: by file, a blank line between files; in a file the lint findings, then the smells, by
# line, as "<path>:<line>: <tool>/<rule>: <message>", a clone followed by its places. With $only_new, the new ones
# only, and nothing at all without any.
IFS= read -r -d '' findings_text_jq <<'JQ' || true
def plural($n; $word): "\($n) \($word)\(if $n == 1 then "" else "s" end)";
def where: "\(.artifactLocation.uri // "" | uri_path):\(.region.startLine)-\(.region.endLine // .region.startLine)";
[.runs | to_entries[] | (if .key == 0 then "lint" else "smells" end) as $run | .key as $order | .value.results[]?
  | {path: path, line: line, order: $order, rule: (.ruleId // "" | sub(":"; "/")), new: (.baselineState == "new"),
     about_a_place: about_a_place($run),
     message: ((.message.text // "" | gsub("[\\r\\n\\t]+"; " "))
       + (if clone then ": " + ([place, .relatedLocations[]?.physicalLocation] | map(where) | join(", ")) else "" end))}]
| if $only_new then map(select(.new)) else . end
| (map(select(.new)) | length) as $new_count
| (group_by(.path)
    | map(sort_by(.order, .line, .rule)
        | map("\(.path):\(.line): \(.rule): \(.message)"
            + if .new or $only_new then "" elif .about_a_place then " (not on new code)" else " (at the base too)" end)
        | join("\n"))
    | join("\n\n")) as $body
| length as $all
| if $only_new then
    if $new_count == 0 then empty
    else $body, "", "\(plural($new_count; "new finding")) on the change: fix each one (assay findings shows them among the rest)"
    end
  elif $all == 0 then "no findings on the change"
  else $body, "", "\(plural($all; "finding")) on the change, "
    + if $new_count == 0 then "none new: the findings check passes"
      else "\($new_count) of them new: the findings check fails on those" end
  end
JQ

radarlint_bin=
tool_missing=
# findings_tools: qlty on the PATH, and radarlint when the configuration runs it, whose absolute path goes in
# radarlint_bin. Returns 1, with the message in tool_missing, when one is missing.
findings_tools() {
	local languages
	if ! command -v qlty >/dev/null; then
		tool_missing="cannot find qlty on the PATH"
		return 1
	fi
	languages=$(jq -r '.findings.radarlint // [] | join(" and ")' "$ASSAY_CONFIG") || die "cannot read $ASSAY_CONFIG"
	[ -n "$languages" ] || return 0
	if ! radarlint_bin=$(command -v radarlint) || ! radarlint_bin=$(readlink -f -- "$radarlint_bin"); then
		tool_missing="cannot find radarlint on the PATH, which the findings run for $languages"
		return 1
	fi
}

# findings_prepare: .qlty/ kept out of git through .git/info/exclude, then .qlty/qlty.toml and
# .qlty/configs/radarlint.properties written from the configuration, as on every run.
findings_prepare() {
	local exclude last
	if git ls-files --error-unmatch -- .qlty/qlty.toml >/dev/null 2>&1; then
		die "the repo tracks .qlty/qlty.toml, which assay writes on every run from assay.findings: move its settings" \
			"there and remove the file from git"
	fi
	exclude=$(git rev-parse --path-format=absolute --git-path info/exclude) || die "cannot find .git/info/exclude"
	if ! grep -qxF .qlty/ "$exclude" 2>/dev/null; then
		# Empty when the file is missing, empty, or ends in a newline.
		last=
		if [ -s "$exclude" ]; then last=$(tail -c 1 "$exclude") || last=; fi
		{
			mkdir -p "$(dirname "$exclude")" &&
				if [ -n "$last" ]; then echo >>"$exclude"; fi &&
				echo .qlty/ >>"$exclude"
		} || die "cannot add .qlty/ to $exclude"
	fi
	mkdir -p .qlty/configs || die "cannot create .qlty/configs"
	jq -r --arg radarlint "$radarlint_bin" "$findings_toml_jq" "$ASSAY_CONFIG" >.qlty/qlty.toml ||
		die "cannot write .qlty/qlty.toml"
	jq -r "$radarlint_properties_jq" "$ASSAY_CONFIG" >.qlty/configs/radarlint.properties ||
		die "cannot write .qlty/configs/radarlint.properties"
}

# run_qlty <out> <what> <dir> <arg>...: qlty with its arguments, from <dir>, with telemetry off and no update check;
# its SARIF log goes to <out>. A failure, or anything but a SARIF log, is exit 2 with qlty's own message.
run_qlty() {
	local out=$1 what=$2 dir=$3 err rc=0
	shift 3
	tmp_file err
	(
		cd "$dir" || exit 2
		# Elsewhere than in the repo, git's variables would name the repo instead.
		if [ "$dir" != . ]; then unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE; fi
		QLTY_TELEMETRY=off exec qlty --no-upgrade-check "$@"
	) >"$out" 2>"$err" || rc=$?
	if [ "$rc" -eq 0 ] && jq -e '.runs | type == "array"' "$out" >/dev/null 2>&1; then return 0; fi
	{
		grep -v '^[[:space:]]*$' "$err" | tail -n 20
		jq -r '.runs[]?.invocations[]?.toolExecutionNotifications[]?.message.text' "$out" 2>/dev/null
	} >&2
	if [ "$rc" -ne 0 ]; then die "$what failed (exit $rc)"; fi
	die "$what printed no SARIF log"
}

# findings_base_smells <out> <path>...: qlty's smells about those files of the base, in a copy of the base's tree
# (qlty needs a git repository: an empty one will do). A path the base does not have is left out.
findings_base_smells() {
	local out=$1 index copy p
	local -a present=()
	shift
	tmp_file index
	tmp_file copy -d
	rm -f -- "$index"
	GIT_INDEX_FILE=$index git read-tree "$base_sha" || die "cannot read the tree of the base $base_sha"
	GIT_INDEX_FILE=$index git checkout-index -a -f --prefix="$copy/" || die "cannot copy the base's tree to $copy"
	for p in "$@"; do
		if [ -f "$copy/$p" ] && [ ! -L "$copy/$p" ]; then present+=("$p"); fi
	done
	if [ ${#present[@]} -eq 0 ]; then
		echo '{"runs": []}' >"$out"
		return 0
	fi
	env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git -C "$copy" init --quiet || die "cannot create a repository in $copy"
	{ mkdir -p "$copy/.qlty" && cp .qlty/qlty.toml "$copy/.qlty/qlty.toml"; } || die "cannot write $copy/.qlty/qlty.toml"
	run_qlty "$out" "qlty smells at the base" "$copy" smells --sarif --quiet -- "${present[@]}"
}

# findings_sarif <out>: the findings on the change, as findings_jq writes them, to <out>.
findings_sarif() {
	local out=$1 diff new renames lint smells base paths p
	local -a base_paths=()
	tmp_file diff
	tmp_file new
	tmp_file renames
	tmp_file lint
	tmp_file smells
	tmp_file base
	tmp_file paths
	findings_prepare
	change_diff "$base_sha" >"$diff"
	new_code_json "$diff" >"$new"
	renames_json "$diff" >"$renames"
	run_qlty "$lint" "qlty check" . check --upstream "$base_sha" --sarif --no-progress --no-fail --no-formatters \
		--level note
	run_qlty "$smells" "qlty smells" . smells --upstream "$base_sha" --sarif --quiet
	# The base's paths of the files whose smells need a counterpart.
	jq -j --slurpfile renames "$renames" \
		"$sarif_defs"'[.runs[]?.results[]? | path] | unique[] | ($renames[0][.] // .) + "\u0000"' "$smells" >"$paths" ||
		die "cannot read qlty's smells"
	while IFS= read -r -d '' p; do base_paths+=("$p"); done <"$paths"
	if [ ${#base_paths[@]} -gt 0 ]; then
		findings_base_smells "$base" "${base_paths[@]}"
	else
		echo '{"runs": []}' >"$base"
	fi
	jq -n --slurpfile config "$ASSAY_CONFIG" --slurpfile lint "$lint" --slurpfile smells "$smells" \
		--slurpfile base "$base" --slurpfile new_code "$new" --slurpfile renames "$renames" "$sarif_defs$findings_jq" >"$out" ||
		die "cannot match the findings against the base"
}

# findings_run <exit>: the findings on the change, as findings_sarif writes them, in the file findings_log names. A
# missing tool ends the run with that exit code and the tool's name.
findings_log=
findings_run() {
	load_config
	find_repo
	resolve_base
	if ! findings_tools; then
		echo "assay: $tool_missing" >&2
		finish "$1"
	fi
	tmp_file findings_log
	findings_sarif "$findings_log"
}

cmd_findings() {
	local sarif=0 arg
	local -a rest=()
	for arg in "$@"; do
		case $arg in
		--sarif) sarif=1 ;;
		-h | --help)
			usage_text
			finish 0
			;;
		*) rest+=("$arg") ;;
		esac
	done
	parse_base_option findings "${rest[@]}"
	findings_run 2
	if [ "$sarif" = 1 ]; then
		jq . "$findings_log" || die "cannot print the SARIF log"
	else
		jq -r --argjson only_new false "$sarif_defs$findings_text_jq" "$findings_log" || die "cannot print the findings"
	fi
	finish 0
}

builtin_findings() {
	local text
	parse_base_option findings "$@"
	findings_run 127
	text=$(jq -r --argjson only_new true "$sarif_defs$findings_text_jq" "$findings_log") || die "cannot print the findings"
	[ -n "$text" ] || finish 0
	printf '%s\n' "$text"
	finish 1
}

# The marker that opens each placeholder `assay rule new` writes: "<fill in: what goes here>".
rule_placeholder='<fill in:'

# sg_load: the root's sgconfig.yml as compact JSON, in sg_json. Returns 1, with yq's error on one line in sg_error, when
# it cannot be read as YAML.
sg_json=
sg_error=
sg_load() {
	command -v yq >/dev/null || die "cannot find yq on the PATH"
	if ! sg_json=$(yq -o=json -I=0 '.' sgconfig.yml 2>&1); then
		sg_error=${sg_json//$'\n'/ }
		return 1
	fi
}

# sg_dirs <rules|tests|all>: the directories sgconfig.yml names (sg_load first), NUL-terminated, in its order: its
# ruleDirs, its testConfigs' testDir, or every one of those and its utilDirs.
sg_dirs() {
	# shellcheck disable=SC2016 # jq's program, not the shell's
	jq -j -n --arg kind "$1" 'def names: if type == "array" then .[] | select(type == "string" and length > 0) else empty end;
		input | (if $kind == "tests" then empty else (try .ruleDirs catch null) | names end),
			(if $kind == "all" then (try .utilDirs catch null) | names else empty end),
			(if $kind == "rules" then empty else [(try .testConfigs[] catch empty) | try .testDir catch null] | names end)
		| . + "\u0000"' <<<"$sg_json" || die "cannot read the directories sgconfig.yml names"
}

# root_relative <path>: the path relative to the repo root (the current directory) when it lies inside the repo, else
# absolute.
root_relative() {
	local abs
	abs=$(realpath -m -s -- "$1") || die "cannot resolve $1"
	case $abs in
	"$root") echo . ;;
	"$root"/*) echo "${abs#"$root"/}" ;;
	*) echo "$abs" ;;
	esac
}

# sg_grep <out> <pattern> <pathspec>...: the lines that hold the fixed string, in the files git sees (tracked, or
# untracked but not ignored; binary files left out), as <path>:<line>:<text>, into <out>. Every option that a user's
# configuration could change is fixed. Returns 1 when no line does.
sg_grep() {
	local out=$1 pattern=$2 rc=0
	shift 2
	git -c core.quotePath=false grep --untracked -I -n -F --full-name --no-color --no-column --no-recurse-submodules \
		--no-textconv -e "$pattern" -- "$@" >"$out" || rc=$?
	case $rc in
	0 | 1) return "$rc" ;;
	*) die "cannot search the working tree for $pattern" ;;
	esac
}

# sg_run <ast-grep argument>...: print the command, then run it with its output on stdout; returns its exit code.
sg_run() {
	local arg shown="\$ ast-grep" rc=0
	for arg in "$@"; do shown+=" $(shell_word "$arg")"; done
	echo "$shown"
	ast-grep "$@" 2>&1 || rc=$?
	return "$rc"
}

# ast-grep: the repo's ast-grep rules (sgconfig.yml at the root, whatever directories it names) and the rule packs the
# configuration turns on (rulePacks, each an ast-grep project of its own, scanning the repo from its root), in three
# steps, in order:
# 1. a plain text search of the files git sees, for ast-grep-ignore outside the rule directories (a bare one on a line
#    also silences a rule written to forbid it, so exceptions live in the rule's own file), and for the placeholders
#    of `assay rule new` inside them;
# 2. `ast-grep test --skip-snapshot-tests` (snapshots only restate the message, and ast-grep test fails without them);
# 3. `ast-grep scan`, which exits 1 on an error finding.
# Every step runs, so that one run shows every failure, but a placeholder ends the check after the first: the rule is
# not written yet, and ast-grep would take its placeholder pattern for code. ast-grep's own errors (a rule it cannot
# read, a missing rule directory) fail the step they happen in.
builtin_ast_grep() {
	local has_config=0 hits dirs count d i config ignores=0 placeholders=0 tests_failed=0 scan_failed=0 all_inside=0
	local -a excluded=() inside=()
	[ $# -eq 0 ] || usage_error "ast-grep takes no argument"
	load_config
	find_repo
	if [ -f sgconfig.yml ]; then has_config=1; fi
	if [ "$has_config" = 0 ] && [ ${#pack_names[@]} -eq 0 ]; then finish 0; fi
	if ! command -v ast-grep >/dev/null; then
		echo "assay: cannot find ast-grep on the PATH" >&2
		finish 127
	fi

	# 1. The plain text search, outside and inside the rule directories that lie in the repo.
	tmp_file hits
	if [ "$has_config" = 1 ]; then
		if ! sg_load; then
			echo "sgconfig.yml cannot be read as YAML: $sg_error"
			finish 1
		fi
		tmp_file dirs
		sg_dirs all >"$dirs"
		while IFS= read -r -d '' d; do
			d=$(root_relative "$d")
			case $d in
			/*) continue ;;
			.) all_inside=1 ;;
			esac
			excluded+=(":(top,exclude,literal)$d")
			inside+=(":(top,literal)$d")
		done <"$dirs"
	fi
	if [ "$all_inside" = 0 ] && sg_grep "$hits" ast-grep-ignore . "${excluded[@]}"; then
		cat "$hits"
		count=$(wc -l <"$hits")
		if [ "$count" -eq 1 ]; then echo -n "1 line with"; else echo -n "$count lines with"; fi
		echo " ast-grep-ignore outside the rule directories: remove each one. An exception lives in the rule's own file" \
			"(its ignores, or a not: clause in its rule), where a review sees it; an ast-grep-ignore also silences a rule" \
			"written to forbid it."
		ignores=1
	fi
	if [ ${#inside[@]} -gt 0 ] && sg_grep "$hits" "$rule_placeholder" "${inside[@]}"; then
		cat "$hits"
		count=$(wc -l <"$hits")
		if [ "$count" -eq 1 ]; then echo -n "1 placeholder"; else echo -n "$count placeholders"; fi
		echo " of assay rule new left in the rules and their tests: fill each one in, as the comment above its field says."
		placeholders=1
	fi
	[ "$placeholders" = 0 ] || finish 1

	# 2. The rules' tests: the repo's, then each pack's.
	if [ "$has_config" = 1 ]; then sg_run test --skip-snapshot-tests --color never || tests_failed=1; fi
	for i in "${!pack_names[@]}"; do
		sg_run test -c "${pack_dirs[$i]}/sgconfig.yml" --skip-snapshot-tests --color never || tests_failed=1
	done
	if [ "$tests_failed" = 1 ]; then
		echo "ast-grep test failed: each rule reports its invalid cases and none of its valid ones; fix the rule or its tests."
	fi

	# 3. The scan: the repo's rules, then each pack's.
	if [ "$has_config" = 1 ] && ! sg_run scan --color never; then
		echo "ast-grep scan found code a rule forbids: fix each finding; \`ast-grep scan -U\` applies a rule's fix:," \
			"where it has one."
		scan_failed=1
	fi
	for i in "${!pack_names[@]}"; do
		if ! sg_run scan -c "${pack_dirs[$i]}/sgconfig.yml" --color never; then
			config=$(shell_word "${pack_dirs[$i]}/sgconfig.yml")
			echo "ast-grep scan found code a rule forbids: fix each finding;" \
				"\`ast-grep scan -c $config -U\` applies a pack rule's fix:, where it has one."
			scan_failed=1
		fi
	done
	if [ "$ignores$tests_failed$scan_failed" = 000 ]; then finish 0; fi
	finish 1
}

# tla: TLC over the repo's TLA+ models: each configuration tla/<Name>.cfg that git sees (tracked, or untracked but not
# ignored) against tla/<Name>.tla, one after another in name order, every one run so that one run shows every failure.
# One worker and a pinned fingerprint polynomial keep the result and a violation's trace the same from run to run.
# Nothing is written into the tree: TLC's states go to <git-dir>/assay/tla (-metadir), emptied first, where TLC leaves
# them after a violation; Java's temporary files, where TLC unpacks its standard modules, to its tmp/; and
# -noGenerateSpecTE keeps TLC from writing a trace module beside the spec. Any non-zero exit of TLC fails the check
# (12 an invariant violated, 11 a deadlock, 150 and 151 parse and configuration errors), its trace in the output.
builtin_tla() {
	# fp: which of TLC's fingerprint polynomials (-fp) every run uses.
	local dir list cfg spec rc fp=0
	local -a cfgs=() failures=()
	[ $# -eq 0 ] || usage_error "tla takes no argument"
	find_repo
	if ! command -v tlc >/dev/null; then
		echo "assay: cannot find tlc on the PATH" >&2
		finish 127
	fi
	dir=$gitdir/assay/tla
	rm -rf "${dir:?}"
	mkdir -p "$dir/tmp" || die "cannot create $dir"
	tmp_file list
	git ls-files -z --cached --others --exclude-standard --deduplicate -- ':(top,glob)tla/*.cfg' >"$list" ||
		die "cannot list the working tree"
	LC_ALL=C sort -z -o "$list" "$list" || die "cannot sort $list"
	while IFS= read -r -d '' cfg; do
		if [ -f "$cfg" ]; then cfgs+=("$cfg"); fi
	done <"$list"
	if [ ${#cfgs[@]} -eq 0 ]; then
		echo "no tla/*.cfg to check"
		finish 0
	fi
	for cfg in "${cfgs[@]}"; do
		spec=${cfg%.cfg}.tla
		if [ ! -f "$spec" ]; then
			failures+=("$cfg: no $spec beside it")
			continue
		fi
		echo "\$ tlc -workers 1 -fp $fp -noGenerateSpecTE -metadir $dir -config $cfg $spec"
		rc=0
		JDK_JAVA_OPTIONS="${JDK_JAVA_OPTIONS:+$JDK_JAVA_OPTIONS }-Djava.io.tmpdir=$dir/tmp" \
			tlc -workers 1 -fp "$fp" -noGenerateSpecTE -metadir "$dir" -config "$cfg" "$spec" </dev/null 2>&1 ||
			rc=$?
		echo
		if [ "$rc" -ne 0 ]; then failures+=("$cfg: TLC exit $rc"); fi
	done
	[ ${#failures[@]} -gt 0 ] || finish 0
	printf '%s\n' "${failures[@]}"
	if [ ${#cfgs[@]} -eq 1 ]; then
		echo "1 of 1 TLA+ configuration failed"
	else
		echo "${#failures[@]} of ${#cfgs[@]} TLA+ configurations failed"
	fi
	finish 1
}

# lean: the repo's Lean proofs, a Lake package in lean/, in four steps run from lean/, each run whatever the others
# found, so that one run shows every failure:
#   1. build: `lake build --wfail`, which fails on a false theorem and on a `sorry` (a warning --wfail fails);
#   2. axioms: `lake check`, Lean's own audit since 4.35.0, which builds and exports the package's default targets in
#      a bubblewrap sandbox, replays them through the kernel and fails on any axiom but propext, Classical.choice and
#      Quot.sound: an axiom of the package's own, native_decide's Lean.ofReduceBool, a hidden sorry. Its replay takes
#      a minute or more whatever the package's size (it replays Lean's core too), so a pass is kept in
#      lean/.lake/assay-check, keyed by Lean's version and the content of the files git sees under lean/ but
#      lean/vectors/, and a later run with the same key prints the kept output instead of running it again;
#   3. vectors: `lake exe vectors <git-dir>/assay/lean/vectors`, whose files must be the same, byte for byte and as a
#      set, as those git sees in lean/vectors/;
#   4. links: each `-- assay: abstracts <path>` line of a module names a file git sees, which names the module back
#      (`assay: proved in lean/<module path>.lean`, in a comment of its own syntax); each such comment outside lean/
#      names a module that abstracts that file; a module with an abstracts line has its vectors file, and each vectors
#      file is named by some file git sees outside lean/, the host test that replays it.
# Lean 4.35.0 or later, for lake check: an older one fails the check, naming its version. Nothing is written into the
# tree but lean/.lake/, which git must ignore (the build steps are skipped when it does not, and the check fails).
# <git-dir>/assay/lean is emptied first. Lake's progress lines, which carry timings and say "Built" on one run and
# "Replayed" on the next, and its trace lines are left out of the log, so that the same tree gives the same log. The
# last lines name each failing step with what failed, then each failing module.
lean_min_minor=35
lean_check_scheme="assay lean check 1"

# lean_module <path>: the module of a file under lean/: lean/Proofs/Version.lean is Proofs.Version.
lean_module() {
	local m=${1#lean/}
	m=${m%.lean}
	echo "${m//\//.}"
}

# lean_quiet <file>: a Lake command's output without its progress and trace lines.
lean_quiet() {
	LC_ALL=C grep -v -E '^(trace: |(✔|✖|⚠|ℹ) \[[0-9]+/[0-9]+\] )' "$1" || true
}

# lean_visible <list> <pathspec>...: the files git sees (tracked, or untracked but not ignored) that match, in name
# order, NUL-terminated, into <list>.
lean_visible() {
	local list=$1 f
	shift
	git ls-files -z --cached --others --exclude-standard --deduplicate -- "$@" >"$list.all" ||
		die "cannot list the working tree"
	LC_ALL=C sort -z -o "$list.all" "$list.all" || die "cannot sort $list.all"
	: >"$list"
	while IFS= read -r -d '' f; do
		if [ -f "$f" ]; then printf '%s\0' "$f" >>"$list"; fi
	done <"$list.all"
	rm -f -- "$list.all"
}

# lean_sees <path>: git sees the file at <path>.
lean_sees() {
	local out
	[ -f "$1" ] || return 1
	out=$(git ls-files --cached --others --exclude-standard -- ":(top,literal)$1") || return 1
	[ -n "$out" ]
}

builtin_lean() {
	local dir list out rc version key keep f m p name line hit
	local -a failures=() modules=() names=()
	declare -A failing=() abstracts=() generated=() committed=()
	[ $# -eq 0 ] || usage_error "lean takes no argument"
	find_repo
	if ! command -v lake >/dev/null; then
		echo "assay: cannot find lake on the PATH" >&2
		finish 127
	fi
	if [ ! -f lean/lakefile.toml ] && [ ! -f lean/lakefile.lean ]; then
		echo "no lean/lakefile.* to check"
		finish 0
	fi
	out=$(lake --version 2>&1 </dev/null) || true
	if ! [[ $out =~ Lean\ version\ ([0-9]+)\.([0-9]+)\.([0-9]+) ]]; then
		echo "cannot read Lean's version from lake --version: $out"
		finish 1
	fi
	version=${BASH_REMATCH[1]}.${BASH_REMATCH[2]}.${BASH_REMATCH[3]}
	if [ "${BASH_REMATCH[1]}" -lt 4 ] || { [ "${BASH_REMATCH[1]}" -eq 4 ] && [ "${BASH_REMATCH[2]}" -lt "$lean_min_minor" ]; }; then
		echo "Lean $version found: the lean check needs Lean 4.$lean_min_minor.0 or later, for lake check"
		finish 1
	fi
	dir=$gitdir/assay/lean
	rm -rf "${dir:?}"
	mkdir -p "$dir" || die "cannot create $dir"

	tmp_file list
	lean_visible "$list" ':(top,glob)lean/**/*.lean'
	while IFS= read -r -d '' f; do modules+=("$f"); done <"$list"

	rc=0
	git check-ignore -q lean/.lake || rc=$?
	if [ "$rc" -gt 1 ]; then die "cannot ask git whether lean/.lake is ignored"; fi
	if [ "$rc" -eq 1 ]; then
		failures+=("lean/.lake is not ignored: lean/.gitignore needs the line /.lake, as lake new writes it")
		echo "lean/.lake is not ignored by git: the build, lake check and lake exe vectors, which write there, are skipped"
		echo
	else
		if [ ! -f lean/lake-manifest.json ]; then
			failures+=("no lean/lake-manifest.json: the build writes it; commit it")
		fi

		# 1. The build.
		echo "\$ lake build --wfail"
		rc=0
		(cd lean && lake build -q --wfail) </dev/null >"$dir/build.out" 2>&1 || rc=$?
		lean_quiet "$dir/build.out"
		echo
		if [ "$rc" -ne 0 ]; then
			failures+=("build: lake build --wfail exit $rc")
			# Lake names each target that failed: "- Proofs.Version", or "- Proofs.Version:c.o".
			sed -n 's/^- \([^ ]*\)$/\1/p' "$dir/build.out" >"$dir/targets" || die "cannot read $dir/build.out"
			while IFS= read -r m; do failing[${m%%:*}]=1; done <"$dir/targets"
		fi

		# 2. The axioms.
		key=$(
			{
				echo "$lean_check_scheme"
				lake --version 2>&1 </dev/null
				lean_visible "$dir/key.list" ':(top)lean/' ':(top,exclude)lean/vectors/'
				xargs -0 -r sha256sum -- <"$dir/key.list"
			} | sha256sum
		) || die "cannot hash lean/"
		key=${key%% *}
		keep=lean/.lake/assay-check
		echo "\$ lake check"
		line=
		if [ -f "$keep" ]; then read -r line <"$keep" || true; fi
		if [ "$line" = "$key" ]; then
			tail -n +2 "$keep"
		else
			rc=0
			(cd lean && lake check) </dev/null >"$dir/check.out" 2>&1 || rc=$?
			# The axioms it lists come in no fixed order.
			lean_quiet "$dir/check.out" | awk '
				/^Uses axioms: / {
					n = split(substr($0, 14), a, ", ")
					for (i = 2; i <= n; i++) { v = a[i]; for (j = i - 1; j >= 1 && a[j] > v; j--) a[j + 1] = a[j]; a[j + 1] = v }
					s = a[1]; for (i = 2; i <= n; i++) s = s ", " a[i]
					print "Uses axioms: " s; next
				}
				{ print }' >"$dir/check.txt"
			cat "$dir/check.txt"
			if [ "$rc" -eq 0 ]; then
				if [ -d lean/.lake ]; then { echo "$key" && cat "$dir/check.txt"; } >"$keep" || die "cannot write $keep"; fi
			elif [ "$rc" -eq 2 ]; then
				failures+=("axioms: lake check could not start (exit 2): its message is above")
			else
				failures+=("axioms: lake check exit $rc")
				# "error: Axiom 'everything_holds' is not permitted; it is used by 'cmp_lt_of_any'": the module that
				# declares the theorem, by its last name.
				sed -n "s/.*it is used by '\\([^']*\\)'.*/\\1/p" "$dir/check.txt" >"$dir/theorems" ||
					die "cannot read $dir/check.txt"
				while IFS= read -r name; do
					name=${name##*.}
					for f in "${modules[@]}"; do
						if grep -q -E "(theorem|lemma|def|abbrev|instance)[[:space:]]+([^[:space:]]*\.)?$name([[:space:]]|$)" "$f"; then
							failing[$(lean_module "$f")]=1
						fi
					done
				done <"$dir/theorems"
			fi
		fi
		echo

		# 3. The vectors.
		echo "\$ lake exe vectors $dir/vectors"
		rc=0
		(cd lean && lake -q exe vectors "$dir/vectors") </dev/null >"$dir/vectors.out" 2>&1 || rc=$?
		lean_quiet "$dir/vectors.out"
		if [ "$rc" -ne 0 ]; then
			failures+=("vectors: lake exe vectors exit $rc")
		else
			if [ -d "$dir/vectors" ]; then
				find "$dir/vectors" -type f -print0 >"$dir/generated" || die "cannot list $dir/vectors"
				while IFS= read -r -d '' f; do generated[${f#"$dir/vectors/"}]=1; done <"$dir/generated"
			fi
			lean_visible "$list" ':(top)lean/vectors/'
			while IFS= read -r -d '' f; do committed[${f#lean/vectors/}]=1; done <"$list"
			printf '%s\n' "${!generated[@]}" "${!committed[@]}" >"$dir/names"
			LC_ALL=C sort -u -o "$dir/names" "$dir/names" || die "cannot sort $dir/names"
			mapfile -t names <"$dir/names"
			for name in "${names[@]}"; do
				[ -n "$name" ] || continue
				m=
				if [ -z "${generated[$name]:-}" ]; then
					failures+=("vectors: lean/vectors/$name is extra: no reference writes it")
				elif [ -z "${committed[$name]:-}" ]; then
					failures+=("vectors: lean/vectors/$name is missing")
					m=1
				elif ! cmp -s -- "$dir/vectors/$name" "lean/vectors/$name"; then
					failures+=("vectors: lean/vectors/$name is stale: the reference computes other vectors")
					diff -- "lean/vectors/$name" "$dir/vectors/$name" | head -n 10 || true
					m=1
				fi
				if [ -n "$m" ]; then
					for f in "${modules[@]}"; do
						if [ "${f##*/}" = "${name%.jsonl}.lean" ]; then failing[$(lean_module "$f")]=1; fi
					done
				fi
			done
			if [ ${#failures[@]} -gt 0 ] && [[ ${failures[-1]} == vectors:* ]]; then
				echo "regenerate them: cd lean && rm -rf vectors && lake exe vectors vectors"
			fi
		fi
		echo
	fi

	# 4. The links.
	echo "links"
	for f in "${modules[@]}"; do
		abstracts[$f]=
		sed -n 's/^--[[:space:]]*assay: abstracts[[:space:]]\{1,\}//p' "$f" >"$dir/abstracts" || die "cannot read $f"
		while IFS= read -r p; do
			p=${p%"${p##*[![:space:]]}"}
			abstracts[$f]+="$p"$'\n'
			if ! lean_sees "$p"; then
				failures+=("links: $f abstracts $p, which is not a file git sees")
				failing[$(lean_module "$f")]=1
			elif ! grep -q -F -- "assay: proved in $f" "$p"; then
				failures+=("links: $p does not name $f back (a comment holding \`assay: proved in $f\`)")
				failing[$(lean_module "$f")]=1
			fi
		done <"$dir/abstracts"
		if [ -n "${abstracts[$f]}" ]; then
			name=${f##*/}
			name=lean/vectors/${name%.lean}.jsonl
			if ! lean_sees "$name"; then
				failures+=("links: $f abstracts code but has no vectors file, $name")
				failing[$(lean_module "$f")]=1
			fi
		fi
	done
	# Each `assay: proved in` comment outside lean/: git grep prints "<file>\0<line>\0<match>".
	while IFS= read -r -d '' f && IFS= read -r -d '' line && IFS= read -r hit; do
		m=${hit#assay: proved in }
		if [ -z "${abstracts[$m]+set}" ]; then
			failures+=("links: $f:$line names $m, which is not a module git sees")
		elif [[ $'\n'${abstracts[$m]} != *$'\n'"$f"$'\n'* ]]; then
			failures+=("links: $f:$line names $m, which does not abstract $f (no \`-- assay: abstracts $f\` line)")
			failing[$(lean_module "$m")]=1
		fi
	done < <(git grep --untracked -I -z -n -o -E 'assay: proved in lean/[^[:space:]]+\.lean' -- ':(top)' \
		':(top,exclude)lean/' || true)
	# Each vectors file is named outside lean/, by the host test that replays it.
	lean_visible "$list" ':(top)lean/vectors/'
	while IFS= read -r -d '' f; do
		if ! git grep --untracked -I -q -F -e "$f" -- ':(top)' ':(top,exclude)lean/'; then
			failures+=("links: $f is named by no file outside lean/: no host test replays it")
			name=${f##*/}
			for m in "${modules[@]}"; do
				if [ "${m##*/}" = "${name%.jsonl}.lean" ]; then failing[$(lean_module "$m")]=1; fi
			done
		fi
	done <"$list"
	echo

	if [ ${#failures[@]} -eq 0 ]; then
		echo "every step passed: build, axioms, vectors, links"
		finish 0
	fi
	printf '%s\n' "${failures[@]}"
	if [ ${#failing[@]} -gt 0 ]; then printf 'failing module: %s\n' "${!failing[@]}" | LC_ALL=C sort; fi
	finish 1
}

cmd_builtin() {
	[ $# -ge 1 ] || usage_error "builtin needs the name of a built-in check"
	local check=$1
	shift
	case $check in
	agents-md) builtin_agents_md "$@" ;;
	ast-grep) builtin_ast_grep "$@" ;;
	commit-trailers) builtin_commit_trailers "$@" ;;
	gitleaks) builtin_gitleaks "$@" ;;
	osv-scanner) builtin_osv_scanner "$@" ;;
	cargo-deny-advisories) builtin_cargo_deny_advisories "$@" ;;
	mutation) builtin_mutation "$@" ;;
	preset) builtin_preset "$@" ;;
	suppressions) builtin_suppressions "$@" ;;
	findings) builtin_findings "$@" ;;
	tla) builtin_tla "$@" ;;
	lean) builtin_lean "$@" ;;
	*) usage_error "no built-in check named '$check'" ;;
	esac
}

# assay rule new: the scaffold of an ast-grep rule, in ast-grep's own layout, whose placeholders fail the ast-grep
# check until they are filled in. Only ast-grep rules: a native rule is a line in its tool's configuration, and a
# guard rule a Nix entry.

# A shell script's shebang: sh, bash, dash, ksh or bats, by path or through env.
shebang_re='^#![[:space:]]*[^[:space:]]*/(env[[:space:]]+(-[^[:space:]]+[[:space:]]+)*)?((ba|da|k)?sh|bats)([[:space:]]|$)'

# lang_of_file <path>: the ast-grep language of a file, in lowercase: bash for a script whose name has no extension and
# whose shebang names a shell, else the one ast-grep parses it as (by its extension, or the languageGlobs of the
# sgconfig.yml it finds); nothing when it has none.
lang_of_file() {
	local first="" out
	if [[ ${1##*/} != ?*.* ]]; then
		IFS= read -r first <"$1" || true
		if [[ $first =~ $shebang_re ]]; then
			echo bash
			return 0
		fi
	fi
	# Any node matches $A, and the first match names the language; the file holds at least one non-blank line.
	# shellcheck disable=SC2016 # ast-grep's metavariable $A, not the shell's
	out=$(ast-grep run -p '$A' --json=stream -- "$1" 2>/dev/null | head -n 1) || true
	jq -r '.language // empty | ascii_downcase' <<<"$out" 2>/dev/null || true
}

# from_case <file> <first> <last>: lines <first> to <last> of the file as the first item of a YAML list, indented by
# two: dedented by the whitespace they all start with, trailing whitespace cut, as a block scalar; or as a quoted
# string when the first line still starts with whitespace (a block scalar would take it for indentation) or a line
# holds a control character other than a tab. Dies when the file is shorter, or the lines are blank.
from_case() {
	local file=$1 first=$2 last=$3 text line range quoted
	# shellcheck disable=SC2016 # awk's $0, not the shell's
	text=$(LC_ALL=C awk -v first="$first" -v last="$last" '
    NR >= first && NR <= last { sub(/[ \t]+$/, ""); line[++n] = $0 }
    END {
      if (NR < last) { print NR; exit 3 }
      for (i = 1; i <= n; i++) if (line[i] != "") { match(line[i], /^[ \t]*/); ws = substr(line[i], 1, RLENGTH)
        if (!have++) prefix = ws; else { j = 0; while (j < length(prefix) && substr(prefix, j + 1, 1) == substr(ws, j + 1, 1)) j++; prefix = substr(prefix, 1, j) } }
      if (!have) exit 4
      for (i = 1; i <= n; i++) print (line[i] == "") ? "" : substr(line[i], length(prefix) + 1)
    }' "$file") || {
		case $? in
		3) die "--from: $file has $text lines, not $last" ;;
		4)
			if [ "$first" = "$last" ]; then range="line $first of $file is"; else range="lines $first-$last of $file are"; fi
			die "--from: $range blank"
			;;
		*) die "--from: cannot read $file" ;;
		esac
	}
	if [[ $text =~ ^[[:space:]] ]] || LC_ALL=C grep -q '[[:cntrl:]]' <<<"${text//$'\t'/ }"; then
		quoted=$(jq -Rs . <<<"$text") || die "--from: cannot quote the lines of $file"
		printf '  - %s\n' "$quoted"
	else
		printf '  - |\n'
		while IFS= read -r line; do
			if [ -z "$line" ]; then echo; else printf '    %s\n' "$line"; fi
		done <<<"$text"
	fi
}

# first_dir <rules|tests>: the first directory of that kind sgconfig.yml names (sg_load first), relative to the root
# when it lies inside the repo; nothing when it names none.
first_dir() {
	local list d
	tmp_file list
	sg_dirs "$1" >"$list"
	if IFS= read -r -d '' d <"$list"; then root_relative "$d"; fi
}

# rule_new <argument>...: `assay rule new`. Writes the scaffold and prints the paths it created, relative to the
# directory it was called from.
rule_new() {
	local name="" lang="" lang_set=0 from="" from_set=0 file="" first="" last="" case_file rule_dir test_dir d f hit list
	local caller_dir dirs
	local -a created=()
	caller_dir=$(pwd -P) || die "cannot read the current directory"
	while [ $# -gt 0 ]; do
		case $1 in
		--lang)
			[ $# -ge 2 ] || usage_error "--lang needs a language"
			lang=$2 lang_set=1
			shift
			;;
		--lang=*) lang=${1#--lang=} lang_set=1 ;;
		--from)
			[ $# -ge 2 ] || usage_error "--from needs <file>:<line>[-<line>]"
			from=$2 from_set=1
			shift
			;;
		--from=*) from=${1#--from=} from_set=1 ;;
		-h | --help)
			usage_text
			finish 0
			;;
		-*) usage_error "rule new: unknown option '$1'" ;;
		*)
			[ -z "$name" ] || usage_error "rule new takes one name, not '$name' and '$1'"
			name=$1
			;;
		esac
		shift
	done
	[ -n "$name" ] || usage_error "rule new needs the rule's name, in kebab-case"
	[[ $name =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]] || usage_error "rule new: '$name' is not kebab-case (lowercase words joined by -)"
	if [ "$lang_set" = 1 ] && ! [[ $lang =~ ^[A-Za-z][A-Za-z0-9_-]*$ ]]; then
		usage_error "--lang: '$lang' is not the name of a language ast-grep knows"
	fi
	if [ "$from_set" = 1 ]; then
		[[ $from =~ ^(.+):([1-9][0-9]*)(-([1-9][0-9]*))?$ ]] || usage_error "--from takes <file>:<line>[-<line>], not '$from'"
		file=${BASH_REMATCH[1]} first=${BASH_REMATCH[2]} last=${BASH_REMATCH[4]:-${BASH_REMATCH[2]}}
		[ "$first" -le "$last" ] || usage_error "--from: the range $first-$last ends before it starts"
		if [ ! -f "$file" ] || [ ! -r "$file" ]; then die "--from: cannot read $file"; fi
		# Relative to the current directory, before moving to the repo root.
		tmp_file case_file
		from_case "$file" "$first" "$last" >"$case_file"
		if [ "$lang_set" = 0 ]; then lang=$(lang_of_file "$file"); fi
	fi
	load_config
	find_repo

	# The language: --lang, else --from's file's, else the repo's single enabled one.
	if [ -z "$lang" ] && [ ${#cfg_languages[@]} -eq 1 ]; then lang=${cfg_languages[0]}; fi
	if [ -z "$lang" ]; then
		local why="" of=" of assay's languages"
		if [ "$from_set" = 1 ]; then
			why="ast-grep gives $file no language, and "
			of=
		fi
		if [ ${#cfg_languages[@]} -eq 0 ]; then
			why+="the repo enables none$of"
		else
			printf -v list '%s, ' "${cfg_languages[@]}"
			why+="the repo enables several$of (${list%, })"
		fi
		die "rule new needs --lang <language>: $why"
	fi

	# Where the rule and its tests go: the first rule and test directories of the repo's sgconfig.yml, or the ones the
	# sgconfig.yml written here names.
	tmp_file dirs
	if [ -f sgconfig.yml ]; then
		sg_load || die "sgconfig.yml cannot be read as YAML: $sg_error"
		rule_dir=$(first_dir rules)
		test_dir=$(first_dir tests)
		[ -n "$rule_dir" ] || die "sgconfig.yml names no rule directory (ruleDirs), where the rule would go"
		[ -n "$test_dir" ] ||
			die "sgconfig.yml names no test directory (testConfigs: - testDir: <dir>), where the rule's tests would go"
		sg_dirs all >"$dirs"
	else
		rule_dir=rules test_dir=rule-tests
	fi
	local rule_file=$rule_dir/$name.yml test_file=$test_dir/$name-test.yml

	# A rule of that name: its files, or a rule of that id in any of the directories sgconfig.yml names.
	for f in "$rule_file" "$test_file"; do
		if [ -e "$f" ] || [ -L "$f" ]; then
			echo "assay: a rule named $name already exists: $f" >&2
			finish 1
		fi
	done
	while IFS= read -r -d '' d; do
		d=$(root_relative "$d")
		[ -d "$d" ] || continue
		hit=$(grep -rlE --include='*.yml' --include='*.yaml' "^id:[[:space:]]*[\"']?${name}[\"']?[[:space:]]*(#.*)?$" -- "$d" |
			LC_ALL=C sort | head -n 1) || true
		if [ -n "$hit" ]; then
			echo "assay: a rule named $name already exists: $hit" >&2
			finish 1
		fi
	done <"$dirs"

	if [ ! -e sgconfig.yml ]; then
		cat >sgconfig.yml <<'EOF' || die "cannot write sgconfig.yml"
# ast-grep's project configuration, written by `assay rule new`. Its paths are relative to this file. While it
# exists, the ast-grep check runs the rules and their tests (assay check ast-grep).
ruleDirs:
  - rules
testConfigs:
  - testDir: rule-tests
EOF
		created+=(sgconfig.yml)
	fi
	mkdir -p -- "$rule_dir" "$test_dir" || die "cannot create $rule_dir and $test_dir"
	{
		cat <<'EOF'
# A code rule: a check born from a correction, scaffolded by `assay rule new`; the assay-rule skill has the
# procedure. Until every placeholder is replaced, `assay check ast-grep` fails, so a half-written rule cannot be
# committed. Each comment says what the field under it must hold.
EOF
		printf 'id: %s\nlanguage: %s\n' "$name" "$lang"
		cat <<'EOF'
# Always error: a rule is a check, never a warning.
severity: error
# One line, shown at the location: what is wrong and what to do instead. In English, with no quote of the user.
message: "<fill in: what is wrong and what to do instead>"
# Why: the root cause, what goes wrong otherwise. Fix: the right change, concretely: the API, command or file to use.
# Not a fix: the known dodges (renaming, aliasing, casting, moving the call elsewhere, suppressing). The closing line
# stays as it is.
note: |
  Why: <fill in: the root cause>
  Fix: <fill in: the right change>
  Not a fix: <fill in: the known dodges>
  If the rule is wrong here, stop and tell the user; exceptions go in the rule's own file.
# The shape of the corrected code, and no wider: a pattern, or kind, has, inside, all, any. An exception is a not:
# clause here, never an inline ast-grep-ignore.
rule:
  pattern: "<fill in: the shape of the corrected code>"
# Files the rule does not apply to, as globs; existing occurrences that could not be verified go here, under a comment
# that marks them as existing occurrences.
# ignores:
#   - "<glob>"
# The rewrite to the fix, where it is mechanical: `ast-grep scan -U` applies it.
# fix: "<the fix>"
# A document in this repo that explains the rule (an ADR), if there is one.
# url: "<path in this repo>"
EOF
	} >"$rule_file" || die "cannot write $rule_file"
	created+=("$rule_file")
	{
		echo "# The tests of $rule_file, run by \`ast-grep test --skip-snapshot-tests\` (assay check ast-grep)."
		printf 'id: %s\n' "$name"
		echo "# At least one case the rule must report: the corrected code, cut down to the minimum."
		echo "invalid:"
		if [ -n "$from" ]; then
			cat -- "$case_file"
		else
			echo '  - "<fill in: the corrected code, cut down to the minimum>"'
		fi
		cat <<'EOF'
# At least one case the rule must let pass: the fix, and a near miss (the same words in a string or a comment, a
# similar call that is fine).
valid:
  - "<fill in: the fix>"
  - "<fill in: a near miss>"
EOF
	} >"$test_file" || die "cannot write $test_file"
	created+=("$test_file")
	# Each path as the caller names it: relative to their directory, or absolute outside the repo.
	for f in "${created[@]}"; do
		if [[ $f == /* ]]; then echo "$f"; else realpath -m -s --relative-to="$caller_dir" -- "$root/$f"; fi
	done
	finish 0
}

cmd_rule() {
	[ $# -ge 1 ] || usage_error "rule needs a subcommand: new"
	local sub=$1
	shift
	case $sub in
	new) rule_new "$@" ;;
	-h | --help)
		usage_text
		finish 0
		;;
	*) usage_error "no rule subcommand named '$sub' (new)" ;;
	esac
}

# parse_base_arg <arg>...: consume one --base option, setting base_arg_count for the caller's shift.
parse_base_arg() {
	case $1 in
	--base)
		[ $# -ge 2 ] || usage_error "--base needs a revision"
		opt_base=$2 base_arg_count=2
		;;
	--base=*) opt_base=${1#--base=} base_arg_count=1 ;;
	*) return 1 ;;
	esac
	opt_base_set=1
}

validate_base_option() {
	if [ "$opt_base_set" = 1 ] && [ -z "$opt_base" ]; then usage_error "--base needs a revision"; fi
}

# parse_base_option <command> [--base <rev>]: the arguments of a command whose only option is --base.
parse_base_option() {
	local command=$1 base_arg_count
	shift
	while [ $# -gt 0 ]; do
		parse_base_arg "$@" || usage_error "$command: unexpected argument '$1'"
		shift "$base_arg_count"
	done
	validate_base_option
}

now_us() { now=${EPOCHREALTIME//[!0-9]/}; }
# fmt_secs <var> <microseconds>
fmt_secs() { printf -v "$1" '%d.%02ds' $(($2 / 1000000)) $(($2 % 1000000 / 10000)); }

plural() { if [ "$1" -eq 1 ]; then echo "$1 check"; else echo "$1 checks"; fi; }

# shell_word <string>: the string as one word for bash and zsh alike, quoted only when it needs it.
shell_word() {
	local q="'\\''"
	if [[ $1 =~ ^[A-Za-z0-9._/@:+=-]+$ ]]; then echo "$1"; else echo "'${1//\'/$q}'"; fi
}

# report_path <coverage> <assay dir>: the path of a check's coverage report. $ASSAY_DIR (or ${ASSAY_DIR}) in it
# stands for assay's directory, and a relative path is taken from the repo root.
# shellcheck disable=SC2016 # the literal text $ASSAY_DIR
report_path() {
	local p=${1//'${ASSAY_DIR}'/"$2"}
	p=${p//'$ASSAY_DIR'/"$2"}
	if [[ $p != /* ]]; then p=$root/$p; fi
	echo "$p"
}

# measure <check> <report> <dir>: coverage of new code, for a check that passed. Runs diff-cover on the report
# against the base, with the PATH assay was called with, writing its console report to <dir>/<check>.txt. Sets note
# to what the check's line says about it, and returns 1 when the check fails on it: the new lines the report can
# cover are under new_code percent covered, the report is missing, or diff-cover cannot run.
measure() {
	local n=$1 report=$2 dir=$3 rc=0 total missed covered word counts
	if [ ! -f "$report" ]; then
		note="no coverage report at $report"
		return 1
	fi
	if ! mkdir -p "$dir"; then
		note="cannot create $dir"
		return 1
	fi
	word=$(shell_word "$report")
	{
		echo "\$ diff-cover $word --compare-branch=$base_sha --diff-range-notation=.. --include-untracked"
		PATH=$caller_path diff-cover "$report" --compare-branch="$base_sha" --diff-range-notation=.. \
			--include-untracked --format "json:$dir/$n.json" </dev/null 2>&1 || rc=$?
	} >"$dir/$n.txt"
	if [ "$rc" -eq 127 ]; then
		note="diff-cover not found"
		return 1
	elif [ "$rc" -ne 0 ]; then
		note="diff-cover exit $rc"
		return 1
	fi
	if ! counts=$(jq -r '"\(.total_num_lines) \(.total_num_violations)"' "$dir/$n.json" 2>/dev/null) ||
		! read -r total missed <<<"$counts" || ! [[ $total =~ ^[0-9]+$ && $missed =~ ^[0-9]+$ ]]; then
		note="cannot read diff-cover's report $dir/$n.json"
		return 1
	fi
	if [ "$total" -eq 0 ]; then
		note="new code: no lines to cover"
		return 0
	fi
	covered=$((total - missed))
	note="new code: $covered of $total lines covered"
	# Exact: covered / total >= new_code / 100, without rounding.
	if [ $((covered * 100)) -ge $((new_code * total)) ]; then return 0; fi
	note+=", $((covered * 100 / total))%, under $new_code%"
	return 1
}

# print_head <file>: the first 100 lines of a file, ending in a newline, and how many more it has.
print_head() {
	local lines last
	lines=$(wc -l <"$1") || die "cannot read $1"
	# Empty when the file ends in a newline.
	last=$(tail -c 1 "$1") || die "cannot read $1"
	if [ -n "$last" ]; then lines=$((lines + 1)); fi
	if [ "$lines" -eq 0 ]; then
		echo "(no output)"
		return 0
	fi
	head -n 100 "$1"
	if [ -n "$last" ] && [ "$lines" -le 100 ]; then echo; fi
	if [ "$lines" -gt 100 ]; then echo "[$((lines - 100)) more lines in the log]"; fi
}

run_checks() {
	local logdir=$gitdir/assay n log rc t0 now secs start i shown what lowered default note report changed line
	local covdir=$gitdir/assay/coverage.tmp
	local -a skipped=()
	# why: what a failing check's lines say in parentheses; detail: the file its failure section shows instead of its
	# log (diff-cover's report).
	declare -A is_skipped=() why=() detail=()
	mkdir -p "$logdir" 2>/dev/null || die "cannot create $logdir"
	[ -w "$logdir" ] || die "cannot write to $logdir"
	rm -rf "$covdir"

	for n in "${selected[@]}"; do
		if [ -n "${c_requires[$n]}" ] && ! requires_met "${c_requires[$n]}"; then
			skipped+=("$n")
			is_skipped[$n]=1
		fi
	done
	rm -f "$logdir/requires.tmp"

	# Header: the mode and the base, then the loosenings and the skipped checks.
	local mode="assay check"
	if [ "$opt_fast" = 1 ]; then mode+=" --fast"; fi
	if [ ${#wanted[@]} -gt 0 ]; then mode+=" ${selected[*]}"; fi
	base_short=$(git rev-parse --short "$base_sha")
	if [[ $base_sha == "$base_label"* ]]; then shown=$base_short; else shown=$base_label@$base_short; fi
	echo "$mode · base $shown ($base_source)"
	for i in "${!loose_kind[@]}"; do
		n=${loose_check[$i]}
		case ${loose_kind[$i]} in
		off) what="$n is off" ;;
		exec) what="$n runs the repo's own exec" ;;
		coverage)
			if [ -z "${c_coverage[$n]}" ]; then
				what="$n measures no coverage of new code"
			else
				what="$n reads another coverage report, ${c_coverage[$n]}"
			fi
			;;
		new-code)
			read -r lowered default <<<"${loose_value[$i]}"
			what="new code needs $lowered% coverage, not assay's $default%"
			;;
		setting) what="$n ${loose_value[$i]}" ;;
		esac
		echo "  loosening: $what: ${loose_reason[$i]//$'\n'/ }"
	done
	for n in "${skipped[@]}"; do
		echo "  skipped: $n (no ${c_requires[$n]})"
	done
	presets_behind
	if base_has_lean "$base_sha"; then
		tmp_file changed
		statements_changed "$base_sha" "$changed"
		while IFS= read -r line; do echo "  statement changed: $line"; done <"$changed"
	fi

	now_us
	start=$now
	for n in "${selected[@]}"; do
		log=$logdir/$n.log
		if [ -n "${is_skipped[$n]:-}" ]; then
			rm -f "$log"
			echo "skip $n (no ${c_requires[$n]})"
			continue
		fi
		now_us
		t0=$now
		rc=0
		report=
		# A report left by an earlier run never counts.
		if [ -n "${c_coverage[$n]}" ]; then
			report=$(report_path "${c_coverage[$n]}" "$logdir")
			rm -f "$report"
		fi
		PATH=$caller_path ASSAY_BASE=$base_sha ASSAY_DIR=$logdir "$BASH" -c "${c_exec[$n]}" </dev/null >"$log" 2>&1 ||
			rc=$?
		note=
		if [ "$rc" -eq 0 ] && [ -n "$report" ]; then
			if ! measure "$n" "$report" "$covdir"; then
				failed+=("$n")
				why[$n]=$note
			fi
			if [ -f "$covdir/$n.txt" ]; then
				{
					echo
					cat "$covdir/$n.txt"
				} >>"$log"
				detail[$n]=$covdir/$n.txt
			fi
		fi
		now_us
		fmt_secs secs $((now - t0))
		if [ "$rc" -eq 0 ] && [ -z "${why[$n]:-}" ]; then
			echo "ok   $n $secs${note:+ ($note)}"
		elif [ "$rc" -eq 0 ]; then
			echo "FAIL $n $secs (${why[$n]})"
		else
			failed+=("$n")
			why[$n]="exit $rc"
			if [ "$rc" -eq 127 ]; then
				echo "FAIL $n $secs (exit 127: tool not found)"
			else
				echo "FAIL $n $secs (exit $rc)"
			fi
		fi
	done
	now_us
	fmt_secs secs $((now - start))

	# Each failure: its command, the first 100 lines of its output (of diff-cover's report, when it failed on
	# coverage), and the path of its full log.
	for n in "${failed[@]}"; do
		log=$logdir/$n.log
		echo
		echo "--- FAIL $n (${why[$n]})"
		echo "\$ ${c_exec[$n]}"
		print_head "${detail[$n]:-$log}"
		echo "log: $log"
	done
	rm -rf "$covdir"

	# The last line: the count, and the command that reruns the failures.
	local last rerun
	if [ ${#failed[@]} -gt 0 ]; then
		rerun="assay check"
		if [ "$opt_base_set" = 1 ]; then rerun+=" --base $(shell_word "$opt_base")"; fi
		rerun+=" ${failed[*]}"
		last="${#failed[@]} of $(plural ${#selected[@]}) failed in $secs; rerun: $rerun"
		echo
	elif [ ${#selected[@]} -eq 0 ]; then
		last="no checks to run"
	else
		last="$(plural ${#selected[@]}) passed"
		if [ ${#skipped[@]} -gt 0 ]; then last+=" (${#skipped[@]} skipped)"; fi
		last+=" in $secs"
	fi
	if [ "$opt_fast" = 1 ] && [ $((now - start)) -gt $((fast_budget * 1000000)) ]; then
		last+=" (over the fast set's ${fast_budget}s budget)"
	fi
	echo "$last"
	if [ ${#failed[@]} -gt 0 ]; then finish 1; fi
	finish 0
}

cmd_check() {
	while [ $# -gt 0 ]; do
		case $1 in
		--fast) opt_fast=1 ;;
		--list) opt_list=1 ;;
		--base)
			[ $# -ge 2 ] || usage_error "--base needs a revision"
			opt_base=$2 opt_base_set=1
			shift
			;;
		--base=*) opt_base=${1#--base=} opt_base_set=1 ;;
		-h | --help)
			usage_text
			finish 0
			;;
		--)
			shift
			wanted+=("$@")
			break
			;;
		-*) usage_error "unknown option '$1'" ;;
		*) wanted+=("$1") ;;
		esac
		shift
	done
	if [ "$opt_base_set" = 1 ] && [ -z "$opt_base" ]; then usage_error "--base needs a revision"; fi
	if [ "$opt_list" = 1 ] && { [ "$opt_fast" = 1 ] || [ "$opt_base_set" = 1 ] || [ ${#wanted[@]} -gt 0 ]; }; then
		usage_error "--list takes no other argument"
	fi
	if [ "$opt_list" = 0 ]; then
		now_us
		run_start=$now
	fi

	local t
	for t in git jq head tail wc mkdir rm; do
		command -v "$t" >/dev/null || die "cannot find $t on the PATH"
	done
	load_config
	if [ "$opt_list" = 1 ]; then
		list_checks
		finish 0
	fi
	select_checks
	find_repo
	resolve_base
	run_checks
}

# A snapshot can be extracted below another repo; do not climb out of it to that repo's .git.
find_snapshot() {
	local dir=$PWD
	while [ "$dir" != / ]; do
		if [ -e "$dir/.git" ] || [ -L "$dir/.git" ] || [ -f "$dir/devenv.nix" ]; then
			root=$dir
			cd "$root"
			return
		fi
		dir=${dir%/*}
		dir=${dir:-/}
	done
	root=$PWD
}

snapshot_git() {
	local dir=$1
	if [ -e .git ] || [ -L .git ]; then
		gitdir=$(git rev-parse --absolute-git-dir) || die "cannot find the git directory"
		return
	fi
	# qlty and the file-based checks discover .git, and bats needs an index. Supply one without a commit,
	# parent, remote or hooks. Only the temporary gitfile lives in the extracted tree.
	unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
	git init --quiet --template= --separate-git-dir="$dir/git" || die "cannot create snapshot git metadata"
	snapshot_gitfile=$root/.git
	gitdir=$dir/git
	mkdir -p "$gitdir/info"
	printf '%s\n' /.devenv/ /.devenv.flake.nix /.pre-commit-config.yaml /.qlty/ >"$gitdir/info/exclude"
	# An archive can contain committed files that now match a .gitignore pattern. Keep them, but not
	# the shell's generated files. Do not run global clean filters when constructing the index.
	GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -c core.autocrlf=false add -f -- . \
		':(exclude,top).devenv' ':(exclude,top).direnv' ':(exclude,top).devenv.flake.nix' \
		':(exclude,top).pre-commit-config.yaml' || die "cannot index the snapshot"
}

snapshot_checks() {
	local dir=$1 artifacts=$2 n report rc start now secs
	local -a checks_failed=()
	now_us
	start=$now
	for n in "${names[@]}"; do
		[ "${c_enable[$n]}" = 1 ] || continue
		case $n in
		commit-trailers | findings | suppressions | mutation | diff-cover | advisory | advisories | \
			*-advisory | *-advisories | osv-scanner | osv-scanner-*)
			continue
			;;
		esac
		report=
		if [ -n "${c_coverage[$n]}" ]; then
			printf '%s\n' null >"$dir/coverage/$n"
			report=$(report_path "${c_coverage[$n]}" "$artifacts")
		fi
		if [ -n "${c_requires[$n]}" ] && ! requires_met "${c_requires[$n]}" "$dir/requires"; then continue; fi
		# Never consume a report from an earlier run, even if the check passes.
		if [ -n "$report" ] && ! rm -f -- "$report"; then report=; fi
		rc=0
		PATH=$caller_path ASSAY_DIR=$artifacts "$BASH" -c "${c_exec[$n]}" </dev/null >"$dir/check.log" 2>&1 || rc=$?
		if [ "$rc" -ne 0 ]; then
			checks_failed+=("$n")
			printf 'assay: measure: %s failed (exit %s)\n' "$n" "$rc" >&2
			print_head "$dir/check.log" >&2
		elif [ -n "$report" ]; then
			snapshot_coverage "$report" >"$dir/coverage/$n"
		fi
	done
	now_us
	fmt_secs secs "$((now - start))"
	jq -nc --argjson seconds "${secs%s}" --args \
		'{seconds: $seconds, failed: $ARGS.positional}' "${checks_failed[@]}" >"$dir/checks.json"
}

# LCOV summaries are per source record. Some producers omit them; DA records still carry the counts.
IFS= read -r -d '' snapshot_lcov_awk <<'AWK' || true
{ sub(/\r$/, "") }
$1 == "SF" { if (open || length($0) < 4) bad = 1; open = 1; lf = lh = -1; da = hit = 0 }
$1 == "LF" { if (!open || $2 !~ /^[0-9]+$/ || lf >= 0) bad = 1; lf = $2 + 0 }
$1 == "LH" { if (!open || $2 !~ /^[0-9]+$/ || lh >= 0) bad = 1; lh = $2 + 0 }
$1 == "DA" { if (!open || $2 !~ /^[1-9][0-9]*$/ || $3 !~ /^[0-9]+$/) bad = 1; da++; hit += ($3 > 0) }
$0 == "end_of_record" {
  if (!open || (lf < 0) != (lh < 0) || lh > lf) bad = 1
  total += (lf < 0 ? da : lf); covered += (lh < 0 ? hit : lh); records++; open = 0
}
END { if (bad || open || !records) exit 1; printf "%.0f %.0f\n", covered, total }
AWK

snapshot_coverage() {
	local report=$1 counts covered total
	if [ -f "$report" ]; then
		# Cobertura's root attributes count distinct covered and coverable lines.
		local -a counters=(-v /coverage/@lines-covered -o ' ' -v /coverage/@lines-valid)
		if ! counts=$(xmlstarlet sel -T -t "${counters[@]}" "$report" 2>/dev/null); then
			counts=$(awk -F '[:,]' "$snapshot_lcov_awk" "$report") || counts=
		fi
		read -r covered total <<<"$counts"
		if [[ $covered =~ ^[0-9]+$ && $total =~ ^[0-9]+$ ]]; then
			if jq -enc --arg c "$covered" --arg t "$total" '{covered: ($c|tonumber), total: ($t|tonumber)}
				| select(.covered <= .total)'; then return; fi
		fi
	fi
	printf '%s\n' null
}

# Each probe writes exactly one value. A failure (including a malformed report) is local to that metric.
snapshot_metric() {
	local out=$1 metric=$2 value
	shift 2
	if value=$("$@"); then
		printf '%s\n' "$value" >"$out"
	else
		printf 'assay: measure: could not measure %s\n' "$metric" >&2
		printf '%s\n' null >"$out"
	fi
}

snapshot_qlty() {
	local kind=$1 tmp=$2 filter=$3
	shift 3
	QLTY_TELEMETRY=off qlty --no-upgrade-check "$kind" --all --sarif "$@" >"$tmp" || return 1
	jq -ces '
		def text: type == "string" and length > 0;
		select(length == 1) | .[0]
		| if type != "object" or (.runs | type) != "array" then error("invalid SARIF") else . end
		| [.runs[]
			| if any(.invocations[]?; .executionSuccessful == false) then error("failed SARIF invocation") else . end
			| .tool.driver.name as $driver
			| (.results // [])[]
			| if (.ruleId | text | not) then error("missing SARIF rule") else . end
			| {tool: (if .ruleId | contains(":") then .ruleId | split(":")[0] else $driver end),
				rule: .ruleId, level: (.level // "warning")}
			| if all(.[]; text) then . else error("invalid SARIF result") end]
		| '"$filter" "$tmp"
}

snapshot_duplication() {
	local dir=$1
	printf '{}\n' >"$dir/jscpd.json" || return 1
	jscpd --config "$dir/jscpd.json" --gitignore --noSymlinks --reporters json --output "$dir" \
		--ignore '**/.git/**,**/.devenv/**,**/.qlty/**' . >&2 || return 1
	jq -ces 'def count: type == "number" and . >= 0 and . == floor;
		select(length == 1) | .[0].statistics.total | {duplicated: .duplicatedLines, total: .lines}
		| select(all(.[]; count))' "$dir/jscpd-report.json"
}

snapshot_loc() {
	scc --format json --exclude-dir .devenv,.qlty . |
		jq -ces 'select(length == 1) | .[0] | select(type == "array" and
			all(.[]; (.Name | type == "string" and length > 0) and
				(.Code | type == "number" and . >= 0 and . == floor)))
			| map({language: .Name, lines: .Code}) | sort_by(.language)'
}

# On an archive, keep any pre-existing configuration intact and remove only assay's generated files.
snapshot_prepare_qlty() {
	if [ -L .qlty ] || [ -L .qlty/configs ] || [ -L .qlty/qlty.toml ] ||
		[ -L .qlty/configs/radarlint.properties ]; then
		printf 'assay: measure: cannot prepare qlty configuration through a symlink\n' >&2
		return 1
	fi
	if [ -n "$snapshot_gitfile" ]; then
		if [ -e .qlty/qlty.toml ] || [ -e .qlty/configs/radarlint.properties ]; then
			printf 'assay: measure: the archive already contains qlty configuration; use assay.findings instead\n' >&2
			return 1
		fi
		snapshot_qlty_files=("$root/.qlty/qlty.toml" "$root/.qlty/configs/radarlint.properties")
		if [ ! -d .qlty/configs ]; then snapshot_qlty_dirs+=("$root/.qlty/configs"); fi
		if [ ! -d .qlty ]; then snapshot_qlty_dirs+=("$root/.qlty"); fi
	fi
	(findings_prepare)
}

cmd_measure() {
	[ $# -eq 0 ] || usage_error "measure takes no argument"
	local dir artifacts report n qlty_ready=0 lint_ready=0 tool_missing='' radarlint_bin=''
	load_config
	find_snapshot
	tmp_file dir -d
	# A check chooses its own names under ASSAY_DIR. Keep those separate from snapshot bookkeeping.
	tmp_file artifacts -d
	snapshot_git "$dir"
	unset ASSAY_BASE ASSAY_HITS_LOG
	mkdir "$dir/coverage"
	snapshot_metric "$dir/duplication.json" duplication snapshot_duplication "$dir"
	snapshot_metric "$dir/loc.json" 'lines of code' snapshot_loc
	if command -v qlty >/dev/null; then
		if findings_tools; then lint_ready=1; else printf 'assay: %s\n' "$tool_missing" >&2; fi
		if snapshot_prepare_qlty; then qlty_ready=1; fi
	fi
	if [ "$qlty_ready" = 1 ]; then
		snapshot_metric "$dir/smells.json" smells snapshot_qlty smells "$dir/sarif.json" \
			'group_by(.rule) | map({kind: .[0].rule, count: length})' --quiet
	else
		printf '%s\n' null >"$dir/smells.json"
	fi
	if [ "$qlty_ready" = 1 ] && [ "$lint_ready" = 1 ]; then
		snapshot_metric "$dir/lint.json" lint snapshot_qlty check "$dir/sarif.json" \
			'group_by([.tool, .rule, .level]) | map(.[0] + {count: length})' \
			--no-progress --no-fail --no-formatters --level note
	else
		printf '%s\n' null >"$dir/lint.json"
	fi
	snapshot_checks "$dir" "$artifacts"
	for report in "$dir"/coverage/*; do
		[ -f "$report" ] || continue
		n=${report##*/}
		jq -nc --arg n "$n" --slurpfile counts "$report" '{($n): $counts[0]}'
	done >"$dir/coverage.json"
	jq -n --slurpfile checks "$dir/checks.json" --slurpfile coverage "$dir/coverage.json" \
		--slurpfile lint "$dir/lint.json" --slurpfile smells "$dir/smells.json" \
		--slurpfile duplication "$dir/duplication.json" --slurpfile loc "$dir/loc.json" \
		'{version: 1} + $checks[0] + {coverage: ($coverage | add // {}), lint: $lint[0],
			smells: $smells[0], duplication: $duplication[0], loc: $loc[0]}'
	finish 0
}

# not_adopted <why>: exit 2 for a repo that has not adopted assay, naming the procedure.
not_adopted() {
	{
		echo "assay: this repo has not adopted assay: $*"
		echo "assay: adopting it is a change of its own, on its own branch and pull request, made before any other" \
			"work in the repo; tell the user about it before starting"
		echo "assay: the procedure: $adoption_doc"
	} >&2
	finish 2
}

# What the delegating assay runs inside the repo's devenv, from the repo root: it records in the directory given first
# whether the devenv set ASSAY_CONFIG (assay's module does) and whether it handed over, then runs the repo's own
# assay from the caller's directory, given second, so that a path among the arguments means what the caller meant.
# Being the delegating assay's own code, it works whatever version of assay the repo pins.
# shellcheck disable=SC2016 # expanded by the bash that runs it
delegate_sh='tmp=$1 cwd=$2
shift 2
if [ -z "${ASSAY_CONFIG:-}" ]; then
  : >"$tmp/unadopted"
  exit 2
fi
: >"$tmp/started"
cd -- "$cwd" || exit 2
exec assay "$@"'

# delegate <command> [<arg>...]: outside the repo's devenv, run `assay <command> <arg>...` inside it, entered from the
# repo root, so that the version the repo pins decides. devenv runs with the caller's PATH, not assay's own tools.
delegate() {
	local rc=0 cwd=$PWD
	if [ "$1" = measure ]; then find_snapshot; else find_repo; fi
	[ -f "$root/devenv.nix" ] || not_adopted "$root has no devenv.nix"
	PATH=$caller_path command -v devenv >/dev/null ||
		die "cannot find devenv on the PATH, which assay needs to run inside the repo's devenv"
	local delegate_tmp
	tmp_file delegate_tmp -d
	PATH=$caller_path devenv shell -- "$BASH" -c "$delegate_sh" assay "$delegate_tmp" "$cwd" "$@" || rc=$?
	if [ -e "$delegate_tmp/unadopted" ]; then not_adopted "the devenv of $root does not import assay's module"; fi
	# devenv itself failed (exit 1 on an evaluation error), which must not pass for a failing check.
	[ -e "$delegate_tmp/started" ] || die "devenv shell failed (exit $rc) before assay could run in the repo's devenv"
	case $rc in
	0 | 1 | 2 | 130) finish "$rc" ;;
	*) die "the repo's assay exited $rc" ;;
	esac
}

# The machine-level entrypoints: the agent guard and the global git hooks. They run outside any devenv, never
# delegate, and read one rule list, the JSON file given with --rules, which assay's home-manager module renders from
# programs.assay.rules. assay ships no rules.

# The rule list, validated whole and emitted as shell assignments (strings quoted with @sh) that end with
# rules_loaded=1. A rule's examples (deny, allow) are the check builder's: the entrypoints do not read them.
IFS= read -r -d '' rules_jq <<'JQ' || true
def fail($m): "\($m)\n" | halt_error(1);
def text: type == "string" and length > 0;
def line: text and (test("\n") | not);
def rule_ok($i):
  (if (.name? | type) == "string" then .name else "#\($i + 1)" end) as $n
  | if type != "object" then fail("rule \($n): not an object")
  elif (.name | text | not) or (.name | test($name_re) | not) then fail("rule \($n): name must match \($name_re)")
  elif (.on | IN("command", "path", "commit-msg", "pre-push", "stop") | not) then
    fail("rule \($n): on must be command, path, commit-msg, pre-push or stop, not \(.on | tojson)")
  elif .on == "command" and (.match | type) != "object" then fail("rule \($n): match must be an ast-grep rule, an object")
  elif .on == "command" and (.match | has("rule")) and
    (.match | keys - ["rule", "constraints", "utils", "transform"] | length) > 0 then
    fail("rule \($n): a match with a rule key is a rule file body: rule, constraints, utils and transform only")
  elif .on != "command" and (.match | text | not) then fail("rule \($n): match must be a non-empty string")
  elif .on == "pre-push" and (.match | IN("agent-branch", "agents-md") | not) then
    fail("rule \($n): a pre-push rule matches agent-branch or agents-md, not \(.match | tojson)")
  elif .on == "stop" and (.match | IN("unsaved-work", "checks-fast") | not) then
    fail("rule \($n): a stop rule matches unsaved-work or checks-fast, not \(.match | tojson)")
  elif (.message | line | not) then fail("rule \($n): message must be one non-empty line")
  elif .note != null and (.note | type) != "string" then fail("rule \($n): note must be a string")
  elif .who != null and (.who | IN("agents", "everyone") | not) then
    fail("rule \($n): who must be agents or everyone, not \(.who | tojson)")
  elif .cwd != null and (.on != "command" or (.cwd | text | not)) then
    fail("rule \($n): cwd belongs to a command rule, a glob or main-checkout")
  elif .workspaceRoot != null and (((.workspaceRoot | type) != "string") or
    (.workspaceRoot | startswith("/") | not) or
    ((.on == "path" and .match == "main-checkout" or .on == "command" and .cwd == "main-checkout") | not)) then
    fail("rule \($n): workspaceRoot needs an absolute path and a main-checkout predicate")
  elif .fileContent != null and (.on != "command" or (.fileContent | text | not)) then
    fail("rule \($n): fileContent belongs to a command rule, a regex")
  elif .timeout != null and (.on != "stop" or .match != "checks-fast" or
    (.timeout | type != "number" or . != floor or . < 1)) then
    fail("rule \($n): timeout belongs to a checks-fast stop rule, a whole number of seconds from 1")
  else . end;
[inputs]
| if length != 1 then fail("expected one JSON document, found \(length)") else .[0] end
| if type != "object" then fail("not a JSON object")
  elif .version != 1 then fail("unknown version \(.version | tojson)")
  elif (.rules | type) != "array" then fail("rules must be an array")
  else .rules end
| . as $rules
| reduce range(0; length) as $i ({};
    ($rules[$i] | rule_ok($i)).name as $n
    | if has($n) then fail("two rules are named \($n)") else .[$n] = true end)
| ($rules[]
    | "r_name+=(\(.name | @sh)) r_on+=(\(.on | @sh)) r_who+=(\(.who // "agents" | @sh))",
      "r_match+=(\(if .on != "command" then .match elif .match | has("rule") then .match | tojson
        else {rule: .match} | tojson end | @sh))",
      "r_message+=(\(.message | @sh)) r_note+=(\(.note // "" | @sh))",
      "r_workspace+=(\(.workspaceRoot // "" | @sh))",
      "r_cwd+=(\(.cwd // "" | @sh)) r_file_content+=(\(.fileContent // "" | @sh))",
      "r_timeout+=(\(.timeout // "" | tostring | @sh))"),
  "rules_loaded=1"
JQ

r_name=()
r_on=()
r_who=()
r_match=()
r_message=()
r_note=()
r_workspace=()
r_cwd=()
r_file_content=()
# A checks-fast rule's timeout in seconds; empty for the default, fast_timeout.
r_timeout=()
rules_loaded=0
rules_file=

# parse_rules_option <command> <arg>...: --rules <file> first, as both entrypoints take it; sets rules_file and
# rest_args to the arguments after it.
rest_args=()
parse_rules_option() {
	local command=$1
	shift
	case ${1:-} in
	--rules)
		[ $# -ge 2 ] || usage_error "$command: --rules needs a file"
		rules_file=$2
		shift 2
		;;
	--rules=*)
		rules_file=${1#--rules=}
		shift
		;;
	*) usage_error "$command needs --rules <file>" ;;
	esac
	[ -n "$rules_file" ] || usage_error "$command: --rules needs a file"
	rest_args=("$@")
}

load_rules() {
	local out
	if [ ! -f "$rules_file" ] || [ ! -r "$rules_file" ]; then die "cannot read the rule list $rules_file"; fi
	if ! out=$(jq -n -r --arg name_re "$name_re" "$rules_jq" "$rules_file" 2>&1); then
		die "invalid rule list $rules_file: $out"
	fi
	eval "$out"
	[ "$rules_loaded" = 1 ] || die "invalid rule list $rules_file: incomplete"
}

# rule_runs <i>: rule <i> runs in this session: it binds everyone, or it binds agents and the agent marker is set.
rule_runs() { [ "${r_who[$1]}" = everyone ] || [ -n "${ASSAY_AGENT:-}" ]; }

# active_rules <on>: the indices of the rules on <on> that run in this session, in the list's order, in active.
active=()
active_rules() {
	local i
	active=()
	for i in "${!r_name[@]}"; do
		if [ "${r_on[$i]}" = "$1" ] && rule_runs "$i"; then active+=("$i"); fi
	done
}

# rule_text <i> [<detail>...]: what a violated rule says: its message, the details indented under it, then its note
# after a blank line.
rule_text() {
	local i=$1 d
	shift
	printf '%s\n' "${r_message[$i]}"
	for d in "$@"; do printf '  %s\n' "$d"; done
	if [ -n "${r_note[$i]}" ]; then printf '\n%s\n' "${r_note[$i]}"; fi
}

# The violated rules, in the list's order, each with its text.
violated=()
declare -A violated_text=()
# violate <i> [<detail>...]
violate() {
	local i=$1
	shift
	if [ -z "${violated_text[$i]+set}" ]; then violated+=("$i"); fi
	violated_text[$i]=$(rule_text "$i" "$@")
}
# violated_texts: every violated rule's text, a blank line between two.
violated_texts() {
	local i sep=
	for i in "${violated[@]}"; do
		printf '%s%s\n' "$sep" "${violated_text[$i]}"
		sep=$'\n'
	done
}

# The guard. The event, in Claude Code's hook JSON, emitted as shell assignments.
# shellcheck disable=SC2016 # jq's $variables, not the shell's
event_jq='
def fail($m): "\($m)\n" | halt_error(1);
def get(f): (try f catch null) | if type == "string" then . else "" end;
[inputs]
| if length != 1 then fail("expected one JSON document, found \(length)") else .[0] end
| if type != "object" then fail("the event is not a JSON object") else . end
| "ev_name=\(get(.hook_event_name) | @sh) ev_tool=\(get(.tool_name) | @sh) ev_cwd=\(get(.cwd) | @sh)",
  "ev_stop_active=\(if .stop_hook_active == true then 1 else 0 end)",
  "ev_command=\(get(.tool_input.command) | @sh)",
  "ev_path=\(get(.tool_input.file_path // .tool_input.notebook_path) | @sh)",
  "event_loaded=1"
'
ev_name=
ev_tool=
ev_cwd=
ev_stop_active=0
ev_command=
ev_path=
event_loaded=0

# glob_matches <glob> <absolute path>: `*` and `?` stay within a path component and `**` crosses them; `[...]` is a
# class (`[!...]` negated), and `\` makes the next character plain. A glob with no `/` matches the path's last
# component, one that starts with `/` the whole path, any other the path's end at a component boundary.
glob_matches() {
	local g=$1 path=$2 re="" c i j n=${#1} class
	for ((i = 0; i < n; i++)); do
		c=${g:i:1}
		case $c in
		'*')
			if [ "${g:i+1:1}" != '*' ]; then
				re+='[^/]*'
			elif [ "${g:i+2:1}" = / ]; then
				re+='(.*/)?'
				i=$((i + 2))
			else
				re+='.*'
				i=$((i + 1))
			fi
			;;
		'?') re+='[^/]' ;;
		'[')
			# The class ends at the first `]` after its first character.
			j=$((i + 2))
			while [ "$j" -lt "$n" ] && [ "${g:j:1}" != ']' ]; do j=$((j + 1)); done
			if [ "$j" -ge "$n" ]; then
				re+='\['
			else
				class=${g:i+1:j-i-1}
				if [[ $class == '!'* ]]; then class="^${class:1}"; fi
				re+="[$class]"
				i=$j
			fi
			;;
		\\)
			i=$((i + 1))
			c=${g:i:1}
			if [ -n "$c" ]; then re+="\\$c"; fi
			;;
		[.^\$+\(\)\{\}\|]) re+="\\$c" ;;
		*) re+=$c ;;
		esac
	done
	if [[ $g != */* ]]; then
		[[ ${path##*/} =~ ^$re$ ]]
	elif [[ $g == /* ]]; then
		[[ $path =~ ^$re$ ]]
	else
		[[ $path =~ (^|/)$re$ ]]
	fi
}

# in_main_checkout <absolute path>: the path is inside a main checkout: in its working tree, whose git dir is its
# common dir (a linked worktree's is not), or in the git dir of a repo that is not bare, which sits in its main
# checkout. A path that does not exist yet is judged by its nearest existing directory. Sets checkout_root to the
# checkout's top level.
checkout_root=
in_main_checkout() {
	local d=$1 out in_tree in_git_dir bare git_dir common_dir
	while [ ! -d "$d" ]; do
		d=${d%/*}
		if [ -z "$d" ]; then d=/; fi
	done
	out=$(git -C "$d" rev-parse --path-format=absolute --is-inside-work-tree --is-inside-git-dir \
		--is-bare-repository --git-dir --git-common-dir 2>/dev/null) || return 1
	{ read -r in_tree && read -r in_git_dir && read -r bare && read -r git_dir && read -r common_dir; } <<<"$out" ||
		return 1
	if [ "$in_tree" = true ]; then
		[ "$git_dir" = "$common_dir" ] || return 1
		checkout_root=$(git -C "$d" rev-parse --show-toplevel 2>/dev/null) || return 1
	elif [ "$in_git_dir" = true ] && [ "$bare" = false ]; then
		checkout_root=${common_dir%/*}
	else
		return 1
	fi
}

# path_matches <glob or main-checkout> <path>: a path rule's match, or a command rule's cwd.
path_matches() {
	local abs workspace
	[ -n "$2" ] || return 1
	if [ -n "$3" ]; then
		abs=$(realpath -m -- "$2") || return 1
		in_main_checkout "$abs" || return 1
		workspace=$(realpath -qe -- "$3") && checkout_root=$(realpath -e -- "$checkout_root") || return 1
		[[ $checkout_root == "$workspace" || $checkout_root == "${workspace%/}/"* ]]
		return
	fi
	abs=$(realpath -m -s -- "$2") || die "cannot resolve the path $2"
	if [ "$1" = main-checkout ]; then in_main_checkout "$abs"; else glob_matches "$1" "$abs"; fi
}

# guard_answer <decision>: print the answer for the violated rules, log one hit per rule, and exit 0.
guard_answer() {
	local decision=$1 reason i
	reason=$(violated_texts)
	case $decision in
	deny)
		jq -nc --arg r "$reason" \
			'{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $r}}'
		;;
	block) jq -nc --arg r "$reason" '{decision: "block", reason: $r}' ;;
	esac
	for i in "${violated[@]}"; do
		# shellcheck disable=SC2016 # jq's $variables, not the shell's
		log_hit guard '{event: $event, tool: (if $tool == "" then null else $tool end), rule: $rule, decision: $decision}' \
			--arg event "$ev_name" --arg tool "$ev_tool" --arg rule "${r_name[$i]}" --arg decision "$decision"
	done
	finish 0
}

# unquote_word <word>: a shell word as the shell would pass it, for the simple forms: quotes around it removed, a
# leading --option= cut off, and a leading ~/ expanded.
unquote_word() {
	local w=$1
	strip_quotes() {
		if [ ${#w} -ge 2 ] && { [[ $w == \"*\" ]] || [[ $w == \'*\' ]]; }; then w=${w:1:${#w}-2}; fi
	}
	strip_quotes
	if [[ $w == -*=* ]]; then
		w=${w#*=}
		strip_quotes
	fi
	if [[ $w == \~/* ]]; then w=$HOME/${w#\~/}; fi
	printf '%s' "$w"
}

# file_holds <word> <regex>: the file a command names with <word> holds text matching the regex. A file that cannot
# be read (missing, standard input, a variable) holds nothing.
file_holds() {
	local f rc=0
	f=$(unquote_word "$1")
	if [ -z "$f" ] || [ "$f" = - ] || [ ! -f "$f" ] || [ ! -r "$f" ]; then return 1; fi
	jq -n -e --rawfile text "$f" --arg re "$2" '$text | test($re)' >/dev/null 2>&1 || rc=$?
	case $rc in
	0) return 0 ;;
	1) return 1 ;;
	*) die "cannot match $f against the regex $2" ;;
	esac
}

# guard_command: the command rules over the Bash tool's command, all at once through ast-grep.
guard_command() {
	local i inline="" sep="" out err file bound matches
	local -a matched=()
	active_rules command
	for i in "${active[@]}"; do
		if [ -n "${r_cwd[$i]}" ] && ! path_matches "${r_cwd[$i]}" "$ev_cwd" "${r_workspace[$i]}"; then continue; fi
		# r_match holds a rule file's body, an object: the id, the language and the severity go first.
		inline+="$sep{\"id\": \"r$i\", \"language\": \"bash\", \"severity\": \"hint\", ${r_match[$i]:1}"
		sep=$'\n---\n'
	done
	if [ -z "$inline" ] || [ -z "$ev_command" ]; then finish 0; fi
	command -v ast-grep >/dev/null || die "cannot find ast-grep on the PATH"
	tmp_file err
	# From the root: ast-grep would read a project's sgconfig.yml in the cwd.
	out=$(cd / && printf '%s' "$ev_command" | ast-grep scan --inline-rules "$inline" --stdin --json=stream 2>"$err") ||
		die "ast-grep cannot match the command rules: $(<"$err")"
	# One record per match: the rule's index, whether it binds $FILE, and what.
	tmp_file matches
	jq -j '(.metaVariables.single.FILE // null) as $f
    | "\(.ruleId[1:])\u0000\(if $f then 1 else 0 end)\u0000\($f.text // "")\u0000"' <<<"$out" >"$matches" ||
		die "cannot read ast-grep's matches"
	while IFS= read -r -d '' i && IFS= read -r -d '' bound && IFS= read -r -d '' file; do
		if [ -n "${r_file_content[$i]}" ] && [ "$bound" = 1 ] && ! file_holds "$file" "${r_file_content[$i]}"; then continue; fi
		matched[i]=1
	done <"$matches"
	for i in "${!matched[@]}"; do violate "$i"; done
	if [ ${#violated[@]} -gt 0 ]; then guard_answer deny; fi
	finish 0
}

# guard_path: the path rules over the path an Edit, Write or NotebookEdit writes, relative to the cwd if it is not
# absolute.
guard_path() {
	local i abs
	[ -n "$ev_path" ] || finish 0
	abs=$(realpath -m -s -- "$ev_path") || die "cannot resolve the path $ev_path"
	active_rules path
	for i in "${active[@]}"; do
		if path_matches "${r_match[$i]}" "$ev_path" "${r_workspace[$i]}"; then
			if [ "${r_match[$i]}" = main-checkout ]; then
				violate "$i" "$abs is in the main checkout $checkout_root"
			else
				violate "$i" "$abs"
			fi
		fi
	done
	if [ ${#violated[@]} -gt 0 ]; then guard_answer deny; fi
	finish 0
}

# unsaved_work: the cwd is in a worktree with uncommitted changes (untracked files included) or, when the repo has a
# remote, commits on no remote-tracking branch. Sets unsaved to what is unsaved, with the worktree's top level.
unsaved=
unsaved_work() {
	local top status n inside remotes
	local -a what=()
	inside=$(git rev-parse --is-inside-work-tree 2>/dev/null) || return 1
	[ "$inside" = true ] || return 1
	top=$(git rev-parse --show-toplevel) || die "cannot find the top level of $PWD"
	# No optional locks: the guard runs beside the agent's own git commands.
	status=$(git --no-optional-locks status --porcelain --untracked-files=normal) ||
		die "cannot read the status of $top"
	if [ -n "$status" ]; then what+=("uncommitted changes"); fi
	remotes=$(git remote) || die "cannot list the remotes of $top"
	if [ -n "$remotes" ] && git rev-parse -q --verify HEAD >/dev/null; then
		n=$(git rev-list --count HEAD --not --remotes) || die "cannot count the unpushed commits of $top"
		if [ "$n" -eq 1 ]; then
			what+=("1 commit on no remote")
		elif [ "$n" -gt 1 ]; then
			what+=("$n commits on no remote")
		fi
	fi
	[ ${#what[@]} -gt 0 ] || return 1
	unsaved="$top: ${what[0]}"
	if [ ${#what[@]} -gt 1 ]; then unsaved+=" and ${what[1]}"; fi
}

# adopts_assay <dir>: the repo whose top level is <dir> has adopted assay, as its files say without entering devenv: a
# devenv.nix, and a devenv.yaml whose imports list assay's module, as assay/devenv (the input README names) or as a
# local directory that holds it (module.nix and defaults.nix, as assay's own ./devenv).
adopts_assay() {
	local dir=$1 imports imp
	[ -f "$dir/devenv.nix" ] && [ -f "$dir/devenv.yaml" ] || return 1
	command -v yq >/dev/null || die "cannot find yq on the PATH"
	# A devenv.yaml yq cannot read imports nothing; devenv would reject it anyway.
	imports=$(yq -r '.imports // [] | .[] | select(tag == "!!str")' "$dir/devenv.yaml" 2>/dev/null) || return 1
	while IFS= read -r imp; do
		imp=${imp%/}
		if [ "$imp" = assay/devenv ]; then return 0; fi
		if [[ $imp == ./* || $imp == ../* ]] && [ -f "$dir/$imp/module.nix" ] && [ -f "$dir/$imp/defaults.nix" ]; then
			return 0
		fi
	done <<<"$imports"
	return 1
}

# The fast checks' run that checks-fast rules share: run once per event; fast_failed holds what failed, empty when
# they passed or did not run.
fast_ran=
fast_failed=()
# run_fast <rule>: when the cwd is in a worktree that differs from HEAD (untracked files included), in a repo that has
# adopted assay, run `assay check --fast` from the worktree's top level through the repo's devenv: this script again,
# with the PATH the guard was called with and ASSAY_CONFIG unset, so that it delegates. The rule's timeout bounds it.
# A failing check sets fast_failed to the worktree and the failing checks, then the command that reruns them. A run
# over its timeout, or one that cannot run (exit 2: devenv fails, or its devenv does not set ASSAY_CONFIG), passes and
# says so on stderr: the guard fails open.
run_fast() {
	local i=$1 inside top status secs timeout_bin out rc=0 line last rerun=""
	local -a names=()
	fast_ran=1
	inside=$(git rev-parse --is-inside-work-tree 2>/dev/null) || return 0
	[ "$inside" = true ] || return 0
	top=$(git rev-parse --show-toplevel) || die "cannot find the top level of $PWD"
	adopts_assay "$top" || return 0
	# No optional locks: the guard runs beside the agent's own git commands.
	status=$(git --no-optional-locks status --porcelain --untracked-files=normal) ||
		die "cannot read the status of $top"
	[ -n "$status" ] || return 0
	timeout_bin=$(command -v timeout) || die "cannot find timeout on the PATH"
	secs=${r_timeout[$i]:-$fast_timeout}
	tmp_file out
	cd "$top" || die "cannot enter $top"
	# The group's own stderr is bash's: its "Killed" when timeout has to kill the run.
	{
		(
			unset ASSAY_CONFIG
			PATH=$caller_path exec "$timeout_bin" -k 2 "$secs" "$BASH" "$assay_self" check --fast
		) </dev/null >"$out" 2>&1
	} 2>/dev/null || rc=$?
	last=$(awk 'NF { l = $0 } END { print l }' "$out") || last=
	case $rc in
	0) ;;
	1)
		# Each check's line, up to the first failure's section, whose output may hold anything; the rerun, from the
		# last line.
		while IFS= read -r line; do
			if [[ $line == "--- FAIL "* ]]; then break; fi
			if [[ $line =~ ^FAIL\ ([^ ]+)\ [0-9]+\.[0-9]+s ]]; then names+=("${BASH_REMATCH[1]}"); fi
		done <"$out"
		# The last line may end with the note of a fast set over its budget, which is no part of the command.
		if [[ $last =~ \;\ rerun:\ (.+)$ ]]; then
			rerun=${BASH_REMATCH[1]}
			if [[ $rerun =~ ^(.+)\ \(over\ the\ fast\ set\'s\ [0-9]+s\ budget\)$ ]]; then rerun=${BASH_REMATCH[1]}; fi
		fi
		if [ ${#names[@]} -gt 0 ]; then
			printf -v line '%s, ' "${names[@]}"
			fast_failed=("$top: assay check --fast failed: ${line%, }" "rerun: ${rerun:-assay check ${names[*]}}")
		else
			fast_failed=("$top: assay check --fast failed: $last" "rerun: ${rerun:-assay check --fast}")
		fi
		;;
	124 | 137)
		echo "assay: ${r_name[$i]}: assay check --fast in $top ran over its ${secs}s timeout; the turn ends unchecked" >&2
		;;
	*)
		echo "assay: ${r_name[$i]}: assay check --fast could not run in $top (exit $rc): $last" >&2
		;;
	esac
}

# guard_stop: the stop rules over the session's cwd, once per turn: Claude Code sets stop_hook_active when a Stop hook
# already kept the turn going.
guard_stop() {
	local i
	[ "$ev_stop_active" = 0 ] || finish 0
	[ -n "$ev_cwd" ] && [ -d "$ev_cwd" ] || finish 0
	active_rules stop
	for i in "${active[@]}"; do
		case ${r_match[$i]} in
		unsaved-work)
			if unsaved_work; then violate "$i" "$unsaved"; fi
			;;
		checks-fast)
			if [ -z "$fast_ran" ]; then run_fast "$i"; fi
			if [ ${#fast_failed[@]} -gt 0 ]; then violate "$i" "${fast_failed[@]}"; fi
			;;
		esac
	done
	if [ ${#violated[@]} -gt 0 ]; then guard_answer block; fi
	finish 0
}

cmd_guard() {
	# The guard fails open: on its own error, exit 1, which Claude Code shows without blocking. Never 2, which blocks.
	error_exit=1
	local event
	parse_rules_option guard "$@"
	[ ${#rest_args[@]} -eq 0 ] || usage_error "guard: unexpected argument '${rest_args[0]}'"
	load_rules
	event=$(cat) || die "cannot read the event on stdin"
	local out
	out=$(jq -n -r "$event_jq" <<<"$event" 2>&1) || die "invalid event: $out"
	eval "$out"
	[ "$event_loaded" = 1 ] || die "invalid event: incomplete"
	# Paths and git's answers are the session's: its cwd, and no repository forced through the environment.
	unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE
	if [ -n "$ev_cwd" ] && [ -d "$ev_cwd" ]; then cd "$ev_cwd" || die "cannot enter $ev_cwd"; fi
	case $ev_name in
	PreToolUse)
		case $ev_tool in
		Bash) guard_command ;;
		Edit | Write | NotebookEdit) guard_path ;;
		esac
		;;
	Stop) guard_stop ;;
	esac
	finish 0
}

# The global git hooks. Git appends the hook's own arguments to the command it is registered with, and runs it from
# the worktree's top level.

# hook_reject <hook>: print every violated rule on stderr, log one hit each, and exit 1.
hook_reject() {
	local hook=$1 i sep=
	for i in "${violated[@]}"; do
		printf '%sassay: %s: %s\n' "$sep" "${r_name[$i]}" "${violated_text[$i]}" >&2
		sep=$'\n'
	done
	for i in "${violated[@]}"; do
		# shellcheck disable=SC2016 # jq's $variables, not the shell's
		log_hit git-hook '{hook: $hook, rule: $rule}' --arg hook "$hook" --arg rule "${r_name[$i]}"
	done
	finish 1
}

# hook_commit_msg <message file>: the commit-msg rules' regexes over the message as git stores it: what follows the
# scissors line of `git commit --verbose` cut off, comments stripped.
hook_commit_msg() {
	[ $# -eq 1 ] || die "commit-msg takes the message file"
	local file=$1 msg i rc out
	active_rules commit-msg
	[ ${#active[@]} -gt 0 ] || finish 0
	if [ ! -f "$file" ] || [ ! -r "$file" ]; then die "cannot read the message $file"; fi
	msg=$(awk 'index($0, "------------------------ >8 ------------------------") { exit } { print }' "$file" |
		git stripspace --strip-comments) || die "cannot read the message $file"
	for i in "${active[@]}"; do
		rc=0
		out=$(jq -n -e --arg msg "$msg" --arg re "${r_match[$i]}" '$msg | test($re)' 2>&1) || rc=$?
		case $rc in
		0) violate "$i" ;;
		1) ;;
		*) die "rule ${r_name[$i]}'s regex cannot be used: $out" ;;
		esac
	done
	if [ ${#violated[@]} -gt 0 ]; then hook_reject commit-msg; fi
	finish 0
}

# remote_default_branch <remote> <url>: the remote's default branch, in remote_default: its HEAD as the last fetch
# saw it (refs/remotes/<remote>/HEAD), else as the remote says. An empty remote has none yet: remote_default stays
# empty and any branch may be its first.
remote_default=
remote_default_known=0
remote_default_branch() {
	local ref out re=$'(^|\n)ref: refs/heads/([^\t]+)\tHEAD(\n|$)'
	[ "$remote_default_known" = 0 ] || return 0
	if ref=$(git symbolic-ref -q "refs/remotes/$1/HEAD" 2>/dev/null); then
		remote_default=${ref#"refs/remotes/$1/"}
	elif ! out=$(git ls-remote --symref "$2" HEAD 2>&1); then
		die "cannot find the default branch of $1: ${out//$'\n'/ }"
	elif [[ $out =~ $re ]]; then
		remote_default=${BASH_REMATCH[2]}
	elif ! out=$(git ls-remote --heads "$2" 2>&1) || [ -n "$out" ]; then
		die "cannot find the default branch of $1: it names no HEAD"
	fi
	remote_default_known=1
}

# hook_pre_push <remote> <url>: the pre-push rules over the refs git pushes, given on stdin as
# "<local ref> <local oid> <remote ref> <remote oid>" lines.
# - agent-branch: every pushed refs/heads/* (a deletion too) is agent/* or the remote's default branch; tags and other
#   refs pass.
# - agents-md: every pushed branch tip's tree has the AGENTS.md / CLAUDE.md shape (agents_md_problems).
hook_pre_push() {
	[ $# -ge 1 ] && [ $# -le 2 ] || die "pre-push takes the remote's name and URL"
	local remote=$1 url=${2:-$1} lref loid rref i pushed problem problems
	local -a lines=() details=()
	active_rules pre-push
	[ ${#active[@]} -gt 0 ] || finish 0
	tmp_file problems
	while read -r lref loid rref _ || [ -n "$lref" ]; do
		if [ -n "$rref" ]; then lines+=("$loid $rref"); fi
	done
	for i in "${active[@]}"; do
		details=()
		for pushed in "${lines[@]}"; do
			loid=${pushed%% *} rref=${pushed#* }
			[[ $rref == refs/heads/* ]] || continue
			case ${r_match[$i]} in
			agent-branch)
				if [[ $rref == refs/heads/agent/* ]]; then continue; fi
				remote_default_branch "$remote" "$url"
				if [ -z "$remote_default" ] || [ "$rref" = "refs/heads/$remote_default" ]; then continue; fi
				details+=("$rref")
				;;
			agents-md)
				if [[ $loid =~ ^0+$ ]]; then continue; fi
				# In this shell, so that a tree it cannot read stops the hook.
				agents_md_problems "$loid" >"$problems" || true
				while IFS= read -r problem; do
					details+=("$rref: $problem")
				done <"$problems"
				;;
			esac
		done
		if [ ${#details[@]} -gt 0 ]; then violate "$i" "${details[@]}"; fi
	done
	if [ ${#violated[@]} -gt 0 ]; then hook_reject pre-push; fi
	finish 0
}

cmd_git_hook() {
	# The git hooks fail closed: when they cannot evaluate their rules they exit 1, as for a violated rule. They stand
	# only in front of commits and pushes, and a person can still bypass them.
	error_exit=1
	die_prefix="cannot evaluate rules: "
	parse_rules_option git-hook "$@"
	set -- "${rest_args[@]}"
	[ $# -ge 1 ] || usage_error "git-hook needs the hook's name"
	local hook=$1
	shift
	case $hook in
	commit-msg | pre-push) ;;
	*) die "no hook named '$hook' (commit-msg or pre-push)" ;;
	esac
	load_rules
	case $hook in
	commit-msg) hook_commit_msg "$@" ;;
	pre-push) hook_pre_push "$@" ;;
	esac
}

main() {
	[ $# -ge 1 ] || usage
	case $1 in
	check)
		shift
		if [ -z "${ASSAY_CONFIG:-}" ]; then delegate check "$@"; fi
		cmd_check "$@"
		;;
	builtin)
		shift
		if [ -z "${ASSAY_CONFIG:-}" ]; then delegate builtin "$@"; fi
		cmd_builtin "$@"
		;;
	new-code)
		shift
		if [ -z "${ASSAY_CONFIG:-}" ]; then delegate new-code "$@"; fi
		cmd_new_code "$@"
		;;
	preset)
		shift
		if [ -z "${ASSAY_CONFIG:-}" ]; then delegate preset "$@"; fi
		cmd_preset "$@"
		;;
	findings)
		shift
		if [ -z "${ASSAY_CONFIG:-}" ]; then delegate findings "$@"; fi
		cmd_findings "$@"
		;;
	measure)
		shift
		if [ -z "${ASSAY_CONFIG:-}" ]; then delegate measure "$@"; fi
		cmd_measure "$@"
		;;
	rule)
		shift
		if [ -z "${ASSAY_CONFIG:-}" ]; then delegate rule "$@"; fi
		cmd_rule "$@"
		;;
	# The machine-level subcommands run outside any devenv and never delegate.
	collect)
		shift
		local dir
		dir=$(realpath "${BASH_SOURCE[0]}")
		dir=${dir%/*}
		export ASSAY_SCHEMA=${assay_schema:-$dir/schema}
		local -a priority=(nice -n 10)
		if command -v ionice >/dev/null; then priority+=(ionice -c 3); fi
		exec "${priority[@]}" "${assay_python:-python3}" "${assay_collect:-$dir/collector/main.py}" "$@"
		;;
	guard)
		shift
		cmd_guard "$@"
		;;
	git-hook)
		shift
		cmd_git_hook "$@"
		;;
	-h | --help | help)
		usage_text
		finish 0
		;;
	*) usage_error "unknown command '$1'" ;;
	esac
}

main "$@"

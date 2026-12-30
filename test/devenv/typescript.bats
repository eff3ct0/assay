# shellcheck disable=SC2016 # the fixtures' TypeScript and Nix text is literal
bats_require_minimum_version 1.5.0
# shellcheck source=test/devenv/helpers.bash
source "${BATS_TEST_DIRNAME:?}/helpers.bash"

# TypeScript's default checks and preset through the real devenv, pnpm, npm's registry and OSV: a fixture project
# built with `pnpm init` and `assay preset typescript`, each check failing on a defect and passing on its fix, the test
# check's coverage of new code and fixed seed, and the advisories on the change. The consumers import assay with the
# languages' checks alone, except where `devenv test` runs them all.
#
# They use the nixpkgs assay's own devenv.lock pins (devenv-nixpkgs, as the templates do) rather than the flake's: the
# type-aware check needs an oxlint built with tsgolint 7, which the flake's nixpkgs (oxlint 1.65, tsgolint 0.23)
# predates.

export NIXPKGS_URL
NIXPKGS_URL=github:cachix/devenv-nixpkgs/$(jq -r .nodes.nixpkgs.locked.rev "$BATS_TEST_DIRNAME/../../devenv.lock")

# typescript_devenv [<directory>] [extra configuration]: the node template's JavaScript options, with pnpm installing
# the project's dependencies on entering the shell, the project in the directory given.
typescript_devenv() {
	local directory=
	if [ -n "${1:-}" ]; then directory="directory = \"$1\";"; fi
	devenv_nix "{
  languages.javascript = { enable = true; pnpm.enable = true; pnpm.install.enable = true; $directory };
  ${2:-}
}"
}

# in_devenv <command>...: run the command in the devenv, as `run --separate-stderr` does, with only its own stdout in
# output and lines: what the devenv prints on entering the shell (pnpm install's lines) stays out.
in_devenv() {
	local out=$T/in_devenv.out
	run --separate-stderr devenv shell -- bash -c '"$@" >"$0"' "$out" "$@"
	output=$(cat "$out")
	mapfile -t lines <<<"$output"
}

# check_fails <check> <text>: `assay check <check>` fails, and its output holds the text.
check_fails() {
	in_devenv assay check "$1"
	echo "$output"
	[ "$status" -eq 1 ]
	[[ ${lines[1]} == "FAIL $1 "* ]]
	[[ $output == *"$2"* ]]
}

# check_passes <check>...: `assay check <check>...` passes.
check_passes() {
	in_devenv assay check "$@"
	echo "$output"
	[ "$status" -eq 0 ]
}

# typescript_project [assay source] [<directory>]: a consumer whose devenv sets up JavaScript with pnpm, the project
# `pnpm init` writes in the directory given (the root without one), without the pin of pnpm it writes (see
# README.md), and TypeScript's preset taken by `assay preset typescript`, whose output is checked; not committed.
typescript_project() {
	consumer "${1:-$ASSAY_LANGUAGES}"
	local dir=${2:-}
	local at=${dir:+$dir/}
	# Committed now: the pre-commit hook stashes what is not staged, and node_modules/ must stay ignored then too.
	echo node_modules/ >>.gitignore
	git commit --quiet -m 'node_modules' .gitignore
	if [ -n "$dir" ]; then mkdir -p "$dir"; fi
	typescript_devenv "$dir"
	devenv shell -- bash -ec "cd ./$dir && pnpm init >/dev/null && jq 'del(.packageManager, .devEngines)' package.json >p &&
		mv p package.json"
	in_devenv assay preset typescript
	echo "$output$stderr"
	[ "$status" -eq 0 ]
	output_is "wrote ${at}.oxfmtrc.json" "wrote ${at}.oxlintrc.json" "wrote ${at}pnpm-workspace.yaml" \
		"wrote ${at}tsconfig.json" "wrote ${at}vitest.config.ts" "wrote ${at}vitest.setup.ts" \
		'added dependency typescript@7' 'added dependency vitest' 'added dependency @vitest/coverage-v8' \
		'added dependency knip' 'added dependency fast-check' 'added dependency @types/node' 'wrote .assay-preset.json'
	local f
	for f in .oxfmtrc.json .oxlintrc.json pnpm-workspace.yaml tsconfig.json vitest.config.ts vitest.setup.ts; do
		diff "$ASSAY/preset/typescript/2/$f" "$at$f"
	done
	holds .assay-preset.json '{' '  "typescript": 2' '}'
	local dependency
	for dependency in typescript vitest @vitest/coverage-v8 knip fast-check @types/node; do
		jq -e --arg d "$dependency" '.devDependencies[$d]' "${at}package.json" >/dev/null
		grep -Eq "^ +'?$dependency'?:\$" "${at}pnpm-lock.yaml"
	done
	jq -e '.devDependencies.typescript | startswith("^7.")' "${at}package.json" >/dev/null
	[ -d "${at}node_modules/.bin" ]
}

# commit_all <message>: commit every change without the pre-commit hook, which runs the fast checks: a fixture's
# commit may hold what a check fails on, which the test then shows.
commit_all() {
	git add -A
	git commit --quiet --no-verify -m "$1"
}

# sources [<directory>]: a module and the test that imports it, as oxfmt formats them.
sources() {
	local at=${1:+$1/}
	mkdir -p "${at}src" "${at}test"
	printf '%s\n' 'export function sum(values: readonly number[]): number {' \
		'  return values.reduce((total, value) => total + value, 0);' '}' >"${at}src/sum.ts"
	printf '%s\n' 'import { expect, test } from "vitest";' '' 'import { sum } from "../src/sum.js";' '' \
		'test("sum adds every value", () => {' '  expect(sum([1, 2, 3])).toBe(6);' '});' >"${at}test/sum.test.ts"
}

@test "TypeScript: --list shows oxlint and knip fast, dependency-cruiser and mutation off, three full; without package.json all are skipped" {
	consumer "$ASSAY_LANGUAGES"
	devenv_nix '{ languages.javascript.enable = true; }'
	in_devenv assay check --list
	echo "$output"
	[ "$status" -eq 0 ]
	[ "$output" = "$(printf '%s\n' 'dependency-cruiser (fast, off)' 'knip (fast)' 'mutation (off)' \
		osv-scanner-typescript 'oxlint (fast)' oxlint-type-aware vitest)" ]
	in_devenv assay check
	echo "$output"
	[ "$status" -eq 0 ]
	local n
	for n in knip osv-scanner-typescript oxlint oxlint-type-aware vitest; do
		[[ $output == *$'\n'"  skipped: $n (no package.json)"$'\n'* ]]
	done
	[ "${lines[-1]%% in *}" = "5 checks passed (5 skipped)" ]
}

@test "TypeScript: a fresh pnpm project takes the preset under the cooldown, and passes devenv test with no source" {
	typescript_project "$ASSAY"
	shape
	holds pnpm-workspace.yaml 'minimumReleaseAge: 10080' 'allowBuilds: {}'
	# pnpm reads both from pnpm-workspace.yaml.
	in_devenv pnpm config get minimumReleaseAge
	[ "$output" = 10080 ]
	# The pre-commit hook runs the fast checks, the built-in ones (oxfmt over the preset's files) included.
	git add -A
	git commit --quiet -m project
	run devenv test
	echo "$output"
	[ "$status" -eq 0 ]
	# Every check ran, each with a log.
	local logs n
	logs=$(git rev-parse --absolute-git-dir)/assay
	for n in oxlint knip oxlint-type-aware vitest osv-scanner-typescript oxfmt preset findings; do [ -f "$logs/$n.log" ]; done
	[ ! -e "$logs/dependency-cruiser.log" ]
}

@test "TypeScript: after pnpm add of a dependency, the oxfmt check still passes on package.json" {
	typescript_project "$ASSAY"
	commit_all project
	devenv shell -- pnpm add ms@2.1.3
	jq -e '.dependencies.ms == "2.1.3"' package.json
	check_passes oxfmt
}

@test "TypeScript: oxlint, knip and the type-aware check fail on their defects and pass on the fix" {
	typescript_project
	sources
	commit_all project
	check_passes

	printf '%s\n' 'export function stop(): void {' '  debugger;' '}' >src/stop.ts
	check_fails oxlint "eslint(no-debugger)"
	rm src/stop.ts
	check_passes oxlint

	printf '%s\n' 'export const unused = 1;' >>src/sum.ts
	check_fails knip "Unused exports (1)"
	git checkout --quiet src/sum.ts
	check_passes knip

	printf '%s\n' 'export const label: string = sum([1]);' >>src/sum.ts
	check_fails oxlint-type-aware "TS2322"
	git checkout --quiet src/sum.ts
	printf '%s\n' '// @ts-expect-error TS2322: a number is no string' 'export const label: number = sum([1]);' \
		>>src/sum.ts
	check_fails oxlint-type-aware "TS2578"
	git checkout --quiet src/sum.ts
	printf '%s\n' '// oxlint-disable-next-line no-debugger -- nothing to silence here' \
		'export const total: number = sum([1]);' >>src/sum.ts
	check_fails oxlint-type-aware "Unused oxlint-disable directive"
	git checkout --quiet src/sum.ts
	printf '%s\n' 'import { sum } from "./sum.js";' '' 'export async function later(): Promise<number> {' \
		'  return Promise.resolve(sum([1]));' '}' '' 'export function now(): void {' '  later();' '}' >src/later.ts
	check_fails oxlint-type-aware "no-floating-promises"
	printf '%s\n' 'import { sum } from "./sum.js";' '' 'export async function later(): Promise<number> {' \
		'  return Promise.resolve(sum([1]));' '}' '' 'export async function now(): Promise<void> {' '  await later();' \
		'}' >src/later.ts
	check_passes oxlint-type-aware
	# No check edits the tree: oxlint applies no fix.
	run git status --porcelain --untracked-files=no
	[ -z "$output" ]
}

@test "TypeScript: vitest fails with a test; a file no test imports is in lcov.info and fails the new code" {
	typescript_project
	sources
	commit_all project
	printf '%s\n' 'import { expect, test } from "vitest";' '' 'test("fails", () => {' '  expect(1).toBe(2);' '});' \
		>test/fails.test.ts
	check_fails vitest "1 failed"
	rm test/fails.test.ts

	printf '%s\n' 'export function lonely(value: number): number {' '  return value + 1;' '}' >src/lonely.ts
	# V8 counts the function's first two lines, not its closing brace.
	check_fails vitest "(new code: 0 of 2 lines covered, 0%, under 80%)"
	local report
	report=$(git rev-parse --absolute-git-dir)/assay/vitest/lcov.info
	awk '$0 == "SF:src/lonely.ts", $0 == "end_of_record"' "$report" >"$T/lonely"
	grep -qx 'DA:2,0' "$T/lonely"

	printf '%s\n' 'import { expect, test } from "vitest";' '' 'import { lonely } from "../src/lonely.js";' '' \
		'test("lonely adds one", () => {' '  expect(lonely(1)).toBe(2);' '});' >test/lonely.test.ts
	in_devenv assay check vitest
	echo "$output"
	[ "$status" -eq 0 ]
	[[ ${lines[1]} == "ok   vitest "*"(new code: 2 of 2 lines covered)" ]]
}

@test "TypeScript: with ASSAY_SEED, a failing fast-check property fails the same way on two runs" {
	typescript_project
	printf '%s\n' 'import * as fc from "fast-check";' 'import { test } from "vitest";' '' 'test("small", () => {' \
		'  fc.assert(fc.property(fc.integer(), (n) => n < 1000));' '});' >"$T/property.test.ts"
	mkdir test
	cp "$T/property.test.ts" test/
	commit_all project
	local log runs=()
	log=$(git rev-parse --absolute-git-dir)/assay/vitest.log
	local i
	for i in 1 2; do
		check_fails vitest "Property failed"
		grep -o '{ seed: [-0-9]*, path: "[0-9:]*"' "$log" >"$T/run$i"
		runs+=("$(cat "$T/run$i")")
	done
	[ "${runs[0]}" = "${runs[1]}" ]
	[[ ${runs[0]} == '{ seed: 42, path: '* ]]
	# assay.seed reaches fast-check through ASSAY_SEED.
	typescript_devenv '' 'assay.seed = 7;'
	check_fails vitest "Property failed"
	grep -q '{ seed: 7, path: ' "$log"
}

@test "TypeScript: the advisory check fails on a vulnerable version the change adds, not on one locked at the base" {
	typescript_project
	commit_all project
	check_passes osv-scanner-typescript
	devenv shell -- pnpm add minimist@1.2.5
	commit_all "a vulnerable version, locked at the base"
	in_devenv assay check --base HEAD osv-scanner-typescript
	echo "$output"
	[ "$status" -eq 0 ]
	devenv shell -- pnpm add lodash@4.17.20
	in_devenv assay check --base HEAD osv-scanner-typescript
	echo "$output"
	[ "$status" -eq 1 ]
	[[ $output == *"pnpm-lock.yaml: lodash 4.17.20 (npm)"* ]]
	[[ $output != *"minimist"* ]]
}

@test "TypeScript: in languages.javascript.directory, the preset and every check work below the root" {
	typescript_project "$ASSAY_LANGUAGES" frontend
	sources frontend
	commit_all project
	check_passes
	# The report names each file from the repo root, so that a new file's lines count where diff-cover sees them.
	local gitdir
	gitdir=$(git rev-parse --absolute-git-dir)
	grep -qx 'SF:frontend/src/sum.ts' "$gitdir/assay/vitest/lcov.info"
	printf '%s\n' 'export function lonely(value: number): number {' '  return value + 1;' '}' >frontend/src/lonely.ts
	check_fails vitest "(new code: 0 of 2 lines covered"
	[[ $output == *"frontend/src/lonely.ts (0.0%): Missing lines 1-2"* ]]
}

@test "TypeScript: in languages.javascript.directory, the built-in oxfmt check takes the project's .oxfmtrc.json" {
	typescript_project "$ASSAY" frontend
	commit_all project
	devenv shell -- bash -ec 'cd frontend && pnpm add ms@2.1.3'
	check_passes oxfmt
}

@test "TypeScript: dependency-cruiser, once on, is added by assay preset typescript, and fails on a broken rule" {
	typescript_project
	sources
	commit_all project
	typescript_devenv '' 'assay.checks.dependency-cruiser.enable = true;'
	check_fails dependency-cruiser "assay preset typescript adds dependency-cruiser"
	in_devenv assay preset typescript
	echo "$output"
	[ "$status" -eq 0 ]
	output_is 'added dependency dependency-cruiser'
	# dependency-cruiser's rules, with a src/ that imports from test/.
	dependency_cruiser() {
		printf '%s\n' 'module.exports = {' '  forbidden: [' \
			'    { name: "src-not-test", severity: "error", from: { path: "^src" }, to: { path: "^test" } },' '  ],' \
			'  options: {' "$1" '    doNotFollow: { path: "node_modules" },' '    exclude: { path: "node_modules" },' \
			'    tsConfig: { fileName: "tsconfig.json" },' '  },' '};' >.dependency-cruiser.cjs
	}
	dependency_cruiser ''
	printf '%s\n' 'import { sum } from "../src/sum.js";' '' 'export const six = sum([1, 2, 3]);' >test/six.ts
	printf '%s\n' 'import { six } from "../test/six.js";' '' 'export const seven = six + 1;' >src/seven.ts
	# dependency-cruiser 18 reads the sources through the API of the TypeScript the preset adds (7.1 or later).
	check_fails dependency-cruiser "src-not-test"
	[[ $output != *"read none of the TypeScript sources"* ]]
	# Without the import from test/, the rule holds.
	mv src/seven.ts seven.ts.kept
	check_passes dependency-cruiser
	mv seven.ts.kept src/seven.ts
	# It reads nothing through TypeScript 7.0's: the check fails rather than pass.
	devenv shell -- pnpm add -D typescript@7.0.2
	check_fails dependency-cruiser "dependency-cruiser read none of the TypeScript sources"
	# swc reads it; its build script is not needed.
	printf '%s\n' 'minimumReleaseAge: 10080' 'allowBuilds:' '  "@swc/core": false' >pnpm-workspace.yaml
	devenv shell -- pnpm add -D @swc/core
	dependency_cruiser '    parser: "swc",'
	check_fails dependency-cruiser "src-not-test"
	rm src/seven.ts test/six.ts
	check_passes dependency-cruiser
}

@test "TypeScript: mutation, off by default, runs nothing; once on, assay preset adds StrykerJS, and a survivor fails" {
	local gitdir
	typescript_project
	sources
	printf '%s\n' 'export function double(value: number): number {' '  return value * 2;' '}' >src/double.ts
	printf '%s\n' 'import { test } from "vitest";' '' 'import { double } from "../src/double.js";' '' \
		'test("double runs", () => {' '  double(3);' '});' >test/double.test.ts
	commit_all project
	in_devenv assay check --list
	[[ $output == *$'\n'"mutation (off)"$'\n'* ]]
	typescript_devenv '' 'assay.checks.mutation.enable = true;'
	in_devenv assay preset typescript
	echo "$output"
	[ "$status" -eq 0 ]
	output_is 'added dependency @stryker-mutator/core' 'added dependency @stryker-mutator/vitest-runner'
	commit_all "StrykerJS"
	# The new code: the function, whose test asserts nothing.
	printf '%s\n' 'export function triple(value: number): number {' '  return value * 3;' '}' >src/triple.ts
	printf '%s\n' 'import { test } from "vitest";' '' 'import { triple } from "../src/triple.js";' '' \
		'test("triple runs", () => {' '  triple(3);' '});' >test/triple.test.ts
	check_fails mutation "typescript: survived: src/triple.ts:2:"
	[[ $output == *"(Survived)"* ]]
	printf '%s\n' 'import { expect, test } from "vitest";' '' 'import { triple } from "../src/triple.js";' '' \
		'test("triple multiplies by three", () => {' '  expect(triple(3)).toBe(9);' '});' >test/triple.test.ts
	check_passes mutation
	gitdir=$(git rev-parse --absolute-git-dir)
	grep -q ' 0 survived$' "$gitdir/assay/mutation.log"
	# StrykerJS left nothing in the project.
	run git status --porcelain --ignored -- reports .stryker-tmp stryker.log
	[ -z "$output" ]
}

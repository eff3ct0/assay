bats_require_minimum_version 1.5.0
# shellcheck source=test/helpers.bash
source "${BATS_TEST_DIRNAME:?}/helpers.bash"

# The mutation check, `assay builtin mutation <language>...`, with the stubs of cargo-mutants and StrykerJS in
# test/stub/, which take a line of new code holding a marker comment (`// survives`, `// caught`, ...) for a mutant with
# that outcome.

# rust_repo: a repo with a Cargo.toml and a library, its one commit the base, as the current directory.
rust_repo() {
	local_repo
	no_checks
	languages rust
	printf '%s\n' '[package]' 'name = "demo"' >Cargo.toml
	mkdir src
	printf '%s\n' 'pub fn one() -> u8 {' '    1' '}' >src/lib.rs
	git add -A
	git commit --quiet -m base
	export CARGO_MUTANTS_STUB_CALLS=$T/cargo-mutants.calls CARGO_MUTANTS_STUB_DIFF=$T/cargo-mutants.diff
}

# typescript_repo [<directory>]: a repo with a package.json and a module in the directory given (the root without one),
# its one commit the base, as the current directory.
typescript_repo() {
	local_repo
	no_checks
	languages javascript
	local at=${1:+$1/}
	if [ -n "${1:-}" ]; then
		jq --arg d "$1" '.presetDirectories = {typescript: $d}' "$ASSAY_CONFIG" >"$ASSAY_CONFIG.new"
		mv "$ASSAY_CONFIG.new" "$ASSAY_CONFIG"
	fi
	mkdir -p "${at}src" "${at}test"
	echo '{}' >"${at}package.json"
	printf '%s\n' 'export function one(): number {' '  return 1;' '}' >"${at}src/one.ts"
	git add -A
	git commit --quiet -m base
	export STRYKER_STUB_CALLS=$T/stryker.calls STRYKER_STUB_CONFIG=$T/stryker.json
}

@test "Rust: a mutant on new code that survives fails, named, cargo-mutants taking the whole workspace and the change" {
	rust_repo
	printf '%s\n' '' 'pub fn double(x: u64) -> u64 {' '    x * 2 // survives' '}' >>src/lib.rs
	# An untracked file is new code too.
	printf '%s\n' 'pub fn two() -> u8 {' '    2 // caught' '}' >src/two.rs
	run --separate-stderr "$assay" builtin mutation rust
	echo "$output$stderr"
	[ "$status" -eq 1 ]
	[[ $output == *$'\n'"rust: survived: src/lib.rs:6:5: replace with survives"$'\n'* ]]
	[ "${lines[-1]}" = "rust: 2 mutants on new code: 1 caught, 0 timed out (caught), 0 unviable (not counted), 1 survived" ]
	local out
	out=$(git rev-parse --absolute-git-dir)/assay/mutation/rust
	holds "$CARGO_MUTANTS_STUB_CALLS" "--workspace --no-shuffle --colors never --in-diff <diff> --output $out"
	grep -qxF '+++ b/src/two.rs' "$CARGO_MUTANTS_STUB_DIFF"
	grep -qxF '+++ b/src/lib.rs' "$CARGO_MUTANTS_STUB_DIFF"
	# Nothing in the tree: cargo-mutants' output is under assay's directory.
	[ ! -e mutants.out ]
	[ -f "$out/mutants.out/outcomes.json" ]
}

@test "Rust: caught and timed-out mutants pass, an unviable one does not count" {
	rust_repo
	printf '%s\n' '' 'pub fn f(x: u64) -> u64 {' '    x * 2 // caught' '}' 'pub fn g(x: u64) -> u64 {' \
		'    x + 1 // timeout' '}' 'pub fn h() -> u8 {' '    1 // unviable' '}' >>src/lib.rs
	run --separate-stderr "$assay" builtin mutation rust
	echo "$output$stderr"
	[ "$status" -eq 0 ]
	[ "${lines[-1]}" = "rust: 3 mutants on new code: 1 caught, 1 timed out (caught), 1 unviable (not counted), 0 survived" ]
	[[ $output != *"survived:"* ]]
}

@test "Rust: no new code passes; the tests failing before any mutant fails" {
	rust_repo
	run --separate-stderr "$assay" builtin mutation rust
	echo "$output"
	[ "$status" -eq 0 ]
	[ "${lines[-1]}" = "rust: no mutant on new code" ]
	[ ! -s "$CARGO_MUTANTS_STUB_DIFF" ]
	printf '%s\n' '' 'pub fn f() -> u8 {' '    2 // caught' '}' >>src/lib.rs
	run --separate-stderr env CARGO_MUTANTS_STUB_EXIT=4 "$assay" builtin mutation rust
	echo "$output"
	[ "$status" -eq 1 ]
	[ "${lines[-1]}" = "rust: the tests fail before any mutant is applied: make them pass first" ]
	run --separate-stderr env CARGO_MUTANTS_STUB_EXIT=1 "$assay" builtin mutation rust
	echo "$output"
	[ "$status" -eq 1 ]
	[ "${lines[-1]}" = "rust: cargo-mutants failed (exit 1)" ]
}

@test "Rust: --base names the base the change's diff starts from" {
	rust_repo
	printf '%s\n' '' 'pub fn f() -> u8 {' '    2 // caught' '}' >>src/lib.rs
	git commit --quiet -am "f"
	run --separate-stderr "$assay" builtin mutation --base HEAD rust
	echo "$output"
	[ "$status" -eq 0 ]
	[ "${lines[-1]}" = "rust: no mutant on new code" ]
	run --separate-stderr "$assay" builtin mutation --base HEAD~1 rust
	echo "$output"
	[ "$status" -eq 0 ]
	[ "${lines[-1]}" = "rust: 1 mutants on new code: 1 caught, 0 timed out (caught), 0 unviable (not counted), 0 survived" ]
}

@test "Rust: without Cargo.toml it is skipped; without cargo-mutants, exit 127" {
	rust_repo
	mv Cargo.toml "$T/"
	run --separate-stderr "$assay" builtin mutation rust
	[ "$status" -eq 0 ]
	output_is "rust: skipped (no Cargo.toml)"
	mv "$T/Cargo.toml" .
	local path
	path=$(path_without cargo-mutants)
	run -127 --separate-stderr env PATH="$path" "$assay" builtin mutation rust
	output_is "rust: cannot find cargo-mutants on the PATH: the mutation check brings it once it is on"
}

@test "TypeScript: what git ignores stays out of StrykerJS's sandbox, each path a pattern of its own" {
	typescript_repo frontend
	printf '%s\n' '.devenv' 'dist' 'a[[]b' >.gitignore
	mkdir -p .devenv/profile frontend/dist 'frontend/a[b' frontend/kept
	touch .devenv/profile/x frontend/dist/x 'frontend/a[b/x' frontend/kept/x
	printf '%s\n' 'export const a = 1; // caught' >frontend/src/a.ts
	run --separate-stderr "$assay" builtin mutation typescript
	echo "$output$stderr"
	[ "$status" -eq 0 ]
	jq -e '.ignorePatterns | sort == (["/a\\[b/", "/dist/"] | sort)' "$STRYKER_STUB_CONFIG"
}

@test "TypeScript: survived and uncovered mutants on new code fail; StrykerJS gets the change's lines of the project's sources" {
	typescript_repo
	printf '%s\n' '' 'export function double(x: number): number {' '  return x * 2; // survives' '}' \
		'export function triple(x: number): number {' '  return x * 3; // nocov' '}' >>src/one.ts
	printf '%s\n' 'export const two = 2; // caught' >src/two.ts
	# Tests, declarations and configuration are not mutated.
	printf '%s\n' 'test("x", () => {}); // survives' >test/one.test.ts
	printf '%s\n' 'export declare const d: number; // survives' >src/d.d.ts
	printf '%s\n' 'export default {}; // survives' >vitest.config.ts
	mkdir -p src/__tests__
	printf '%s\n' 'export const h = 1; // survives' >src/__tests__/helper.ts
	printf '%s\n' 'export const h = 1; // survives' >test/helper.ts
	run --separate-stderr "$assay" builtin mutation typescript
	echo "$output$stderr"
	[ "$status" -eq 1 ]
	holds "$STRYKER_STUB_CALLS" "$PWD: src/one.ts:4-10 src/two.ts:1-1"
	[[ $output == *$'\n'"typescript: survived: src/one.ts:6:10: ArithmeticOperator (Survived): x / 2"$'\n'* ]]
	[[ $output == *$'\n'"typescript: survived: src/one.ts:9:10: ArithmeticOperator (NoCoverage): x / 2"$'\n'* ]]
	[ "${lines[-1]}" = "typescript: 3 mutants on new code: 1 caught, 0 timed out (caught), 0 unviable (not counted), 0 ignored, 2 survived" ]
	# StrykerJS's configuration, reports and sandbox are under assay's directory, with the Vitest runner named.
	local out
	out=$(git rev-parse --absolute-git-dir)/assay/mutation/typescript
	jq -e --arg out "$out" '.testRunner == "vitest" and .plugins == ["@stryker-mutator/vitest-runner"]
		and .jsonReporter.fileName == "\($out)/mutation.json" and .tempDirName == "\($out)/tmp"
		and .incremental == false' "$STRYKER_STUB_CONFIG"
	run git status --porcelain --ignored -- reports .stryker-tmp
	[ -z "$output" ]
}

@test "TypeScript: killed and timed-out mutants pass, compile and runtime errors and ignored ones do not count" {
	typescript_repo
	printf '%s\n' 'export const a = 1; // caught' 'export const b = 2; // timeout' 'export const c = 3; // compile-error' \
		'export const d = 4; // ignored' >src/more.ts
	run --separate-stderr "$assay" builtin mutation typescript
	echo "$output$stderr"
	[ "$status" -eq 0 ]
	[ "${lines[-1]}" = "typescript: 4 mutants on new code: 1 caught, 1 timed out (caught), 1 unviable (not counted), 1 ignored, 0 survived" ]
}

@test "TypeScript: in a project below the root, StrykerJS runs there over its own files only" {
	typescript_repo frontend
	printf '%s\n' 'export const a = 1; // survives' >frontend/src/a.ts
	printf '%s\n' 'export const b = 1; // survives' >b.ts
	run --separate-stderr "$assay" builtin mutation typescript
	echo "$output$stderr"
	[ "$status" -eq 1 ]
	holds "$STRYKER_STUB_CALLS" "$PWD/frontend: src/a.ts:1-1"
	[[ $output == *$'\n'"typescript: survived: frontend/src/a.ts:1:10: ArithmeticOperator (Survived): x / 2"$'\n'* ]]
}

@test "TypeScript: no new source needs no StrykerJS; without it, exit 127 naming what adds it; its failure fails" {
	typescript_repo
	local path
	path=$(path_without stryker)
	printf '%s\n' 'test("x", () => {});' >test/one.test.ts
	run --separate-stderr env PATH="$path" "$assay" builtin mutation typescript
	[ "$status" -eq 0 ]
	output_is "typescript: no mutant on new code"
	printf '%s\n' 'export const a = 1; // caught' >src/a.ts
	run -127 --separate-stderr env PATH="$path" "$assay" builtin mutation typescript
	output_is "typescript: stryker is not on the PATH: assay preset typescript adds @stryker-mutator/core and @stryker-mutator/vitest-runner to the project's development dependencies while the mutation check is on, which pnpm install puts in node_modules"
	run --separate-stderr env STRYKER_STUB_FAIL=1 "$assay" builtin mutation typescript
	echo "$output"
	[ "$status" -eq 1 ]
	[ "${lines[-1]}" = "typescript: StrykerJS failed (exit 1)" ]
	rm package.json
	run --separate-stderr "$assay" builtin mutation typescript
	[ "$status" -eq 0 ]
	output_is "typescript: skipped (no package.json)"
}

@test "both languages run, each with its own command: one failing fails the check" {
	rust_repo
	languages rust javascript
	echo '{}' >package.json
	mkdir -p ts
	printf '%s\n' 'export const a = 1; // caught' >ts/a.ts
	printf '%s\n' '' 'pub fn f() -> u8 {' '    2 // survives' '}' >>src/lib.rs
	export STRYKER_STUB_CALLS=$T/stryker.calls
	run --separate-stderr "$assay" builtin mutation rust typescript
	echo "$output$stderr"
	[ "$status" -eq 1 ]
	[[ $output == *$'\n'"rust: 1 mutants on new code: 0 caught, 0 timed out (caught), 0 unviable (not counted), 1 survived"$'\n'* ]]
	[ "${lines[-1]}" = "typescript: 1 mutants on new code: 1 caught, 0 timed out (caught), 0 unviable (not counted), 0 ignored, 0 survived" ]
}

@test "the mutation check takes languages it knows, at least one" {
	local_repo
	run --separate-stderr "$assay" builtin mutation
	[ "$status" -eq 2 ]
	[[ $stderr == *"mutation needs the languages to mutate: rust typescript"* ]]
	run --separate-stderr "$assay" builtin mutation python
	[ "$status" -eq 2 ]
	[[ $stderr == *"mutation: no language 'python'; it takes rust typescript"* ]]
	run --separate-stderr "$assay" builtin mutation --fast rust
	[ "$status" -eq 2 ]
	[[ $stderr == *"mutation: unknown option '--fast'"* ]]
}

@test "off by default, the mutation check runs nothing; turned on, it fails on a survivor like any check" {
	rust_repo
	PATH=$DEVENV_STUB_PROFILE:$PATH
	check mutation 'assay builtin mutation rust' --off --requires Cargo.toml
	printf '%s\n' '' 'pub fn f() -> u8 {' '    2 // survives' '}' >>src/lib.rs
	run --separate-stderr "$assay" check --base HEAD
	[ "$status" -eq 0 ]
	[ ! -e "$CARGO_MUTANTS_STUB_CALLS" ]
	run --separate-stderr "$assay" check --base HEAD mutation
	[ "$status" -eq 2 ]
	[ "$stderr" = "assay: check 'mutation' is off in this repo" ]
	check mutation 'assay builtin mutation rust' --requires Cargo.toml
	run --separate-stderr "$assay" check --base HEAD
	echo "$output"
	[ "$status" -eq 1 ]
	[[ $output == *$'\n'"FAIL mutation "* ]]
	[[ $output == *$'\n'"rust: survived: src/lib.rs:"* ]]
}

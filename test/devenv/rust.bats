# shellcheck disable=SC2016 # the fixtures' Rust and Nix text is literal
bats_require_minimum_version 1.5.0
# shellcheck source=test/devenv/helpers.bash
source "${BATS_TEST_DIRNAME:?}/helpers.bash"

# Rust's default checks and preset, and the mutation check, through the real devenv, a Rust toolchain from rust-overlay
# (the rust template's), crates.io and RustSec's advisory database: a fixture crate built with `cargo init --lib` and
# `assay preset rust`, each check failing on a defect and passing on its fix. The consumers import assay with the
# languages' checks alone, except where `devenv test` runs them all.
#
# They use the nixpkgs assay's own devenv.lock pins (devenv-nixpkgs, as the templates do), and a fixed rust-overlay
# and toolchain, so that a run does not depend on upstream's latest.

export NIXPKGS_URL
NIXPKGS_URL=github:cachix/devenv-nixpkgs/$(jq -r .nodes.nixpkgs.locked.rev "$BATS_TEST_DIRNAME/../../devenv.lock")
rust_overlay_rev=1f26bb4b0f4cecf7c26719a27b80a581808b037b
rust_toolchain=1.101.0

# rust_devenv [extra configuration]: the rust template's devenv.nix, with the configuration given.
rust_devenv() {
	devenv_nix "{
  languages.rust = { enable = true; toolchainFile = ./rust-toolchain.toml; };
  ${1:-}
}"
}

# in_devenv <command>...: run the command in the devenv, with only its own stdout in output and lines.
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

# commit_all <message>: commit every change without the pre-commit hook, which runs the fast checks.
commit_all() {
	git add -A
	git commit --quiet --no-verify -m "$1"
}

# rust_consumer [assay source]: a consumer whose devenv.yaml also brings rust-overlay, with the rust template's
# rust-toolchain.toml at a fixed toolchain, and target/ ignored.
rust_consumer() {
	consumer "${1:-$ASSAY_LANGUAGES}"
	# The input goes among the others, above devenv.yaml's last two lines, its imports.
	{
		head -n -2 devenv.yaml
		printf '%s\n' '  rust-overlay:' "    url: github:oxalica/rust-overlay/$rust_overlay_rev" '    inputs:' '      nixpkgs:' \
			'        follows: nixpkgs' 'imports:' '  - assay/devenv'
	} >devenv.yaml.next
	mv devenv.yaml.next devenv.yaml
	printf '%s\n' '[toolchain]' "channel = \"$rust_toolchain\"" \
		'components = ["rustfmt", "clippy", "rust-analyzer", "rust-src", "llvm-tools"]' >rust-toolchain.toml
	echo target/ >>.gitignore
	git add -A
	git commit --quiet -m 'rust toolchain'
	rust_devenv
}

# rust_project [assay source]: a rust_consumer with the crate `cargo init --lib` writes, unpublished (publish = false),
# and Rust's preset taken by `assay preset rust`, whose output is checked; not committed.
rust_project() {
	rust_consumer "${1:-}"
	devenv shell -- bash -ec 'cargo init --lib --vcs none --name fixture >/dev/null 2>&1 &&
		sed -i "s/^edition = .*/&\npublish = false/" Cargo.toml && cargo generate-lockfile --quiet'
	in_devenv assay preset rust
	echo "$output$stderr"
	[ "$status" -eq 0 ]
	output_is 'wrote .cargo/config.toml' 'wrote deny.toml' 'wrote .assay-preset.json'
	diff "$ASSAY/preset/rust/1/deny.toml" deny.toml
	diff "$ASSAY/preset/rust/1/.cargo/config.toml" .cargo/config.toml
	holds .assay-preset.json '{' '  "rust": 1' '}'
}

# path_crate <name> <license>: a crate of the workspace, at <name>/, published (no publish = false) under the license
# given, which the fixture depends on by path.
path_crate() {
	devenv shell -- bash -ec "cargo new --lib --vcs none --name $1 $1 >/dev/null 2>&1 &&
		sed -i 's/^edition = .*/&\nlicense = \"$2\"/' $1/Cargo.toml && cargo add --quiet --path $1"
}

@test "Rust: --list shows cargo-fmt and cargo-shear fast, four full, mutation off; without Cargo.toml all are skipped" {
	rust_consumer
	in_devenv assay check --list
	echo "$output"
	[ "$status" -eq 0 ]
	[ "$output" = "$(printf '%s\n' cargo-deny cargo-deny-advisories 'cargo-fmt (fast)' 'cargo-shear (fast)' cargo-test \
		clippy 'mutation (off)')" ]
	in_devenv assay check
	echo "$output"
	[ "$status" -eq 0 ]
	local n
	for n in cargo-deny cargo-deny-advisories cargo-fmt cargo-shear cargo-test clippy; do
		[[ $output == *$'\n'"  skipped: $n (no Cargo.toml)"$'\n'* ]]
	done
	[ "${lines[-1]%% in *}" = "6 checks passed (6 skipped)" ]
}

@test "Rust: a fresh crate takes the preset, passes cargo deny's licenses, bans and sources, and devenv test" {
	rust_project "$ASSAY"
	shape
	in_devenv cargo deny check licenses bans sources
	echo "$stderr"
	[ "$status" -eq 0 ]
	# cargo 1.100 or later reads the preset's cooldown.
	in_devenv cargo --version
	[[ $output == "cargo $rust_toolchain "* ]]
	git add -A
	git commit --quiet -m project
	run devenv test
	echo "$output"
	[ "$status" -eq 0 ]
	local logs n
	logs=$(git rev-parse --absolute-git-dir)/assay
	for n in cargo-fmt cargo-shear clippy cargo-deny cargo-deny-advisories cargo-test oxfmt preset findings; do
		[ -f "$logs/$n.log" ]
	done
	[ ! -e "$logs/mutation.log" ]
}

@test "Rust: cargo-fmt, cargo-shear, cargo-deny and clippy fail on their defects and pass on the fix" {
	rust_project
	commit_all project
	check_passes

	printf '%s\n' 'pub fn spaced( ) -> u8 { 1 }' >>src/lib.rs
	check_fails cargo-fmt "Diff in"
	git checkout --quiet src/lib.rs
	check_passes cargo-fmt

	path_crate unused MIT
	check_fails cargo-shear "unused"
	rm -r unused
	git checkout --quiet Cargo.toml Cargo.lock
	check_passes cargo-shear

	# A dependency under a license the preset does not allow; the crate is published, so its license counts.
	path_crate copyleft GPL-3.0-only
	printf '%s\n' 'pub fn copyleft() -> u64 {' '    copyleft::add(1, 1)' '}' >>src/lib.rs
	check_fails cargo-deny "licenses FAILED"
	sed -i 's/^license = .*/license = "MIT"/' copyleft/Cargo.toml
	check_passes cargo-deny
	rm -r copyleft
	git checkout --quiet Cargo.toml Cargo.lock src/lib.rs

	# A crate-level allow of the lints that forbid allow: a compile error under -F, which -D would not catch.
	sed -i '1i #![allow(clippy::allow_attributes, clippy::allow_attributes_without_reason)]' src/lib.rs
	check_fails clippy "incompatible with previous forbid"
	git checkout --quiet src/lib.rs
	# An #[allow] with its reason still fails; an #[expect] that silences nothing fails too.
	printf '%s\n' '#[allow(dead_code, reason = "kept")]' 'fn kept() {}' >>src/lib.rs
	check_fails clippy "#[allow] attribute found"
	git checkout --quiet src/lib.rs
	printf '%s\n' '#[expect(dead_code, reason = "kept")]' 'pub fn used() {}' >>src/lib.rs
	check_fails clippy "this lint expectation is unfulfilled"
	git checkout --quiet src/lib.rs
	check_passes clippy
	# No check edits the tree.
	run git status --porcelain
	[ -z "$output" ]
}

@test "Rust: a new untested function fails cargo-test through diff-cover; a file no test calls is in the report" {
	rust_project
	commit_all project
	mkdir tests
	printf '%s\n' '#[test]' 'fn fails() {' '    assert_eq!(1, 2);' '}' >tests/fails.rs
	check_fails cargo-test "test result: FAILED"
	rm -r tests

	printf '%s\n' 'pub mod lonely;' >>src/lib.rs
	printf '%s\n' 'pub fn lonely(value: u64) -> u64 {' '    value + 1' '}' >src/lonely.rs
	check_fails cargo-test "under 80%)"
	local report
	report=$(git rev-parse --absolute-git-dir)/assay/cargo-test/lcov.info
	awk -v f="SF:$PWD/src/lonely.rs" '$0 == f, $0 == "end_of_record"' "$report" >"$T/lonely"
	grep -qx 'DA:1,0' "$T/lonely"
	[[ $output == *"src/lonely.rs (0.0%): Missing lines 1-3"* ]]

	printf '%s\n' '' '#[cfg(test)]' 'mod tests {' '    #[test]' '    fn adds_one() {' '        assert_eq!(super::lonely(1), 2);' \
		'    }' '}' >>src/lonely.rs
	in_devenv assay check cargo-test
	echo "$output"
	[ "$status" -eq 0 ]
	[[ ${lines[1]} == "ok   cargo-test "*"lines covered)" ]]
}

@test "Rust: with ASSAY_SEED, a proptest property tries the same inputs on two runs under assay check" {
	rust_project
	devenv shell -- cargo add --quiet --dev proptest@1.7
	mkdir tests
	# The property passes, and records each input it tried in SEEN.
	printf '%s\n' 'use proptest::prelude::*;' 'use std::io::Write;' '' 'proptest! {' \
		'    #![proptest_config(ProptestConfig::with_cases(8))]' '    #[test]' '    fn records(x in any::<u64>()) {' \
		'        let mut f = std::fs::OpenOptions::new().append(true).create(true)' \
		'            .open(std::env::var("SEEN").unwrap()).unwrap();' '        writeln!(f, "{x}").unwrap();' \
		'        prop_assert_eq!(fixture::add(x % 1000, 0), x % 1000);' '    }' '}' >tests/property.rs
	commit_all project
	local i n
	for i in 1 2; do
		SEEN=$T/seen$i in_devenv assay check cargo-test
		echo "$output"
		[ "$status" -eq 0 ]
		n=$(wc -l <"$T/seen$i")
		[ "$n" -ge 8 ]
	done
	diff "$T/seen1" "$T/seen2"
	# assay.seed reaches proptest through ASSAY_SEED.
	rust_devenv 'assay.seed = 7;'
	SEEN=$T/seen3 in_devenv assay check cargo-test
	[ "$status" -eq 0 ]
	run diff -q "$T/seen1" "$T/seen3"
	[ "$status" -eq 1 ]
}

@test "Rust: the advisory check fails on a vulnerable crate version the change adds, not on one locked at the base" {
	rust_project
	commit_all project
	check_passes cargo-deny-advisories
	devenv shell -- cargo add --quiet smallvec@=1.6.0
	check_fails cargo-deny-advisories "Cargo.lock: smallvec 1.6.0: RUSTSEC-2021-0003"
	commit_all "a vulnerable version, locked at the base"
	in_devenv assay check --base HEAD cargo-deny-advisories
	echo "$output"
	[ "$status" -eq 0 ]
	# Licenses, bans and sources still hold on the whole tree, smallvec included.
	check_passes cargo-deny
}

@test "Rust: mutation, off by default, runs nothing; once on, a mutant on new code that survives fails" {
	local gitdir
	rust_project
	commit_all project
	in_devenv assay check
	[ "$status" -eq 0 ]
	gitdir=$(git rev-parse --absolute-git-dir)
	[ ! -e "$gitdir/assay/mutation.log" ]
	rust_devenv 'assay.checks.mutation.enable = true;'
	printf '%s\n' '' 'pub fn double(x: u64) -> u64 {' '    x * 2' '}' '' '#[test]' 'fn double_runs() {' \
		'    let _ = double(3);' '}' >>src/lib.rs
	check_fails mutation "rust: survived: src/lib.rs:"
	sed -i 's/    let _ = double(3);/    assert_eq!(double(3), 6);/' src/lib.rs
	check_passes mutation
	grep -q ' 0 survived$' "$gitdir/assay/mutation.log"
	run git status --porcelain --ignored -- mutants.out mutants.out.old
	[ -z "$output" ]
}

@test "Rust: a Cargo.toml with no target is a broken project, whose checks fail" {
	rust_consumer
	printf '%s\n' '[package]' 'name = "broken"' 'version = "0.1.0"' 'edition = "2024"' 'publish = false' >Cargo.toml
	commit_all broken
	in_devenv assay check cargo-fmt cargo-shear clippy cargo-test
	echo "$output"
	[ "$status" -eq 1 ]
	[ "${lines[-1]%% in *}" = "4 of 4 checks failed" ]
}

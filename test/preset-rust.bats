bats_require_minimum_version 1.5.0
# shellcheck source=test/helpers.bash
source "${BATS_TEST_DIRNAME:?}/helpers.bash"

# Rust's preset through `assay preset`: deny.toml and .cargo/config.toml at the root, with no development dependency,
# so no package manager runs.

preset_dir=$BATS_TEST_DIRNAME/../preset/rust/1

# rust_repo: a repo whose devenv enables Rust, with a Cargo.toml committed, as the current directory.
rust_repo() {
	local_repo
	languages rust
	printf '%s\n' '[package]' 'name = "demo"' 'version = "0.1.0"' 'edition = "2024"' 'publish = false' >Cargo.toml
	git add Cargo.toml
	git commit --quiet -m project
}

@test "rust's preset applies with languages.rust once Cargo.toml is at the root, tracked or not, and not ignored" {
	local_repo
	languages rust
	run --separate-stderr "$assay" builtin preset
	[ "$status" -eq 0 ]
	touch Cargo.toml
	run --separate-stderr "$assay" builtin preset
	[ "$status" -eq 1 ]
	output_is "rust's preset applies (the repo has Cargo.toml), and .assay-preset.json does not list rust" \
		'run: assay preset rust'
	echo Cargo.toml >.gitignore
	run --separate-stderr "$assay" builtin preset
	[ "$status" -eq 0 ]
	rm .gitignore
	mkdir crate
	mv Cargo.toml crate/
	run --separate-stderr "$assay" builtin preset
	[ "$status" -eq 0 ]
}

@test "assay preset writes rust's deny.toml and .cargo/config.toml and records rust 1, without cargo" {
	rust_repo
	local path
	path=$(path_without cargo)
	run --separate-stderr env PATH="$path" "$assay" preset
	echo "$output$stderr"
	[ "$status" -eq 0 ]
	output_is 'wrote .cargo/config.toml' 'wrote deny.toml' 'wrote .assay-preset.json'
	diff "$preset_dir/deny.toml" deny.toml
	diff "$preset_dir/.cargo/config.toml" .cargo/config.toml
	holds .assay-preset.json '{' '  "rust": 1' '}'
	run --separate-stderr "$assay" builtin preset
	[ "$status" -eq 0 ]
	run --separate-stderr "$assay" preset rust
	[ "$status" -eq 0 ]
	output_is "rust's preset 1: up to date"
}

@test "rust's preset 1 holds the issue's licenses, private crates ignored, unknown sources denied, and a 7-day cooldown" {
	run yq -p toml -o json . "$preset_dir/deny.toml"
	[ "$status" -eq 0 ]
	jq -e '. == {
		licenses: {
			allow: ["MIT", "Apache-2.0", "Apache-2.0 WITH LLVM-exception", "BSD-2-Clause", "BSD-3-Clause", "ISC",
				"Unicode-3.0", "Zlib"],
			private: {ignore: true}
		},
		sources: {"unknown-registry": "deny", "unknown-git": "deny"}
	}' <<<"$output"
	run yq -p toml -o json . "$preset_dir/.cargo/config.toml"
	[ "$status" -eq 0 ]
	jq -e '. == {registry: {"global-min-publish-age": "7 days"}}' <<<"$output"
	# Nothing else: no clippy.toml, no rustfmt.toml, no development dependency.
	run bash -c 'cd "$1" && find . -type f | LC_ALL=C sort' _ "$preset_dir"
	output_is ./.cargo/config.toml ./deny.toml
	[ ! -e "$preset_dir.dependencies" ]
}

@test "a repo's own .deny.toml or .cargo/deny.toml is cargo-deny's, kept and shown against the preset's deny.toml" {
	rust_repo
	local own
	for own in .deny.toml .cargo/deny.toml; do
		git clean -fdxq
		mkdir -p .cargo
		printf '%s\n' '[licenses]' 'allow = ["MIT"]' >"$own"
		run --separate-stderr "$assay" preset rust
		echo "$output"
		[ "$status" -eq 1 ]
		[[ $output == *"kept $own"$'\n'* ]]
		[[ $output == *"--- $own, kept, against rust's preset 1 (the + lines are the preset's)"* ]]
		[[ $output == *"$own differs from rust's preset 1: extend it by hand"* ]]
		[ ! -e deny.toml ]
	done
}

@test "a repo's .cargo/config, which cargo reads in place of .cargo/config.toml, is kept and shown against the preset's" {
	rust_repo
	mkdir .cargo
	printf '%s\n' '[build]' 'jobs = 2' >.cargo/config
	run --separate-stderr "$assay" preset rust
	echo "$output"
	[ "$status" -eq 1 ]
	[ "${lines[0]}" = "kept .cargo/config" ]
	[[ $output == *'+global-min-publish-age = "7 days"'* ]]
	[ ! -e .cargo/config.toml ]
	diff "$preset_dir/deny.toml" deny.toml
}

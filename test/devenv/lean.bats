# shellcheck disable=SC2016 # the devenv's own $DEVENV_PROFILE is literal
bats_require_minimum_version 1.5.0
# shellcheck source=test/devenv/helpers.bash
source "${BATS_TEST_DIRNAME:?}/helpers.bash"

# The lean check through the real devenv: off by default, with no Lean in the devenv; turned on in a bash repo's
# devenv.nix, which brings Lean and bubblewrap, over the fixture test/fixtures/lean/ on devenv's rolling nixpkgs (Lean
# 4.35.0 or later, as assay's own devenv.lock pins it); and on with the Lean language, on the flake's nixpkgs, whose
# Lean is older.

# rolling_nixpkgs: the repo's devenv on the nixpkgs assay's own devenv pins, cachix/devenv-nixpkgs/rolling.
rolling_nixpkgs() {
	local rev
	rev=$(jq -r .nodes.nixpkgs.locked.rev "$BATS_TEST_DIRNAME/../../devenv.lock")
	sed -i "s#url: github:NixOS/nixpkgs/$NIXPKGS_REV#url: github:cachix/devenv-nixpkgs/$rev#" devenv.yaml
	git commit --quiet -am "rolling nixpkgs"
}

@test "lean: off and listed so, without Lean; on in a bash repo, it brings Lean, skips a repo with no lean/, and the fixture passes the full run with bats, leaving the tree clean; a bug fails bats alone" {
	consumer
	shape
	rolling_nixpkgs
	run --separate-stderr devenv shell -- assay check --list
	echo "$output"
	[ "$status" -eq 0 ]
	[[ $output == *$'\nlean (off)\n'* ]]
	run devenv shell -- bash -c 'test -e "$DEVENV_PROFILE/bin/lake"'
	[ "$status" -eq 1 ]

	devenv_nix '{ languages.shell.enable = true; assay.checks.lean.enable = true; }'
	git commit --quiet -am "lean on"
	run --separate-stderr devenv shell -- assay check --list
	[[ $output == *$'\nlean\n'* ]]
	run devenv shell -- bash -c 'test -x "$DEVENV_PROFILE/bin/lake" && test -x "$DEVENV_PROFILE/bin/bwrap"'
	[ "$status" -eq 0 ]
	run --separate-stderr devenv shell -- assay check lean
	echo "$output"
	[ "$status" -eq 0 ]
	[ "${lines[1]}" = "  skipped: lean (no lean/lakefile.*)" ]
	[ "${lines[2]}" = "skip lean (no lean/lakefile.*)" ]

	cp -r "$BATS_TEST_DIRNAME/../fixtures/lean/." .
	run --separate-stderr devenv shell -- assay preset bash
	echo "$output"
	[ "$status" -eq 0 ]
	git add -A
	git commit --quiet -m "the fixture"
	run --separate-stderr devenv shell -- assay check
	echo "$output"
	[ "$status" -eq 0 ]
	[[ $output == *$'\nok   bats '* ]]
	[[ $output == *$'\nok   lean '* ]]
	prints '' git status --porcelain

	sed -i 's/((10#${a\[i\]} < 10#${b\[i\]}))/((10#${a[i]} <= 10#${b[i]}))/' version.sh
	run --separate-stderr devenv shell -- assay check bats lean
	echo "$output"
	[ "$status" -eq 1 ]
	[[ ${lines[1]} == "FAIL bats "* ]]
	[[ ${lines[2]} == "ok   lean "* ]]
	[[ $output == *"version_compare '0' '0': lt, the reference says eq"* ]]
}

@test "lean: on with the Lean language, on the flake's nixpkgs, whose Lean is older than 4.35.0, the check fails naming the version it found" {
	consumer
	devenv_nix '{ languages.lean4.enable = true; }'
	mkdir lean
	printf '%s\n' 'name = "Proofs"' >lean/lakefile.toml
	git add -A
	git commit --quiet -m "lean on"
	version=$(nix eval --raw "github:NixOS/nixpkgs/$NIXPKGS_REV#lean4.version")
	run --separate-stderr devenv shell -- assay check --list
	[[ $output == *$'\nlean\n'* ]]
	run --separate-stderr devenv shell -- assay check lean
	echo "$output"
	[ "$status" -eq 1 ]
	[[ $output == *$'\n'"Lean $version found: the lean check needs Lean 4.35.0 or later, for lake check"$'\n'* ]]
}

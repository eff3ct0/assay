# shellcheck disable=SC2016 # the fixtures' shell text and the messages' backquotes are literal
bats_require_minimum_version 1.5.0
# shellcheck source=test/helpers.bash
source "${BATS_TEST_DIRNAME:?}/helpers.bash"

# The helpers assay's default checks run (devenv/bin/), against throwaway repos, with the real tools on the PATH.

bin=$BATS_TEST_DIRNAME/../devenv/bin

# listed <command>...: the NUL-terminated entries a command prints, one per line.
listed() {
	"$@" >"$T/listed" || return
	tr '\0' '\n' <"$T/listed"
}

@test "assay-files lists the files git sees that exist, matching git glob pathspecs from the root" {
	local_repo
	mkdir -p sub/deep
	printf '%s\n' ignored.nix >.gitignore
	touch top.nix sub/a.nix sub/deep/b.nix ignored.nix 'with space.nix' gone.nix notes.txt
	git add top.nix sub/a.nix gone.nix .gitignore
	git commit --quiet -m files
	rm gone.nix
	run listed "$bin/assay-files" '**/*.nix'
	[ "$status" -eq 0 ]
	[ "$output" = "$(printf '%s\n' sub/a.nix sub/deep/b.nix top.nix 'with space.nix')" ]
	run listed "$bin/assay-files" '*.nix'
	[ "$output" = "$(printf '%s\n' top.nix 'with space.nix')" ]
	cd sub
	run listed "$bin/assay-files" '*.nix'
	[ "$output" = "$(printf '%s\n' ../top.nix '../with space.nix')" ]
	run listed "$bin/assay-files"
	[[ $output == *"../notes.txt"* ]]
	[[ $output == *"../a.txt"* ]]
	[[ $output != *ignored.nix* ]]
}

@test "assay-files leaves out directories, such as a submodule" {
	local_repo
	git init --quiet "$T/module"
	commit_file "$T/module" inner.nix
	git -c protocol.file.allow=always submodule --quiet add "$T/module" mod
	git commit --quiet -m submodule
	run listed "$bin/assay-files"
	[ "$output" = "$(printf '%s\n' .gitmodules a.txt)" ]
}

@test "assay-nixf-tidy turns nixf-tidy's diagnostics into lines and a failure, and passes a clean file" {
	local_repo
	printf '{ a = 1; }\n' >good.nix
	printf '{\n  x = undefinedThing;\n}\n' >undefined.nix
	printf '{ a = (1 + ; }\n' >broken.nix
	run --separate-stderr "$bin/assay-nixf-tidy" good.nix
	[ "$status" -eq 0 ]
	[ -z "$output" ]
	run --separate-stderr "$bin/assay-nixf-tidy" good.nix undefined.nix broken.nix
	echo "$output"
	[ "$status" -eq 1 ]
	[ "${lines[0]}" = 'undefined.nix:2:7: error sema-undefined-variable: undefined variable `undefinedThing`' ]
	[[ ${lines[1]} == "broken.nix:1:"*": error parse-expected: expected "* ]]
	run --separate-stderr "$bin/assay-nixf-tidy"
	[ "$status" -eq 0 ]
}

# class_file: awk rules that set f to the file of each <class>, relative to the directory root names (ending in /).
class_file='
    /<source>/ { src = $0; sub(/.*<source>/, "", src); sub(/<\/source>.*/, "", src) }
    /<class / { f = $0; sub(/.*filename="/, "", f); sub(/".*/, "", f); if (f !~ /^\//) f = src (src ~ /\/$/ ? "" : "/") f; sub("^" root, "", f) }
'

# hits <cobertura.xml>: each line the report lists, as <file>:<line>:<hits>, the file relative to the current
# directory.
hits() {
	awk -v root="$PWD/" "$class_file"'
    /<line / { n = $0; sub(/.*number="/, "", n); sub(/".*/, "", n); h = $0; sub(/.*hits="/, "", h); sub(/".*/, "", h); print f ":" n ":" h }
  ' "$1" >"$T/hits" || return
	LC_ALL=C sort -t: -k1,1 -k2,2n "$T/hits"
}

# needs_kcov: skip the test where nixpkgs has no kcov (it has it for Linux only).
needs_kcov() {
	if ! command -v kcov >/dev/null; then skip "no kcov on this platform"; fi
}

# bash_project: scripts, tested or not, a test file, and files that are not shell scripts git sees. The test runs the
# tool through bash: the sandbox of `nix flake check` has no /usr/bin/env.
bash_project() {
	mkdir -p lib test
	printf 'greet() {\n\techo "hello $1"\n}\n' >lib/greet.sh
	printf '#!/usr/bin/env bash\nset -eu\necho "tool $1"\n' >tool
	printf '#!/usr/bin/env bash\necho untested\necho twice\n' >untested.sh
	chmod +x tool untested.sh
	# A library kcov does not take for a script: no .sh, no shebang, no "sh" in its first 80 bytes.
	printf 'quiet() {\n\ttrue\n}\n' >lib/quiet.bash
	printf 'x = 1\n' >other.py
	printf '%s\n' ignored.sh >.gitignore
	printf '#!/usr/bin/env bash\necho ignored\n' >ignored.sh
	cat >test/a.bats <<'BATS'
setup() { source "$BATS_TEST_DIRNAME/../lib/greet.sh"; }
@test "greets" { run greet you; [ "$output" = "hello you" ]; }
@test "runs the tool" { run bash "$BATS_TEST_DIRNAME/../tool" x; [ "$output" = "tool x" ]; }
BATS
	git add -A
}

@test "assay-bats runs the tests under kcov; its report lists every script git sees, those no test runs too" {
	needs_kcov
	local_repo
	bash_project
	run --separate-stderr "$bin/assay-bats" .git/assay/kcov
	echo "$output"
	[ "$status" -eq 0 ]
	[ "${lines[0]}" = 1..2 ]
	[ "${lines[2]}" = "ok 2 runs the tool" ]
	run hits .git/assay/kcov/bats/cobertura.xml
	echo "$output"
	[ "$output" = "$(printf '%s\n' lib/greet.sh:2:1 lib/quiet.bash:2:0 tool:2:1 tool:3:1 untested.sh:2:0 untested.sh:3:0)" ]
}

@test "assay-bats runs the tracked .bats files only" {
	needs_kcov
	local_repo
	bash_project
	printf '@test "untracked" { false; }\n' >test/untracked.bats
	run --separate-stderr "$bin/assay-bats" .git/assay/kcov
	echo "$output"
	[ "$status" -eq 0 ]
	[ "${lines[0]}" = 1..2 ]
}

@test "assay-bats fails with bats, starts from an empty report, and keeps kcov's trace noise out of its output" {
	needs_kcov
	local_repo
	bash_project
	mkdir -p .git/assay/kcov/bats
	echo stale >.git/assay/kcov/bats/cobertura.xml
	printf '@test "fails" { run printf "a\\nb\\n"; false; }\n' >test/b.bats
	git add test/b.bats
	run --separate-stderr "$bin/assay-bats" .git/assay/kcov
	echo "$output"
	[ "$status" -ne 0 ]
	[[ $output == *"not ok 3 fails"* ]]
	[[ $output != *kcov@* ]]
	[ "${lines[-1]}" = "assay-bats: kcov's and bats' standard error: .git/assay/kcov/kcov.stderr" ]
	[ -f .git/assay/kcov/kcov.stderr ]
	grep -q '<coverage' .git/assay/kcov/bats/cobertura.xml
}

@test "assay-bats with no test still writes the report, every script uncovered; with no script, an empty one" {
	needs_kcov
	local_repo
	bash_project
	git rm --quiet --force test/a.bats
	run --separate-stderr "$bin/assay-bats" .git/assay/kcov
	echo "$output"
	[ "$status" -eq 0 ]
	run hits .git/assay/kcov/bats/cobertura.xml
	[ "$output" = "$(printf '%s\n' lib/greet.sh:2:0 lib/quiet.bash:2:0 tool:2:0 tool:3:0 untested.sh:2:0 untested.sh:3:0)" ]
	rm -r lib tool untested.sh
	run --separate-stderr "$bin/assay-bats" .git/assay/kcov
	[ "$status" -eq 0 ]
	run hits .git/assay/kcov/bats/cobertura.xml
	[ -z "$output" ]
	mkdir -p test
	printf '@test "passes" { true; }\n' >test/c.bats
	git add test/c.bats
	run --separate-stderr "$bin/assay-bats" .git/assay/kcov
	[ "$status" -eq 0 ]
	[ "${lines[1]}" = "ok 1 passes" ]
	run hits .git/assay/kcov/bats/cobertura.xml
	[ -z "$output" ]
}

# python_project: a src/ layout as `uv init --lib` writes it, with Python's preset's .coveragerc and conftest.py, a module
# a test imports, one no test imports, and a file in .venv/ that is never measured.
python_project() {
	mkdir -p src/demo tests .venv/lib
	cp "$BATS_TEST_DIRNAME/../preset/python/2/.coveragerc" "$BATS_TEST_DIRNAME/../preset/python/2/conftest.py" .
	printf '%s\n' '[project]' 'name = "demo"' 'version = "0.1.0"' >pyproject.toml
	printf '%s\n' 'def double(x: int) -> int:' '    return 2 * x' >src/demo/__init__.py
	printf '%s\n' 'def lonely(x: int) -> int:' '    return x' >src/demo/lonely.py
	printf '%s\n' 'import sys' '' "sys.path.insert(0, 'src')" >tests/__init__.py
	printf '%s\n' 'from demo import double' '' '' 'def test_double() -> None:' '    assert double(2) == 4' \
		>tests/test_demo.py
	printf '%s\n' 'def venv_only() -> None:' '    pass' >.venv/lib/site.py
	printf '%s\n' .venv/ >.gitignore
	git add -A
}

@test "assay-pytest runs pytest under coverage.py; its report lists a module no test imports at 0%, not .venv/" {
	local_repo
	python_project
	run --separate-stderr "$bin/assay-pytest" .git/assay/pytest
	echo "$output"
	[ "$status" -eq 0 ]
	[ "${lines[0]}" = '$ coverage run --source=. -m pytest --hypothesis-profile=ci' ]
	[[ $output == *"1 passed"* ]]
	run hits .git/assay/pytest/coverage.xml
	echo "$output"
	[[ $output == *$'src/demo/__init__.py:1:1\nsrc/demo/__init__.py:2:1\n'* ]]
	[[ $output == *$'src/demo/lonely.py:1:0\nsrc/demo/lonely.py:2:0\n'* ]]
	[[ $output != *.venv* ]]
	# The data stays out of the tree.
	[ -f .git/assay/pytest/.coverage ]
	[ ! -e .coverage ]
}

@test "assay-pytest: no test is a pass, every source uncovered; a failing test fails; no Python file, an empty report" {
	local_repo
	python_project
	mv tests "$T/no-tests"
	run --separate-stderr "$bin/assay-pytest" .git/assay/pytest
	echo "$output"
	[ "$status" -eq 0 ]
	[[ $output == *"assay-pytest: pytest collected no test (exit 5), which passes"* ]]
	run hits .git/assay/pytest/coverage.xml
	[[ $output == *$'src/demo/__init__.py:2:0\n'* && $output == *$'src/demo/lonely.py:2:0'* ]]
	mkdir tests
	printf '%s\n' 'def test_fails() -> None:' '    assert 1 == 2' >tests/test_fails.py
	run --separate-stderr "$bin/assay-pytest" .git/assay/pytest
	[ "$status" -eq 1 ]
	[ ! -e .git/assay/pytest/coverage.xml ]
	mv src tests conftest.py "$T/no-tests"
	run --separate-stderr "$bin/assay-pytest" .git/assay/pytest
	echo "$output"
	[ "$status" -eq 0 ]
	[ "${lines[-1]}" = "assay-pytest: no Python file to cover; an empty report stands for coverage.py's" ]
	run hits .git/assay/pytest/coverage.xml
	[ -z "$output" ]
	grep -Fq '<sources/>' .git/assay/pytest/coverage.xml
}

@test "assay-pytest runs Hypothesis derandomized and without its example database: two runs try the same inputs" {
	local_repo
	python_project
	printf '%s\n' 'import os' '' 'from hypothesis import given, strategies as st' '' '' '@given(st.integers())' \
		'def test_seen(n: int) -> None:' '    with open(os.environ["SEEN"], "a") as f:' '        f.write(f"{n}\n")' \
		>tests/test_seen.py
	SEEN=$T/first "$bin/assay-pytest" .git/assay/pytest >/dev/null
	SEEN=$T/second "$bin/assay-pytest" .git/assay/pytest >/dev/null
	local seen
	seen=$(wc -l <"$T/first")
	[ "$seen" -gt 10 ]
	cmp "$T/first" "$T/second"
	# Hypothesis caches the source's constants under .hypothesis/ whatever the profile, but keeps no examples.
	[ ! -e .hypothesis/examples ]
}

@test "an empty Cobertura report passes the pytest check in a path with an ampersand" {
	local_repo
	mkdir "$T/space & co"
	mv .git "$T/space & co"
	cd "$T/space & co"
	check pytest "\"$bin/assay-pytest\" \"\$ASSAY_DIR/pytest\"" --coverage '$ASSAY_DIR/pytest/coverage.xml'
	run --separate-stderr "$assay" check --base HEAD pytest
	echo "$output"
	[ "$status" -eq 0 ]
	[[ ${lines[1]} == "ok   pytest "*"(new code: no lines to cover)" ]]
}

# fake_deptry: a deptry that prints its arguments, one per line, and exits with DEPTRY_EXIT (0 unless set), first on the
# PATH.
fake_deptry() {
	local bash_path
	bash_path=$(command -v bash)
	mkdir -p "$T/bin"
	printf '#!%s\nprintf "%%s\\n" "$@"\nexit "${DEPTRY_EXIT:-0}"\n' "$bash_path" >"$T/bin/deptry"
	chmod +x "$T/bin/deptry"
	PATH=$T/bin:$PATH
}

@test "assay-deptry runs deptry from the root with conftest.py left out, on top of the repo's own extend_exclude" {
	local_repo
	fake_deptry
	mkdir sub
	cd sub
	run --separate-stderr "$bin/assay-deptry"
	echo "$output"
	[ "$status" -eq 0 ]
	output_is "\$ deptry . --no-ansi --extend-exclude '(.*/)?conftest\\.py'" . --no-ansi --extend-exclude '(.*/)?conftest\.py'
	cd "$T/work"
	printf '%s\n' '[project]' 'name = "demo"' '' '[tool.deptry]' 'extend_exclude = ["scripts", "docs/.*"]' >pyproject.toml
	run --separate-stderr env DEPTRY_EXIT=1 "$bin/assay-deptry"
	[ "$status" -eq 1 ]
	[ "${lines[-1]}" = 'scripts,docs/.*,(.*/)?conftest\.py' ]
	printf '%s\n' '[project]' 'name = "demo"' >pyproject.toml
	run --separate-stderr "$bin/assay-deptry"
	[ "${lines[-1]}" = '(.*/)?conftest\.py' ]
}

# counters <cobertura.xml>: the root's, then each package's, lines-covered and lines-valid, then each class's
# line-rate, as <file>:<line-rate>, sorted: kcov writes the classes in no fixed order.
counters() {
	awk '
    /<coverage |<package / { c = $0; sub(/.*lines-covered="/, "", c); sub(/".*/, "", c); v = $0; sub(/.*lines-valid="/, "", v); sub(/".*/, "", v); print c "/" v }
  ' "$1" || return
	awk -v root="$PWD/" "$class_file"'
    /<class / { r = $0; sub(/.*line-rate="/, "", r); sub(/".*/, "", r); print f ":" r }
  ' "$1" >"$T/rates" || return
	LC_ALL=C sort "$T/rates"
}

@test "assay-bats gives each line of a multi-line string the most hits of the string and its statement's first line" {
	needs_kcov
	local_repo
	mkdir -p test
	cat >multi.sh <<'SH'
assigned='one
two'
printf '%s
' printed | awk '
  { print }
'
quoted="a
$assigned
b"
cat <<END
$quoted
END
untested() {
	awk '
    { print }
  '
}
SH
	# shfmt -f takes it for a shell script but cannot parse it: kcov's lines stay as they are.
	printf "if then\n'a\nb'\n" >broken.sh
	printf '@test "runs" { run bash "$BATS_TEST_DIRNAME/../multi.sh"; }\n' >test/a.bats
	git add -A
	run --separate-stderr "$bin/assay-bats" .git/assay/kcov
	echo "$output"
	[ "$status" -eq 0 ]
	run hits .git/assay/kcov/bats/cobertura.xml
	echo "$output"
	[ "$output" = "$(printf '%s\n' broken.sh:1:0 broken.sh:2:0 broken.sh:3:0 multi.sh:1:1 multi.sh:2:1 multi.sh:3:1 multi.sh:4:1 multi.sh:5:1 multi.sh:6:1 multi.sh:9:1 multi.sh:10:1 multi.sh:14:0 multi.sh:15:0 multi.sh:16:0)" ]
	run counters .git/assay/kcov/bats/cobertura.xml
	echo "$output"
	[ "$output" = "$(printf '%s\n' 8/14 8/14 broken.sh:0.000 multi.sh:0.727)" ]
}

# fake_vitest: a vitest that prints its arguments, one per line, writes an LCOV report into the reportsDirectory it is
# given, with one record for src/a.ts and one for an absolute path, and exits with VITEST_EXIT (0 unless set), first
# on the PATH.
fake_vitest() {
	local bash_path
	bash_path=$(command -v bash)
	mkdir -p "$T/bin"
	cat >"$T/bin/vitest" <<SH
#!$bash_path
printf '%s\n' "\$@"
for a; do
	case \$a in --coverage.reportsDirectory=*) out=\${a#*=} ;; esac
done
mkdir -p "\$out"
printf '%s\n' 'TN:' 'SF:src/a.ts' 'DA:1,1' 'end_of_record' 'TN:' 'SF:/abs/b.ts' 'DA:1,0' 'end_of_record' >"\$out/lcov.info"
exit "\${VITEST_EXIT:-0}"
SH
	chmod +x "$T/bin/vitest"
	PATH=$T/bin:$PATH
}

@test "assay-vitest runs Vitest once with V8 coverage over the sources into the directory given, passing with no test" {
	local_repo
	fake_vitest
	run --separate-stderr "$bin/assay-vitest" .git/assay/vitest
	echo "$output"
	[ "$status" -eq 0 ]
	local out
	out=$(realpath -m .git/assay/vitest)
	output_is "\$ vitest run --passWithNoTests --coverage.enabled --coverage.provider=v8 --coverage.reporter=lcov --coverage.reportsDirectory=$out --coverage.include=**/*.{js,jsx,mjs,cjs,ts,tsx,mts,cts}" \
		run --passWithNoTests --coverage.enabled --coverage.provider=v8 --coverage.reporter=lcov \
		"--coverage.reportsDirectory=$out" '--coverage.include=**/*.{js,jsx,mjs,cjs,ts,tsx,mts,cts}'
	# At the root, the report's paths stay as Vitest writes them.
	grep -qx 'SF:src/a.ts' "$out/lcov.info"
	run --separate-stderr env VITEST_EXIT=1 "$bin/assay-vitest" .git/assay/vitest
	[ "$status" -eq 1 ]
}

@test "assay-vitest, in a project below the root, makes the report's relative paths the root's" {
	local_repo
	fake_vitest
	mkdir frontend
	cd frontend
	run --separate-stderr "$bin/assay-vitest" ../.git/assay/vitest
	echo "$output"
	[ "$status" -eq 0 ]
	holds "$T/work/.git/assay/vitest/lcov.info" 'TN:' 'SF:frontend/src/a.ts' 'DA:1,1' 'end_of_record' 'TN:' 'SF:/abs/b.ts' \
		'DA:1,0' 'end_of_record'
}

@test "assay-vitest without vitest on the PATH exits 127, saying where it comes from" {
	local_repo
	local path
	path=$(path_without vitest)
	run --separate-stderr env PATH="$path" "$bin/assay-vitest" .git/assay/vitest
	[ "$status" -eq 127 ]
	[[ $output == "vitest is not on the PATH: assay preset typescript adds it"* ]]
}

# fake_depcruise <stderr line>: a depcruise that prints its arguments, one per line, then the line given on stderr, and
# exits with DEPCRUISE_EXIT (0 unless set), first on the PATH.
fake_depcruise() {
	local bash_path
	bash_path=$(command -v bash)
	mkdir -p "$T/bin"
	printf '#!%s\nprintf "%%s\\n" "$@"\necho %q >&2\nexit "${DEPCRUISE_EXIT:-0}"\n' "$bash_path" "$1" >"$T/bin/depcruise"
	chmod +x "$T/bin/depcruise"
	PATH=$T/bin:$PATH
}

@test "assay-depcruise validates the project with the repo's rules, and fails with dependency-cruiser" {
	local_repo
	fake_depcruise 'x 0 dependency violations'
	run --separate-stderr "$bin/assay-depcruise"
	echo "$output"
	[ "$status" -eq 0 ]
	output_is '$ depcruise --validate -- .' --validate -- . 'x 0 dependency violations'
	run --separate-stderr env DEPCRUISE_EXIT=1 "$bin/assay-depcruise"
	[ "$status" -eq 1 ]
}

@test "assay-depcruise fails when dependency-cruiser read no TypeScript, and exits 127 without it" {
	local_repo
	fake_depcruise "    This means it's likely to have missed TypeScript sources and dependencies."
	run --separate-stderr "$bin/assay-depcruise"
	echo "$output"
	[ "$status" -eq 1 ]
	[[ ${lines[-1]} == 'assay-depcruise: dependency-cruiser read none of the TypeScript sources'*'options.parser to "swc"'* ]]
	local path
	path=$(path_without depcruise)
	run --separate-stderr env PATH="$path" "$bin/assay-depcruise"
	[ "$status" -eq 127 ]
	[[ $output == "depcruise is not on the PATH: assay preset typescript adds dependency-cruiser"* ]]
}

# fake_cargo_llvm_cov: a cargo that prints its arguments, one per line, and PROPTEST_RNG_SEED, and for `cargo llvm-cov`
# writes an LCOV report at --output-path, exiting with CARGO_EXIT (0 unless set); and a cargo-llvm-cov beside it, both
# first on the PATH.
fake_cargo_llvm_cov() {
	local bash_path
	bash_path=$(command -v bash)
	mkdir -p "$T/bin"
	cat >"$T/bin/cargo" <<SH
#!$bash_path
printf '%s\n' "\$@" "seed \${PROPTEST_RNG_SEED:-unset}"
prev=
for a; do
	if [ "\$prev" = --output-path ]; then out=\$a; fi
	prev=\$a
done
printf '%s\n' 'SF:/abs/src/lib.rs' 'DA:1,1' 'end_of_record' >"\$out"
exit "\${CARGO_EXIT:-0}"
SH
	printf '#!%s\nexit 0\n' "$bash_path" >"$T/bin/cargo-llvm-cov"
	chmod +x "$T/bin/cargo" "$T/bin/cargo-llvm-cov"
	PATH=$T/bin:$PATH
}

@test "assay-cargo-test runs the workspace's tests once under cargo-llvm-cov, writing LCOV into the directory given" {
	local_repo
	fake_cargo_llvm_cov
	run --separate-stderr env PROPTEST_RNG_SEED=42 "$bin/assay-cargo-test" .git/assay/cargo-test
	echo "$output"
	[ "$status" -eq 0 ]
	local out
	out=$(realpath -m .git/assay/cargo-test)
	output_is "\$ PROPTEST_RNG_SEED=42 cargo llvm-cov --workspace --lcov --output-path $out/lcov.info" \
		llvm-cov --workspace --lcov --output-path "$out/lcov.info" 'seed 42'
	holds "$out/lcov.info" 'SF:/abs/src/lib.rs' 'DA:1,1' 'end_of_record'
	run --separate-stderr env CARGO_EXIT=101 "$bin/assay-cargo-test" .git/assay/cargo-test
	[ "$status" -eq 101 ]
	run --separate-stderr "$bin/assay-cargo-test"
	[ "$status" -eq 2 ]
	[ "$stderr" = "usage: assay-cargo-test <dir>" ]
}

@test "assay-cargo-test fails before any test when Cargo.lock locks a proptest older than 1.7.0, naming it" {
	local_repo
	fake_cargo_llvm_cov
	lock_proptest() {
		local v
		printf '%s\n' 'version = 4' '' '[[package]]' 'name = "demo"' 'version = "0.1.0"' >Cargo.lock
		for v; do printf '%s\n' '' '[[package]]' 'name = "proptest"' "version = \"$v\"" >>Cargo.lock; done
	}
	lock_proptest 1.6.0 0.10.3
	run --separate-stderr "$bin/assay-cargo-test" .git/assay/cargo-test
	echo "$output"
	[ "$status" -eq 1 ]
	output_is "Cargo.lock locks proptest 1.6.0, 0.10.3, which ignores PROPTEST_RNG_SEED: its property tests would take a new random seed on every run. Move it to 1.7.0 or later (cargo update -p proptest)."
	[ ! -e .git/assay/cargo-test/lcov.info ]
	lock_proptest 1.7.0
	run --separate-stderr "$bin/assay-cargo-test" .git/assay/cargo-test
	[ "$status" -eq 0 ]
	lock_proptest 1.11.2
	run --separate-stderr "$bin/assay-cargo-test" .git/assay/cargo-test
	[ "$status" -eq 0 ]
}

@test "assay-cargo-test without cargo-llvm-cov on the PATH exits 127, saying where it comes from" {
	local_repo
	local path
	path=$(path_without cargo-llvm-cov)
	run -127 --separate-stderr env PATH="$path" "$bin/assay-cargo-test" .git/assay/cargo-test
	[[ $output == "cargo-llvm-cov is not on the PATH: assay's module brings it with languages.rust.enable" ]]
}

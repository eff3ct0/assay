# shellcheck disable=SC2016 # the Lean text is literal
bats_require_minimum_version 1.5.0
# shellcheck source=test/helpers.bash
source "${BATS_TEST_DIRNAME:?}/helpers.bash"

# The lean check (`assay builtin lean`) over the bash fixture test/fixtures/lean/, in throwaway repos: version.sh, a
# bash function that compares dotted numeric versions; lean/, the Lake package with its Lean reference, the theorems
# that it is a total order, and its vectors; test/version.bats, which replays them with jq. The tests that run Lean
# need the real one, 4.35.0 or later, with a C compiler (for the vectors executable) and bubblewrap (lake check's
# sandbox): assay's devenv brings them to its bats check; elsewhere (the flake's dev shell and sandbox, whose nixpkgs
# has an older Lean) those tests are skipped. lake check runs for real twice, on the fixture as it is and on the
# axioms it must reject; the other tests that change lean/ stub it (lake_check_passes). And the report of changed
# theorem statements, which reads text only.

# lean_missing: why the real Lean cannot run here, or nothing.
lean_missing() {
	local out
	if ! out=$(lake --version 2>/dev/null); then
		echo "no lake on the PATH"
	elif ! [[ $out =~ Lean\ version\ 4\.([0-9]+)\. ]] || [ "${BASH_REMATCH[1]}" -lt 35 ]; then
		echo "Lean older than 4.35.0: $out"
	elif ! command -v cc >/dev/null || ! command -v bwrap >/dev/null; then
		echo "no C compiler or no bwrap on the PATH"
	fi
}

# The fixture, committed in a repo whose lean/.lake one run of the check has warmed: each test copies it.
setup_file() {
	export LEAN_MISSING
	LEAN_MISSING=$(lean_missing)
	[ -z "$LEAN_MISSING" ] || return 0
	export LEAN_TEMPLATE=${BATS_FILE_TMPDIR:?}/template
	mkdir "$LEAN_TEMPLATE"
	cp -r "$BATS_TEST_DIRNAME/fixtures/lean/." "$LEAN_TEMPLATE/"
	(
		cd "$LEAN_TEMPLATE" || exit 1
		export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
		git init --quiet
		git add -A
		git -c user.name=Test -c user.email=test@example.com commit --quiet -m fixture
		ASSAY_CONFIG=/dev/null "$BATS_TEST_DIRNAME/../assay.sh" builtin lean >"$BATS_FILE_TMPDIR/cold.log" 2>&1
	)
}

# lean_repo: a copy of the warmed fixture, the current directory, with the lean check turned on.
lean_repo() {
	[ -z "$LEAN_MISSING" ] || skip "$LEAN_MISSING"
	cp -a "$LEAN_TEMPLATE" "$T/work"
	cd "$T/work" || return 1
	lean_on
	git_dir=$(git rev-parse --absolute-git-dir)
}

# check_lean <status>: assay check lean, which must exit <status>; its log in $log.
check_lean() {
	run --separate-stderr "$assay" check lean
	echo "$output"
	cat "$git_dir/assay/lean.log"
	[ "$status" -eq "$1" ]
	log=$(cat "$git_dir/assay/lean.log")
}

# has <text>: the log holds the line.
has() {
	if ! grep -qxF -- "$1" <<<"$log"; then
		echo "the log has no line: $1"
		return 1
	fi
}

# lake_check_passes: puts first on the PATH a lake that runs the real one for everything but `lake check`, which passes
# at once. lake check replays all of Lean's core, a minute or more on each tree it has not audited: the tests whose
# change reaches lean/ but not the axioms use it, and the real one runs only where its verdict is what they prove.
lake_check_passes() {
	local real
	real=$(command -v lake)
	mkdir -p "$T/bin"
	printf '%s\n' "#!$BASH" 'if [ "${1:-}" = check ]; then echo "stub: lake check passes"; exit 0; fi' \
		"exec '$real' \"\$@\"" >"$T/bin/lake"
	chmod +x "$T/bin/lake"
	PATH=$T/bin:$PATH
}

# theorem <text>: append a declaration to the reference's module.
theorem() { printf '\n%s\n' "$1" >>lean/Proofs/Version.lean; }

@test "the fixture passes, leaves the tree as it was, and gives the same log on a cold and a warm run, in under a minute warm" {
	lean_repo
	SECONDS=0
	check_lean 0
	[ "$SECONDS" -lt 60 ]
	[[ ${lines[1]} == "ok   lean "* ]]
	has "every step passed: build, axioms, vectors, links"
	has "Lean default kernel accepts the solution"
	prints '' git status --porcelain --ignored=no
	# The cold run, in the template, differs only by where its git directory is.
	cold=$(cat "${BATS_FILE_TMPDIR:?}/cold.log")
	[ "${cold//"$LEAN_TEMPLATE/.git"/GIT_DIR}" = "${log//"$git_dir"/GIT_DIR}" ]
	first=$log
	check_lean 0
	[ "$log" = "$first" ]
}

# One tree, one lake check: a sorry in a module of its own, which the build fails on; an axiom of the package and
# native_decide in the reference's, which the build passes, so that only the audit names that module.
@test "a sorry fails the build and the axiom audit; an axiom of the package and native_decide pass the build and fail the audit; each names its axiom, theorem and module" {
	lean_repo
	printf '%s\n' 'import Proofs.Version' '' \
		'theorem cmp_total (a b : List Nat) : Proofs.Version.cmp a b ≠ .eq ∨ a = b := by sorry' >lean/Proofs/Sorry.lean
	echo 'import Proofs.Sorry' >>lean/Proofs.lean
	theorem 'axiom everything_holds : ∀ p : Prop, p'
	theorem 'theorem cmp_lt (a b : List Nat) : Proofs.Version.cmp a b = .lt := everything_holds _'
	theorem 'theorem cmp_small : Proofs.Version.cmp [1, 9] [1, 10] = .lt := by native_decide'
	check_lean 1
	[[ $log == *"warning: Proofs/Sorry.lean:"*": declaration uses \`sorry\`"* ]]
	has "build: lake build --wfail exit 1"
	has "- Proofs.Sorry"
	[[ $log != *"- Proofs.Version"* ]]
	# One error lists them all, the first on its own line.
	has "error: Axiom 'sorryAx' is not permitted; it is used by 'cmp_total'"
	has "Axiom 'everything_holds' is not permitted; it is used by 'cmp_lt'"
	has "Axiom 'cmp_small._native.native_decide.ax_1_1' is not permitted; it is used by 'cmp_small'"
	has "axioms: lake check exit 1"
	[ "${log#*$'\n'failing module: }" = $'Proofs.Sorry\nfailing module: Proofs.Version' ]
}

@test "the reference changed without regenerating the vectors fails on the stale file, with the command that writes them" {
	lean_repo
	lake_check_passes
	sed -i 's/let parts := \[0, 9, 10\]/let parts := [0, 1, 9, 10]/' lean/Proofs/Version.lean
	check_lean 1
	has "vectors: lean/vectors/Version.jsonl is stale: the reference computes other vectors"
	has "regenerate them: cd lean && rm -rf vectors && lake exe vectors vectors"
	[ "${log##*$'\n'}" = "failing module: Proofs.Version" ]
	(cd lean && rm -rf vectors && lake exe vectors vectors)
	check_lean 0
}

@test "a vectors file removed fails as missing, and as a module with no vectors" {
	lean_repo
	git rm --quiet lean/vectors/Version.jsonl
	check_lean 1
	has "vectors: lean/vectors/Version.jsonl is missing"
	has "links: lean/Proofs/Version.lean abstracts code but has no vectors file, lean/vectors/Version.jsonl"
	[ "${log##*$'\n'}" = "failing module: Proofs.Version" ]
}

@test "an extra vectors file fails" {
	lean_repo
	cp lean/vectors/Version.jsonl lean/vectors/Old.jsonl
	echo 'lean/vectors/Old.jsonl' >>test/version.bats
	check_lean 1
	has "vectors: lean/vectors/Old.jsonl is extra: no reference writes it"
}

@test "the proved-in comment removed from the bash file fails the links" {
	lean_repo
	sed -i '/assay: proved in/d' version.sh
	check_lean 1
	has 'links: version.sh does not name lean/Proofs/Version.lean back (a comment holding `assay: proved in lean/Proofs/Version.lean`)'
	[ "${log##*$'\n'}" = "failing module: Proofs.Version" ]
}

@test "an abstracts path that does not exist fails the links, and so does the comment that names the module" {
	lean_repo
	lake_check_passes
	sed -i 's/^-- assay: abstracts version.sh$/-- assay: abstracts nope.sh/' lean/Proofs/Version.lean
	check_lean 1
	has "links: lean/Proofs/Version.lean abstracts nope.sh, which is not a file git sees"
	has 'links: version.sh:4 names lean/Proofs/Version.lean, which does not abstract version.sh (no `-- assay: abstracts version.sh` line)'
	[ "${log##*$'\n'}" = "failing module: Proofs.Version" ]
}

@test "a proved-in comment naming no module fails the links" {
	lean_repo
	echo '# assay: proved in lean/Proofs/Nope.lean' >>version.sh
	check_lean 1
	has "links: version.sh:31 names lean/Proofs/Nope.lean, which is not a module git sees"
}

@test "the host test no longer naming the vectors file fails the links" {
	lean_repo
	sed -i 's#lean/vectors/Version.jsonl#lean/vectors/$name#; s#^@test#name=Version.jsonl\n@test#' test/version.bats
	check_lean 1
	has "links: lean/vectors/Version.jsonl is named by no file outside lean/: no host test replays it"
	[ "${log##*$'\n'}" = "failing module: Proofs.Version" ]
}

@test "lean/.lake not ignored fails, and the steps that write there are skipped" {
	lean_repo
	git rm --quiet lean/.gitignore
	check_lean 1
	has "lean/.lake is not ignored: lean/.gitignore needs the line /.lake, as lake new writes it"
	[[ $log != *'$ lake build'* ]]
}

@test "a bug in the bash function fails the host test on a vector, while lean passes" {
	lean_repo
	check bats 'bats test'
	sed -i 's/((10#${a\[i\]} < 10#${b\[i\]}))/((10#${a[i]} <= 10#${b[i]}))/' version.sh
	run --separate-stderr "$assay" check bats lean
	echo "$output"
	[ "$status" -eq 1 ]
	[[ ${lines[1]} == "FAIL bats "* ]]
	[[ ${lines[2]} == "ok   lean "* ]]
	[[ $output == *"version_compare '0' '0': lt, the reference says eq"* ]]
}

@test "with a Lean older than 4.35.0, the check fails naming the version it found" {
	local_repo
	mkdir -p lean "$T/bin"
	touch lean/lakefile.toml
	printf '%s\n' "#!$BASH" 'echo "Lake version 5.0.0-src (Lean version 4.29.1)"' >"$T/bin/lake"
	chmod +x "$T/bin/lake"
	PATH=$T/bin:$PATH run --separate-stderr "$assay" builtin lean
	[ "$status" -eq 1 ]
	[ "$output" = "Lean 4.29.1 found: the lean check needs Lean 4.35.0 or later, for lake check" ]
}

@test "without lake, assay builtin lean exits 127; without lean/lakefile.*, it passes with nothing to check" {
	local_repo
	mkdir -p "$T/git-only"
	git=$(command -v git)
	ln -s "$git" "$T/git-only/git"
	PATH=$T/git-only run -127 --separate-stderr "$BASH" "$assay" builtin lean
	[ "$status" -eq 127 ]
	[ "$stderr" = "assay: cannot find lake on the PATH" ]
	mkdir -p "$T/bin"
	printf '%s\n' "#!$BASH" 'exit 1' >"$T/bin/lake"
	chmod +x "$T/bin/lake"
	PATH=$T/bin:$PATH run --separate-stderr "$assay" builtin lean
	[ "$status" -eq 0 ]
	[ "$output" = "no lean/lakefile.* to check" ]
}

@test "the lean check, turned on in a repo with no lean/lakefile.*, is skipped" {
	shaped_repo
	lean_on
	run --separate-stderr "$assay" check lean
	echo "$output"
	[ "$status" -eq 0 ]
	[ "${lines[1]}" = "  skipped: lean (no lean/lakefile.*)" ]
	[ "${lines[2]}" = "skip lean (no lean/lakefile.*)" ]
}

# statements: lean/Proofs/Order.lean with two theorems, committed as the base.
statements() {
	local_repo
	mkdir -p lean/Proofs
	cat >lean/Proofs/Order.lean <<'LEAN'
namespace Proofs.Order

/-- Doc comments and comments are not part of a statement. -/
theorem le_refl' (a : Nat) : a ≤ a := Nat.le_refl a

theorem le_trans' (a b c : Nat)
    (hab : a ≤ b) -- the first step
    (hbc : b ≤ c) : a ≤ c := by
  omega

end Proofs.Order
LEAN
	git add lean
	git commit --quiet -m order
	check demo true
}

@test "a weakened statement of a theorem at the base is listed in assay check's header and in assay new-code's JSON" {
	statements
	sed -i 's/(hbc : b ≤ c) : a ≤ c/(hbc : b ≤ c) (h : 0 < a) : a ≤ c/' lean/Proofs/Order.lean
	run --separate-stderr "$assay" check --base HEAD
	echo "$output"
	[ "$status" -eq 0 ]
	[ "${lines[1]}" = "  statement changed: Proofs.Order.le_trans'" ]
	[[ ${lines[2]} == "ok   demo "* ]]
	run --separate-stderr "$assay" new-code --base HEAD
	[ "$status" -eq 0 ]
	prints "[\"Proofs.Order.le_trans'\"]" jq -c .statements_changed <<<"$output"
}

@test "a removed theorem is listed; a new theorem, a proof, a comment or whitespace changed are not" {
	statements
	sed -i "s/^theorem le_refl' (a : Nat) : a ≤ a := Nat.le_refl a$/theorem le_refl' (a : Nat) :\n    a ≤ a := by omega -- by omega/" \
		lean/Proofs/Order.lean
	sed -i 's/-- the first step/-- the first one/; s/^  omega$/  exact Nat.le_trans hab hbc/' lean/Proofs/Order.lean
	printf '%s\n' 'theorem zero_le'"'"' (a : Nat) : 0 ≤ a := Nat.zero_le a' >>lean/Proofs/Order.lean
	run --separate-stderr "$assay" check --base HEAD
	echo "$output"
	[[ ${lines[1]} == "ok   demo "* ]]
	run --separate-stderr "$assay" new-code --base HEAD
	[ "$status" -eq 0 ]
	prints false jq -c 'has("statements_changed")' <<<"$output"
	git rm --quiet --force lean/Proofs/Order.lean
	run --separate-stderr "$assay" check --base HEAD
	[ "${lines[1]}" = "  statement changed: Proofs.Order.le_refl'" ]
	[ "${lines[2]}" = "  statement changed: Proofs.Order.le_trans'" ]
}

@test "theorems of one name in two namespaces, and an equation-style theorem, are told apart" {
	statements
	cat >lean/Proofs/Shapes.lean <<'LEAN'
namespace A
theorem foo (n : Nat) : n = n := rfl
end A

namespace B
theorem foo (n : Nat) : n + 0 = n := rfl
end B

section
theorem eqn : ∀ n : Nat, n * 0 = 0
  | 0 => rfl
  | _ + 1 => rfl
end

theorem bar (a : Nat) : a + 0 = a := rfl
LEAN
	git add lean
	git commit --quiet -m shapes
	run --separate-stderr "$assay" check --base HEAD
	[[ ${lines[1]} == "ok   demo "* ]]
	sed -i 's/^  | 0 => rfl$/  | 0 => by rfl/' lean/Proofs/Shapes.lean
	run --separate-stderr "$assay" check --base HEAD
	echo "$output"
	[[ ${lines[1]} == "ok   demo "* ]]
	sed -i 's/^theorem bar (a : Nat) : a + 0 = a/theorem bar (a : Nat) (h : a = 0) : a + 0 = a/; s/^theorem foo (n : Nat) : n + 0 = n/theorem foo (n : Nat) (h : 0 < n) : n + 0 = n/' \
		lean/Proofs/Shapes.lean
	run --separate-stderr "$assay" check --base HEAD
	echo "$output"
	[ "${lines[1]}" = "  statement changed: Proofs.Shapes.B.foo" ]
	[ "${lines[2]}" = "  statement changed: Proofs.Shapes.bar" ]
	[[ ${lines[3]} == "ok   demo "* ]]
}

@test "a statement that goes on over lines that start with |, a multi-line match or |a|, is compared whole" {
	statements
	cat >lean/Proofs/Bars.lean <<'LEAN'
theorem pick_pos (n : Nat) : (match n with
    | 0 => 1
    | _ + 1 => 2) > 0 := by
  cases n <;> decide

theorem abs_bound (a : Int) (h : -2 ≤ a ∧ a ≤ 2) :
    |a| ≤ 2 := by
  sorry
LEAN
	git add lean
	git commit --quiet -m bars
	sed -i 's/^    | _ + 1 => 2) > 0 := by$/    | _ + 1 => 3) > 0 := by/; s/^    |a| ≤ 2 := by$/    |a| ≤ 3 := by/' lean/Proofs/Bars.lean
	run --separate-stderr "$assay" check --base HEAD
	echo "$output"
	[ "${lines[1]}" = "  statement changed: Proofs.Bars.abs_bound" ]
	[ "${lines[2]}" = "  statement changed: Proofs.Bars.pick_pos" ]
	[[ ${lines[3]} == "ok   demo "* ]]
}

@test "a mutual block's end closes the block, not the namespace around it" {
	statements
	cat >lean/Proofs/Mutual.lean <<'LEAN'
namespace Parity
mutual
def isEven : Nat → Bool
  | 0 => true
  | n + 1 => isOdd n
def isOdd : Nat → Bool
  | 0 => false
  | n + 1 => isEven n
end

theorem after (n : Nat) : n + 0 = n := rfl
end Parity

theorem after (n : Nat) : 0 + n = n := Nat.zero_add n
LEAN
	git add lean
	git commit --quiet -m mutual
	run --separate-stderr "$assay" check --base HEAD
	echo "$output"
	[[ ${lines[1]} == "ok   demo "* ]]
	sed -i 's/^theorem after (n : Nat) : n + 0 = n := rfl$/theorem after (n : Nat) (h : 0 < n) : n + 0 = n := rfl/' lean/Proofs/Mutual.lean
	run --separate-stderr "$assay" check --base HEAD
	echo "$output"
	[ "${lines[1]}" = "  statement changed: Proofs.Mutual.Parity.after" ]
	[[ ${lines[2]} == "ok   demo "* ]]
}

@test "an equation-style theorem ends at its first | before a declaration with a :=; a line joined to the one before is whitespace" {
	statements
	cat >lean/Proofs/Ends.lean <<'LEAN'
theorem eqn : ∀ n : Nat, n * 0 = 0
  | 0 => rfl
  | _ + 1 => rfl

opaque secret : Nat := 0

theorem abs_bound (a : Int) (h : -2 ≤ a ∧ a ≤ 2) :
    |a| ≤ 2 := by
  sorry
LEAN
	git add lean
	git commit --quiet -m ends
	sed -i 's/^  | _ + 1 => rfl$/  | _ + 1 => by simp/' lean/Proofs/Ends.lean
	sed -i '/(h : -2 ≤ a ∧ a ≤ 2) :$/{N;s/:\n    |a| ≤ 2/: |a| ≤ 2/}' lean/Proofs/Ends.lean
	grep -qF '(h : -2 ≤ a ∧ a ≤ 2) : |a| ≤ 2 := by' lean/Proofs/Ends.lean
	run --separate-stderr "$assay" check --base HEAD
	echo "$output"
	[[ ${lines[1]} == "ok   demo "* ]]
}

@test "a # ends a statement only as a command: a prefix notation's change is listed, #eval after an equation-style theorem is not" {
	statements
	cat >lean/Proofs/Hash.lean <<'LEAN'
prefix:max "#" => List.length

theorem len_le (s t : List Nat) (h : #s ≤ #t) : #s ≤ #t := h

theorem eqn : ∀ n : Nat, n * 0 = 0
  | 0 => rfl
  | _ + 1 => rfl

#eval let x := 1; x
LEAN
	git add lean
	git commit --quiet -m hash
	sed -i 's/^  | _ + 1 => rfl$/  | _ + 1 => by simp/; s/: #s ≤ #t := h$/: #s ≤ #t + 1 := Nat.le_succ_of_le h/' lean/Proofs/Hash.lean
	run --separate-stderr "$assay" check --base HEAD
	echo "$output"
	[ "${lines[1]}" = "  statement changed: Proofs.Hash.len_le" ]
	[[ ${lines[2]} == "ok   demo "* ]]
}

@test "a # command ends a statement only where it starts a line, indented or not: a variable named as a command under a prefix notation is part of it" {
	statements
	cat >lean/Proofs/Time.lean <<'LEAN'
prefix:max "#" => List.length

theorem len_time (time t : List Nat) (h : #time ≤ #t) : #time ≤ #t := h

namespace N
  theorem eqn : ∀ n : Nat, n * 0 = 0
    | 0 => rfl
    | _ + 1 => rfl

  #eval let x := 1; x
end N
LEAN
	git add lean
	git commit --quiet -m time
	sed -i 's/^theorem len_time (time t : List Nat) (h : #time ≤ #t) : #time ≤ #t := h$/theorem len_time (time t : List Nat) (h : #time ≤ #t) : #time ≤ #t + 1 := Nat.le_succ_of_le h/; s/^    | _ + 1 => rfl$/    | _ + 1 => by simp/' \
		lean/Proofs/Time.lean
	run --separate-stderr "$assay" check --base HEAD
	echo "$output"
	[ "${lines[1]}" = "  statement changed: Proofs.Time.len_time" ]
	[[ ${lines[2]} == "ok   demo "* ]]
}

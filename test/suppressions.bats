# shellcheck disable=SC2016 # the fixtures' code is literal text
bats_require_minimum_version 1.5.0
# shellcheck source=test/helpers.bash
source "${BATS_TEST_DIRNAME:?}/helpers.bash"

# suppressions: a new suppression on new code names the rule it silences and gives a reason. A marker with a reason
# field gives it there; one without takes a comment on the same line or the line above.

# This file is a shell file, which the check reads for shellcheck's directives: shell fixtures spell the tool's name
# through this variable, so that this file holds none.
sc=shellcheck

# sup: assay builtin suppressions against $base, the commit the test's change starts from.
sup() {
	run --separate-stderr "$assay" builtin suppressions --base "$base"
	echo "$output"
	echo "$stderr"
}

# start: a repo whose base is its first commit.
start() {
	local_repo
	base=$(sha HEAD)
}

# problems: the problem lines of the last run, without the source lines under them and the closing line.
problems() { grep -E '^[^ ].*:[0-9]+: ' <<<"$output" || true; }

@test "a blanket noqa, an eslint-disable-next-line without a reason and a @ts-ignore fail" {
	start
	printf '%s\n' 'import os' 'x = 1  # noqa' >app.py
	printf '%s\n' '// eslint-disable-next-line no-console' 'console.log(1);' '// @ts-ignore' 'f(x);' >web.ts
	sup
	[ "$status" -eq 1 ]
	expected="app.py:2: noqa names no rule and gives no reason; write it like: # noqa: E501  # <why> (or with the reason in a comment on the line above)
    x = 1  # noqa
web.ts:1: eslint-disable-next-line gives no reason; give one, like: // eslint-disable-next-line no-console -- <why>
    // eslint-disable-next-line no-console
web.ts:3: @ts-ignore is not allowed; use @ts-expect-error, which fails once the error is gone, like: // @ts-expect-error TS2345: <why>
    // @ts-ignore
3 new suppressions fall short: each one names the rule it silences and gives a reason."
	diff <(echo "$expected") <(echo "$output")
}

@test "suppressions that name their rule and give a reason pass, in every language" {
	start
	cat >app.py <<'EOF'
import os  # noqa: F401  # re-exported for the plugin API
x = "a" * 200  # noqa: E501, W505 # a URL that cannot be split
# The stub is untyped.
y = untyped()  # type: ignore[no-untyped-call]
z = w.attr  # pyright: ignore[reportAttributeAccessIssue]  # set by the decorator
if TYPE_CHECKING:  # pragma: no cover  # only for the type checker
    pass
# ruff: noqa: E402  # the path setup must come first
# qlty-ignore(radarlint-python:python:S1192): the literals are the protocol
EOF
	cat >web.ts <<'EOF'
// eslint-disable-next-line no-console -- the CLI prints to the console
console.log(x);
/* eslint-disable no-restricted-syntax, max-lines -- generated code */
// oxlint-disable-next-line no-unused-vars -- kept for the API
// @ts-expect-error TS2345: the fixture is partial on purpose
f(partial);
/* @ts-expect-error TS2322 -- the test passes a wrong type */
// Stryker disable next-line EqualityOperator: both boundaries are equivalent here
// qlty-ignore(eslint:camelcase): public API cannot be renamed
const a = 1; // eslint-disable-line no-magic-numbers -- the protocol's version
/* eslint-disable-next-line
   no-console
   -- the CLI prints */
EOF
	cat >lib.rs <<'EOF'
#![allow(unused, reason = "scaffolding until the API lands")]
#[allow(clippy::too_many_lines, reason = "one match over every opcode")]
fn f() {}
#[expect(
    dead_code,
    reason = "used by the next migration"
)]
fn g() {}
// The mutant is equivalent: both branches return the same value.
#[mutants::skip]
fn h() {}
#[mutants::skip] // equivalent mutant
fn i() {}
EOF
	cat >Main.scala <<'EOF'
@nowarn("cat=deprecation") // the old API until 2.0
def f = ???
// WartRemover cannot see the guard.
@SuppressWarnings(Array("org.wartremover.warts.Var"))
var x = 0 // scalafix:ok DisableSyntax.var; mutable by design
// scalafix:off DisableSyntax.null; the Java API returns null
EOF
	printf '%s\n' "# $sc disable=SC2086 # word splitting is wanted" 'echo $flags' \
		"# The caller sources it." "# $sc source=lib.sh disable=SC1091" '. lib.sh' >run.sh
	sup
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "each marker that names no rule or gives no reason fails, and nothing else does" {
	start
	cat >app.py <<'EOF'
a = 1  # noqa
b = 1  # noqa: E501
c = f()  # type: ignore
d = f()  # type: ignore[call-arg]
# ruff: noqa
if x:  # pragma: no cover
    pass
e = 1  # pyright: ignore
# qlty-ignore: radarlint-python:python:S1192
EOF
	cat >web.ts <<'EOF'
// eslint-disable-next-line
/* eslint-disable */
// eslint-disable-next-line -- the CLI prints
// @ts-nocheck
// @ts-expect-error
// @ts-expect-error: the fixture is partial
// @ts-expect-error TS2345
// Stryker disable next-line all: noisy
// Stryker disable next-line EqualityOperator
// qlty-ignore(eslint): public API
// oxlint-disable no-console
EOF
	cat >lib.rs <<'EOF'
#[allow(dead_code)]
fn f() {}
#[expect(reason = "nothing named")]
fn g() {}
#[expect(
    dead_code,
)]
fn h() {}
#[mutants::skip]
fn i() {}
EOF
	cat >Main.scala <<'EOF'
@nowarn
def f = ???
@nowarn("cat=deprecation")
def g = ???
var x = 0 // scalafix:off
var y = 0 // scalafix:ok DisableSyntax.var
@SuppressWarnings(Array("org.wartremover.warts.Var"))
var z = 0
EOF
	printf '%s\n' "# $sc disable=SC2086" 'echo $flags' "# $sc disable=all # anything goes" >run.sh
	sup
	[ "$status" -eq 1 ]
	expected="Main.scala:1: @nowarn names no rule and gives no reason
Main.scala:3: @nowarn gives no reason
Main.scala:5: scalafix:off names no rule and gives no reason
Main.scala:6: scalafix:ok gives no reason
Main.scala:7: @SuppressWarnings gives no reason
app.py:1: noqa names no rule and gives no reason
app.py:2: noqa gives no reason
app.py:3: type: ignore names no rule and gives no reason
app.py:4: type: ignore gives no reason
app.py:5: ruff: noqa names no rule and gives no reason
app.py:6: pragma: no cover gives no reason
app.py:8: pyright: ignore names no rule and gives no reason
app.py:9: qlty-ignore gives no reason
lib.rs:1: #[allow] gives no reason
lib.rs:3: #[expect] names no rule
lib.rs:5: #[expect] gives no reason
lib.rs:9: #[mutants::skip] gives no reason
run.sh:1: $sc disable gives no reason
run.sh:3: $sc disable names no rule
web.ts:1: eslint-disable-next-line names no rule and gives no reason
web.ts:2: eslint-disable names no rule and gives no reason
web.ts:3: eslint-disable-next-line names no rule
web.ts:4: @ts-nocheck silences the whole file
web.ts:5: @ts-expect-error names no rule and gives no reason
web.ts:6: @ts-expect-error names no rule
web.ts:7: @ts-expect-error gives no reason
web.ts:8: Stryker disable names no rule
web.ts:9: Stryker disable gives no reason
web.ts:10: qlty-ignore names no rule
web.ts:11: oxlint-disable gives no reason"
	found=$(problems)
	actual=$(sed -E 's/[;,] (write|name|give|fix|use) .*//; s/ is not allowed.*/ is not allowed/' <<<"$found")
	diff <(echo "$expected") <(echo "$actual")
}

@test "a suppression already present at the base never fails, even on a line the change modifies" {
	local_repo
	printf '%s\n' 'a = 1  # noqa' 'b = 2' 'c = f()  # type: ignore' >app.py
	git add app.py
	git commit --quiet -m old
	base=$(sha HEAD)
	printf '%s\n' 'a = 10  # noqa' 'b = 20' 'c = g()  # type: ignore' 'd = 4' >app.py
	sup
	[ "$status" -eq 0 ]
	# A changed rule list is a new suppression.
	printf '%s\n' 'a = 10  # noqa' 'b = 20' 'c = g()  # type: ignore[call-arg]' >app.py
	sup
	[ "$status" -eq 1 ]
	found=$(problems)
	[ "$found" = "app.py:3: type: ignore gives no reason; give one, like: # type: ignore[attr-defined]  # <why> (or in a comment on the line above)" ]
	# One old blanket noqa does not let a second one in.
	printf '%s\n' 'a = 10  # noqa' 'b = 20  # noqa' 'c = g()  # type: ignore' >app.py
	sup
	[ "$status" -eq 1 ]
	found=$(problems)
	[[ $found == "app.py:"[12]": noqa names no rule and gives no reason"* ]]
}

@test "a reason on the line above counts only for markers without a reason field" {
	start
	printf '%s\n' '# A URL that cannot be split.' 'x = "a" * 200  # noqa: E501' >app.py
	printf '%s\n' '// The CLI prints to the console.' '// eslint-disable-next-line no-console' 'console.log(1);' >web.ts
	printf '%s\n' '// The lines are counted by the parser.' '#[allow(clippy::too_many_lines)]' 'fn f() {}' >lib.rs
	sup
	[ "$status" -eq 1 ]
	found=$(problems)
	actual=$(cut -d' ' -f1-2 <<<"$found")
	expected=$(printf '%s\n' 'lib.rs:2: #[allow]' 'web.ts:2: eslint-disable-next-line')
	[ "$actual" = "$expected" ]
}

@test "a comment above that is itself a suppression is no reason" {
	start
	printf '%s\n' '# noqa: F401' 'y = 2  # noqa: E501' >app.py
	sup
	[ "$status" -eq 1 ]
	found=$(problems)
	n=$(wc -l <<<"$found")
	[ "$n" -eq 2 ]
}

@test "markers count only in their language: by extension, and by shebang for a shell script without one" {
	start
	printf '%s\n' '# A note' 'Write `x = 1  # noqa` nowhere.' '// @ts-ignore' >README.md
	printf '%s\n' 'x = 1  # @ts-ignore' '# eslint-disable-next-line' >app.py
	printf '%s\n' '#!/usr/bin/env bash' "# $sc disable=SC2086" 'echo $x' >tool
	printf '%s\n' '#!/usr/bin/env python3' "# $sc disable=SC2086" >tool.py-script
	sup
	[ "$status" -eq 1 ]
	found=$(problems)
	[ "$found" = "tool:2: $sc disable gives no reason; give one, like: # $sc disable=SC2086 # <why> (or in a comment on the line above)" ]
}

@test "only new code is read: a suppression on an unchanged line of a changed file passes" {
	local_repo
	printf '%s\n' '// @ts-ignore' 'f(x);' >web.ts
	git add web.ts
	git commit --quiet -m old
	base=$(sha HEAD)
	echo 'g(y);' >>web.ts
	sup
	[ "$status" -eq 0 ]
	echo '// @ts-ignore' >>web.ts
	sup
	[ "$status" -eq 1 ]
	found=$(problems)
	[[ $found == "web.ts:4: @ts-ignore is not allowed"* ]]
}

@test "a multi-line attribute is new when any of its lines is" {
	local_repo
	printf '%s\n' '#[expect(' '    dead_code,' '    reason = "used later"' ')]' 'fn f() {}' >lib.rs
	git add lib.rs
	git commit --quiet -m old
	base=$(sha HEAD)
	printf '%s\n' '#[expect(' '    dead_code,' '    unused_variables,' ')]' 'fn f() {}' >lib.rs
	sup
	[ "$status" -eq 1 ]
	found=$(problems)
	[[ $found == "lib.rs:1: #[expect] gives no reason"* ]]
}

@test "the base comes from ASSAY_BASE, as assay check exports it" {
	upstream
	printf '%s\n' 'x = 1  # noqa' >app.py
	git add app.py
	git commit --quiet -m noqa
	check suppressions "\"$assay\" builtin suppressions"
	run "$assay" check
	[ "$status" -eq 1 ]
	[[ $output == *"app.py:1: noqa names no rule"* ]]
	run "$assay" check --base HEAD
	[ "$status" -eq 0 ]
}

@test "a suppression removed from one file does not excuse a new one in another; a renamed file keeps its own" {
	local_repo
	printf '%s\n' 'x = 1  # noqa' >a.py
	# Unlike b.ts below, so that git sees no rename from a.ts to b.ts.
	{
		echo '// @ts-ignore'
		seq -f 'f%g(x);' 1 9
	} >a.ts
	# Large enough for git to see the rename.
	{
		echo 'y = 1  # noqa'
		seq -f 'v%g = 0' 1 9
	} >old.py
	git add a.py a.ts old.py
	git commit --quiet -m old
	base=$(sha HEAD)
	rm a.py a.ts
	printf '%s\n' 'y = 2  # noqa' >b.py
	printf '%s\n' '// @ts-ignore' 'g(y);' >b.ts
	git mv old.py new.py
	sed -i '1s/.*/y = 10  # noqa/' new.py
	sup
	[ "$status" -eq 1 ]
	found=$(problems)
	actual=$(cut -d: -f1-2 <<<"$found")
	expected=$(printf '%s\n' b.py:1 b.ts:1)
	[ "$actual" = "$expected" ]
}

@test "in a file whose name git quotes, a suppression the change keeps on a modified line passes" {
	local_repo
	f=$'we"ird\tname.py'
	printf '%s\n' 'x = 1  # noqa' >"$f"
	git add -- "$f"
	git commit --quiet -m old
	base=$(sha HEAD)
	printf '%s\n' 'x = 2  # noqa' >"$f"
	sup
	[ "$status" -eq 0 ]
}

@test "a renamed file keeps its suppressions whatever the user's diff.renameLimit" {
	local_repo
	{
		echo 'y = 1  # noqa'
		seq -f 'v%g = 0' 1 20
	} >old.py
	git add old.py
	git commit --quiet -m old
	base=$(sha HEAD)
	git mv old.py new.py
	sed -i '2s/.*/v1 = 1/' new.py
	# Two new files, so that a rename limit of 1 is exceeded.
	echo 'a = 1' >a.py
	echo 'b = 1' >b.py
	git config diff.renameLimit 1
	sup
	[ "$status" -eq 0 ]
}

# Skipped and focused tests: a skip marker silences a test as noqa silences a lint. A skip gives a reason, in its
# reason field where it has one; a focus marker never passes on new code. bats fixtures are written with printf, so that
# this file, which the check reads as bats, holds no skip of its own.

@test "each skip marker without a reason fails, naming the file, the line and the form that passes" {
	start
	cat >test_app.py <<'EOF'
import sys
@pytest.mark.skip
def test_a(): pass
@pytest.mark.skipif(sys.platform == "win32")
def test_b(): pass
@pytest.mark.xfail(strict=True)
def test_c(): pass
@unittest.skip("")
@unittest.skipIf(sys.platform == "win32", "")
@unittest.expectedFailure
def test_d(self):
    self.skipTest(reason=None)
    pytest.xfail()
EOF
	cat >app.test.ts <<'EOF'
it.skip("a", () => {});
describe.skip("b", () => {});
test.skip("c", () => {});
xit("d", () => {});
xdescribe("e", () => {});
it.todo("f");
EOF
	printf '%s\n' '#[test]' '#[ignore]' 'fn slow() {}' '#[ignore] // a comment is no reason field' 'fn slower() {}' >lib.rs
	printf '%s\n' 'test("a".ignore) {}' 'ignore("b") {}' >Suite.scala
	printf '%s\n' '@test "a" {' '	skip' '	[ -x tool ] || skip ""' '}' >app.bats
	sup
	[ "$status" -eq 1 ]
	expected='Suite.scala:1: .ignore gives no reason; give one, like: test("…".ignore) // <why> (or in a comment on the line above)
Suite.scala:2: ignore gives no reason; give one, like: ignore("…") { … } // <why> (or in a comment on the line above)
app.bats:2: skip gives no reason; give one, like: skip "<why>"
app.bats:3: skip gives no reason; give one, like: skip "<why>"
app.test.ts:1: it.skip gives no reason; give one, like: it.skip("…", …) // <why> (or in a comment on the line above)
app.test.ts:2: describe.skip gives no reason; give one, like: describe.skip("…", …) // <why> (or in a comment on the line above)
app.test.ts:3: test.skip gives no reason; give one, like: test.skip("…", …) // <why> (or in a comment on the line above)
app.test.ts:4: xit gives no reason; give one, like: xit("…", …) // <why> (or in a comment on the line above)
app.test.ts:5: xdescribe gives no reason; give one, like: xdescribe("…", …) // <why> (or in a comment on the line above)
app.test.ts:6: it.todo gives no reason; give one, like: it.todo("…") // <why> (or in a comment on the line above)
lib.rs:2: #[ignore] gives no reason; give one, like: #[ignore = "<why>"]
lib.rs:4: #[ignore] gives no reason; give one, like: #[ignore = "<why>"]
test_app.py:2: @pytest.mark.skip gives no reason; give one, like: @pytest.mark.skip(reason="<why>")
test_app.py:4: @pytest.mark.skipif gives no reason; give one, like: @pytest.mark.skipif(sys.platform == "win32", reason="<why>")
test_app.py:6: @pytest.mark.xfail gives no reason; give one, like: @pytest.mark.xfail(reason="<why>")
test_app.py:8: @unittest.skip gives no reason; give one, like: @unittest.skip("<why>")
test_app.py:9: @unittest.skipIf gives no reason; give one, like: @unittest.skipIf(sys.platform == "win32", "<why>")
test_app.py:10: @unittest.expectedFailure gives no reason; give one, like: @unittest.expectedFailure  # <why> (or in a comment on the line above)
test_app.py:12: skipTest gives no reason; give one, like: self.skipTest("<why>")
test_app.py:13: pytest.xfail gives no reason; give one, like: pytest.xfail("<why>")'
	found=$(problems)
	diff <(echo "$expected") <(echo "$found")
	[ "${lines[-1]}" = "20 new suppressions fall short: each one names the rule it silences and gives a reason." ]
}

@test "each skip marker with a reason passes: in its field where it has one, else in a comment" {
	start
	cat >test_app.py <<'EOF'
import sys
@pytest.mark.skip(reason="the service is down until March")
def test_a(): pass
@pytest.mark.skip("the reason as the first argument")
def test_b(): pass
@pytest.mark.skipif(sys.platform == "win32", reason="no fork on Windows")
def test_c(): pass
@pytest.mark.xfail(raises=KeyError, reason="bug 12")
def test_d(): pass
@unittest.skip("not yet")
@unittest.skipUnless(HAS_DB, NO_DB)
@unittest.expectedFailure  # bug 12
def test_e(self):
    self.skipTest("no network")
    pytest.xfail(reason="bug 13")
EOF
	cat >app.test.ts <<'EOF'
it.skip("a", () => {}); // waits for the new API
// The service is down until March.
describe.skip("b", () => {});
xit("c", () => {}); /* flaky on CI, issue 7 */
test.skip(browserName === "webkit", "WebKit lacks the API");
EOF
	printf '%s\n' '#[test]' '#[ignore = "needs a database"]' 'fn slow() {}' >lib.rs
	printf '%s\n' 'test("a".ignore) {} // flaky on CI' '// Waits for the new API.' 'ignore("b") {}' '@Ignore // the suite needs a GPU' 'class C' >Suite.scala
	printf '%s\n' '@test "a" {' '	skip "no kcov on this platform"' '	[ -x tool ] || skip "$TOOL_MISSING"' '	if true; then skip "x"; fi' '}' >app.bats
	sup
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "a focus marker fails, with or without a comment" {
	start
	cat >app.test.ts <<'EOF'
it.only("a", () => {});
// Only this one, while debugging.
describe.only("b", () => {});
fit("c", () => {}); // focused on purpose
fdescribe("d", () => {});
test.describe.only.each([1])("e", () => {});
EOF
	printf '%s\n' 'test("a".only) {}' 'test("b".only) {} // while debugging' >Suite.scala
	sup
	[ "$status" -eq 1 ]
	expected='Suite.scala:1: test("…".only) is not allowed: it runs this test or suite alone and silently drops the rest; remove it
Suite.scala:2: test("…".only) is not allowed
app.test.ts:1: it.only is not allowed
app.test.ts:3: describe.only is not allowed
app.test.ts:4: fit is not allowed
app.test.ts:5: fdescribe is not allowed
app.test.ts:6: test.describe.only.each is not allowed'
	found=$(problems)
	actual=$(sed -E '2,$s/ is not allowed.*/ is not allowed/' <<<"$found")
	diff <(echo "$expected") <(echo "$actual")
}

@test "a skip or focus marker already present at the base passes, even on a line the change modifies" {
	local_repo
	printf '%s\n' '@pytest.mark.skip' 'def test_a(): pass' >test_app.py
	printf '%s\n' 'it.only("a", () => {});' >app.test.ts
	printf '%s\n' '@test "a" {' '	skip' '}' >app.bats
	git add test_app.py app.test.ts app.bats
	git commit --quiet -m old
	base=$(sha HEAD)
	printf '%s\n' '@pytest.mark.skip' 'def test_a(): assert True' 'def test_b(): pass' >test_app.py
	printf '%s\n' 'it.only("a, renamed", () => {});' >app.test.ts
	printf '%s\n' '@test "a" {' '	skip' '	true' '}' >app.bats
	sup
	[ "$status" -eq 0 ]
	# A second one is new.
	printf '%s\n' '@test "b" {' '	skip' '}' >>app.bats
	sup
	[ "$status" -eq 1 ]
	found=$(problems)
	[ "$found" = 'app.bats:6: skip gives no reason; give one, like: skip "<why>"' ]
}

@test "pytest.skip with a reason inside a fixture passes, and pytest.skip() with no argument fails" {
	start
	cat >conftest.py <<'EOF'
@pytest.fixture
def docker():
    if not shutil.which("docker"):
        pytest.skip("no docker on this machine")
    if sys.platform == "win32":
        pytest.skip(reason=NO_DOCKER_ON_WINDOWS)
    pytest.skip()
    pytest.skip(reason="")
    pytest.skip(allow_module_level=True)
EOF
	sup
	[ "$status" -eq 1 ]
	found=$(problems)
	actual=$(cut -d' ' -f1-2 <<<"$found")
	expected=$(printf '%s\n' 'conftest.py:7: pytest.skip' 'conftest.py:8: pytest.skip' 'conftest.py:9: pytest.skip')
	[ "$actual" = "$expected" ]
}

@test "a Python skip whose call spans several lines is read whole, and new when its own line is" {
	start
	cat >test_app.py <<'EOF'
@pytest.mark.skipif(
    sys.platform == "win32",
    reason="no fork on Windows",
)
def test_a(): pass
@pytest.mark.skipif(
    sys.platform == "win32",
)
def test_b(): pass
EOF
	sup
	[ "$status" -eq 1 ]
	found=$(problems)
	[[ $found == "test_app.py:6: @pytest.mark.skipif gives no reason"* ]]
	[[ $found != *$'\n'* ]]
	git add test_app.py
	git commit --quiet -m skips
	base=$(sha HEAD)
	# Only the condition changes: the skip on the line above is the base's.
	sed -i '7s/win32/darwin/' test_app.py
	sup
	[ "$status" -eq 0 ]
}

@test "the other markers on the lines of a Python skip's call are read on their own line" {
	start
	cat >test_app.py <<'EOF'
@pytest.mark.xfail(
    raises=Undefined,  # noqa: F821
    reason="bug #12",
)
def test_a(): pass
EOF
	sup
	[ "$status" -eq 1 ]
	found=$(problems)
	[ "$found" = "test_app.py:2: noqa gives no reason; give one, like: # noqa: E501  # <why> (or in a comment on the line above)" ]
}

@test "ScalaTest's ignore forms, munit's options after other options, and Rust's conditional ignore are skips" {
	start
	cat >Suite.scala <<'EOF'
"pop values" ignore {
it should "pop" ignore {}
ignore should "push" in {}
test("a".tag(Slow).ignore) {}
test(new munit.TestOptions("b").ignore) {}
test("c".tag(Slow).only) {}
EOF
	printf '%s\n' '#[cfg_attr(miri, ignore)]' 'fn slow() {}' >lib.rs
	sup
	[ "$status" -eq 1 ]
	found=$(problems)
	actual=$(sed -E 's/ (gives no reason|is not allowed).*/ \1/' <<<"$found")
	expected='Suite.scala:1: ignore gives no reason
Suite.scala:2: ignore gives no reason
Suite.scala:3: ignore gives no reason
Suite.scala:4: .ignore gives no reason
Suite.scala:5: .ignore gives no reason
Suite.scala:6: test("…".only) is not allowed
lib.rs:1: #[cfg_attr(…, ignore)] gives no reason'
	diff <(echo "$expected") <(echo "$actual")
}

@test "a test marker is code: one in a string or a comment, or a name that only looks like one, is no marker" {
	start
	cat >test_app.py <<'EOF'
doc = "use pytest.skip() or @pytest.mark.skip"  # never pytest.skip() here
raise pytest.skip.Exception("x")
numpy = pytest.importorskip("numpy")
@pytest.mark.skip_if_no_gpu
def test_a(): pass
EOF
	cat >app.test.ts <<'EOF'
const s = "it.only and fit() stay strings";
model.fit(data); // it.skip in a comment
const item = { only: true }; item.only;
EOF
	cat >>test_app.py <<'EOF'
def test_b():
    """Skip with @pytest.mark.skip or pytest.skip()."""
EOF
	cat >>app.test.ts <<'EOF'
/**
 * Focus a test while debugging with it.only("name", fn), and never commit it.
 */
const doc = `
xit("a", fn) skips it
`;
EOF
	printf '%s\n' 'ZIO.attempt(x).ignore' 'ZIO.fail("boom").ignore' 'val s = "ignore(x) and @Ignore"' >Main.scala
	printf '%s\n' '#[cfg_attr(miri, ignore = "slow under miri")]' 'let s = "#[ignore]";' '/* Not yet:' '#[ignore]' '*/' >lib.rs
	printf '%s\n' '@test "a" {' '	echo "skip it"' '	run tool --skip-checks' '	case $x in' '	skip) true ;;' '	esac' '}' >app.bats
	printf '%s\n' '#!/usr/bin/env bash' 'skip' >tool.sh
	sup
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "a script whose shebang runs bats is read as bats" {
	start
	printf '%s\n' '#!/usr/bin/env bats' '@test "a" {' '	skip' '}' >suite
	sup
	[ "$status" -eq 1 ]
	found=$(problems)
	[[ $found == "suite:3: skip gives no reason"* ]]
}

@test "a JavaScript regex literal is no comment and no template literal: the markers after it are read" {
	start
	cat >url.test.ts <<'EOF'
const trim = (p: string) => p.replace(/\/*$/, "");
const tick = /`/;
const half = total / 2 / count;
describe("urls", () => {
  it.only("trims", () => expect(trim("a/")).toBe("a"));
  it.skip("keeps", () => {});
});
EOF
	sup
	[ "$status" -eq 1 ]
	found=$(problems)
	actual=$(cut -d' ' -f1-2 <<<"$found")
	expected=$(printf '%s\n' 'url.test.ts:5: it.only' 'url.test.ts:6: it.skip')
	[ "$actual" = "$expected" ]
}

@test "JavaScript templates nest, a regex literal is told from a division, and no marker after them is hidden" {
	start
	cat >a.test.ts <<'EOF'
const esc = (s: string) => `${s.replace(/`/g, "\\`")}`;
it.only("after a backtick in a regex in ${}", () => {});
void `${/`/}`; it.only("on the same line", () => {});
throw new Error(`Unused args: ${xs.map((arg) => `\`${arg}\``).join(", ")}`);
it.only("after nested templates", () => {});
const t = `a ${f(
  `inner ${x}`,
)} b`;
it.only("after a ${} over several lines", () => {});
export default /\/*$/;
it.only("after a regex after default", () => {});
if (ok) /`/.test(s);
it.only("after a regex after an if", () => {});
const n = i++ / 2; it.only("after a division", () => a / b);
EOF
	cat >b.test.jsx <<'EOF'
render(<div>a</div>); it.only("a/b", () => {});
const view = <p>a</p>{/*
  it.only("in a JSX comment", () => {});
*/};
EOF
	sup
	[ "$status" -eq 1 ]
	found=$(problems)
	actual=$(cut -d' ' -f1-2 <<<"$found")
	expected=$(printf 'a.test.ts:%s it.only\n' 2: 3: 5: 9: 11: 13: 14:)
	expected+=$'\nb.test.jsx:1: it.only'
	[ "$actual" = "$expected" ]
}

@test "JavaScript and TypeScript markers come from ast-grep's parser, whatever the repo's own ast-grep configuration" {
	start
	cat >a.test.ts <<'EOF'
const tick = "\\" + /`/.source;
it.only("after a regex after +", () => {});
const n = mod.default / 2; it.only("a/b", () => {});
it
  .skip("split over lines", () => {});
test.skip(browserName === "webkit", "WebKit lacks the API");
EOF
	cat >b.test.jsx <<'EOF'
render(<Foo a={b}/>); it.only("x/y", () => {});
const view = <Icon size={16}/>{/*
  it.only("in a JSX comment", () => {});
*/};
EOF
	printf '%s\n' 'fdescribe("m", () => {});' >c.test.mts
	printf '%s\n' 'xit("c", () => {});' >d.test.cts
	# A configuration that ast-grep cannot load: the check does not read it.
	printf '%s\n' 'ruleDirs: [missing]' >sgconfig.yml
	sup
	[ "$status" -eq 1 ]
	found=$(problems)
	actual=$(cut -d' ' -f1-2 <<<"$found")
	expected='a.test.ts:2: it.only
a.test.ts:3: it.only
a.test.ts:4: it.skip
b.test.jsx:1: it.only
c.test.mts:1: fdescribe
d.test.cts:1: xit'
	[ "$actual" = "$expected" ]
}

@test "without ast-grep, a change with JavaScript or TypeScript exits 127, and one without needs none" {
	start
	echo 'x = 1  # noqa: E501  # a URL' >app.py
	without=$(path_without ast-grep)
	PATH=$without sup
	[ "$status" -eq 0 ]
	echo 'it.only("a", () => {});' >app.test.ts
	PATH=$without sup
	[ "$status" -eq 127 ]
	[[ $stderr == *"cannot find ast-grep on the PATH"* ]]
}

@test "ast-grep: a description is its own call's, .each and template reasons count, a declared fit is still a marker, fit.width none, JSX text no reason" {
	start
	cat >a.test.ts <<'EOF'
test.skip(cond, "why"); test.skip("b", () => {});
test.skip(isMobile, `no mobile layout`);
fit.each([1])("a", () => {});
xdescribe.each([1])("b", () => {});
EOF
	printf '%s\n' 'it.skip("a", () => render(<a>see http://example.com</a>));' >b.test.jsx
	printf '%s\n' 'const fit = (block: HTMLElement) => block;' 'fit(document.body);' >readme.ts
	printf '%s\n' 'function helper() { let fit; }' 'fit("focused", () => {});' 'xit("skipped", () => {});' >c.test.js
	printf '%s\n' 'const fit = { width: 1 };' 'console.log(fit.width);' 'xit.call(null);' 'fit.failing("f", () => {});' >d.test.js
	sup
	[ "$status" -eq 1 ]
	found=$(problems)
	actual=$(cut -d' ' -f1-2 <<<"$found")
	expected='a.test.ts:1: test.skip
a.test.ts:3: fit
a.test.ts:4: xdescribe
b.test.jsx:1: it.skip
c.test.js:2: fit
c.test.js:3: xit
d.test.js:4: fit
readme.ts:2: fit'
	[ "$actual" = "$expected" ]
}

@test "a JavaScript file ast-grep cannot take keeps the lexer: one not UTF-8, or a name not UTF-8 or with a tab or a backslash" {
	start
	printf '// caf\xe9\nit.only("a", () => {});\n' >a.test.ts
	printf '%s\n' 'it.only("b", () => {});' >"$(printf 'n\xe9.test.ts')"
	printf '%s\n' 'it.only("c", () => {});' >'back\slash.test.ts'
	printf '%s\n' 'it.only("d", () => {});' >"$(printf 'tab\tname.test.ts')"
	echo 'x = 1  # noqa' >ok.py
	sup
	[ "$status" -eq 1 ]
	# The C locale, in which a byte that is not UTF-8 is a character.
	n=$(LC_ALL=C grep -c '^[^ ].*: it.only is not allowed' <<<"$output")
	[ "$n" -eq 4 ]
	[[ $output == *"ok.py:1: noqa"* ]]
}

@test "a skip at the base with a space before its dot passes, read on the removed line as ast-grep reads the new one" {
	local_repo
	printf '%s\n' 'it .skip("a", () => {});' >a.test.ts
	git add a.test.ts
	git commit --quiet -m old
	base=$(sha HEAD)
	printf '%s\n' 'it .skip("a, renamed", () => {});' >a.test.ts
	sup
	[ "$status" -eq 0 ]
}

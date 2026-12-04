bats_require_minimum_version 1.5.0
# shellcheck source=test/helpers.bash
source "${BATS_TEST_DIRNAME:?}/helpers.bash"

# Python's preset through `assay preset`: its files, the development dependencies it adds with uv (the stub in
# test/stub/uv, which logs its calls to UV_STUB_CALLS and edits pyproject.toml's dev group), and the sections of
# pyproject.toml, setup.cfg and tox.ini that hold a tool's configuration in place of a preset file, and the settings it
# puts in pyproject.toml (the uv cooldown). Later versions are synthetic (python_version_3).

preset_dir=$BATS_TEST_DIRNAME/../preset/python/2

# The line `assay preset` prints for the cooldown it sets.
cooldown_line='set pyproject.toml [tool.uv] exclude-newer = "7 days"'

# python_repo: a repo whose devenv enables Python, with the pyproject.toml `uv init --lib` writes, committed, as the
# current directory.
python_repo() {
	local_repo
	languages python
	printf '%s\n' '[project]' 'name = "demo"' 'version = "0.1.0"' 'requires-python = ">=3.13"' 'dependencies = []' \
		>pyproject.toml
	git add pyproject.toml
	git commit --quiet -m project
	export UV_STUB_CALLS=$T/uv.calls
	: >"$UV_STUB_CALLS"
}

# python_version_3 [<dependency line>...]: a copy of assay's presets with a synthetic version 3 of Python's, whose files
# and settings are version 2's and whose dependencies are the lines given, made the presets assay reads
# (assay_presets).
python_version_3() {
	assay_presets=$(mktemp -d "${T:?}/presets.XXXXXX")
	cp -r "$BATS_TEST_DIRNAME/../preset/." "$assay_presets"
	cp -r "$assay_presets/python/2" "$assay_presets/python/3"
	cp "$assay_presets/python/2.manifest.toml" "$assay_presets/python/3.manifest.toml"
	printf '%s\n' "$@" >"$assay_presets/python/3.dependencies"
	export assay_presets
}

dev_group() { awk '/^dev = \[$/ { on = 1; next } on && /^\]$/ { on = 0 } on' pyproject.toml; }

@test "python's preset applies once pyproject.toml is at the root, tracked or not, and not ignored" {
	local_repo
	languages python
	run --separate-stderr "$assay" builtin preset
	[ "$status" -eq 0 ]
	echo '[project]' >pyproject.toml
	run --separate-stderr "$assay" builtin preset
	echo "$output"
	[ "$status" -eq 1 ]
	output_is "python's preset applies (the repo has pyproject.toml), and .assay-preset.json does not list python" \
		'run: assay preset python'
	echo pyproject.toml >.gitignore
	run --separate-stderr "$assay" builtin preset
	[ "$status" -eq 0 ]
	rm .gitignore
	mkdir sub
	mv pyproject.toml sub/
	run --separate-stderr "$assay" builtin preset
	[ "$status" -eq 0 ]
}

@test "assay preset writes python's four files, sets the cooldown, adds its dependencies with uv, and records version 2" {
	python_repo
	cp pyproject.toml "$T/before"
	run --separate-stderr "$assay" preset
	echo "$output"
	[ "$status" -eq 0 ]
	output_is 'wrote .coveragerc' 'wrote conftest.py' 'wrote pyrightconfig.json' 'wrote ruff.toml' "$cooldown_line" \
		'added dependency pytest' 'added dependency coverage' 'added dependency hypothesis' 'added dependency deptry' \
		'wrote .assay-preset.json'
	# The cooldown is set and locked before the dependencies, so that uv resolves them under it.
	holds "$UV_STUB_CALLS" 'lock' 'add --dev pytest coverage hypothesis deptry'
	local f
	for f in .coveragerc conftest.py pyrightconfig.json ruff.toml; do diff "$preset_dir/$f" "$f"; done
	# The table goes at the end of the manifest, which keeps the rest as it was.
	local n
	n=$(wc -l <"$T/before")
	head -n "$n" pyproject.toml >"$T/head"
	cmp "$T/head" "$T/before"
	sed -n '/^\[tool\.uv\]$/,$p' pyproject.toml >"$T/uv"
	holds "$T/uv" '[tool.uv]' 'exclude-newer = "7 days"' '' '[dependency-groups]' 'dev = [' '    "pytest",' \
		'    "coverage",' '    "hypothesis",' '    "deptry",' ']'
	holds .assay-preset.json '{' '  "python": 2' '}'
	run --separate-stderr "$assay" builtin preset
	[ "$status" -eq 0 ]
	# Run again, it has nothing to do, and calls no uv.
	: >"$UV_STUB_CALLS"
	run --separate-stderr "$assay" preset
	[ "$status" -eq 0 ]
	output_is "python's preset 2: up to date"
	[ ! -s "$UV_STUB_CALLS" ]
}

@test "a dependency the project already has, in either of uv's dev lists and under any spelling, is not added" {
	python_repo
	printf '%s\n' '' '[dependency-groups]' 'dev = [' '    "PyTest>=8",' '    { include-group = "lint" },' ']' \
		'lint = ["ruff"]' '' '[tool.uv]' 'dev-dependencies = ["Coverage[toml] >= 7", "hypo_thesis"]' >>pyproject.toml
	run --separate-stderr "$assay" preset python
	echo "$output"
	[ "$status" -eq 0 ]
	[[ $output == *$'\nadded dependency hypothesis\nadded dependency deptry\n'* ]]
	[[ $output != *"dependency pytest"* && $output != *"dependency coverage"* ]]
	holds "$UV_STUB_CALLS" lock 'add --dev hypothesis deptry'
}

@test "import-linter is added only while its check is on, and never removed" {
	python_repo
	check import-linter lint-imports --fast --off
	"$assay" preset >/dev/null
	holds "$UV_STUB_CALLS" lock 'add --dev pytest coverage hypothesis deptry'
	check import-linter lint-imports --fast
	: >"$UV_STUB_CALLS"
	run --separate-stderr "$assay" preset
	echo "$output"
	[ "$status" -eq 0 ]
	output_is 'added dependency import-linter'
	holds "$UV_STUB_CALLS" 'add --dev import-linter'
	dev_group >"$T/dev"
	grep -qx '    "import-linter",' "$T/dev"
	check import-linter lint-imports --fast --off
	: >"$UV_STUB_CALLS"
	run --separate-stderr "$assay" preset
	output_is "python's preset 2: up to date"
	[ ! -s "$UV_STUB_CALLS" ]
}

@test "first adoption refuses a marker-only requirement before writing files or running uv" {
	python_repo
	cat >>pyproject.toml <<'EOF'
[dependency-groups]
dev = ["pytest; python_version < '3.10'"]
EOF
	cp pyproject.toml "$T/before"
	run --separate-stderr "$assay" preset python
	[ "$status" -eq 2 ]
	[[ $stderr == *pytest*'unconditional'* ]]
	cmp "$T/before" pyproject.toml
	[ ! -e .assay-preset.json ] && [ ! -e ruff.toml ] && [ ! -s "$UV_STUB_CALLS" ]
}

@test "upgrades intersect a direct constraint and preserve extras, but leave marker variants for manual resolution" {
	python_repo
	"$assay" preset >/dev/null
	uv add --dev 'coverage[toml]<9'
	python_version_3 pytest 'coverage>=7' hypothesis deptry
	: >"$UV_STUB_CALLS"
	run --separate-stderr "$assay" preset python
	[ "$status" -eq 0 ]
	holds "$UV_STUB_CALLS" 'add --dev coverage[toml]<9,>=7'
	grep -Fq '"coverage[toml]<9,>=7"' pyproject.toml
	printf '{"python":2}\n' >.assay-preset.json
	sed -i '/^dev = \[$/a\    "coverage; sys_platform == '\''win32'\''",' pyproject.toml
	cp pyproject.toml "$T/before"
	: >"$UV_STUB_CALLS"
	run --separate-stderr "$assay" preset python
	[ "$status" -eq 2 ]
	[[ $stderr == *coverage*'resolve'* ]]
	cmp "$T/before" pyproject.toml
	[ ! -s "$UV_STUB_CALLS" ]
	holds .assay-preset.json '{"python":2}'
}

@test "a later version upgrades a dependency whose spec changed, adds a new one and removes a dropped one" {
	python_repo
	"$assay" preset >/dev/null
	python_version_3 'pytest>=9' coverage hypothesis mutmut 'import-linter when import-linter is on'
	: >"$UV_STUB_CALLS"
	run --separate-stderr "$assay" preset
	echo "$output"
	[ "$status" -eq 0 ]
	output_is 'upgraded dependency pytest>=9' 'added dependency mutmut' 'removed dependency deptry' \
		'wrote .assay-preset.json'
	holds "$UV_STUB_CALLS" 'add --dev pytest>=9 mutmut' 'remove --dev deptry'
	dev_group >"$T/dev"
	holds "$T/dev" '    "coverage",' '    "hypothesis",' '    "pytest>=9",' '    "mutmut",'
	holds .assay-preset.json '{' '  "python": 3' '}'
}

@test "a dependency the project dropped by hand is not removed again, and one it lacks is added back" {
	python_repo
	"$assay" preset >/dev/null
	UV_STUB_CALLS=/dev/null uv remove --dev deptry
	UV_STUB_CALLS=/dev/null uv remove --dev coverage
	python_version_3 pytest coverage hypothesis
	: >"$UV_STUB_CALLS"
	run --separate-stderr "$assay" preset
	echo "$output"
	[ "$status" -eq 0 ]
	output_is 'added dependency coverage' 'wrote .assay-preset.json'
	holds "$UV_STUB_CALLS" 'add --dev coverage'
}

@test "a dependency a later version drops is left alone when the project has it only through an included group" {
	python_repo
	"$assay" preset >/dev/null
	UV_STUB_CALLS=/dev/null uv remove --dev deptry
	sed -i '/^dev = \[$/a\    { include-group = "lint" },' pyproject.toml
	printf '%s\n' 'lint = ["deptry"]' >>pyproject.toml
	cp pyproject.toml "$T/before"
	python_version_3 pytest coverage hypothesis
	: >"$UV_STUB_CALLS"
	run --separate-stderr "$assay" preset
	echo "$output"
	[ "$status" -eq 0 ]
	output_is 'wrote .assay-preset.json'
	[ ! -s "$UV_STUB_CALLS" ]
	cmp "$T/before" pyproject.toml
	holds .assay-preset.json '{' '  "python": 3' '}'
}

@test "a dependency the project has both directly and through an included group is removed from the dev group only" {
	python_repo
	"$assay" preset >/dev/null
	sed -i '/^dev = \[$/a\    { include-group = "lint" },' pyproject.toml
	printf '%s\n' 'lint = ["deptry"]' >>pyproject.toml
	python_version_3 pytest coverage hypothesis
	: >"$UV_STUB_CALLS"
	run --separate-stderr "$assay" preset
	echo "$output"
	[ "$status" -eq 0 ]
	output_is 'removed dependency deptry' 'wrote .assay-preset.json'
	holds "$UV_STUB_CALLS" 'remove --dev deptry'
	grep -qx 'lint = \["deptry"\]' pyproject.toml
}

@test "a requirement written as a TOML multiline string is read as uv reads it, and the manifest is left as written" {
	python_repo
	"$assay" preset >/dev/null
	UV_STUB_CALLS=/dev/null uv remove --dev pytest
	sed -i '/^dev = \[$/a\    """pytest\n>=8\n""",' pyproject.toml
	cp pyproject.toml "$T/before"
	: >"$UV_STUB_CALLS"
	run --separate-stderr "$assay" preset
	echo "$output"
	[ "$status" -eq 0 ]
	output_is "python's preset 2: up to date"
	[ ! -s "$UV_STUB_CALLS" ]
	cmp "$T/before" pyproject.toml
	python_version_3 'pytest>=7' coverage hypothesis deptry
	run --separate-stderr "$assay" preset
	echo "$output"
	[ "$status" -eq 0 ]
	output_is 'upgraded dependency pytest>=8,>=7' 'wrote .assay-preset.json'
	holds "$UV_STUB_CALLS" 'add --dev pytest>=8,>=7'
}

@test "a tool configured in pyproject.toml keeps its section: no file of the preset's beside it, its content shown" {
	python_repo
	printf '%s\n' '' '[tool.ruff.lint]' 'select = ["E"]' '' '[tool.pyright]' 'typeCheckingMode = "basic"' >>pyproject.toml
	run --separate-stderr "$assay" preset
	echo "$output"
	[ "$status" -eq 1 ]
	[ "${lines[0]}" = 'wrote .coveragerc' ]
	[ "${lines[1]}" = 'wrote conftest.py' ]
	[ "${lines[2]}" = 'kept pyproject.toml [tool.pyright]' ]
	[ "${lines[3]}" = 'kept pyproject.toml [tool.ruff]' ]
	[ ! -e ruff.toml ] && [ ! -e pyrightconfig.json ]
	[[ $output == *$'\n--- pyproject.toml [tool.ruff], kept, against python\'s preset 2\'s ruff.toml (the + lines are the preset\'s)\n+# Every rule ruff has'* ]]
	[[ $output == *$'\n+"**/conftest.py" = ["S101", "PLR2004"]\n'* ]]
	[[ $output == *$'\n+  "typeCheckingMode": "strict",\n'* ]]
	[ "${lines[-1]}" = "pyproject.toml [tool.ruff] holds what python's preset puts in ruff.toml, which it therefore does not write: extend it by hand to hold what ruff.toml holds (the + lines above), in its own syntax" ]
	holds .assay-preset.json '{' '  "python": 2' '}'
	# Extended by hand (or not: assay cannot compare the two), the next run has nothing to do.
	run --separate-stderr "$assay" preset
	[ "$status" -eq 0 ]
	output_is "python's preset 2: up to date"
}

@test "coverage.py's configuration in setup.cfg, tox.ini or pyproject.toml keeps .coveragerc out" {
	local file
	for file in setup.cfg tox.ini pyproject.toml; do
		python_repo
		case $file in
		pyproject.toml) printf '%s\n' '[tool.coverage.run]' 'branch = true' >>pyproject.toml ;;
		*) printf '%s\n' '[metadata]' 'name = demo' '' '  [coverage:report]' 'show_missing = true' >"$file" ;;
		esac
		run --separate-stderr "$assay" preset
		echo "$output"
		[ "$status" -eq 1 ]
		if [ "$file" = pyproject.toml ]; then
			[ "${lines[0]}" = "kept pyproject.toml [tool.coverage]" ]
		else
			[ "${lines[0]}" = "kept $file [coverage:*]" ]
		fi
		[ ! -e .coveragerc ]
		cd "$T"
		mv "$T/work" "$T/project-$file"
	done
	# A setup.cfg without coverage's sections is not coverage's configuration.
	python_repo
	printf '%s\n' '[metadata]' 'name = demo' >setup.cfg
	run --separate-stderr "$assay" preset
	[ "$status" -eq 0 ]
	[ "${lines[0]}" = 'wrote .coveragerc' ]
}

@test "ruff reads .ruff.toml before ruff.toml: the preset keeps it and shows it against its ruff.toml" {
	python_repo
	printf '%s\n' '[lint]' 'select = ["E"]' >.ruff.toml
	run --separate-stderr "$assay" preset
	echo "$output"
	[ "$status" -eq 1 ]
	[ "${lines[3]}" = 'kept .ruff.toml' ]
	[ ! -e ruff.toml ]
	[[ $output == *$'\n--- .ruff.toml, kept, against python\'s preset 2 (the + lines are the preset\'s)\n'* ]]
}

@test "a later version's change to a file a section stands for is shown as the change between the two versions" {
	python_repo
	printf '%s\n' '' '[tool.ruff]' 'line-length = 100' >>pyproject.toml
	"$assay" preset >/dev/null || true
	python_version_3 pytest coverage hypothesis deptry
	printf '%s\n' '' '[format]' 'quote-style = "single"' >>"$assay_presets/python/3/ruff.toml"
	run --separate-stderr "$assay" preset
	echo "$output"
	[ "$status" -eq 1 ]
	output_is 'kept pyproject.toml [tool.ruff]' 'wrote .assay-preset.json' '' \
		"--- ruff.toml, from python's preset 2 to 3, for pyproject.toml [tool.ruff] (the + lines are 3's)" \
		'@@ -22,3 +22,6 @@ ignore = [' ' "**/*_test.py" = ["S101", "PLR2004"]' ' "**/tests/**" = ["S101", "PLR2004"]' \
		' "**/conftest.py" = ["S101", "PLR2004"]' '+' '+[format]' '+quote-style = "single"' '' \
		"pyproject.toml [tool.ruff] holds what python's preset puts in ruff.toml, which it therefore does not write: make the change above to it by hand, in its own syntax"
	# A version that leaves the file alone shows nothing for it.
	echo '{"python": 2}' >.assay-preset.json
	python_version_3 pytest coverage hypothesis deptry
	run --separate-stderr "$assay" preset
	[ "$status" -eq 0 ]
	output_is 'wrote .assay-preset.json'
}

@test "a repo at version 1 takes the cooldown: set in pyproject.toml, then uv lock, with nothing else to change" {
	python_repo
	printf '%s\n' '' '[dependency-groups]' 'dev = ["pytest", "coverage", "hypothesis", "deptry"]' >>pyproject.toml
	cp -r "$BATS_TEST_DIRNAME/../preset/python/1/." .
	echo '{"python": 1}' >.assay-preset.json
	cp pyproject.toml "$T/before"
	# Setting it needs uv, which locks the project with it.
	local path
	path=$(path_without uv)
	run --separate-stderr env PATH="$path" "$assay" preset
	[ "$status" -eq 2 ]
	[ "$stderr" = "assay: cannot find uv on the PATH, which locks the project with the settings python's preset puts in pyproject.toml: turn on languages.python.uv.enable in devenv.nix" ]
	cmp "$T/before" pyproject.toml
	holds .assay-preset.json '{"python": 1}'
	run --separate-stderr "$assay" preset
	echo "$output"
	[ "$status" -eq 0 ]
	output_is "$cooldown_line" 'wrote .assay-preset.json'
	holds "$UV_STUB_CALLS" lock
	diff "$T/before" pyproject.toml >"$T/diff" || true
	holds "$T/diff" '8a9,11' '> ' '> [tool.uv]' '> exclude-newer = "7 days"'
	holds .assay-preset.json '{' '  "python": 2' '}'
}

@test "the cooldown goes under an existing [tool.uv] header; a manifest without a final newline gets one" {
	python_repo
	printf '%s\n' '' '[tool.uv]  # uv' 'package = true' '' '[[tool.uv.index]]' 'name = "local"' 'url = "https://example.com/simple"' \
		>>pyproject.toml
	run --separate-stderr "$assay" preset
	echo "$output"
	[ "$status" -eq 0 ]
	[ "${lines[4]}" = "$cooldown_line" ]
	sed -n '/^\[tool\.uv\]/,/^name/p' pyproject.toml >"$T/uv"
	holds "$T/uv" '[tool.uv]  # uv' 'exclude-newer = "7 days"' 'package = true' '' '[[tool.uv.index]]' 'name = "local"'
	# Without a final newline, the table starts after a blank line all the same.
	cd "$T" && mv work header
	python_repo
	head -c -1 pyproject.toml >"$T/p"
	cat "$T/p" >pyproject.toml
	run --separate-stderr "$assay" preset
	[ "$status" -eq 0 ]
	sed -n '/^dependencies = \[\]$/,/^exclude-newer/p' pyproject.toml >"$T/uv"
	holds "$T/uv" 'dependencies = []' '' '[tool.uv]' 'exclude-newer = "7 days"'
}

@test "a cooldown the repo sets is kept: the same one silently, another one shown once, with exit 1" {
	python_repo
	printf '%s\n' '' '[tool.uv]' 'exclude-newer = "7 days"' >>pyproject.toml
	run --separate-stderr "$assay" preset
	[ "$status" -eq 0 ]
	[[ $output != *exclude-newer* ]]
	holds "$UV_STUB_CALLS" 'add --dev pytest coverage hypothesis deptry'
	cd "$T" && mv work same
	python_repo
	printf '%s\n' '' '[tool.uv]' 'exclude-newer = "14 days"' >>pyproject.toml
	cp pyproject.toml "$T/before"
	run --separate-stderr "$assay" preset
	echo "$output"
	[ "$status" -eq 1 ]
	[ "${lines[4]}" = 'kept pyproject.toml [tool.uv] exclude-newer' ]
	[[ $output == *$'\n\n--- pyproject.toml [tool.uv] exclude-newer, kept, against python\'s preset 2 (the + lines are the preset\'s)\n-exclude-newer = "14 days"\n+[tool.uv]\n+exclude-newer = "7 days"\n'* ]]
	[ "${lines[-1]}" = "pyproject.toml [tool.uv] exclude-newer differs from python's preset 2: set it by hand to the preset's (the + line above), or keep the repo's" ]
	grep -qx 'exclude-newer = "14 days"' pyproject.toml
	holds "$UV_STUB_CALLS" 'add --dev pytest coverage hypothesis deptry'
	holds .assay-preset.json '{' '  "python": 2' '}'
	run --separate-stderr "$assay" preset
	[ "$status" -eq 0 ]
	output_is "python's preset 2: up to date"
}

@test "a [tool.uv] that only its subtables declare gets its own header after them; one declared by dotted keys does not" {
	python_repo
	printf '%s\n' '' '[tool.uv.sources]' 'demo = { workspace = true }' '' '[[tool.uv.index]]' 'name = "local"' \
		'url = "https://example.com/simple"' >>pyproject.toml
	run --separate-stderr "$assay" preset
	echo "$output"
	[ "$status" -eq 0 ]
	[ "${lines[4]}" = "$cooldown_line" ]
	sed -n '/^url = /,/^exclude-newer/p' pyproject.toml >"$T/uv"
	holds "$T/uv" 'url = "https://example.com/simple"' '' '[tool.uv]' 'exclude-newer = "7 days"'
	holds "$UV_STUB_CALLS" lock 'add --dev pytest coverage hypothesis deptry'
	cd "$T" && mv work subtables
	python_repo
	{ echo 'tool.uv.sources.demo = { workspace = true }' && cat pyproject.toml; } >"$T/p"
	cat "$T/p" >pyproject.toml
	run --separate-stderr "$assay" preset
	echo "$output"
	[ "$status" -eq 1 ]
	[ "${lines[4]}" = 'kept pyproject.toml [tool.uv]' ]
	run ! grep -q exclude-newer pyproject.toml
}

@test "a manifest with CRLF line endings gets the cooldown with its own line ending" {
	python_repo
	printf '%s\r\n' '' '[tool.uv]' 'package = true' >>pyproject.toml
	run --separate-stderr "$assay" preset
	echo "$output"
	[ "$status" -eq 0 ]
	[ "${lines[4]}" = "$cooldown_line" ]
	grep -qx $'exclude-newer = "7 days"\r' pyproject.toml
}

@test "a [tool.uv] assay cannot extend, or a uv.toml, leaves the cooldown to set by hand, with exit 1" {
	python_repo
	{ echo 'tool.uv.package = true' && cat pyproject.toml; } >"$T/p" && cat "$T/p" >pyproject.toml
	run --separate-stderr "$assay" preset
	echo "$output"
	[ "$status" -eq 1 ]
	[ "${lines[4]}" = 'kept pyproject.toml [tool.uv]' ]
	[ "${lines[-1]}" = "assay cannot write exclude-newer = \"7 days\" into pyproject.toml [tool.uv], as it writes only under the table's own header line: set it by hand" ]
	run ! grep -q exclude-newer pyproject.toml
	holds "$UV_STUB_CALLS" 'add --dev pytest coverage hypothesis deptry'
	cd "$T" && mv work dotted
	python_repo
	printf '%s\n' 'exclude-newer = "7 days"' >uv.toml
	run --separate-stderr "$assay" preset
	[ "$status" -eq 0 ]
	[[ $output != *exclude-newer* && $output != *uv.toml* ]]
	cd "$T" && mv work uv-toml-set
	python_repo
	printf '%s\n' 'native-tls = true' >uv.toml
	local path
	path=$(path_without uv)
	run --separate-stderr env PATH="$path" "$assay" preset python
	[ "$status" -eq 2 ]
	[[ $stderr == *'which adds python'* ]]
	run --separate-stderr "$assay" preset
	echo "$output"
	[ "$status" -eq 1 ]
	[ "${lines[4]}" = 'kept uv.toml' ]
	[[ $output == *$'\n\n--- uv.toml, kept, against python\'s preset 2 (the + lines are the preset\'s)\n+[tool.uv]\n+exclude-newer = "7 days"\n'* ]]
	[ "${lines[-1]}" = "uv.toml holds uv's settings, which it reads in place of pyproject.toml's [tool.uv]: set the + lines above in it by hand, in its own syntax" ]
	run ! grep -q exclude-newer pyproject.toml uv.toml
	holds "$UV_STUB_CALLS" 'add --dev pytest coverage hypothesis deptry'
	# A uv.toml with a cooldown of its own shows it beside the preset's.
	cd "$T" && mv work uv-toml
	python_repo
	printf '%s\n' 'exclude-newer = "3 days"' >uv.toml
	run --separate-stderr "$assay" preset
	[ "$status" -eq 1 ]
	[[ $output == *$'\n--- uv.toml, kept, against python\'s preset 2 (the + lines are the preset\'s)\n-exclude-newer = "3 days"\n+[tool.uv]\n'* ]]
}

@test "uv lock failing with the cooldown puts pyproject.toml back and exits 2 before any dependency, file or record" {
	python_repo
	cp pyproject.toml "$T/before"
	run --separate-stderr env UV_STUB_FAIL=lock "$assay" preset
	[ "$status" -eq 2 ]
	[ "${stderr_lines[0]}" = "error: No solution found when resolving dependencies" ]
	[ "${stderr_lines[1]}" = "assay: uv lock failed (exit 1) with the settings python's preset 2 sets in pyproject.toml, so assay put it back as it was: make the project lock with them, as uv's output says, and retry assay preset" ]
	[ -z "$output" ]
	cmp "$T/before" pyproject.toml
	holds "$UV_STUB_CALLS" lock
	[ ! -e ruff.toml ] && [ ! -e .assay-preset.json ]
}

@test "a later version's change to a setting replaces the repo's line when it still holds the recorded version's value" {
	python_repo
	"$assay" preset >/dev/null
	python_version_3 pytest coverage hypothesis deptry
	sed -i 's/"7 days"/"3 days"/' "$assay_presets/python/3.manifest.toml"
	# A new key whose value holds a backslash is written as TOML reads it back.
	echo "cache-dir = 'C:\cache'" >>"$assay_presets/python/3.manifest.toml"
	: >"$UV_STUB_CALLS"
	run --separate-stderr "$assay" preset
	echo "$output"
	[ "$status" -eq 0 ]
	output_is 'set pyproject.toml [tool.uv] exclude-newer = "3 days"' \
		'set pyproject.toml [tool.uv] cache-dir = "C:\\cache"' 'wrote .assay-preset.json'
	holds "$UV_STUB_CALLS" lock
	sed -n '/^\[tool\.uv\]$/,/^$/p' pyproject.toml >"$T/uv"
	holds "$T/uv" '[tool.uv]' 'cache-dir = "C:\\cache"' 'exclude-newer = "3 days"'
	# A repo that set its own value keeps it.
	echo '{"python": 2}' >.assay-preset.json
	sed -i 's/"3 days"/"1 day"/' pyproject.toml
	sed -i 's/"3 days"/"5 days"/' "$assay_presets/python/3.manifest.toml"
	run --separate-stderr "$assay" preset
	[ "$status" -eq 1 ]
	[ "${lines[0]}" = 'kept pyproject.toml [tool.uv] exclude-newer' ]
	grep -qx 'exclude-newer = "1 day"' pyproject.toml
}

@test "without pyproject.toml, assay preset python exits 2 and writes nothing" {
	local_repo
	languages python
	export UV_STUB_CALLS=$T/uv.calls
	run --separate-stderr "$assay" preset python
	[ "$status" -eq 2 ]
	[ "$stderr" = "assay: python's preset adds development dependencies to pyproject.toml, which the repo does not have: create the project first (uv init)" ]
	[ ! -e ruff.toml ] && [ ! -e .assay-preset.json ]
	# With no language named, python's preset does not apply.
	run --separate-stderr "$assay" preset
	[ "$status" -eq 0 ]
	output_is "no preset to apply: no language this repo's devenv enables has a preset that applies"
}

@test "without uv, assay preset exits 2 and writes nothing; with nothing to change it does not need uv" {
	python_repo
	local path
	path=$(path_without uv)
	run --separate-stderr env PATH="$path" "$assay" preset
	[ "$status" -eq 2 ]
	[ "$stderr" = "assay: cannot find uv on the PATH, which adds python's development dependencies: turn on languages.python.uv.enable in devenv.nix" ]
	[ ! -e ruff.toml ] && [ ! -e .assay-preset.json ]
	"$assay" preset >/dev/null
	run --separate-stderr env PATH="$path" "$assay" preset
	[ "$status" -eq 0 ]
	output_is "python's preset 2: up to date"
}

@test "uv add failing is exit 2 with its output, and no file or record is written" {
	python_repo
	run --separate-stderr env UV_STUB_FAIL=add "$assay" preset
	[ "$status" -eq 2 ]
	[ "${stderr_lines[0]}" = "error: No solution found when resolving dependencies" ]
	[ "${stderr_lines[1]}" = "assay: uv add --dev pytest coverage hypothesis deptry failed (exit 1): check the dependency constraints in pyproject.toml and retry assay preset" ]
	[ -z "$output" ]
	[ ! -e ruff.toml ] && [ ! -e .assay-preset.json ]
}

@test "a pyproject.toml that is not TOML, or a dependency line assay cannot read, is exit 2" {
	python_repo
	echo 'dev = [' >>pyproject.toml
	run --separate-stderr "$assay" preset
	[ "$status" -eq 2 ]
	[[ $stderr == "assay: cannot read pyproject.toml as TOML: "* ]]
	git checkout --quiet pyproject.toml
	python_version_3 pytest 'coverage when' '-x'
	run --separate-stderr "$assay" preset
	[ "$status" -eq 2 ]
	[ "$stderr" = "assay: cannot read line 2 of $assay_presets/python/3.dependencies: coverage when" ]
	python_version_3 pytest '-x'
	run --separate-stderr "$assay" preset
	[ "$status" -eq 2 ]
	[ "$stderr" = "assay: line 2 of $assay_presets/python/3.dependencies names no package: -x" ]
}

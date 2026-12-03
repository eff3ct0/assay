bats_require_minimum_version 1.5.0
# shellcheck source=test/helpers.bash
source "${BATS_TEST_DIRNAME:?}/helpers.bash"

scala_v1() {
	local_repo
	languages scala
	mkdir "$T/bin"
	printf '%s\n' "#!${BASH:?}" "echo \"scalafmt \${FORMAT_VERSION:?}\"" >"$T/bin/scalafmt"
	chmod +x "$T/bin/scalafmt"
	export PATH=$T/bin:$PATH assay_presets=$T/presets FORMAT_VERSION=3.11.1
	cp -r "$BATS_TEST_DIRNAME/../preset" "$assay_presets"
	run "$assay" preset
	[ "$status" -eq 0 ]
	[ ! -e .assay-preset.json ]
	touch build.sbt
	"$assay" preset
	grep -Fx 'version = 3.11.1' .scalafmt.conf
}

@test "scala's preset applies once build.sbt is at the root, tracked or not, and not ignored" {
	local_repo
	languages scala
	run --separate-stderr "$assay" builtin preset
	[ "$status" -eq 0 ]
	touch build.sbt
	run --separate-stderr "$assay" builtin preset
	[ "$status" -eq 1 ]
	output_is "scala's preset applies (the repo has build.sbt), and .assay-preset.json does not list scala" \
		'run: assay preset scala'
	echo build.sbt >.gitignore
	run --separate-stderr "$assay" builtin preset
	[ "$status" -eq 0 ]
	rm .gitignore
	mkdir sub
	mv build.sbt sub/
	run --separate-stderr "$assay" builtin preset
	[ "$status" -eq 0 ]
}

upgrade() {
	export FORMAT_VERSION=3.11.5
	cp -r "$assay_presets/scala/1" "$assay_presets/scala/2"
	sed -i '1i # revised' "$assay_presets/scala/2/.scalafmt.conf"
	"$assay" preset
}

@test "an untouched Scala v1 merges when the preset and CLI change together" {
	scala_v1
	upgrade
	grep -Fx '# revised' .scalafmt.conf
	grep -Fx 'version = 3.11.5' .scalafmt.conf
	jq -e '.scala == 2' .assay-preset.json
}

# expect_conf <line>...: .scalafmt.conf is exactly these lines.
expect_conf() {
	diff <(printf '%s\n' "$@") .scalafmt.conf
}

@test "an untouched Scala v1 with a setting appended merges, its version following the CLI" {
	scala_v1
	printf '\nmaxColumn = 120\n' >>.scalafmt.conf
	run upgrade
	[ "$status" -eq 0 ]
	[[ $output == *"merged .scalafmt.conf"* ]]
	expect_conf '# revised' 'version = 3.11.5' 'runner.dialect = scala3' '# assay preset base: scalafmt 3.11.5' '' \
		'maxColumn = 120'
}

@test "a version set as the fast check directs merges with a preset that edits next to it" {
	scala_v1
	printf '\nmaxColumn = 120\n' >>.scalafmt.conf
	sed -i 's/^version = .*/version = 3.11.5/' .scalafmt.conf
	cp -r "$assay_presets/scala/1" "$assay_presets/scala/2"
	sed -i 's/^runner.dialect = .*/runner.dialect = scala3\nmaxColumn = 100/' "$assay_presets/scala/2/.scalafmt.conf"
	sed -i '1i # revised' "$assay_presets/scala/2/.scalafmt.conf"
	FORMAT_VERSION=3.11.5 run "$assay" preset
	[ "$status" -eq 0 ]
	expect_conf '# revised' 'version = 3.11.5' 'runner.dialect = scala3' 'maxColumn = 100' \
		'# assay preset base: scalafmt 3.11.5' '' 'maxColumn = 120'
	jq -e '.scala == 2' .assay-preset.json
}

@test "a version the project set itself is kept through a joint upgrade, with its unrelated config" {
	scala_v1
	printf '\nmaxColumn = 120\n' >>.scalafmt.conf
	sed -i 's/^version = .*/version = 3.11.2/' .scalafmt.conf
	run upgrade
	[ "$status" -eq 0 ]
	expect_conf '# revised' 'version = 3.11.2' 'runner.dialect = scala3' '# assay preset base: scalafmt 3.11.5' '' \
		'maxColumn = 120'
}

@test "a Scala v1 without its stamp keeps its version through an upgrade" {
	scala_v1
	sed -i '/^# assay preset base:/d' .scalafmt.conf
	run upgrade
	[ "$status" -eq 0 ]
	expect_conf '# revised' 'version = 3.11.1' 'runner.dialect = scala3'
}

@test "a project edit on the version line's neighbour still conflicts with the preset's own edit there" {
	scala_v1
	sed -i 's/^runner.dialect = .*/runner.dialect = scala213/' .scalafmt.conf
	cp -r "$assay_presets/scala/1" "$assay_presets/scala/2"
	sed -i 's/^runner.dialect = .*/runner.dialect = scala3future/' "$assay_presets/scala/2/.scalafmt.conf"
	FORMAT_VERSION=3.11.5 run "$assay" preset
	[ "$status" -eq 1 ]
	grep -Fx '<<<<<<< .scalafmt.conf' .scalafmt.conf
	grep -Fx 'runner.dialect = scala213' .scalafmt.conf
	grep -Fx 'runner.dialect = scala3future' .scalafmt.conf
	grep -Fx 'version = 3.11.5' .scalafmt.conf
	run ! grep -F '@SCALAFMT_VERSION@' .scalafmt.conf
}

@test "assay preset scala without scalafmt on the PATH exits 2 and writes nothing" {
	local_repo
	languages scala bash
	export assay_presets=$T/presets
	cp -r "$BATS_TEST_DIRNAME/../preset" "$assay_presets"
	touch build.sbt
	git add build.sbt
	printf '%s\n' '#!/usr/bin/env bash' 'true' >run.sh
	git add run.sh
	local dir path=
	while IFS= read -r -d : dir; do
		if [ ! -x "$dir/scalafmt" ]; then path+=${path:+:}$dir; fi
	done <<<"$PATH:"
	PATH=$path
	run ! command -v scalafmt
	run --separate-stderr "$assay" preset
	[ "$status" -eq 2 ]
	[[ $stderr == *"scalafmt, which is not on the PATH"* ]]
	run git status --porcelain --untracked-files=all -- . ':!run.sh' ':!build.sbt'
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

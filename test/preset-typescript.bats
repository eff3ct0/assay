bats_require_minimum_version 1.5.0
# shellcheck source=test/helpers.bash
source "${BATS_TEST_DIRNAME:?}/helpers.bash"

# TypeScript's preset through `assay preset`: its files, in languages.javascript.directory, and the development
# dependencies it adds with pnpm (the stub in test/stub/pnpm, which logs its calls to PNPM_STUB_CALLS, what
# pnpm-workspace.yaml held then to PNPM_STUB_SEEN, and edits package.json's devDependencies). Later versions are
# synthetic (typescript_version_3).

preset_dir=$BATS_TEST_DIRNAME/../preset/typescript/2
preset_files=(.oxfmtrc.json .oxlintrc.json pnpm-workspace.yaml tsconfig.json vitest.config.ts vitest.setup.ts)

# javascript_config [<directory>]: the configuration of a repo whose devenv enables JavaScript, its project in the
# directory given (the root without one).
javascript_config() {
	no_checks
	languages javascript
	if [ -n "${1:-}" ]; then
		jq --arg d "$1" '.presetDirectories = {typescript: $d}' "$ASSAY_CONFIG" >"$ASSAY_CONFIG.new"
		mv "$ASSAY_CONFIG.new" "$ASSAY_CONFIG"
	fi
}

# typescript_repo [<directory>]: a repo whose devenv enables JavaScript, with the package.json `pnpm init` writes
# (without its pin of pnpm) in the directory given, committed, as the current directory.
typescript_repo() {
	local_repo
	javascript_config "${1:-}"
	local dir=${1:-.}
	mkdir -p "$dir"
	printf '%s\n' '{' '  "name": "demo",' '  "version": "1.0.0",' '  "type": "module"' '}' >"$dir/package.json"
	git add "$dir/package.json"
	git commit --quiet -m project
	export PNPM_STUB_CALLS=$T/pnpm.calls PNPM_STUB_SEEN=$T/pnpm.seen
	: >"$PNPM_STUB_CALLS"
	: >"$PNPM_STUB_SEEN"
}

# typescript_version_3 [<dependency line>...]: a copy of assay's presets with a synthetic version 3 of TypeScript's,
# whose files are version 2's and whose dependencies are the lines given, made the presets assay reads (assay_presets).
typescript_version_3() {
	assay_presets=$(mktemp -d "${T:?}/presets.XXXXXX")
	cp -r "$BATS_TEST_DIRNAME/../preset/." "$assay_presets"
	cp -r "$assay_presets/typescript/2" "$assay_presets/typescript/3"
	printf '%s\n' "$@" >"$assay_presets/typescript/3.dependencies"
	export assay_presets
}

# typescript_version_1: a copy of assay's presets without TypeScript's version 2, made the presets assay reads
# (assay_presets).
typescript_version_1() {
	assay_presets=$(mktemp -d "${T:?}/presets.XXXXXX")
	cp -r "$BATS_TEST_DIRNAME/../preset/." "$assay_presets"
	rm -r "$assay_presets/typescript/2" "$assay_presets/typescript/2.dependencies"
	export assay_presets
}

@test "typescript's preset applies with languages.javascript once package.json is in its directory, not ignored" {
	local_repo
	javascript_config
	run --separate-stderr "$assay" builtin preset
	[ "$status" -eq 0 ]
	echo '{}' >package.json
	run --separate-stderr "$assay" builtin preset
	echo "$output"
	[ "$status" -eq 1 ]
	output_is "typescript's preset applies (the repo has package.json), and .assay-preset.json does not list typescript" \
		'run: assay preset typescript'
	echo package.json >.gitignore
	run --separate-stderr "$assay" builtin preset
	[ "$status" -eq 0 ]
	rm .gitignore
	# languages.typescript alone turns no check on, and takes no preset.
	languages typescript
	run --separate-stderr "$assay" builtin preset
	[ "$status" -eq 0 ]
	# In a JavaScript project below the root, its own package.json, not the root's.
	javascript_config frontend
	run --separate-stderr "$assay" builtin preset
	[ "$status" -eq 0 ]
	mkdir frontend
	mv package.json frontend/
	run --separate-stderr "$assay" builtin preset
	[ "$status" -eq 1 ]
	output_is "typescript's preset applies (the repo has frontend/package.json), and .assay-preset.json does not list typescript" \
		'run: assay preset typescript'
}

@test "assay preset writes typescript's six files, then adds its six dependencies with one pnpm add -D under the cooldown" {
	typescript_repo
	run --separate-stderr "$assay" preset
	echo "$output"
	[ "$status" -eq 0 ]
	output_is 'wrote .oxfmtrc.json' 'wrote .oxlintrc.json' 'wrote pnpm-workspace.yaml' 'wrote tsconfig.json' \
		'wrote vitest.config.ts' 'wrote vitest.setup.ts' 'added dependency typescript@7' 'added dependency vitest' \
		'added dependency @vitest/coverage-v8' 'added dependency knip' 'added dependency fast-check' \
		'added dependency @types/node' 'wrote .assay-preset.json'
	holds "$PNPM_STUB_CALLS" './ add -D --config.confirmModulesPurge=false typescript@7 vitest @vitest/coverage-v8 knip fast-check @types/node'
	# pnpm ran with the preset's pnpm-workspace.yaml in place: seven days' cooldown.
	holds "$PNPM_STUB_SEEN" 10080
	local f
	for f in "${preset_files[@]}"; do diff "$preset_dir/$f" "$f"; done
	jq -e '.devDependencies == {"typescript": "^7.0.0", "vitest": "^1.0.0", "@vitest/coverage-v8": "^1.0.0",
		"knip": "^1.0.0", "fast-check": "^1.0.0", "@types/node": "^1.0.0"}' package.json
	holds .assay-preset.json '{' '  "typescript": 2' '}'
	run --separate-stderr "$assay" builtin preset
	[ "$status" -eq 0 ]
	# Run again, it has nothing to do, and calls no pnpm.
	: >"$PNPM_STUB_CALLS"
	run --separate-stderr "$assay" preset
	[ "$status" -eq 0 ]
	output_is "typescript's preset 2: up to date"
	[ ! -s "$PNPM_STUB_CALLS" ]
}

@test "in a JavaScript project below the root, the preset's files and dependencies go there, and the record at the root" {
	typescript_repo frontend
	run --separate-stderr "$assay" preset
	echo "$output"
	[ "$status" -eq 0 ]
	output_is 'wrote frontend/.oxfmtrc.json' 'wrote frontend/.oxlintrc.json' 'wrote frontend/pnpm-workspace.yaml' \
		'wrote frontend/tsconfig.json' 'wrote frontend/vitest.config.ts' 'wrote frontend/vitest.setup.ts' \
		'added dependency typescript@7' 'added dependency vitest' 'added dependency @vitest/coverage-v8' \
		'added dependency knip' 'added dependency fast-check' 'added dependency @types/node' 'wrote .assay-preset.json'
	holds "$PNPM_STUB_CALLS" 'frontend/ add -D --config.confirmModulesPurge=false typescript@7 vitest @vitest/coverage-v8 knip fast-check @types/node'
	local f
	for f in "${preset_files[@]}"; do
		diff "$preset_dir/$f" "frontend/$f"
		[ ! -e "$f" ]
	done
	jq -e '.devDependencies.typescript == "^7.0.0"' frontend/package.json
	holds .assay-preset.json '{' '  "typescript": 2' '}'
	# Run from the project's directory, it takes the same one.
	: >"$PNPM_STUB_CALLS"
	cd frontend
	run --separate-stderr "$assay" preset
	[ "$status" -eq 0 ]
	output_is "typescript's preset 2: up to date"
}

@test "a dependency the project has is kept, typescript at another major is upgraded, and one in dependencies is refused" {
	typescript_repo
	jq '.devDependencies = {"typescript": "^5.9.3", "vitest": "^4.1.0", "@types/node": "~24.1.0"}
		| .dependencies = {"fast-check": "^3.0.0"}' package.json >package.json.next
	mv package.json.next package.json
	run --separate-stderr "$assay" preset typescript
	echo "$output"
	[ "$status" -eq 0 ]
	[[ $output == *$'\nupgraded dependency typescript@7\nadded dependency @vitest/coverage-v8\nadded dependency knip\nwrote .assay-preset.json'* ]]
	[[ $output != *"dependency vitest"* && $output != *"dependency fast-check"* && $output != *"dependency @types/node"* ]]
	holds "$PNPM_STUB_CALLS" './ add -D --config.confirmModulesPurge=false typescript@7 @vitest/coverage-v8 knip'
	jq -e '.devDependencies.typescript == "^7.0.0" and .dependencies["fast-check"] == "^3.0.0"' package.json
}

@test "typescript already at major 7, in any range of it, is not upgraded" {
	typescript_repo
	local range
	for range in '^7.0.2' '~7.1.0' '7' '7.x' '7.0.2'; do
		git clean -fdxq
		git checkout --quiet package.json
		jq --arg r "$range" '.devDependencies = {"typescript": $r}' package.json >package.json.next
		mv package.json.next package.json
		: >"$PNPM_STUB_CALLS"
		run --separate-stderr "$assay" preset typescript
		echo "$output"
		[ "$status" -eq 0 ]
		[[ $output != *"dependency typescript"* ]]
		jq -e --arg r "$range" '.devDependencies.typescript == $r' package.json
	done
}

@test "a package in devDependencies and in peerDependencies is taken by its devDependencies range" {
	typescript_repo
	jq '.devDependencies = {"typescript": "^7.0.2"} | .peerDependencies = {"typescript": ">=5"}' package.json \
		>package.json.next
	mv package.json.next package.json
	run --separate-stderr "$assay" preset typescript
	echo "$output$stderr"
	[ "$status" -eq 0 ]
	[[ $output != *"dependency typescript"* ]]
	jq -e '.devDependencies.typescript == "^7.0.2" and .peerDependencies.typescript == ">=5"' package.json
	# At another major, the devDependencies range is upgraded, and the peer range left as it is.
	git clean -fdxq
	jq '.devDependencies.typescript = "^5.9.3"' package.json >package.json.next
	mv package.json.next package.json
	run --separate-stderr "$assay" preset typescript
	echo "$output$stderr"
	[ "$status" -eq 0 ]
	[[ $output == *$'\nupgraded dependency typescript@7\n'* ]]
	jq -e '.devDependencies.typescript == "^7.0.0" and .peerDependencies.typescript == ">=5"' package.json
}

@test "a package also in dependencies or optionalDependencies is refused at another major, and never removed" {
	typescript_repo
	local list
	for list in dependencies optionalDependencies; do
		git clean -fdxq
		git checkout --quiet package.json
		jq --arg l "$list" '.devDependencies = {"typescript": "^5.9.3"} | .[$l] = {"typescript": "^5.9.3"}' \
			package.json >package.json.next
		mv package.json.next package.json
		: >"$PNPM_STUB_CALLS"
		run --separate-stderr "$assay" preset typescript
		[ "$status" -eq 2 ]
		[[ $stderr == *"the project depends on it outside devDependencies"* ]]
		[ ! -s "$PNPM_STUB_CALLS" ]
	done
	# Within the major, nothing to do; and a later version that drops it removes nothing.
	git clean -fdxq
	git checkout --quiet package.json
	jq '.devDependencies = {"knip": "^6.0.0"} | .dependencies = {"knip": "^6.0.0"}' package.json >package.json.next
	mv package.json.next package.json
	"$assay" preset >/dev/null
	typescript_version_3 typescript@7 vitest @vitest/coverage-v8 fast-check @types/node
	: >"$PNPM_STUB_CALLS"
	run --separate-stderr "$assay" preset
	echo "$output"
	[ "$status" -eq 0 ]
	output_is 'wrote .assay-preset.json'
	[ ! -s "$PNPM_STUB_CALLS" ]
}

@test "a package in devDependencies and peerDependencies is never removed, as pnpm remove would drop its peer range" {
	typescript_repo
	jq '.devDependencies = {"knip": "^6.0.0"} | .peerDependencies = {"knip": ">=5"}' package.json >package.json.next
	mv package.json.next package.json
	"$assay" preset >/dev/null
	typescript_version_3 typescript@7 vitest @vitest/coverage-v8 fast-check @types/node
	: >"$PNPM_STUB_CALLS"
	run --separate-stderr "$assay" preset
	echo "$output"
	[ "$status" -eq 0 ]
	output_is 'wrote .assay-preset.json'
	[ ! -s "$PNPM_STUB_CALLS" ]
	jq -e '.devDependencies.knip == "^6.0.0" and .peerDependencies.knip == ">=5"' package.json
}

@test "typescript in the project's own dependencies at another major is exit 2 before anything is written" {
	typescript_repo
	jq '.dependencies = {"typescript": "^5.9.3"}' package.json >package.json.next
	mv package.json.next package.json
	cp package.json "$T/before"
	run --separate-stderr "$assay" preset typescript
	[ "$status" -eq 2 ]
	[ "$stderr" = "assay: cannot apply preset requirement 'typescript@7' over 'typescript@^5.9.3' in package.json: the project depends on it outside devDependencies; resolve the dev dependency in package.json and retry assay preset" ]
	diff "$T/before" package.json
	[ ! -s "$PNPM_STUB_CALLS" ]
	[ ! -e tsconfig.json ] && [ ! -e .assay-preset.json ]
}

@test "dependency-cruiser is added only while its check is on" {
	typescript_repo
	"$assay" preset >/dev/null
	check dependency-cruiser depcruise --fast
	: >"$PNPM_STUB_CALLS"
	run --separate-stderr "$assay" preset
	echo "$output"
	[ "$status" -eq 0 ]
	output_is 'added dependency dependency-cruiser'
	holds "$PNPM_STUB_CALLS" './ add -D --config.confirmModulesPurge=false dependency-cruiser'
}

@test "StrykerJS and its Vitest runner are added only while the mutation check is on" {
	typescript_repo
	"$assay" preset >/dev/null
	check mutation 'assay builtin mutation typescript' --off
	: >"$PNPM_STUB_CALLS"
	run --separate-stderr "$assay" preset
	[ "$status" -eq 0 ]
	output_is "typescript's preset 2: up to date"
	[ ! -s "$PNPM_STUB_CALLS" ]
	check mutation 'assay builtin mutation typescript'
	run --separate-stderr "$assay" preset
	echo "$output"
	[ "$status" -eq 0 ]
	output_is 'added dependency @stryker-mutator/core' 'added dependency @stryker-mutator/vitest-runner'
	holds "$PNPM_STUB_CALLS" './ add -D --config.confirmModulesPurge=false @stryker-mutator/core @stryker-mutator/vitest-runner'
}

@test "a repo at typescript's preset 1 takes version 2: fast-check imported as a namespace, and StrykerJS waits for the mutation check" {
	typescript_repo
	typescript_version_1
	"$assay" preset >/dev/null
	holds .assay-preset.json '{' '  "typescript": 1' '}'
	unset assay_presets
	: >"$PNPM_STUB_CALLS"
	run --separate-stderr "$assay" preset
	echo "$output"
	[ "$status" -eq 0 ]
	output_is 'merged vitest.setup.ts' 'wrote .assay-preset.json'
	[ ! -s "$PNPM_STUB_CALLS" ]
	holds .assay-preset.json '{' '  "typescript": 2' '}'
	local f
	for f in "${preset_files[@]}"; do diff "$preset_dir/$f" "$f"; done
	grep -qx 'import \* as fc from "fast-check";' vitest.setup.ts
}

@test "a later version removes a dependency it drops, from devDependencies only" {
	typescript_repo
	"$assay" preset >/dev/null
	jq '.dependencies = {"left-alone": "^1.0.0"}' package.json >package.json.next
	mv package.json.next package.json
	typescript_version_3 typescript@7 vitest @vitest/coverage-v8 fast-check @types/node left-alone
	: >"$PNPM_STUB_CALLS"
	run --separate-stderr "$assay" preset
	echo "$output"
	[ "$status" -eq 0 ]
	output_is 'removed dependency knip' 'wrote .assay-preset.json'
	holds "$PNPM_STUB_CALLS" './ remove --config.confirmModulesPurge=false knip'
	jq -e '.devDependencies | has("knip") | not' package.json
	holds .assay-preset.json '{' '  "typescript": 3' '}'
}

@test "Vite's configuration, which Vitest reads without vitest.config.*, keeps the preset's out and is shown against it" {
	typescript_repo
	printf '%s\n' 'import { defineConfig } from "vite";' '' 'export default defineConfig({});' >vite.config.ts
	run --separate-stderr "$assay" preset
	echo "$output"
	[ "$status" -eq 1 ]
	[ ! -e vitest.config.ts ]
	[[ $output == *$'\nkept vite.config.ts\n'* ]]
	[[ $output == *"--- vite.config.ts, kept, against typescript's preset 2 (the + lines are the preset's)"* ]]
	[[ $output == *'+    setupFiles: ["./vitest.setup.ts"],'* ]]
	[[ $output == *"vite.config.ts differs from typescript's preset 2: extend it by hand"* ]]
}

@test "without package.json, assay preset typescript exits 2 and writes nothing; without its directory too" {
	local_repo
	javascript_config
	export PNPM_STUB_CALLS=$T/pnpm.calls
	run --separate-stderr "$assay" preset typescript
	[ "$status" -eq 2 ]
	[ "$stderr" = "assay: typescript's preset adds development dependencies to package.json, which the repo does not have: create the project first (pnpm init)" ]
	[ ! -e tsconfig.json ] && [ ! -e .assay-preset.json ]
	javascript_config web
	run --separate-stderr "$assay" preset typescript
	[ "$status" -eq 2 ]
	[ "$stderr" = "assay: typescript's preset writes into web, which the repo does not have: create the project there first (languages.javascript.directory)" ]
	mkdir web
	run --separate-stderr "$assay" preset typescript
	[ "$status" -eq 2 ]
	[ "$stderr" = "assay: typescript's preset adds development dependencies to web/package.json, which the repo does not have: create the project first (pnpm init)" ]
	[ ! -e web/tsconfig.json ] && [ ! -e .assay-preset.json ]
}

@test "without pnpm, assay preset exits 2 and writes nothing; with nothing to change it does not need pnpm" {
	typescript_repo
	local path
	path=$(path_without pnpm)
	run --separate-stderr env PATH="$path" "$assay" preset
	[ "$status" -eq 2 ]
	[ "$stderr" = "assay: cannot find pnpm on the PATH, which adds typescript's development dependencies: turn on languages.javascript.pnpm.enable in devenv.nix" ]
	[ ! -e tsconfig.json ] && [ ! -e .assay-preset.json ]
	"$assay" preset >/dev/null
	run --separate-stderr env PATH="$path" "$assay" preset
	[ "$status" -eq 0 ]
	output_is "typescript's preset 2: up to date"
}

@test "pnpm failing is exit 2 with its output, and the files the run wrote are gone again" {
	typescript_repo
	echo '{ "printWidth": 80 }' >.oxfmtrc.json
	run --separate-stderr env PNPM_STUB_FAIL=1 "$assay" preset
	[ "$status" -eq 2 ]
	[ "${stderr_lines[0]}" = "ERR_PNPM_NO_MATURE_MATCHING_VERSION  No matching version found for typescript@7" ]
	[ "${stderr_lines[1]}" = "assay: pnpm add -D --config.confirmModulesPurge=false typescript@7 vitest @vitest/coverage-v8 knip fast-check @types/node failed (exit 1): check the dependency constraints in package.json and retry assay preset" ]
	[ -z "$output" ]
	local f
	for f in .oxlintrc.json pnpm-workspace.yaml tsconfig.json vitest.config.ts vitest.setup.ts .assay-preset.json; do
		[ ! -e "$f" ]
	done
	# The repo's own file stays as it was.
	holds .oxfmtrc.json '{ "printWidth": 80 }'
}

@test "a package.json that is not JSON, or a dependency line assay cannot read, is exit 2" {
	typescript_repo
	echo '{' >package.json
	run --separate-stderr "$assay" preset
	[ "$status" -eq 2 ]
	[ "$stderr" = "assay: cannot read the dependencies in package.json" ]
	git checkout --quiet package.json
	typescript_version_3 typescript@7 'Not A Name'
	run --separate-stderr "$assay" preset
	[ "$status" -eq 2 ]
	[ "$stderr" = "assay: cannot read line 2 of $assay_presets/typescript/3.dependencies: Not A Name" ]
	typescript_version_3 typescript@7 'UPPER'
	run --separate-stderr "$assay" preset
	[ "$status" -eq 2 ]
	[ "$stderr" = "assay: line 2 of $assay_presets/typescript/3.dependencies names no package: UPPER" ]
}

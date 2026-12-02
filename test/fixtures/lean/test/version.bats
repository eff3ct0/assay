# The conformance vectors of version_compare: every case lean/vectors/Version.jsonl holds, which the Lean reference
# computed, replayed against the bash function.
# shellcheck source-path=SCRIPTDIR/.. source=version.sh
source "${BATS_TEST_DIRNAME:?}/../version.sh"

@test "version_compare returns the reference's output for every vector" {
	local a b want got n=0
	jq -r '[.input.a, .input.b, .output] | join(",")' "$BATS_TEST_DIRNAME/../lean/vectors/Version.jsonl" \
		>"${BATS_TEST_TMPDIR:?}/vectors"
	while IFS=, read -r a b want; do
		got=$(version_compare "$a" "$b")
		if [ "$got" != "$want" ]; then
			echo "version_compare '$a' '$b': $got, the reference says $want"
			return 1
		fi
		n=$((n + 1))
	done <"${BATS_TEST_TMPDIR:?}/vectors"
	[ "$n" -gt 0 ]
}

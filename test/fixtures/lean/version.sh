# shellcheck shell=bash
# Dotted numeric versions, compared as the release tools of a repo compare them: component by component as numbers,
# so that 1.10 sorts after 1.9, and a version sorts before any longer one it is a prefix of.
# assay: proved in lean/Proofs/Version.lean

# version_compare <a> <b>: prints lt, eq or gt, as <a> sorts before, the same as, or after <b>.
version_compare() {
	local -a a b
	local i
	IFS=. read -r -a a <<<"$1"
	IFS=. read -r -a b <<<"$2"
	for ((i = 0; ; i++)); do
		if [ "$i" -ge ${#a[@]} ] && [ "$i" -ge ${#b[@]} ]; then
			echo eq
			return
		elif [ "$i" -ge ${#a[@]} ]; then
			echo lt
			return
		elif [ "$i" -ge ${#b[@]} ]; then
			echo gt
			return
		elif ((10#${a[i]} < 10#${b[i]})); then
			echo lt
			return
		elif ((10#${a[i]} > 10#${b[i]})); then
			echo gt
			return
		fi
	done
}

bats_require_minimum_version 1.5.0
# shellcheck source=test/helpers.bash
source "${BATS_TEST_DIRNAME:?}/helpers.bash"

fixture() {
	export ASSAY_COLLECT_ROOT="$T/root" ASSAY_COLLECT_OWNERS='["one","two"]'
	export ASSAY_HITS_LOG="$T/events" GIT_ALLOW_PROTOCOL=file
	unset ASSAY_RULES
	db=$T/data/metrics.db
	mkdir "$T/data"
	cd "$T" || return 1
	for r in one/example two/local other/ignored one/ignored.wt; do
		git init -q "$ASSAY_COLLECT_ROOT/$r"
		git -C "$ASSAY_COLLECT_ROOT/$r" commit -qm init --allow-empty
	done
	cd "$ASSAY_COLLECT_ROOT/one/example" || return 1
}

collect() { "$assay" collect --db "$db"; }
sql() { sqlite3 -readonly "$db" "$1"; }

@test "collect rebuilds remote first-parent history and leaves main checkout alone" {
	fixture
	git commit --allow-empty -qm 'change (#12)'
	git -c 'user.name=automation[bot]' commit --allow-empty -qm bot
	git switch -qc topic
	git commit --allow-empty -qm 'Revert "something"'
	git switch -q main
	git merge -q --no-ff topic -m 'Merge pull request #3 from topic'
	git init -q --bare "$T/remote"
	git remote add origin "$T/remote"
	git push -q origin main
	git remote set-head origin main
	git switch -qc other HEAD~1
	echo dirty >untracked
	before=$(git status --porcelain && git worktree list)
	collect
	actual=$(sql 'select group_concat(repo) from (select repo from repos order by repo)')
	[ "$actual" = 'one/example,two/local' ]
	actual=$(sql "select count(*),sum(pr),sum(revert) from changes where repo='one/example'")
	[ "$actual" = '3|2|1' ]
	actual=$(sql 'select count(*) from snapshots')
	[ "$actual" = 0 ]
	actual=$(git status --porcelain && git worktree list)
	[ "$actual" = "$before" ]
	tree=$(git rev-parse 'origin/main^{tree}')
	replacement=$(git commit-tree "$tree" -m 'This reverts commit abcdef1234')
	git push -qf origin "$replacement:refs/heads/main"
	collect
	actual=$(sql "select sha,revert from changes where repo='one/example'")
	[ "$actual" = "$replacement|1" ]
	actual=$(git status --porcelain && git worktree list)
	[ "$actual" = "$before" ]
}

@test "collect measures only changed tips and keeps failures null and unadopted repos snapshot-free" {
	fixture
	devenv_files yes
	outside_devenv
	# A repo-pinned measuring command, invoked only from the extracted tree.
	unlink "$DEVENV_STUB_PROFILE/assay"
	printf '#!%s\n' "$BASH" >"$DEVENV_STUB_PROFILE/assay"
	cat >>"$DEVENV_STUB_PROFILE/assay" <<'SH'
[[ $1 = measure && ! -e .git && -f devenv.nix && ! -f fail ]] || exit 2
echo '{"version":1,"seconds":1,"failed":[],"coverage":{},"lint":null,"smells":[],"duplication":null,"loc":[]}'
SH
	chmod +x "$DEVENV_STUB_PROFILE/assay"
	(cd "$ASSAY_COLLECT_ROOT/two/local" && devenv_files no)
	collect
	collect
	actual=$(sql "select count(*),metrics->>'seconds' from snapshots")
	[ "$actual" = '1|1' ]
	actual=$(sql "select state from repos where repo='two/local'")
	[ "$actual" = unadopted ]
	touch fail
	git add fail
	git commit -qm broken
	collect
	collect
	actual=$(sql 'select count(*),count(error),count(metrics) from snapshots')
	[ "$actual" = '2|1|1' ]
	actual=$(wc -l <"$DEVENV_STUB_CALLS")
	[ "$actual" -eq 3 ]
}

@test "a failed check in an archive retains metrics and diagnostic until the tip moves" {
	fixture
	devenv_files yes
	check needs-history 'git rev-parse --verify HEAD'
	outside_devenv
	collect
	collect
	actual=$(sql "select state,metrics->>'seconds' is not null,error from repos join snapshots using(repo,tip)")
	[ "$actual" = 'failed|1|Failed checks: needs-history' ]
	actual=$(wc -l <"$DEVENV_STUB_CALLS")
	[ "$actual" -eq 1 ]
	git commit -qm moved --allow-empty
	collect
	actual=$(sql 'select count(error) from snapshots')
	[ "$actual" = 2 ]
}

@test "concurrent writers append long lines whole, and collect moves them all and empties the log" {
	fixture
	# One check named 1000 times: each run's line lists the names as given, about 200 KB, far past what a single
	# write keeps whole, so unlocked writers interleave.
	printf -v name 'x%.0s' {1..200}
	check "$name" false
	names=()
	for _ in {1..1000}; do names+=("$name"); done
	pids=()
	for _ in {1..32}; do
		"$assay" check "${names[@]}" >/dev/null 2>&1 &
		pids+=($!)
	done
	for pid in "${pids[@]}"; do wait "$pid" || true; done
	size=$(wc -c <"$ASSAY_HITS_LOG")
	[ "$size" -gt $((32 * 200000)) ]
	actual=$(jq -s 'map(select(.source == "check" and (.only | length) == 1000)) | length' "$ASSAY_HITS_LOG")
	[ "$actual" -eq 32 ]
	collect
	actual=$(sql 'select count(*),(select count(*) from hit_rejects),(select count(*) from hit_cursors) from hits')
	[ "$actual" = '32|0|0' ]
	[ ! -s "$ASSAY_HITS_LOG" ]
}

@test "a line appended through a descriptor opened before the cut arrives once" {
	fixture
	"$assay" check --base HEAD
	# An older, unlocked writer: its append descriptor is open across the collector's cut.
	exec 7>>"$ASSAY_HITS_LOG"
	collect
	[ ! -s "$ASSAY_HITS_LOG" ]
	sql 'select event from hits' >&7
	exec 7>&-
	collect
	collect
	actual=$(sql "select count(*),count(distinct event),min(repo) from hits")
	[ "$actual" = '2|1|one/example' ]
	[ ! -s "$ASSAY_HITS_LOG" ]
}

@test "the cursor waits for a newline, and an interrupted import or cut never loses or doubles a line" {
	fixture
	check bad false
	check good true
	run "$assay" check bad
	[ "$status" -eq 1 ]
	line=$(cat "$ASSAY_HITS_LOG")
	printf '%s' "$line" >>"$ASSAY_HITS_LOG"
	collect
	actual=$(sql 'select count(*) from hits')
	[ "$actual" = 1 ]
	# The partial line stays in the log, and nothing else.
	actual=$(cat "$ASSAY_HITS_LOG")
	[ "$actual" = "$line" ]
	printf '\n' >>"$ASSAY_HITS_LOG"
	# Abort before the rows and the cursor commit: nothing imported, nothing cut.
	sqlite3 "$db" "create trigger fail before insert on hit_cursors begin select raise(abort,'interrupted'); end;"
	run collect
	[ "$status" -ne 0 ]
	actual=$(sql 'select count(*) from hits')
	[ "$actual" = 1 ]
	actual=$(cat "$ASSAY_HITS_LOG")
	[ "$actual" = "$line" ]
	sqlite3 "$db" 'drop trigger fail'
	# Abort after the cut, before the cursor is cleared: then new lines longer than the cut arrive.
	sqlite3 "$db" "create trigger fail before delete on hit_cursors begin select raise(abort,'interrupted'); end;"
	run collect
	[ "$status" -ne 0 ]
	[ ! -s "$ASSAY_HITS_LOG" ]
	sqlite3 "$db" 'drop trigger fail'
	"$assay" check good
	"$assay" check good
	collect
	collect
	actual=$(sql "select count(*),sum(event->>'exit'=0) from hits")
	[ "$actual" = '4|2' ]
	[ ! -s "$ASSAY_HITS_LOG" ]
	chmod 555 "$T/data"
	chmod 444 "$db"
	actual=$(sql 'pragma journal_mode')
	[ "$actual" = delete ]
	actual=$(sql "select count(*) from failures where name='bad'")
	[ "$actual" = 2 ]
	chmod 755 "$T/data"
}

@test "an earlier collector's batches and cursor are honoured, and lines that are not hits are kept aside" {
	fixture
	hit() { jq -nc --arg repo "$1" --arg rule "$2" '{v: 1, time: "2026-01-01T00:00:00Z", source: "guard", repo: $repo, agent: null, rule: $rule}'; }
	repo=$(pwd -P)
	hit "$repo" pending >"$ASSAY_HITS_LOG.pending-aaa"
	hit "$repo" receipted >"$ASSAY_HITS_LOG.pending-bbb"
	{
		hit "$repo" imported
		hit "$T/elsewhere" outside
		echo 'not json'
		echo '{"v":2}'
	} >"$ASSAY_HITS_LOG"
	identity=$(stat -c '%d %i' "$ASSAY_HITS_LOG")
	read -r device inode <<<"$identity"
	first=$(head -n 1 "$ASSAY_HITS_LOG")
	position=$((${#first} + 1))
	# A database from an append-only collector, upgraded from a renaming one: bbb was imported, so was line 1.
	sqlite3 "$db" "create table batches(id text primary key); insert into batches values('events.pending-bbb');
		create table hit_cursors(path TEXT PRIMARY KEY, device INTEGER, inode INTEGER, position INTEGER NOT NULL);
		insert into hit_cursors values('$ASSAY_HITS_LOG', $device, $inode, $position);"
	run --separate-stderr collect
	[ "$status" -eq 0 ]
	[ "$stderr" = 'assay: 2 hits log line(s) are not version 1 hits: kept in hit_rejects' ]
	actual=$(sql "select group_concat(coalesce(repo,'-')||':'||(event->>'rule'),' ') from (select * from hits order by event->>'rule')")
	[ "$actual" = '-:outside one/example:pending' ]
	actual=$(sql "select group_concat(line,' | ') from hit_rejects")
	[ "$actual" = 'not json | {"v":2}' ]
	[ ! -s "$ASSAY_HITS_LOG" ]
	left=$(compgen -G "$ASSAY_HITS_LOG.pending-*" || true)
	[ -z "$left" ]
	collect
	actual=$(sql 'select count(*) from hits')
	[ "$actual" = 2 ]
}

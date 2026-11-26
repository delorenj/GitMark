#!/usr/bin/env bash
# Regression tests for git-autocommit.
#   1. debounce: a freshly written file waits, a quiet one is committed
#   2. guard offenders (forbidden path + secret content) stay unstaged, the rest is
#      committed, and exactly ONE alert is sent (deduped on the next pass)
#   3. oversize files and nested repositories are never staged
#   4. batching splits a big catch-up into several commits
#   5. a hijacked checkout (wip/* branch ahead of main) is healed
#   6. push lands on the remote; a second pass is a no-op
#   7. deletions are recorded; commit messages name the changed areas
#   8. tracked files the repo's .gitignore now matches are untracked (kept on disk);
#      globally-ignored tracked files are left alone
#   9. another writer's fresh staging is never reset; a stale skip-worktree bit is cleared
#  10. a pre-commit refusal the pre-screen missed is bisected: refused file held + hidden +
#      alerted once, the rest committed and pushed; a hook refusing everything holds nothing
#
# Run: bash tests/git-autocommit.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AC="$(cd "$HERE/../bin" && pwd)/git-autocommit"
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/gm-autocommit.XXXXXX")"
trap 'rm -rf "$ROOT"' EXIT

export NO_COLOR=1
export HOME="$ROOT/home"; mkdir -p "$HOME"
git config --global user.name t; git config --global user.email t@t
git config --global init.defaultBranch main

# Stand-in for the global guard: same function names, trivial rules.
cat >"$ROOT/guard.sh" <<'EOF'
guard_forbidden_path() { case "$1" in *.pem|*.bak) return 0;; esac; return 1; }
guard_scan_diff() { ! grep -q 'sk-LIVE' ; }
EOF
export GITMARK_GUARD="$ROOT/guard.sh"
cat >"$ROOT/alert.sh" <<EOF
#!/usr/bin/env bash
echo "ALERT \$*" >> "$ROOT/alerts.log"
EOF
chmod +x "$ROOT/alert.sh"
export GITMARK_ALERT_CMD="$ROOT/alert.sh"

PASS=0; FAIL=0
ok(){ echo "  ok   $1"; PASS=$((PASS+1)); }
no(){ echo "  FAIL $1"; FAIL=$((FAIL+1)); }
alerts(){ [ -f "$ROOT/alerts.log" ] && grep -c "^ALERT" "$ROOT/alerts.log" || echo 0; }

new_repo() {
  local W="$ROOT/$1"
  git init -q "$W"; git init -q --bare "$W.git"
  git -C "$W" remote add origin "$W.git"
  echo seed >"$W/seed.md"; git -C "$W" add -A; git -C "$W" commit -qm seed
  git -C "$W" push -qu origin main
  printf '[autocommit]\nquiet_seconds = 60\nbatch_files = 3\n' >"$W/.autocommit.toml"
  echo "$W"
}
old() { touch -d '10 minutes ago' "$@"; }   # makes mtime old; ctime is fixed up below
backdate() { # backdate mtime AND ctime by faking the clock is impossible; use --force-quiet instead
  :
}

echo "-- debounce + offenders + oversize + nested"
W="$(new_repo r1)"
cd "$W"
echo quiet >a.md; echo fine >b.md
printf 'key sk-LIVE123\n' >leak.md
echo x >cert.pem
head -c 6000000 /dev/zero | tr '\0' 'a' >big.md
git init -q nested; echo n >nested/n.md
mkdir -p Projects/X; echo p >Projects/X/p.md
git config gitmark.checkpoint false
# ctime cannot be backdated, so quiet_seconds is lowered to 0 for the "old" pass and a
# separate pass proves the busy window with the default.
"$AC" run . >"$ROOT/out1" 2>&1; rc=$?
[ $rc -eq 0 ] && ok "pass exits 0" || { no "pass exits 0 (rc=$rc)"; cat "$ROOT/out1"; }
grep -q 'committed=0' "$ROOT/out1" && ok "fresh files are held by the debounce window" || no "debounce window (out: $(tail -2 "$ROOT/out1"))"
"$AC" run . --force-quiet >"$ROOT/out2" 2>&1
git ls-files | grep -qx a.md && git ls-files | grep -qx b.md && ok "quiet files committed" || no "quiet files committed"
git ls-files | grep -qx leak.md && no "secret content NOT committed" || ok "secret content NOT committed"
git ls-files | grep -qx cert.pem && no "forbidden path NOT committed" || ok "forbidden path NOT committed"
git ls-files | grep -qx big.md && no "oversize NOT committed" || ok "oversize NOT committed"
git ls-files | grep -q '^nested' && no "nested repo NOT committed" || ok "nested repo NOT committed"
git ls-files | grep -qx Projects/X/p.md && ok "subdir file committed" || no "subdir file committed"
[ "$(alerts)" = "1" ] && ok "exactly one alert" || no "exactly one alert (got $(alerts))"
grep -q 'leak.md' "$ROOT/alerts.log" && grep -q 'cert.pem' "$ROOT/alerts.log" && grep -q 'big.md' "$ROOT/alerts.log" && ok "alert names every held file" || no "alert names every held file"
grep -q 'sk-LIVE' "$ROOT/alerts.log" && no "alert never carries content" || ok "alert never carries content"
"$AC" run . --force-quiet >/dev/null 2>&1
[ "$(alerts)" = "1" ] && ok "alert deduped on the next pass" || no "alert deduped (got $(alerts))"
[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] && ok "pushed; nothing ahead" || no "pushed; nothing ahead"
git log -1 --format=%B | grep -q 'Areas:' && ok "message lists areas" || no "message lists areas"
n=$(git rev-list --count HEAD); "$AC" run . --force-quiet >/dev/null 2>&1
[ "$(git rev-list --count HEAD)" = "$n" ] && ok "second pass is a no-op" || no "second pass is a no-op"

echo "-- held files are hidden from status, then released when fixed"
st="$(git status --porcelain)"
echo "$st" | grep -qE 'leak.md|cert.pem|big.md' && no "held files hidden from git status" || ok "held files hidden from git status"
echo 'now clean' >leak.md
echo 'tracked edit sk-LIVE999' >>a.md
"$AC" run . --force-quiet >/dev/null 2>&1
git ls-files | grep -qx leak.md && ok "fixed file is committed on the next pass" || no "fixed file is committed on the next pass"
git show HEAD:a.md | grep -q 'sk-LIVE' && no "tracked file with secret NOT committed" || ok "tracked file with secret NOT committed"
git status --porcelain | grep -q 'a.md' && no "held tracked edit hidden from status" || ok "held tracked edit hidden from status"
echo 'fine again' >a.md
"$AC" run . --force-quiet >/dev/null 2>&1
git show HEAD:a.md | grep -q 'fine again' && ok "released tracked file committed" || no "released tracked file committed"

echo "-- batching + deletion"
for i in 1 2 3 4 5 6 7; do echo "n$i" >"Projects/X/n$i.md"; done
before=$(git rev-list --count HEAD)
"$AC" run . --force-quiet >/dev/null 2>&1
after=$(git rev-list --count HEAD)
[ $((after-before)) -ge 3 ] && ok "7 files at batch_files=3 -> >=3 commits ($((after-before)))" || no "batching ($((after-before)) commits)"
rm Projects/X/n1.md
"$AC" run . --force-quiet >/dev/null 2>&1
git ls-files | grep -qx Projects/X/n1.md && no "deletion recorded" || ok "deletion recorded"

echo "-- hijack heal"
git checkout -qb wip/agent-thing
echo h >hijack.md; git add hijack.md; git commit -qm 'agent wip'
"$AC" run . --force-quiet >"$ROOT/out3" 2>&1
[ "$(git symbolic-ref --short HEAD)" = main ] && ok "re-attached to main" || no "re-attached to main ($(git symbolic-ref --short HEAD))"
git ls-tree -r main --name-only | grep -qx hijack.md && ok "agent commit preserved on main" || no "agent commit preserved on main"

echo "-- status + init"
"$AC" status . | grep -q '"pending"' && ok "status prints JSON" || no "status prints JSON"
W2="$ROOT/r2"; git init -q "$W2"; "$AC" init "$W2" >/dev/null 2>&1
[ -f "$W2/.autocommit.toml" ] && [ "$(git -C "$W2" config gitmark.checkpoint)" = false ] && ok "init writes config + opts out of git-checkpoint" || no "init"

echo "-- tracked-but-ignored files are untracked (repo .gitignore only), kept on disk"
W3="$(new_repo r3)"; cd "$W3"
printf 'global-only\n' >"$HOME/global-ignore"; git config --global core.excludesFile "$HOME/global-ignore"
echo ws >ws.json; echo g >global-only; git add -f ws.json global-only; git commit -qm 'track ws + global-only'; git push -q
echo 'ws.json' >.gitignore
"$AC" run . --force-quiet >"$ROOT/out4" 2>&1
git ls-files | grep -qx ws.json && no "ignored tracked file untracked" || ok "ignored tracked file untracked"
[ -f ws.json ] && ok "untracked file kept on disk" || no "untracked file kept on disk"
git ls-files | grep -qx global-only && ok "globally-ignored tracked file left tracked" || no "globally-ignored tracked file left tracked"
[ -z "$(git status --porcelain)" ] && ok "status clean after untrack" || no "status clean after untrack ($(git status --porcelain | head -3))"
git log -1 --format=%s | grep -q 'untracked 1' && ok "message counts the untrack" || no "message counts the untrack ($(git log -1 --format=%s))"
git config --global --unset core.excludesFile

echo "-- a pass never resets another writer's fresh staging"
echo staged >mine.md; git add mine.md
"$AC" run . >"$ROOT/out5" 2>&1
git diff --cached --name-only | grep -qx mine.md && ok "fresh staged change left alone" || no "fresh staged change left alone"
grep -q 'another writer' "$ROOT/out5" && ok "pass reports the busy index" || no "pass reports the busy index"
"$AC" run . --force-quiet >/dev/null 2>&1
git ls-files | grep -qx mine.md && ok "committed once forced/quiet" || no "committed once forced/quiet"

echo "-- a stale skip-worktree bit (lost state file) is cleared"
git update-index --skip-worktree seed.md; rm -f .git/autocommit-state.json
"$AC" run . --force-quiet >/dev/null 2>&1
git ls-files -t seed.md | grep -q '^H ' && ok "stale skip-worktree cleared" || no "stale skip-worktree cleared ($(git ls-files -t seed.md))"

echo "-- a commit-hook refusal the pre-screen missed: bisect, hold, commit the rest"
: >"$ROOT/alerts.log"
cat >.git/hooks/pre-commit <<'EOF'
#!/usr/bin/env bash
! git diff --cached -U0 | grep -q '^+.*HOOKREJECT'
EOF
chmod +x .git/hooks/pre-commit
echo ok1 >h1.md; echo ok2 >h2.md; echo 'HOOKREJECT' >h3.md; echo ok4 >h4.md
"$AC" run . --force-quiet >"$ROOT/out6" 2>&1; rc=$?
[ $rc -eq 0 ] && ok "pass still exits 0" || { no "pass still exits 0 (rc=$rc)"; tail -5 "$ROOT/out6"; }
for f in h1.md h2.md h4.md; do git ls-files | grep -qx $f || no "$f committed past the refusal"; done
git ls-files | grep -qx h4.md && ok "rest of the batch committed" || :
git ls-files | grep -qx h3.md && no "refused file NOT committed" || ok "refused file NOT committed"
git status --porcelain | grep -q h3.md && no "refused file hidden from status" || ok "refused file hidden from status"
[ "$(alerts)" = "1" ] && grep -q 'h3.md' "$ROOT/alerts.log" && ok "one alert names the refused file" || no "one alert names the refused file ($(alerts))"
[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] && ok "pushed after the refusal" || no "pushed after the refusal"
echo 'fixed' >h3.md
"$AC" run . --force-quiet >/dev/null 2>&1
git ls-files | grep -qx h3.md && ok "fixed refused file committed" || no "fixed refused file committed"

echo "-- a hook that refuses everything is a broken hook: nothing held, pass fails"
printf '#!/bin/sh\nexit 1\n' >.git/hooks/pre-commit
echo b1 >b1.md; echo b2 >b2.md
"$AC" run . --force-quiet >"$ROOT/out7" 2>&1; rc=$?
[ $rc -ne 0 ] && ok "broken hook fails the pass" || no "broken hook fails the pass"
git status --porcelain | grep -q b1.md && ok "nothing hidden behind a broken hook" || no "nothing hidden behind a broken hook"
[ -z "$(git diff --cached --name-only)" ] && ok "index left clean" || no "index left clean"
rm -f .git/hooks/pre-commit

echo
echo "passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ]

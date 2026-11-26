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

echo
echo "passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ]

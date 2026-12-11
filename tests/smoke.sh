#!/usr/bin/env bash
# shellcheck disable=SC2034  # variables are read inside check's eval strings
# Smoke tests for lanes. Offline and harmless: a local bare repo as origin,
# fake `docker` and `gitnexus` that only log what they would do, and no global
# git config.
#   tests/smoke.sh                 # test bin/lanes
#   LANES_BIN=/path/to/lanes tests/smoke.sh
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LANES="${LANES_BIN:-$HERE/bin/lanes}"
# A space in every path: lanes must not split them.
TROOT="$(mktemp -d)"; T="$TROOT/${LANES_TEST_DIR:-my projects}"; mkdir -p "$T"; trap 'rm -rf "$TROOT"' EXIT
pass=0; fail=0
ok()   { echo "  ok    $1"; pass=$((pass + 1)); }
bad()  { echo "  FAIL  $1"; fail=$((fail + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
# Capture output first, then search it: `lanes … | grep -q` lets grep quit
# early, lanes gets SIGPIPE and pipefail turns a match into a failure.
has() { grep -qF -- "$2" <<<"$1"; }

# Fake docker: `compose ls` answers from $T/compose-ls.json, the rest is logged.
mkdir -p "$T/bin"
cat > "$T/bin/docker" <<EOF
#!/bin/sh
if [ "\$1 \$2" = "compose ls" ]; then cat "$T/compose-ls.json"; else echo "\$*" >> "$T/docker.log"; fi
EOF
printf '#!/bin/sh\necho "$*" >> "%s"\n' "$T/gitnexus.log" > "$T/bin/gitnexus"
chmod +x "$T/bin/docker" "$T/bin/gitnexus"
export GIT_CONFIG_GLOBAL=/dev/null XDG_CONFIG_HOME="$T/xdg"   # a developer's global ignore would hide bugs
export PATH="$T/bin:$PATH" CLAUDE_CONFIG_DIR="$T/claude"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
mkdir -p "$CLAUDE_CONFIG_DIR"; echo '[]' > "$T/compose-ls.json"; : > "$T/docker.log"

git init -q --bare -b main "$T/origin.git"
git clone -q "$T/origin.git" "$T/shop" 2>/dev/null
cd "$T/shop"
git commit -q --allow-empty -m init && git push -q origin main
cat > .lanes.conf <<'EOF'
LANES_COMPOSE_FILE=""
LANES_PORTS="APP_PORT=47100"
LANES_GITNEXUS="off"
EOF
port_of() { sed -n 's/^APP_PORT=//p' "$1/.env.local"; }
project_of() { sed -n 's/^COMPOSE_PROJECT_NAME=//p' "$1/.env.local"; }

echo "ports"
git worktree add -q "$T/shop.feat-wt" -b feat/wt            # another tool's worktree, outside shop-lanes/
"$LANES" adopt "$T/shop.feat-wt" >/dev/null
git worktree add -q "$T/shop-lanes/feat-a" -b feat/a
"$LANES" adopt "$T/shop-lanes/feat-a" >/dev/null
check "a lane outside LANES_ROOT keeps its port" '[ "$(port_of "$T/shop.feat-wt")" != "$(port_of "$T/shop-lanes/feat-a")" ]'
git worktree add -q "$T/shop-lanes/feat-b" -b feat/b
git worktree add -q "$T/shop-lanes/feat-c" -b feat/c
"$LANES" adopt "$T/shop-lanes/feat-b" >/dev/null & "$LANES" adopt "$T/shop-lanes/feat-c" >/dev/null & wait
check "parallel adopts get different ports" '[ "$(port_of "$T/shop-lanes/feat-b")" != "$(port_of "$T/shop-lanes/feat-c")" ]'

echo "prune"
cat > "$T/compose-ls.json" <<EOF
[{"Name":"shop-admin","ConfigFiles":"$T/shop-admin/docker-compose.yml"},
 {"Name":"$(project_of "$T/shop.feat-wt")","ConfigFiles":"$T/shop.feat-wt/docker-compose.yml"},
 {"Name":"$(project_of "$T/shop-lanes/feat-a")","ConfigFiles":"$T/shop-lanes/feat-a/docker-compose.yml"},
 {"Name":"shop-feat-gone","ConfigFiles":"$T/shop-lanes/feat-gone/docker-compose.yml"}]
EOF
"$LANES" prune --yes >/dev/null
check "a stack whose lane is gone is removed" 'grep -q -- "-p shop-feat-gone down" "$T/docker.log"'
check "another project with the same prefix is left alone" '! grep -q -- "-p shop-admin " "$T/docker.log"'
check "a live lane outside LANES_ROOT is left alone" '! grep -q -- "-p $(project_of "$T/shop.feat-wt") " "$T/docker.log"'
check "a live lane under LANES_ROOT is left alone" '! grep -q -- "-p $(project_of "$T/shop-lanes/feat-a") " "$T/docker.log"'

echo "sync"
echo '[]' > "$T/compose-ls.json"
git branch feat/later                                        # made to start on later
git switch -q -c feat/done && git commit -q --allow-empty -m "merged work" && git push -q origin feat/done
git switch -q main && git merge -q --ff-only feat/done && git push -q origin main
"$LANES" sync >/dev/null 2>&1
check "a fresh branch without commits survives sync" 'git show-ref -q --verify refs/heads/feat/later'
check "a merged branch is deleted by sync" '! git show-ref -q --verify refs/heads/feat/done'

echo "doctor"
out="$("$LANES" doctor)" || true
check "without the plugin, the briefing is a FIX" 'has "$out" "FIX   SessionStart briefing"'
echo '{"enabledPlugins":{"lanes@xudo-lanes":true}}' > "$CLAUDE_CONFIG_DIR/settings.json"
out="$("$LANES" doctor)" || true
check "with the plugin enabled, the briefing is ok" 'has "$out" "ok    SessionStart briefing"'
check "no forge, no check of its branch setting" '! has "$out" "merged branches"'
# A GitHub repo: forge() reads "github" in the origin URL; a fake gh answers the setting.
git clone -q --bare "$T/origin.git" "$T/github-acme.git"
git clone -q "$T/github-acme.git" "$T/gh" 2>/dev/null
printf '#!/bin/sh\n[ "$1" = api ] && cat "%s"\n' "$T/gh-delete" > "$T/bin/gh"; chmod +x "$T/bin/gh"
echo false > "$T/gh-delete"
out="$(cd "$T/gh" && "$LANES" doctor)" || true
check "GitHub keeping merged branches is a FIX" 'has "$out" "FIX   merged branches stay on GitHub"'
echo true > "$T/gh-delete"
out="$(cd "$T/gh" && "$LANES" doctor)" || true
check "…and ok once GitHub deletes them" 'has "$out" "ok    merged branches are deleted on GitHub"'
rm "$T/gh-delete"
out="$(cd "$T/gh" && "$LANES" doctor)" || true
check "a setting gh cannot read is not a FIX" 'has "$out" "--    could not read the GitHub setting" && ! has "$out" "FIX   merged"'
rm "$T/bin/gh"

echo "plugin hook"
mkdir "$T/plain" && git -C "$T/plain" init -q
check "silent in a repo without .lanes.conf" '[ -z "$(cd "$T/plain" && "$HERE/hooks/session-start.sh")" ]'

echo ".lanes.conf is data"
mkdir "$T/evil" && git -C "$T/evil" init -q -b main
cat > "$T/evil/.lanes.conf" <<EOF
touch "$T/pwned-line"
LANES_URL="\$(touch "$T/pwned-subst")"
LANES_COMPOSE_FILE=""  # trailing comment
LANES_DROP_BRANCH=1
EOF
(cd "$T/evil" && "$HERE/hooks/session-start.sh" >/dev/null 2>&1; "$LANES" status >/dev/null 2>&1) || true
check "a plain command in .lanes.conf does not run" '[ ! -e "$T/pwned-line" ]'
check "\$(…) in a value does not run" '[ ! -e "$T/pwned-subst" ]'
out="$(cd "$T/evil" && "$LANES" status 2>&1 >/dev/null)" || true
check "internal variables can't be set from .lanes.conf" 'has "$out" "ignoring unknown setting LANES_DROP_BRANCH"'
printf 'LANES_PORTS="X=a[$(touch "%s/pwned-arith")]"\n' "$T" > "$T/evil/.lanes.conf"
check "a non-numeric port is refused" '! (cd "$T/evil" && "$LANES" status >/dev/null 2>&1)'
check "…and not evaluated" '[ ! -e "$T/pwned-arith" ]'

echo "session start is local"
git clone -q "$T/origin.git" "$T/other" 2>/dev/null
echo x > "$T/other/shared.txt" && git -C "$T/other" add shared.txt && git -C "$T/other" commit -q -m remote \
  && git -C "$T/other" push -q origin HEAD:feat/remote
git -C "$T/other" reset -q --hard HEAD~1 && git -C "$T/other" commit -q --allow-empty -m "news on main" \
  && git -C "$T/other" push -q origin HEAD:main
before="$(git rev-parse origin/main)"
(cd "$T/shop-lanes/feat-a" && "$LANES" status >/dev/null 2>&1)
check "status does not fetch" '[ "$(git rev-parse origin/main)" = "$before" ]'
git fetch -q origin
echo y > "$T/shop-lanes/feat-a/shared.txt" && git -C "$T/shop-lanes/feat-a" add shared.txt && git -C "$T/shop-lanes/feat-a" commit -q -m mine
out="$(cd "$T/shop-lanes/feat-a" && "$LANES" status 2>/dev/null)" || true
check "status runs the overlap check" 'has "$out" "overlap with other lanes"'
check "status checks overlap with lanes only" '! has "$out" "feat/remote shares"'
out="$(cd "$T/shop-lanes/feat-a" && "$LANES" overlap 2>&1)" || true
check "lanes overlap still sees origin branches" 'has "$out" "feat/remote shares"'

echo "rm"
mkdir "$T/shop-lanes/feat-a/docs"
check "refuses a folder inside a lane" '! (cd "$T/shop-lanes/feat-a" && "$LANES" rm docs --force >/dev/null 2>&1)'
check "…and the lane is still there" '[ -d "$T/shop-lanes/feat-a/docs" ]'
check "refuses a folder of another repo" '! "$LANES" rm "$T/plain" --force >/dev/null 2>&1'
"$LANES" rm "$T/shop-lanes/feat-c" >/dev/null 2>&1 || true
check "removes a clean lane by its path, without --force" '[ ! -d "$T/shop-lanes/feat-c" ]'

echo "ls: dirty, activity and the main checkout"
# A repo of its own, without .lanes.conf and with an env file nothing ignores.
git init -q --bare -b main "$T/web.git"
git clone -q "$T/web.git" "$T/web" 2>/dev/null
cd "$T/web"
echo a > a.txt && git add a.txt && git commit -q -m init && git push -q origin main
LANES_ROW="web-lanes/feat-x "
row() { "$LANES" ls --no-fetch | grep -F "$LANES_ROW"; }
col() { row | awk -v n="$1" '{print $(NF - n)}'; }          # from the right: paths have spaces
dirty() { col 1; }
active() { col 0; }
"$LANES" new feat/x --no-up --no-index >/dev/null 2>&1
X="$T/web-lanes/feat-x"
check "the env file lanes wrote does not count as dirty" '[ "$(dirty)" = 0 ]'
check "a fresh lane is active" '[ "$(active)" = "<1m" ]'
out="$("$LANES" ls --no-fetch)"
check "no warning for a clean, current main checkout" '! has "$out" WARNING'
# Age the lane: HEAD moved long ago, then a file changed two hours ago.
reflog="$(git -C "$X" rev-parse --absolute-git-dir)/logs/HEAD"
sed 's/> [0-9]* /> 1000000000 /' "$reflog" > "$T/reflog" && cp "$T/reflog" "$reflog"
ago() { date -d "$1 ago" +%Y%m%d%H%M 2>/dev/null || date -v-"$2" +%Y%m%d%H%M; }
check "an untouched clean lane shows the age of its last HEAD move" '[[ "$(active)" =~ ^[0-9]{4,}d$ ]]'
mkdir "$X/new dir" && echo n > "$X/new dir/n.txt" && touch -t "$(ago '2 hours' 2H)" "$X/new dir/n.txt"
check "an uncommitted file sets the activity" '[ "$(active)" = 2h ]'
check "…and counts as dirty" '[ "$(dirty)" = 1 ]'
echo b >> "$X/a.txt"
check "the newest uncommitted file wins" '[ "$(active)" = "<1m" ]'
touch -t "$(ago '2 hours' 2H)" "$X/a.txt"; echo n > "$X/new dir/z.txt"
check "…also when it is not listed first" '[ "$(active)" = "<1m" ]'
rm "$X/new dir/z.txt"; touch -t "$(ago '5 minutes' 5M)" "$X/new dir/n.txt"
check "minutes are shown as minutes" '[[ "$(active)" =~ ^[4-6]m$ ]]'
rm "$X/new dir/n.txt" && git -C "$X" checkout -q a.txt && rm "$X/a.txt"
check "a deleted file counts as activity" '[ "$(active)" = "<1m" ]'
git -C "$X" checkout -q a.txt && git -C "$X" mv a.txt "renamed file.txt"
check "a staged rename is read as one change" '[ "$(dirty)" = 1 ] && [ "$(active)" = "<1m" ]'
touch -t "$(ago '2 hours' 2H)" "$X/renamed file.txt"
check "a rename that keeps the file time counts as activity" '[ "$(active)" = "<1m" ]'
git -C "$X" mv "renamed file.txt" a.txt
index="$(git -C "$X" rev-parse --absolute-git-dir)/index"
touch -t "$(ago '2 hours' 2H)" "$X/a.txt"; before="$(cksum < "$index")"; "$LANES" ls --no-fetch >/dev/null
check "ls does not rewrite another checkout's index" '[ "$(cksum < "$index")" = "$before" ]'
mkdir "$X/many" && (cd "$X/many" && seq 1 2100 | xargs touch -t "$(ago '2 hours' 2H)")
check "a huge untracked tree is cut off and marked" '[ "$(active)" = "<=2h" ]'
rm -r "$X/many"

echo n > "$T/web/.env.local"                                 # in the main checkout it is yours
out="$("$LANES" ls --no-fetch)"
check "warns about uncommitted changes in the main checkout" 'has "$out" "1 uncommitted change(s) in the main checkout"'
rm "$T/web/.env.local"
git clone -q "$T/web.git" "$T/web2" 2>/dev/null
git -C "$T/web2" commit -q --allow-empty -m elsewhere && git -C "$T/web2" push -q origin main
out="$("$LANES" ls)"
check "warns when the main checkout is behind" 'has "$out" "1 commit(s) behind origin/main — there: git pull --ff-only origin main"'
check "…without sending anyone to sync, which removes lanes" '! has "$out" "lanes sync"'
git switch -q -c side
check "no behind warning when main is on another branch" '! has "$("$LANES" ls --no-fetch)" "behind origin"'
git switch -q main && git branch -q -D side
check "a standalone prune warns too" 'has "$("$LANES" prune 2>&1)" "behind origin/main"'
out="$(cd "$X" && "$LANES" status 2>/dev/null)" || true
check "status shows the warning inside a lane too" 'has "$out" "behind origin/main"'
git commit -q --allow-empty -m local
out="$("$LANES" ls --no-fetch)"
check "warns that a push will be rejected when diverged" 'has "$out" "1 ahead: a push will be rejected"'
check "…and asks before combining them" 'has "$out" "ask the integrator"'
git reset -q --hard origin/main

# Merged elsewhere a moment ago: rm has to see it without anyone fetching.
git -C "$X" commit -q --allow-empty -m feature && git -C "$X" push -q origin feat/x 2>/dev/null
git -C "$T/web2" fetch -q origin && git -C "$T/web2" merge -q --no-ff -m merge origin/feat/x && git -C "$T/web2" push -q origin main
out="$("$LANES" rm feat-x 2>&1)" || true
check "rm fetches, so it deletes a branch merged a moment ago" 'has "$out" "deleted local branch feat/x"'
check "rm points at a main checkout that is behind" 'has "$out" "behind origin/main"'
git pull -q --ff-only origin main

echo "status: merged lanes wait for sync"
"$LANES" new feat/m --no-up --no-index >/dev/null 2>&1
M="$T/web-lanes/feat-m"
check "no sync note while no lane is merged" '! has "$("$LANES" status 2>/dev/null)" "lanes sync"'
git -C "$M" commit -q --allow-empty -m m && git -C "$M" push -q origin feat/m 2>/dev/null
git -C "$T/web2" fetch -q origin && git -C "$T/web2" merge -q --no-ff -m merge origin/feat/m && git -C "$T/web2" push -q origin main
git fetch -q origin
out="$("$LANES" status 2>/dev/null)" || true
check "status in the main checkout points at sync after a merge" 'has "$out" "NOTE: 1 lane(s) merged into origin/main" && has "$out" "lanes sync"'
out="$(cd "$M" && "$LANES" status 2>/dev/null)" || true
check "…but a session in a lane is not sent there" '! has "$out" "lanes sync"'
"$LANES" sync >/dev/null 2>&1
check "sync removes the merged lane" '[ ! -d "$M" ] && ! git show-ref -q --verify refs/heads/feat/m'
check "…pulls the main checkout" '[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ]'
check "…and the note is gone" '! has "$("$LANES" status 2>/dev/null)" "NOTE:"'

echo "rm and ls: unusual setups"
lane() { "$LANES" new "feat/$1" --no-up --no-index >/dev/null 2>&1; }
conf() { printf '%s\n' "$@" > "$T/web/.lanes.conf"; }
echo .lanes.conf >> .git/info/exclude
lane off; git remote set-url origin "$T/nowhere.git"
out="$("$LANES" rm feat-off 2>&1)" || true
check "rm carries on when the fetch fails, and says so" '[ ! -d "$T/web-lanes/feat-off" ] && has "$out" "WARNING: git fetch failed"'
git remote set-url origin "ext::sleep 60"; lane stall 2>/dev/null || true
GIT_ALLOW_PROTOCOL=ext:file timeout 30 "$LANES" rm feat-stall > "$T/stall.log" 2>&1 || true
check "a stalled fetch does not block rm" '[ ! -d "$T/web-lanes/feat-stall" ]'
git remote set-url origin "$T/web.git"

lane broken; echo x > "$T/web-lanes/feat-broken/work.txt"
echo garbage > "$(git -C "$T/web-lanes/feat-broken" rev-parse --absolute-git-dir)/index"
"$LANES" rm feat-broken >/dev/null 2>&1 || true
check "rm refuses when git status fails" '[ -f "$T/web-lanes/feat-broken/work.txt" ]'
"$LANES" rm feat-broken --force >/dev/null 2>&1 || true

conf 'LANES_ENV_FILE="../shared.env"'; lane outside
echo x > "$T/web-lanes/feat-outside/work.txt"
check "an env file outside the lane does not break ls" '"$LANES" ls --no-fetch >/dev/null 2>&1'
"$LANES" rm feat-outside >/dev/null 2>&1 || true
check "…nor let rm drop uncommitted work" '[ -f "$T/web-lanes/feat-outside/work.txt" ]'
"$LANES" rm feat-outside --force >/dev/null 2>&1 || true

git push -q origin main:develop
conf 'LANES_BASE="origin/develop"'; lane dev
D="$T/web-lanes/feat-dev"
git -C "$D" commit -q --allow-empty -m dev && git -C "$D" push -q origin HEAD:feat/dev 2>/dev/null
git -C "$T/web2" fetch -q origin && git -C "$T/web2" switch -q -c develop origin/develop \
  && git -C "$T/web2" merge -q --no-ff -m merge origin/feat/dev && git -C "$T/web2" push -q origin develop
out="$("$LANES" rm feat-dev 2>&1)" || true
check "rm sees a merge into a custom base" '[ ! -d "$D" ] && has "$out" "deleted local branch feat/dev"'
check "no pull advice because a custom base moved" '! has "$("$LANES" ls)" "behind"'

conf 'LANES_ROOT=".lanes"'; lane inside
check "lanes inside the main checkout are not its uncommitted work" '! has "$("$LANES" ls --no-fetch)" "uncommitted change"'
"$LANES" rm "$T/web/.lanes/feat-inside" >/dev/null 2>&1 || true

rm .lanes.conf; lane opt
conf "LANES_DEFAULT_BRANCH=\"--upload-pack=touch '$T/pwned-fetch';git-upload-pack\"" 'LANES_BASE="origin/main"'
"$LANES" rm feat-opt >/dev/null 2>&1 || true
check "a default branch that looks like an option runs nothing" '[ ! -e "$T/pwned-fetch" ]'
check "…and is refused" '! "$LANES" ls --no-fetch >/dev/null 2>&1'
conf 'LANES_BASE="--output=x"'
check "a base that looks like an option is refused" '! "$LANES" ls --no-fetch >/dev/null 2>&1'
rm .lanes.conf
"$LANES" rm feat-opt >/dev/null 2>&1 || true

git clone -q --bare "$T/web.git" "$T/bare.git"
git -C "$T/bare.git" config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*'
git -C "$T/bare.git" fetch -q origin
git -C "$T/bare.git" worktree add -q "$T/bare-wt" -b feat/b origin/main
check "ls works with a bare main repository" '(cd "$T/bare-wt" && "$LANES" ls --no-fetch >/dev/null 2>&1)'
(cd "$T/bare-wt" && "$LANES" new feat/c --no-up --no-index >/dev/null 2>&1) || true
check "…and so does rm" '(cd "$T/bare-wt" && "$LANES" rm feat-c >/dev/null 2>&1)'
cd "$T/shop"

echo "default branch"
git init -q --bare -b master "$T/legacy.git"
git clone -q "$T/legacy.git" "$T/legacy" 2>/dev/null
git -C "$T/legacy" commit -q --allow-empty -m init && git -C "$T/legacy" push -q origin master
git -C "$T/legacy" remote set-head origin --auto >/dev/null
out="$(cd "$T/legacy" && "$LANES" status 2>&1)" || true
check "status ran in the master repo" 'has "$out" "This session:"'
check "master is found as the default branch" '! has "$out" WARNING'

echo "settings"
sed 's/^# *\(LANES_[A-Z_]*=\)/\1/' "$HERE/skills/lanes/templates/lanes.conf" > .lanes.conf   # every setting, uncommented
out="$("$LANES" status 2>&1 >/dev/null)" || true
check "every setting in the template is accepted" '! has "$out" "ignoring unknown setting"'
printf 'LANES_ROOT="$(dirname "$MAIN")/shop-wt"\nLANES_COMPOSE_FILE=""\nLANES_GITNEXUS=off\n' > .lanes.conf
"$LANES" new feat/rooted --no-up --no-index >/dev/null 2>&1
check "\$(dirname \"\$MAIN\") in LANES_ROOT still works" '[ -d "$T/shop-wt/feat-rooted" ]'

echo "ssh: a quiet connection does not hang"
# A fake ssh that logs its options and runs git's remote side locally: a real
# ssh transport without a network.
printf '#!/bin/sh\necho "$*" >> "%s"\nfor a; do last="$a"; done\nexec sh -c "$last"\n' "$T/ssh.log" > "$T/bin/ssh"
chmod +x "$T/bin/ssh"
git clone -q --bare "$T/origin.git" "$T/net.git"
git clone -q "fake:$T/net.git" "$T/net" 2>/dev/null
git clone -q "fake:$T/net.git" "$T/net2" 2>/dev/null
cd "$T/net"
printf 'LANES_COMPOSE_FILE=""\n' > .lanes.conf && echo .lanes.conf >> .git/info/exclude
every_ssh() { [ -s "$T/ssh.log" ] && ! grep -v -- "$1" "$T/ssh.log" >/dev/null; }
: > "$T/ssh.log"; "$LANES" ls >/dev/null 2>&1
check "a fetch sets keepalives and never prompts" 'every_ssh "ServerAliveInterval=10" && every_ssh "BatchMode=yes"'
git -C "$T/net2" commit -q --allow-empty -m moved && git -C "$T/net2" push -q origin main 2>/dev/null
: > "$T/ssh.log"; "$LANES" sync >/dev/null 2>&1
check "sync pulls through the same ssh options" '[ "$(grep -c . "$T/ssh.log")" -ge 2 ] && every_ssh "ServerAliveInterval=10"'
check "…and the pull got there" '[ "$(git rev-parse HEAD)" = "$(git -C "$T/net2" rev-parse HEAD)" ]'
"$LANES" new feat/n --no-up --no-index >/dev/null 2>&1
git -C "$T/net-lanes/feat-n" commit -q --allow-empty -m n
: > "$T/ssh.log"; (cd "$T/net-lanes/feat-n" && "$LANES" claim >/dev/null 2>&1) || true
check "claim pushes with timeouts" 'every_ssh "ConnectTimeout=15" && every_ssh "ServerAliveInterval=10"'
check "…but may still ask for a passphrase" '! grep -q BatchMode "$T/ssh.log"'
git -C "$T/net-lanes/feat-n" commit -q --allow-empty -m n2
: > "$T/ssh.log"; (cd "$T/net-lanes/feat-n" && GIT_SSH_COMMAND="ssh -o User=mine" "$LANES" claim >/dev/null 2>&1) || true
check "a user's own GIT_SSH_COMMAND is kept for the push" 'every_ssh "User=mine" && ! grep -q ServerAlive "$T/ssh.log"'
rm "$T/bin/ssh"
cd "$T/shop"

echo "index freshness"
# A gitnexus that indexes like the real one: records HEAD in .gitnexus/meta.json
# (which the real one keeps out of git through info/exclude). GX_SLEEP slows it down.
mkdir -p "$T/gx"
cat > "$T/gx/gitnexus" <<EOF
#!/bin/sh
echo "\$1 \$(basename "\$PWD")" >> "$T/gx.log"
if [ "\$1" = analyze ]; then
  sleep "\${GX_SLEEP:-0}"; mkdir -p .gitnexus
  printf '{"lastCommit": "%s"}\n' "\$(git rev-parse HEAD)" > .gitnexus/meta.json
fi
EOF
chmod +x "$T/gx/gitnexus"; : > "$T/gx.log"
OLDPATH="$PATH"; export PATH="$T/gx:$PATH"
git init -q --bare -b main "$T/idx.git"
git clone -q "$T/idx.git" "$T/idx" 2>/dev/null
cd "$T/idx"
printf '%s\n' .lanes.conf .gitnexus/ >> .git/info/exclude
printf 'LANES_COMPOSE_FILE=""\n' > .lanes.conf
echo a > a.txt && git add a.txt && git commit -q -m init && git push -q origin main
runs() { grep -c "^analyze $1\$" "$T/gx.log" || true; }
indexed() { sed -n 's/.*"lastCommit": "\([0-9a-f]*\)".*/\1/p' "$1/.gitnexus/meta.json" 2>/dev/null; }
settled() {  # the index of <dir> reaches HEAD and no refresh is left running
  local _
  for _ in $(seq 1 100); do
    [ "$(indexed "$1")" = "$(git -C "$1" rev-parse HEAD)" ] \
      && [ ! -e "$(git -C "$1" rev-parse --absolute-git-dir)/lanes-index.lock" ] && return 0
    sleep 0.1
  done
  return 1
}
"$LANES" index >/dev/null
hooks="$(git rev-parse --git-common-dir)/hooks"
check "lanes index builds the index" '[ "$(indexed .)" = "$(git rev-parse HEAD)" ]'
check "…and installs the git hooks that refresh it" 'grep -q "index --bg" "$hooks/post-commit" && [ -x "$hooks/post-rewrite" ]'
echo b >> a.txt && git commit -q -am b
check "a commit refreshes the index in the background" 'settled .'
before="$(runs idx)"
for i in 1 2 3 4; do echo "$i" >> a.txt && GX_SLEEP=1 git commit -q -am "burst $i"; done
check "a burst of commits ends on HEAD" 'settled .'
check "…in at most two runs" '[ $(( $(runs idx) - before )) -le 2 ]'

before="$(runs idx)"
LANES_RUNNING=1 git commit -q --allow-empty -m quiet; sleep 1
check "a git step lanes takes itself does not trigger the hook" '[ "$(runs idx)" = "$before" ]'
out="$("$LANES" status 2>/dev/null)" || true
check "status names the stale index" 'has "$out" "GitNexus: index at"'
git checkout -q -- a.txt; sleep 1
check "a file checkout does not trigger it either" '[ "$(runs idx)" = "$before" ]'
git switch -q -c feat/other
check "a branch switch does" 'settled .'
before="$(runs idx)"; git switch -q main; sleep 1
check "…but not to the same commit" '[ "$(runs idx)" = "$before" ]'

out="$("$LANES" index --if-stale)"
check "--if-stale does nothing on a current index" '[ "$(runs idx)" = "$before" ] && [ -z "$out" ]'
echo c >> a.txt
out="$("$LANES" index --if-stale)"
check "--if-stale refreshes after an uncommitted edit" 'has "$out" "uncommitted changes since the last index" && [ "$(runs idx)" = $((before + 1)) ]'
git checkout -q -- a.txt
LANES_RUNNING=1 git commit -q --allow-empty -m quiet2
out="$("$LANES" index --if-stale)"
check "--if-stale refreshes after a commit" 'has "$out" "HEAD at" && [ "$(indexed .)" = "$(git rev-parse HEAD)" ]'

dead="$(sh -c 'echo $$')"                                   # a process that has ended
echo "$dead" > "$(git rev-parse --absolute-git-dir)/lanes-index.lock"
LANES_RUNNING=1 git commit -q --allow-empty -m "after a crash"
check "a lock whose owner died is taken over" '"$LANES" index --if-stale >/dev/null && [ "$(indexed .)" = "$(git rev-parse HEAD)" ]'

"$LANES" new feat/bare --no-up --no-index >/dev/null 2>&1
B="$T/idx-lanes/feat-bare"
git -C "$B" commit -q --allow-empty -m x; sleep 1
check "a lane made with --no-index gets no index from the hooks" '[ "$(runs feat-bare)" = 0 ] && [ ! -e "$B/.gitnexus" ]'
"$LANES" new feat/full --no-up >/dev/null 2>&1
F="$T/idx-lanes/feat-full"; sleep 1
check "a new lane is indexed once (its worktree add fires no second run)" '[ "$(runs feat-full)" = 1 ]'
git -C "$F" commit -q --allow-empty -m y
check "the shared hooks refresh a lane too" 'settled "$F"'
cp .lanes.conf "$F/"                                        # committed, in a real repo
out="$(cd "$F" && "$HERE/hooks/index-fresh.sh" </dev/null)"
check "the plugin hook is quiet on a current index" '[ -z "$out" ]'
echo z > "$F/z.txt"
out="$(cd "$F" && echo '{}' | "$HERE/hooks/index-fresh.sh")"
check "the plugin hook refreshes a stale one before a GitNexus tool" 'has "$out" "uncommitted changes"'
check "the plugin hook is silent in a repo without .lanes.conf" '[ -z "$(cd "$T/plain" && "$HERE/hooks/index-fresh.sh" </dev/null)" ]'

out="$("$LANES" doctor)" || true
check "doctor: the index hooks are in place" 'has "$out" "ok    git hooks refresh the index"'
printf '#!/bin/sh\necho mine\n' > "$hooks/post-merge"
"$LANES" index >/dev/null
check "a hook of yours is left alone" 'grep -q "echo mine" "$hooks/post-merge" && ! grep -q lanes "$hooks/post-merge"'
out="$("$LANES" doctor)" || true
check "…and doctor says what to add to it" 'has "$out" "FIX   your own git hook(s) post-merge"'
git config core.hooksPath .husky
out="$("$LANES" doctor)" || true
check "with core.hooksPath, doctor asks to add the line there" 'has "$out" "core.hooksPath is .husky"'
git config --unset core.hooksPath
printf 'LANES_COMPOSE_FILE=""\nLANES_INDEX_HOOKS=0\n' > .lanes.conf
before="$(runs idx)"; git commit -q --allow-empty -m off; sleep 1
check "LANES_INDEX_HOOKS=0 turns the background refresh off" '[ "$(runs idx)" = "$before" ]'
export PATH="$OLDPATH"
cd "$T/shop"

echo ""
echo "$pass passed, $fail failed"
[ "$fail" = 0 ]

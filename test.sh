#!/usr/bin/env bash
# test.sh — runs in an isolated worktree before deploy. Self-contained, fast,
# no network, no cache mutation. Exit non-zero to abort the deploy.
#
# The suite is split into groups (run_group below). A group is hermetic: its own
# cache root, build store, HOME and build-slot lock dir, created by new_cache, so
# groups can run concurrently. Each group's output is buffered and replayed in
# declaration order, so a parallel run reads like a serial one. TEST_JOBS=1
# forces one group at a time when a failure needs untangling.
#
# Two tiers, as in the rest of the fleet: the deploy gate runs the fast tier;
# a nightly runner sets MOONWELL_RUN_SLOW=1 for full coverage. See docs/testing.md.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ "${MOONWELL_TEST_KIND:-}" != integration ]] || exit 0
# A managed host provides private-scratch: the suite then runs in its context
# (docs/substrate/testing.md). Elsewhere, such as CI or a user's machine, the
# suite runs directly.
_scratch_bin="${MOONWELL_LIB:-/opt/moonwell/lib}/../bin/private-scratch"
_scratch_py="${MOONWELL_HOST_SOURCE_ROOT:-${MOONWELL_LIB:-/opt/moonwell/lib}}/substrate/testkit/private_scratch.py"
_private_scratch=()
if [[ -x "$_scratch_bin" ]]; then
  _private_scratch=("$_scratch_bin")
# TODO: remove by 2026-12-26T02:00+00:00
elif [[ -f "$_scratch_py" ]]; then
  _private_scratch=(python3 -I "$_scratch_py")
fi
if (( ${#_private_scratch[@]} )); then
  if [[ -z "${MOONWELL_PRIVATE_SCRATCH:-}" ]]; then
      exec "${_private_scratch[@]}" run -- bash "$REPO_DIR/test.sh" "$@"
  fi
  "${_private_scratch[@]}" verify
fi
unset _scratch_bin _scratch_py _private_scratch
CLI="$REPO_DIR/bin/lean-cache"

# The cold-build policy reads CLAUDE_BASH_MODE *and* CLAUDECODE (see
# in_bounded_foreground in bin/lean-cache). Both are ambient inside a Claude Code
# Bash call and absent under the deploy handler, so leaving them inherited would
# make every unannotated build in this suite mean something different depending
# on who ran it. Clear them once here; the cases that care set both explicitly.
unset CLAUDE_BASH_MODE CLAUDECODE

# Fixtures that write straight into a build store (rather than through the CLI,
# which normalizes what it writes) inherit the caller's umask. A group-writable
# umask makes those files trip the seed-time group/other-writable guard, so the
# case under test never runs. Pin the umask so a run means the same thing under
# every caller's.
umask 022

RUN_SLOW="${MOONWELL_RUN_SLOW:-0}"
fail=0
note() { echo "  $*"; }
check() { # check <description> <expected> <actual>
  if [[ "$2" == "$3" ]]; then note "ok: $1"
  else note "FAIL: $1 — expected '$2', got '$3'"; fail=1; fi
}
# Guard for a case whose end-to-end round-trip through the real CLI costs more
# than the deploy gate should pay for it. `slow <what> || { ... }` skips the body
# unless MOONWELL_RUN_SLOW=1.
slow() {
  [[ "$RUN_SLOW" == 1 ]] && return 0
  note "skip (nightly): $1"; return 1
}

# ---------------------------------------------------------------- fixtures ---
gitc() { git -C "$1" -c user.email=t@t -c user.name=t "${@:2}"; }
# Same, with the lean-cache-managed hooks disabled. For fixture plumbing whose
# hook side effects are not what the case asserts: every commit/checkout in a
# `use`d repo otherwise re-enters the CLI, which dwarfs the git call itself.
gitq() { git -C "$1" -c core.hooksPath=/dev/null -c user.email=t@t -c user.name=t "${@:2}"; }
# pin <version> <dir>: pin the toolchain, and write the lake-manifest.json a
# project on that version's mathlib tag has, with the revisions the fixture
# cache holds for that version (a fixed placeholder when it holds none).
pin() {
  printf 'leanprover/lean4:%s\n' "$1" > "$2/lean-toolchain"
  local slug="${1//./-}" p rev entries=""
  for p in mathlib batteries; do
    rev="$(cat "${LEAN_CACHE_ROOT:-/nonexistent}/lakes/$slug/packages/$p/.git/HEAD" 2>/dev/null || printf '%040d' 0)"
    entries+="${entries:+,
  }{\"url\": \"https://example.invalid/$p\", \"type\": \"git\", \"subDir\": null, \"rev\": \"$rev\", \"name\": \"$p\", \"inputRev\": \"$1\", \"inherited\": $([[ $p == mathlib ]] && echo false || echo true)}"
  done
  printf '{"version": "1.1.0",\n "packagesDir": ".lake/packages",\n "packages":\n [%s],\n "name": "p"}\n' "$entries" > "$2/lake-manifest.json"
}
# mkpkg <dir> [dep...]: a cached package checkout as Lake leaves one: a git
# repo at a detached HEAD, whose own manifest lists its dependencies.
mkpkg() {
  local d="$1" dep deps=""; shift
  mkdir -p "$d"
  for dep in "$@"; do deps+="${deps:+, }{\"type\": \"git\", \"name\": \"$dep\", \"rev\": \"x\"}"; done
  printf '{"version": "1.1.0", "packagesDir": ".lake/packages", "packages": [%s]}\n' "$deps" > "$d/lake-manifest.json"
  gitq "$d" init -q; gitq "$d" add -A; gitq "$d" commit -qm "pkg $d"; gitq "$d" checkout -q --detach
  gitq "$d" remote add origin "https://example.invalid/${d##*/}"
}
live_slug() { # slug the project's overlay currently points its mathlib at
  local t; t="$(readlink "$1/.lake/packages/mathlib" 2>/dev/null || true)"
  t="${t%/packages/mathlib}"; basename "$t"
}
has_dir() { [[ -d "$1" ]] && echo yes || echo no; }
exists()  { [[ -d "$1" ]] && echo yes || echo no; }
inode()   { stat -c '%i' "$1" 2>/dev/null; }
mode()    { stat -c '%a' "$1" 2>/dev/null; }

# A group's hermetic world. LEAN_CACHE_ROOT redirects the layout, LEAN_CACHE_BIN
# makes the installed hooks call this CLI, and HOME is redirected because `use`
# wires the invoking user's real $HOME/.elan at $ELAN_HOME (see wire_elan) — a
# global, per-user, hard-to-notice mutation. The build-slot lock dir defaults to
# /tmp, shared with real host builds and with every other group, so pin it here
# too.
new_cache() {
  TMP="$(mktemp -d)"; trap 'chmod -R u+w "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT
  export LEAN_CACHE_ROOT="$TMP/cache" LEAN_CACHE_BIN="$CLI" HOME="$TMP/home" \
         LEAN_CACHE_BUILDS="$TMP/builds" \
         LEAN_CACHE_BUILD_LOCK_DIR="$TMP" LEAN_CACHE_LOCK_WAIT=0 \
         LEAN_CACHE_OWNER="$(id -un)"   # owner commands never reach sudo
  mkdir -p "$HOME"
  local slug
  for slug in v4-30-0 v4-31-0; do
    mkpkg "$TMP/cache/lakes/$slug/packages/batteries"
    mkpkg "$TMP/cache/lakes/$slug/packages/mathlib" batteries
  done
}

# No real Lean anywhere in this suite: a stub `lake` stands in for the build, so
# publish-build, seed and the build policy run without the toolchain or the
# network. It records the call and the git-relevant env; LAKE_RC decides
# pass/fail.
write_lake_stub() { # write_lake_stub <dir>  (sets nothing; caller uses $1/lake)
  mkdir -p "$1"
  cat > "$1/lake" <<'LK'
#!/usr/bin/env bash
echo "lake $*" >> "${LAKE_LOG:-/dev/null}"
echo "GIT_DIR=${GIT_DIR-<unset>} GIT_WORK_TREE=${GIT_WORK_TREE-<unset>}" >> "${LAKE_ENV_LOG:-/dev/null}"
exit "${LAKE_RC:-0}"
LK
  chmod +x "$1/lake"
}

# install checks mathlib's refs with `git ls-remote` before building. This stub
# answers that offline: every requested rev is a tag, and also a branch when
# LSREMOTE_BRANCH=1. Any other git call, including ls-remote of a fixture
# repository, goes to the real git.
write_git_stub() { # write_git_stub <dir>  (caller uses $1/git)
  mkdir -p "$1"
  cat > "$1/git" <<GS
#!/usr/bin/env bash
if [[ "\$1" == ls-remote && "\$*" == */mathlib4\ * ]]; then
  rev="\${!#}"
  printf '0000000000000000000000000000000000000001\trefs/tags/%s\n' "\$rev"
  [[ "\${LSREMOTE_BRANCH:-0}" == 1 ]] && printf '0000000000000000000000000000000000000002\trefs/heads/%s\n' "\$rev"
  exit 0
fi
exec $(command -v git) "\$@"
GS
  chmod +x "$1/git"
}

# A copy of $PATH with every `flock` executable hidden, so the have_flock
# degrade paths (the macOS case: no flock(1) at all) can be exercised on a
# host that does have it. Any PATH directory holding a flock executable is
# replaced by a stub directory symlinking everything else in it; directories
# without one pass through untouched. Requires $TMP (set by new_cache).
no_flock_path() {
  local out="" d stub f base
  local IFS=:
  for d in $PATH; do
    if [[ -x "$d/flock" ]]; then
      stub="$TMP/noflock.$(printf '%s' "$d" | tr -c 'A-Za-z0-9' '_')"
      mkdir -p "$stub"
      for f in "$d"/*; do
        base="$(basename "$f")"
        [[ "$base" == flock || "$base" == sha1sum ]] || ln -sf "$f" "$stub/$base" 2>/dev/null
      done
      out+="${out:+:}$stub"
    else
      out+="${out:+:}$d"
    fi
  done
  printf '%s' "$out"
}

# A committed Lake project: lakefile, toolchain pin, .gitignore and one module.
new_lake_project() { # new_lake_project <path> <version> <module> <decl>
  mkdir -p "$1/Proj"
  pin "$2" "$1"; printf 'name="p"\n' > "$1/lakefile.toml"
  printf '.lake/\n' > "$1/.gitignore"          # as any real Lake project has
  printf '%s\n' "$4" > "$1/Proj/$3.lean"
  gitq "$1" init -q; gitq "$1" add -A; gitq "$1" commit -qm init
}

# A hooked-project fixture: a `use`d project with hooks installed.
new_hooked_project() { # new_hooked_project <path>
  new_lake_project "$1" v4.30.0 A 'def a := 1'
  "$CLI" use "$1" >/dev/null 2>&1
}

# True if the warm-build store holds a build published for commit $1.
haspub() { grep -Rls "^commit=$1$" "$LEAN_CACHE_BUILDS" 2>/dev/null | grep -q . && echo yes || echo no; }

# Fabricate a store entry with a controlled publish time, for the keep/drop
# policy checks.
mkbuild() { # mkbuild <repodir> <commit> <slug> <age_days>
  local d="$1/$2/$3"; mkdir -p "$d/lib"
  printf 'OLE' > "$d/lib/x.olean"
  printf 'commit=%s\nslug=%s\npublished_at=%s\n' "$2" "$3" "$(( $(date +%s) - $4 * 86400 ))" \
    > "$d/.seed-manifest"
}

# The build-policy fixtures: a cold project (committed, no .lake/build, no
# stored warm build) and a warm one carrying a prior build.
new_policy_projects() {
  CP="$TMP/cold"; new_lake_project "$CP" v4.30.0 C 'def c := 1'
  WP="$TMP/warm"; new_lake_project "$WP" v4.30.0 W 'def w := 1'
  mkdir -p "$WP/.lake/build/lib/lean/Proj"
  printf 'OLE' > "$WP/.lake/build/lib/lean/Proj/W.olean"
}

# Value of <key> from the LAST line of event <ev> in log <file> (empty if none).
ev_field() { awk -F'\t' -v ev="$2" -v key="$3" \
  '$3==ev{for(i=4;i<=NF;i++){p=index($i,"=");if(substr($i,1,p-1)==key)val=substr($i,p+1)}} END{print val}' "$1"; }

# ------------------------------------------------------------------ groups ---
group_static() {
echo "== bash syntax =="
for f in "$CLI" "$REPO_DIR/bin/lake-shim" "$REPO_DIR/deploy.sh" "$REPO_DIR/test.sh" \
         "$REPO_DIR/lib/config.sh" "$REPO_DIR"/admin/*.sh \
         "$REPO_DIR/lean-cache.conf.example"; do
  [[ -e "$f" ]] || continue
  bash -n "$f" && note "ok: $f"
done

if slow "shellcheck"; then
  if command -v shellcheck >/dev/null 2>&1; then
    echo "== shellcheck =="
    shellcheck -S warning "$CLI" "$REPO_DIR/bin/lake-shim" "$REPO_DIR/deploy.sh" "$REPO_DIR/test.sh" \
      "$REPO_DIR/lib/config.sh" "$REPO_DIR"/admin/*.sh && note "ok: shellcheck clean"
  else
    echo "== shellcheck (skipped, not installed) =="
  fi
fi

echo "== version resolution =="
slug_of() { "$CLI" resolve "$1" | awk '/^slug:/ {print $2}'; }
tc_of()   { "$CLI" resolve "$1" | awk '/^toolchain:/ {print $2}'; }
check "4.30 -> v4-30-0"            "v4-30-0"      "$(slug_of 4.30)"
check "4.30.0 -> v4-30-0"          "v4-30-0"      "$(slug_of 4.30.0)"
check "v4.28.0 -> v4-28-0"         "v4-28-0"      "$(slug_of v4.28.0)"
check "prefix form -> v4-30-0"     "v4-30-0"      "$(slug_of leanprover/lean4:v4.30.0)"
check "rc -> v4-30-0-rc2"          "v4-30-0-rc2"  "$(slug_of 4.30.0-rc2)"
check "toolchain string"  "leanprover/lean4:v4.30.0" "$(tc_of 4.30)"

echo "== version validation rejects junk =="
for bad in "" "4" "foo" "4.x" "../etc" "4.30.0; rm -rf /"; do
  if "$CLI" resolve "$bad" >/dev/null 2>&1; then
    note "FAIL: accepted bad version '$bad'"; fail=1
  else
    note "ok: rejected '$bad'"
  fi
done

echo "== config resolution =="
cfg_field() { # cfg_field <env...> <field>
  local field="${@: -1}"
  local env_args=("${@:1:$#-1}")
  env ${env_args[@]:+"${env_args[@]}"} LEAN_CACHE_CONF=/nonexistent "$CLI" config \
    | awk -v f="$field:" '$1==f{print $2}'
}
check "default owner = current user" \
  "$(id -un)" \
  "$(cfg_field owner)"
check "LEAN_CACHE_OWNER override" \
  "somebody" \
  "$(cfg_field LEAN_CACHE_OWNER=somebody owner)"
check "LEAN_CACHE_ROOT override" \
  "/tmp/x" \
  "$(cfg_field LEAN_CACHE_ROOT=/tmp/x root)"
# The per-user config file (XDG) is read when LEAN_CACHE_CONF is unset.
_xdg="$(mktemp -d)"; mkdir -p "$_xdg/lean-cache"
echo 'ROOT=/tmp/from-xdg-conf' > "$_xdg/lean-cache/lean-cache.conf"
check "XDG config file is read" \
  "/tmp/from-xdg-conf" \
  "$(env -u LEAN_CACHE_CONF -u LEAN_CACHE_ROOT XDG_CONFIG_HOME="$_xdg" "$CLI" config | awk '$1=="root:"{print $2}')"
rm -rf "$_xdg"
check "configured root keeps toolchains under it" "/tmp/x/elan" \
  "$(cfg_field LEAN_CACHE_ROOT=/tmp/x elan)"
check "personal cache uses the caller's ELAN_HOME" "/tmp/my-elan" \
  "$(env -u LEAN_CACHE_ROOT -u ROOT ELAN_HOME=/tmp/my-elan LEAN_CACHE_CONF=/nonexistent "$CLI" config | awk '$1=="elan:"{print $2}')"
check "LEAN_CACHE_ELAN_DIR overrides both" "/tmp/e" \
  "$(cfg_field LEAN_CACHE_ROOT=/tmp/x LEAN_CACHE_ELAN_DIR=/tmp/e elan)"

echo "== config block parity (bin/lean-cache vs lib/config.sh) =="
# The config-resolution block at the top of bin/lean-cache is inlined from
# lib/config.sh (the CLI stays a single self-contained file); nothing at runtime
# keeps them in sync. Fail the moment they drift on the parts they genuinely
# share: the config-file discovery block and the OWNER/GROUP/ROOT resolution
# lines. They are NOT byte-identical by design — the CLI adds CONFIG_FILE
# bookkeeping and a different BIN default — so compare only the shared regions.
config_discovery() { # the _conf discovery block, from `_conf=""` to the source line
  awk '/^_conf=""/{f=1} f{print} index($0, ". \"$_conf\""){if(f)exit}' "$1"
}
config_resolution() { grep -E '^(OWNER|GROUP|ROOT)=' "$1"; }
check "config discovery block matches" \
  "$(config_discovery "$CLI")" "$(config_discovery "$REPO_DIR/lib/config.sh")"
check "OWNER/GROUP/ROOT resolution matches" \
  "$(config_resolution "$CLI")" "$(config_resolution "$REPO_DIR/lib/config.sh")"
}

group_overlay_reset() {
new_cache
echo "== overlay staleness: reset --hard (hermetic) =="

A="$TMP/reset"; mkdir -p "$A"; gitq "$A" init -q
pin v4.30.0 "$A"; gitc "$A" add -A; gitc "$A" commit -qm a30
pin v4.31.0 "$A"; gitc "$A" add -A; gitc "$A" commit -qm b31
b31="$(gitc "$A" rev-parse HEAD)"
gitc "$A" checkout -q HEAD~1
# This is the first `use` in a fresh CLI process, so repo_identity's memo
# (_REPO_IDENTITY_CACHE_KEYS) is still empty on its first call — the case that
# broke bash 3.2 under set -u before its array expansions were guarded.
rc=0; "$CLI" use "$A" >/dev/null 2>&1 || rc=$?
check "use succeeds with repo_identity's memo empty" "0" "$rc"
check "use overlays current toolchain"        "v4-30-0" "$(live_slug "$A")"
gitc "$A" reset --hard -q "$b31"
check "reset --hard repoints overlay"         "v4-31-0" "$(live_slug "$A")"
}

group_overlay_pick() {
new_cache
echo "== overlay staleness: cherry-pick, and refresh as a no-op (hermetic) =="

# Scenario: `git cherry-pick` of a commit that bumps the toolchain.
B="$TMP/pick"; mkdir -p "$B"; gitq "$B" init -q
pin v4.30.0 "$B"; gitc "$B" add -A; gitc "$B" commit -qm base
base="$(gitc "$B" rev-parse HEAD)"
gitc "$B" checkout -q -b other
pin v4.31.0 "$B"; gitc "$B" commit -qam bump
pick="$(gitc "$B" rev-parse HEAD)"
gitc "$B" checkout -q "$base"
"$CLI" use "$B" >/dev/null 2>&1
check "use overlays base toolchain"           "v4-30-0" "$(live_slug "$B")"
gitc "$B" cherry-pick "$pick" >/dev/null 2>&1
check "cherry-pick repoints overlay"          "v4-31-0" "$(live_slug "$B")"

# Scenario: refresh is a safe no-op off a Lean project and when already fresh.
rc=0; "$CLI" refresh "$TMP" >/dev/null 2>&1 || rc=$?
check "refresh on non-Lean dir exits 0"       "0" "$rc"
rc=0; "$CLI" refresh "$B" >/dev/null 2>&1 || rc=$?
check "refresh when fresh exits 0"            "0" "$rc"
check "refresh when fresh changes nothing"    "v4-31-0" "$(live_slug "$B")"
}

group_overlay_file() {
new_cache
echo "== overlay staleness: branch vs file checkout (hermetic) =="

# Scenario: post-checkout fires on a branch checkout (git flag $3=1) but not on a
# file checkout ($3=0, HEAD unchanged) — restoring a file must not trigger a
# refresh that could touch .lake/build.
D="$TMP/filecheckout"; mkdir -p "$D"; gitq "$D" init -q
pin v4.30.0 "$D"; printf 'x\n' > "$D/f.txt"; gitc "$D" add -A; gitc "$D" commit -qm a30
base_branch="$(gitc "$D" rev-parse --abbrev-ref HEAD)"
gitc "$D" checkout -q -b bump
pin v4.31.0 "$D"; gitc "$D" commit -qam b31
gitc "$D" checkout -q "$base_branch"
"$CLI" use "$D" >/dev/null 2>&1
check "use overlays the base toolchain"        "v4-30-0" "$(live_slug "$D")"
gitc "$D" checkout -q bump                       # branch checkout (flag=1): refreshes
check "branch checkout repoints overlay"       "v4-31-0" "$(live_slug "$D")"
# Sabotage the overlay to a stale slug by hand; a file checkout must leave it be.
ln -sfn "$TMP/cache/lakes/v4-30-0/packages/mathlib" "$D/.lake/packages/mathlib"
printf 'y\n' > "$D/f.txt"
gitc "$D" checkout -q -- f.txt                   # file checkout (flag=0): no refresh
check "file checkout does not refresh overlay" "v4-30-0" "$(live_slug "$D")"
}

group_overlay_hooks() {
new_cache
echo "== hook installation (hermetic) =="

# Scenario: hooks are installed, sentinel-marked, and idempotent.
C="$TMP/hooks"; mkdir -p "$C"; gitq "$C" init -q
pin v4.30.0 "$C"; gitc "$C" add -A; gitc "$C" commit -qm a
"$CLI" use "$C" >/dev/null 2>&1
H="$C/.git/hooks"
has_sentinel() { grep -qF lean-cache-managed-hook "$1" && echo yes || echo no; }
check "post-checkout hook marked"             "yes" "$(has_sentinel "$H/post-checkout")"
check "reference-transaction hook marked"     "yes" "$(has_sentinel "$H/reference-transaction")"
before="$(md5sum "$H/post-checkout" "$H/reference-transaction")"
"$CLI" use "$C" >/dev/null 2>&1
check "re-running use leaves hooks identical"  "$before" "$(md5sum "$H/post-checkout" "$H/reference-transaction")"

# Scenario: a pre-sentinel legacy hook is upgraded; a foreign hook is preserved.
cat > "$H/post-checkout" <<'LEGACY'
#!/usr/bin/env bash
# Re-establish the .lake/packages overlay onto the shared Lean cache after
# checkout. Installed by `lean-cache use`.
root="$(git rev-parse --show-toplevel)"
LEGACY
printf '#!/bin/sh\necho FOREIGN\n' > "$H/reference-transaction"
foreign="$(cat "$H/reference-transaction")"
"$CLI" use "$C" >/dev/null 2>&1
check "legacy hook upgraded in place"         "yes" "$(has_sentinel "$H/post-checkout")"
check "foreign hook left untouched"           "$foreign" "$(cat "$H/reference-transaction")"

# Scenario: `use` clears a lean-cache-managed pre-push hook out of the slot — no
# hook of ours may stand between a commit and its push.
printf '#!/usr/bin/env bash\n# lean-cache-managed-hook\necho stale\n' > "$H/pre-push"
"$CLI" use "$C" >/dev/null 2>&1
check "use removes its own pre-push hook"     "no" "$([[ -e "$H/pre-push" ]] && echo yes || echo no)"

# Scenario: a foreign pre-push hook (no sentinel) is left untouched.
printf '#!/bin/sh\necho FOREIGN-PREPUSH\n' > "$H/pre-push"
foreign_pp="$(cat "$H/pre-push")"
"$CLI" use "$C" >/dev/null 2>&1
check "use leaves a foreign pre-push hook untouched" "$foreign_pp" "$(cat "$H/pre-push" 2>/dev/null)"
rm -f "$H/pre-push"

# Scenario: `refresh` clears the slot too, on the cheap path where the overlay is
# already current — a worktree is cleared by ordinary checkout traffic, without
# waiting for an explicit `use`.
printf '#!/usr/bin/env bash\n# lean-cache-managed-hook\necho stale\n' > "$H/pre-push"
"$CLI" refresh "$C" >/dev/null 2>&1
check "refresh removes a managed pre-push hook" "no" \
  "$([[ -e "$H/pre-push" ]] && echo yes || echo no)"
printf '#!/bin/sh\necho FOREIGN-PREPUSH\n' > "$H/pre-push"
"$CLI" refresh "$C" >/dev/null 2>&1
check "refresh leaves a foreign pre-push hook untouched" "$foreign_pp" \
  "$(cat "$H/pre-push" 2>/dev/null)"
rm -f "$H/pre-push"

# Scenario: a repo whose three hook slots are ALL foreign. install_hooks writes
# nothing, and both use and refresh must still succeed and overlay the project —
# refresh reaches cmd_use on a path where errexit is live, so an install_hooks
# that reports "wrote no hooks" as a failure aborts the refresh.
AF="$TMP/allforeign"; new_lake_project "$AF" v4.30.0 A 'def a := 1'
for h in post-checkout reference-transaction post-commit; do
  printf '#!/bin/sh\nexit 0\n' > "$AF/.git/hooks/$h"
done
rc=0; "$CLI" use "$AF" >/dev/null 2>&1 || rc=$?
check "use exits 0 with every hook slot foreign"     "0" "$rc"
check "use still overlays with every hook slot foreign" "v4-30-0" "$(live_slug "$AF")"
pin v4.31.0 "$AF"
rc=0; "$CLI" refresh "$AF" >/dev/null 2>&1 || rc=$?
check "refresh exits 0 with every hook slot foreign"  "0" "$rc"
check "refresh still repoints with every hook slot foreign" "v4-31-0" "$(live_slug "$AF")"
}

group_overlay_uninst() {
new_cache
echo "== use/refresh of an uninstalled version (hermetic) =="

# Scenario: a project pinning an UN-installed version. `use` auto-installs by
# default, but with auto-install off it must hard-fail; `refresh` (the hook
# path) must stay a silent no-op rather than kick off an install on checkout.
U="$TMP/uninstalled"; mkdir -p "$U"; gitq "$U" init -q
pin v4.99.0 "$U"; gitc "$U" add -A; gitc "$U" commit -qm u
rc=0; LEAN_CACHE_AUTO_INSTALL=0 "$CLI" use "$U" >/dev/null 2>&1 || rc=$?
check "use of uninstalled ver hard-fails (opt-out)" "1" "$rc"
check "failed use created no overlay"         "" "$(live_slug "$U")"
rc=0; "$CLI" refresh "$U" >/dev/null 2>&1 || rc=$?
check "refresh of uninstalled ver exits 0"    "0" "$rc"
check "refresh of uninstalled ver no overlay" "" "$(live_slug "$U")"

# A bounded foreground call must NOT launch the multi-minute auto-install (the
# harness would kill it mid-build). It bails with the distinct code and names
# the install command to run instead — but still installs nothing.
rc=0; out="$(CLAUDE_BASH_MODE=foreground "$CLI" use "$U" 2>&1)" && rc=0 || rc=$?
check "foreground use of uninstalled ver bails, code 75" "75" "$rc"
check "foreground use bail names the install command"    "yes" \
  "$(grep -q "install v4.99.0" <<<"$out" && echo yes || echo no)"
check "foreground use bail installed nothing"            "" "$(live_slug "$U")"
# (force-wait and slot-held override the bail — exercised with stubs in the
# install section, where the auto-install can run offline.)
}

group_multiproj() {
new_cache

echo "== multi-project discovery (hermetic) =="
# A directory given to use/refresh/seed-build/clean/publish-build that is NOT
# itself a Lake project is swept for Lake projects beneath it via
# find_lake_projects/run_on_subprojects. A directory that IS a Lake project is
# unaffected — covered by the existing tests above; this section only
# exercises the sweep.

MR="$TMP/monorepo"; mkdir -p "$MR/proj-a" "$MR/sub/proj-b"; gitq "$MR" init -q
: > "$MR/proj-a/lakefile.toml"; pin v4.30.0 "$MR/proj-a"
: > "$MR/sub/proj-b/lakefile.toml"; pin v4.31.0 "$MR/sub/proj-b"
gitc "$MR" add -A; gitc "$MR" commit -qm root

"$CLI" use "$MR" >/dev/null 2>&1
check "use on monorepo root overlays proj-a"      "v4-30-0" "$(live_slug "$MR/proj-a")"
check "use on monorepo root overlays proj-b"      "v4-31-0" "$(live_slug "$MR/sub/proj-b")"

# Bumping one subproject's toolchain and refreshing the root repoints only
# that one; the other, already fresh, is left alone.
pin v4.31.0 "$MR/proj-a"
"$CLI" refresh "$MR" >/dev/null 2>&1
check "refresh repoints the bumped subproject"    "v4-31-0" "$(live_slug "$MR/proj-a")"
check "refresh leaves the other subproject alone" "v4-31-0" "$(live_slug "$MR/sub/proj-b")"

# A dependency checkout under .lake that happens to carry its own
# lakefile.toml+lean-toolchain must not be discovered as a project — proves
# the .lake prune in find_lake_projects.
mkdir -p "$MR/proj-a/.lake/packages/fakedep"
: > "$MR/proj-a/.lake/packages/fakedep/lakefile.toml"
pin v4.30.0 "$MR/proj-a/.lake/packages/fakedep"
rc=0; "$CLI" use "$MR" >/dev/null 2>&1 || rc=$?
check "use still succeeds with a .lake dependency present" "0" "$rc"
check ".lake dependency is not discovered as a project" "no" \
  "$([[ -e "$MR/proj-a/.lake/packages/fakedep/.lake/packages/mathlib" ]] && echo yes || echo no)"

# A root with no Lake projects beneath it at all falls back to today's
# not-a-project behavior: use dies, refresh is a silent no-op.
EMPTY="$TMP/emptyroot"; mkdir -p "$EMPTY"; gitq "$EMPTY" init -q
: > "$EMPTY/README.md"; gitc "$EMPTY" add -A; gitc "$EMPTY" commit -qm empty
rc=0; "$CLI" use "$EMPTY" >/dev/null 2>&1 || rc=$?
check "use on a root with no Lake projects dies"         "1" "$rc"
rc=0; "$CLI" refresh "$EMPTY" >/dev/null 2>&1 || rc=$?
check "refresh on a root with no Lake projects exits 0"  "0" "$rc"

# An explicit version bypasses the sweep entirely: it overlays the given path
# directly, even though that path itself has no lean-toolchain.
mkdir -p "$TMP/mrpin"; pin v4.30.0 "$TMP/mrpin"; cp "$TMP/mrpin/lake-manifest.json" "$MR/"
"$CLI" use v4.30.0 "$MR" >/dev/null 2>&1
check "explicit version overlays the root directly" "v4-30-0" "$(live_slug "$MR")"

# clean sweeps too: removing .lake/build from every discovered subproject.
mkdir -p "$MR/proj-a/.lake/build" "$MR/sub/proj-b/.lake/build"
: > "$MR/proj-a/.lake/build/marker"; : > "$MR/sub/proj-b/.lake/build/marker"
"$CLI" clean "$MR" >/dev/null 2>&1
check "clean removes proj-a's build" "no" "$([[ -e "$MR/proj-a/.lake/build" ]] && echo yes || echo no)"
check "clean removes proj-b's build" "no" "$([[ -e "$MR/sub/proj-b/.lake/build" ]] && echo yes || echo no)"
}

group_hookmono() {
new_cache
echo "== multi-project discovery through the hook path (hermetic) =="

# Hook-path regression: the post-checkout hook must NOT bail out just because
# the repo root carries no lean-toolchain of its own — it has to fall through
# into refresh's own discovery. Installed by running `use` on one subproject
# of a fresh monorepo (root has no lean-toolchain); hooks land at the repo's
# shared .git/hooks, not a per-subproject one.
HR="$TMP/hookmono"; mkdir -p "$HR/proj-x"; gitq "$HR" init -q
: > "$HR/proj-x/lakefile.toml"; pin v4.30.0 "$HR/proj-x"
gitc "$HR" add -A; gitc "$HR" commit -qm root
"$CLI" use "$HR/proj-x" >/dev/null 2>&1
gitdir="$(git -C "$HR" rev-parse --git-common-dir)"
[[ "$gitdir" = /* ]] || gitdir="$HR/$gitdir"
check "hooks installed at the repo's shared .git/hooks" "yes" \
  "$([[ -f "$gitdir/hooks/post-checkout" ]] && echo yes || echo no)"

pin v4.31.0 "$HR/proj-x"
( cd "$HR" && "$gitdir/hooks/post-checkout" unused unused 1 >/dev/null 2>&1 )
check "post-checkout hook re-overlays via subproject discovery" "v4-31-0" "$(live_slug "$HR/proj-x")"
}

group_pinnedroot() {
new_cache
echo "== multi-project discovery below a toolchain-pinned root (hermetic) =="

# Regression: a root that DOES carry its own lean-toolchain pin (so a
# toolchain-only "is this a project" check would wrongly treat it as one) but
# has no lakefile of its own must still be swept for the Lake projects beneath
# it, not treated as a single overlay target itself. This is the actual
# courses--fp--2026--admin shape (a root lean-toolchain, no root lakefile,
# real Lake projects below it) — the case the discovery gate must key off
# is_lake_project (lakefile + lean-toolchain), not lean-toolchain alone.
PR="$TMP/pinnedroot"; mkdir -p "$PR/examples" "$PR/homework/hw00"; gitq "$PR" init -q
pin v4.30.0 "$PR"                                     # root pin, no lakefile at root
: > "$PR/examples/lakefile.toml"; pin v4.30.0 "$PR/examples"
: > "$PR/homework/hw00/lakefile.toml"; pin v4.31.0 "$PR/homework/hw00"
gitc "$PR" add -A; gitc "$PR" commit -qm root

"$CLI" use "$PR" >/dev/null 2>&1
check "toolchain-pinned lakefile-less root overlays examples/"      "v4-30-0" "$(live_slug "$PR/examples")"
check "toolchain-pinned lakefile-less root overlays homework/hw00/" "v4-31-0" "$(live_slug "$PR/homework/hw00")"
check "the root itself gets no overlay of its own" "no" \
  "$([[ -e "$PR/.lake/packages" ]] && echo yes || echo no)"

# Same shape through the hook path: the post-checkout hook must discover and
# overlay homework/hw00/ even though root's own lean-toolchain pin is present
# and unchanged.
gitdir2="$(git -C "$PR" rev-parse --git-common-dir)"
[[ "$gitdir2" = /* ]] || gitdir2="$PR/$gitdir2"
pin v4.30.0 "$PR/homework/hw00"
( cd "$PR" && "$gitdir2/hooks/post-checkout" unused unused 1 >/dev/null 2>&1 )
check "hook repoints a subproject beneath a toolchain-pinned root" "v4-30-0" "$(live_slug "$PR/homework/hw00")"
}

group_elanwire() {
new_cache

echo "== elan wiring (hermetic) =="
# `use` points ~/.elan at the shared ELAN_HOME ($LEAN_CACHE_ROOT/elan) so bare
# lean/lake and the editor resolve the shared toolchain, unless a real personal
# elan is present (then it warns and leaves it). HOME is redirected per case, so
# this never touches the developer's real ~/.elan.
mkdir -p "$TMP/cache/elan/bin"; : > "$TMP/cache/elan/bin/lean"
EP="$TMP/elanwire"; mkdir -p "$EP"; gitq "$EP" init -q
pin v4.30.0 "$EP"; gitc "$EP" add -A; gitc "$EP" commit -qm e
elink()    { readlink "$1/.elan" 2>/dev/null || true; }
realdir()  { [[ -d "$1" && ! -L "$1" ]] && echo yes || echo no; }

# (a) absent ~/.elan -> symlinked to the shared elan.
EA="$TMP/eh-fresh"; mkdir -p "$EA"
HOME="$EA" "$CLI" use "$EP" >/dev/null 2>&1
check "use wires an absent ~/.elan"           "$TMP/cache/elan" "$(elink "$EA")"
# (b) a correct link is idempotent.
HOME="$EA" "$CLI" use "$EP" >/dev/null 2>&1
check "use leaves a correct ~/.elan link"     "$TMP/cache/elan" "$(elink "$EA")"
# (c) a wrong/broken link is repointed.
EW="$TMP/eh-wrong"; mkdir -p "$EW"; ln -sfn /nonexistent "$EW/.elan"
HOME="$EW" "$CLI" use "$EP" >/dev/null 2>&1
check "use repoints a wrong ~/.elan link"     "$TMP/cache/elan" "$(elink "$EW")"
# (d) a real personal elan is preserved, never clobbered.
ER="$TMP/eh-real"; mkdir -p "$ER/.elan/bin"; : > "$ER/.elan/bin/lean"
HOME="$ER" "$CLI" use "$EP" >/dev/null 2>&1
check "use preserves a real ~/.elan"          "yes" "$(realdir "$ER/.elan")"
EO="$TMP/eh-own"; mkdir -p "$EO" "$TMP/data/elan/bin"; ln -s "$TMP/data/elan" "$EO/.elan"
HOME="$EO" "$CLI" use "$EP" >/dev/null 2>&1
check "use leaves a link to a non-cache elan (wire_elan's lakes/ sibling test)" "$TMP/data/elan" "$(elink "$EO")"
EM="$TMP/eh-moved"; mkdir -p "$EM" "$TMP/oldroot/lakes" "$TMP/oldroot/elan"
ln -s "$TMP/oldroot/elan" "$EM/.elan"
HOME="$EM" "$CLI" use "$EP" >/dev/null 2>&1
check "use repoints a link into another lean-cache root" "$TMP/cache/elan" "$(elink "$EM")"
EN="$TMP/eh-none"; mkdir -p "$EN"
HOME="$EN" LEAN_CACHE_ELAN_DIR="$TMP/data/elan" "$CLI" use "$EP" >/dev/null 2>&1
check "use leaves ~/.elan alone for a caller-owned elan (wire_elan's CACHE_OWNS_ELAN guard)" "no" \
  "$([[ -e "$EN/.elan" || -L "$EN/.elan" ]] && echo yes || echo no)"
}

group_elancmds() {
new_cache

echo "== fix-filemode (hermetic) =="
# The cache normalizes permissions, which flips the exec bit on tracked files;
# fix-filemode must set core.fileMode=false on each package repo so `git status`
# stops reporting that as a change.
FM="$TMP/cache/lakes/v4-30-0/packages"
for p in mathlib batteries; do
  gitc "$FM/$p" init -q
  printf 'x\n' > "$FM/$p/f.txt"; gitc "$FM/$p" add -A; gitc "$FM/$p" commit -qm seed
  chmod +x "$FM/$p/f.txt"   # mimic the cache's normalized exec bit
done
check "exec bit shows as dirty before fix" " M f.txt" "$(gitc "$FM/mathlib" status --short)"
"$CLI" fix-filemode >/dev/null 2>&1
check "fix-filemode silences mathlib mode diff"   "" "$(gitc "$FM/mathlib" status --short)"
check "fix-filemode silences batteries mode diff" "" "$(gitc "$FM/batteries" status --short)"
check "core.fileMode set to false" "false" "$(gitc "$FM/mathlib" config --get core.fileMode)"

echo "== uninstall (hermetic) =="
# No real elan here: a stub `elan` backed by a flat "installed toolchains" file
# stands in for `elan toolchain list`/`uninstall`, mirroring how the `lake`
# stub below stands in for builds. ELAN_STATE_FILE points the stub at that file.
ELANSTUB="$TMP/elanstub"; mkdir -p "$ELANSTUB"
cat > "$ELANSTUB/elan" <<'EL'
#!/usr/bin/env bash
state="${ELAN_STATE_FILE:?ELAN_STATE_FILE not set}"
case "$1 $2" in
  "toolchain list")
    [[ -f "$state" ]] && cat "$state"
    exit 0 ;;
  "toolchain uninstall")
    tc="$3"
    grep -qxF "$tc" "$state" 2>/dev/null || { echo "elan-stub: no such toolchain: $tc" >&2; exit 1; }
    grep -vxF "$tc" "$state" > "$state.new"    # grep exits 1 when this empties the file; that's fine
    mv "$state.new" "$state"
    exit 0 ;;
  "default "*)                                 # elan default <toolchain>
    tc="$2"
    # Real elan would DOWNLOAD an uninstalled toolchain here; the stub refuses,
    # matching the cache invariant cmd_set_default guards before ever calling us.
    grep -qxF "$tc" "$state" 2>/dev/null || { echo "elan-stub: toolchain not installed: $tc" >&2; exit 1; }
    exit 0 ;;
  *) echo "elan-stub: unsupported: $*" >&2; exit 1 ;;
esac
EL
chmod +x "$ELANSTUB/elan"
ELAN_STATE="$TMP/elan-toolchains.txt"
has_dir() { [[ -d "$1" ]] && echo yes || echo no; }

# (a) A full-state uninstall removes both the lake cache and the toolchain, and
# warns that project pins will stop building.
UTC="leanprover/lean4:v4.77.0"; USLUG="v4-77-0"
mkdir -p "$TMP/cache/lakes/$USLUG/packages/mathlib"
printf '%s\n' "$UTC" > "$ELAN_STATE"
out="$(PATH="$ELANSTUB:$PATH" ELAN_STATE_FILE="$ELAN_STATE" "$CLI" uninstall 4.77.0 2>&1)"
check "uninstall removes the lake cache"      "no"  "$(has_dir "$TMP/cache/lakes/$USLUG")"
check "uninstall removes the toolchain"       "no"  "$(grep -qxF "$UTC" "$ELAN_STATE" && echo yes || echo no)"
check "uninstall warns pinning projects break" "yes" \
  "$(grep -qi 'no longer build' <<<"$out" && echo yes || echo no)"

mkdir -p "$TMP/cache/lakes/$USLUG/packages/mathlib"
printf '%s\n' "$UTC" > "$ELAN_STATE"
PATH="$ELANSTUB:$PATH" ELAN_STATE_FILE="$ELAN_STATE" LEAN_CACHE_ELAN_DIR="$TMP/own-elan" \
  "$CLI" uninstall 4.77.0 >/dev/null 2>&1
check "uninstall with a caller-owned elan removes the lake cache" "no" "$(has_dir "$TMP/cache/lakes/$USLUG")"
check "uninstall with a caller-owned elan keeps the toolchain"    "yes" \
  "$(grep -qxF "$UTC" "$ELAN_STATE" && echo yes || echo no)"
printf '%s\n' "$UTC" > "$ELAN_STATE"; mkdir -p "$TMP/cache/lakes/$USLUG/packages/mathlib"
PATH="$ELANSTUB:$PATH" ELAN_STATE_FILE="$ELAN_STATE" "$CLI" uninstall 4.77.0 >/dev/null 2>&1

# (b) Idempotent re-run on a half-removed version (lake cache already gone,
# toolchain still lingering — the current real state of 4.28.0) finishes the job.
printf '%s\n' "$UTC" > "$ELAN_STATE"     # lake cache stays absent from (a)
PATH="$ELANSTUB:$PATH" ELAN_STATE_FILE="$ELAN_STATE" "$CLI" uninstall 4.77.0 >/dev/null 2>&1
check "half-state re-run removes the lingering toolchain" "no" \
  "$(grep -qxF "$UTC" "$ELAN_STATE" && echo yes || echo no)"

# (c) A further re-run, with nothing left to remove, is a clean no-op.
out="$(PATH="$ELANSTUB:$PATH" ELAN_STATE_FILE="$ELAN_STATE" "$CLI" uninstall 4.77.0 2>&1)"
check "no-op re-run reports nothing to do" "yes" \
  "$(grep -qi 'nothing to do' <<<"$out" && echo yes || echo no)"

# (d) uninstall skips elan's default toolchain (removing it would break elan),
# with a clear note, but still removes the lake cache.
DTC="leanprover/lean4:v4.78.0"; DSLUG="v4-78-0"
mkdir -p "$TMP/cache/lakes/$DSLUG/packages/mathlib"
printf '%s (default)\n' "$DTC" > "$ELAN_STATE"
out="$(PATH="$ELANSTUB:$PATH" ELAN_STATE_FILE="$ELAN_STATE" "$CLI" uninstall 4.78.0 2>&1)"
check "uninstall skips the elan default toolchain" "yes" \
  "$(grep -qxF "$DTC (default)" "$ELAN_STATE" && echo yes || echo no)"
check "uninstall still removes the lake cache for the default" "no" "$(has_dir "$TMP/cache/lakes/$DSLUG")"
check "uninstall notes the default-toolchain skip" "yes" \
  "$(grep -qi 'default' <<<"$out" && echo yes || echo no)"

echo "== set-default-toolchain (hermetic) =="
# Sets the shared elan default, but only for an already-installed toolchain —
# defaulting to an uncached one would download it into the shared tree behind
# `install`'s back. Reuses the elan stub (its `default` arm refuses uninstalled).
STC="leanprover/lean4:v4.79.0"
# (a) installed -> succeeds and confirms the new default.
printf '%s\n' "$STC" > "$ELAN_STATE"
rc=0; out="$(PATH="$ELANSTUB:$PATH" ELAN_STATE_FILE="$ELAN_STATE" "$CLI" set-default-toolchain 4.79.0 2>&1)" || rc=$?
check "set-default of installed ver exits 0"   "0" "$rc"
check "set-default confirms the new default"   "yes" \
  "$(grep -qi 'default toolchain set to' <<<"$out" && echo yes || echo no)"
# (b) not installed -> hard-fails, tells the user to install first, calls no elan.
printf '%s\n' "$STC" > "$ELAN_STATE"    # 4.80.0 absent from state
rc=0; out="$(PATH="$ELANSTUB:$PATH" ELAN_STATE_FILE="$ELAN_STATE" "$CLI" set-default-toolchain 4.80.0 2>&1)" || rc=$?
check "set-default of uninstalled ver fails"   "1" "$rc"
check "set-default names the install remedy"   "yes" \
  "$(grep -qi 'not installed' <<<"$out" && echo yes || echo no)"
}

group_install() {
new_cache

echo "== install: build slot (hermetic) =="
# cmd_install's replay build (lake build Mathlib …) is a cold build and must take
# a host build slot like any policied cold build, so a cache install can't thrash
# alongside them. Stub elan + lake so install runs fully offline; OWNER is the
# current user (exported above) so require_owner passes without sudo.
ISTUB="$TMP/istub"; mkdir -p "$ISTUB"
cat > "$ISTUB/elan" <<'EL'
#!/usr/bin/env bash
# Minimal elan: `toolchain list` is empty (so install takes the install path);
# every call is a no-op success.
exit 0
EL
chmod +x "$ISTUB/elan"
cat > "$ISTUB/lake" <<'LK'
#!/usr/bin/env bash
echo "lake $*" >> "${LAKE_LOG:-/dev/null}"
if [[ "$1 $2" == "update mathlib" ]]; then
  # Fabricate the flat packages tree with a mathlib olean, as real lake would,
  # so install's integrity check passes. OLEAN_CONTENT lets a --force rebuild be
  # told apart from the original tree.
  mkdir -p .lake/packages/mathlib/.lake/build/lib
  printf '%s' "${OLEAN_CONTENT:-OLE}" > .lake/packages/mathlib/.lake/build/lib/M.olean
fi
exit "${LAKE_RC:-0}"
LK
chmod +x "$ISTUB/lake"
write_git_stub "$ISTUB"

# (a) Contend the only slot with zero wait: install must still complete AND
# announce it degraded to unserialized — proving it tried to take a slot.
# Every contended-slot case here holds the lock on a dedicated fd of this shell.
# A backgrounded `flock … sleep N` would tie the hold to a timeout the probe can
# outlive under load, and releasing it means chasing flock(1)'s forked child. The
# CLI probes from its own process, so it sees the lock as held either way.
exec 200>"$TMP/lean-cache-build-slot.0.lock"
flock -x 200
: > "$TMP/i.log"
out="$(PATH="$ISTUB:$PATH" LEAN_CACHE_BUILD_LOCK_DIR="$TMP" \
       LEAN_CACHE_BUILD_SLOTS=1 LEAN_CACHE_BUILD_WAIT=0 \
       LAKE_LOG="$TMP/i.log" "$CLI" install 4.55.0 2>&1)"; rc=$?
check "install completes despite a contended slot" "0" "$rc"
check "install ran the replay build"               "1" "$(grep -c '^lake build Mathlib' "$TMP/i.log" 2>/dev/null)"
check "install acquires a build slot (degrades under contention)" "yes" \
  "$(grep -q 'proceeding unserialized' <<<"$out" && echo yes || echo no)"
check "install published the version"              "yes" "$(has_dir "$TMP/cache/lakes/v4-55-0/packages")"

# (b) A nested install riding a parent's slot (LEAN_CACHE_BUILD_SLOT_HELD) takes
# no new slot, so a `use`-triggered auto-install inside a slotted build never
# deadlocks — even with the slot contended it proceeds without waiting.
: > "$TMP/i.log"
out="$(PATH="$ISTUB:$PATH" LEAN_CACHE_BUILD_LOCK_DIR="$TMP" LEAN_CACHE_BUILD_SLOT_HELD=1 \
       LEAN_CACHE_BUILD_SLOTS=1 LEAN_CACHE_BUILD_WAIT=0 \
       LAKE_LOG="$TMP/i.log" "$CLI" install 4.56.0 2>&1)"; rc=$?
check "slot-held install completes"                "0" "$rc"
check "slot-held install acquires no new slot"     "no" \
  "$(grep -q 'build slot' <<<"$out" && echo yes || echo no)"
flock -u 200; exec 200>&-

# (c) A --force rebuild swaps the freshly built tree into an already-populated
# $pkgs and leaves no scratch dirs behind — via mv --exchange (coreutils >=9.5)
# or the two-mv fallback, whichever this host has. OLEAN_CONTENT marks the new
# tree so the swap is observable; v4-55-0 exists from (a).
: > "$TMP/i.log"
PATH="$ISTUB:$PATH" LEAN_CACHE_BUILD_LOCK_DIR="$TMP" OLEAN_CONTENT=NEW \
  LAKE_LOG="$TMP/i.log" "$CLI" install --force 4.55.0 >/dev/null 2>&1
check "force rebuild replaced the packages tree"  "NEW" \
  "$(cat "$TMP/cache/lakes/v4-55-0/packages/mathlib/.lake/build/lib/M.olean" 2>/dev/null)"
check "force rebuild left no scratch dirs"        "0" \
  "$(find "$TMP/cache/lakes/v4-55-0" -maxdepth 1 -name '.packages.*' 2>/dev/null | wc -l)"

# OWNER may be started in a directory it cannot enter, such as a caller's home.
mkdir "$TMP/locked"
rc=0; ( cd "$TMP/locked" && chmod 000 . && PATH="$ISTUB:$PATH" \
  LEAN_CACHE_BUILD_LOCK_DIR="$TMP" "$CLI" install 4.59.0 ) >/dev/null 2>&1 || rc=$?
chmod 700 "$TMP/locked"
check "install works from an inaccessible directory" "0" "$rc"

# Another user's install lets sudo ask for a password only on a terminal.
SUDOSTUB="$TMP/sudostub"; mkdir -p "$SUDOSTUB"
printf '#!/bin/sh\necho "$*" >> "%s"\n' "$TMP/sudo.log" > "$SUDOSTUB/sudo"
chmod +x "$SUDOSTUB/sudo"
as_other() { PATH="$SUDOSTUB:$PATH" LEAN_CACHE_OWNER=other-user "$@" >/dev/null 2>&1; }
: > "$TMP/sudo.log"
as_other "$CLI" install 4.60.0 </dev/null
check "install without a terminal forbids a sudo prompt" \
  "-n -u other-user $CLI install 4.60.0" "$(cat "$TMP/sudo.log")"
: > "$TMP/sudo.log"
as_other python3 -c 'import pty, sys; pty.spawn(sys.argv[1:])' "$CLI" install 4.60.0 </dev/null
check "install on a terminal allows a sudo prompt" \
  "-u other-user $CLI install 4.60.0" "$(cat "$TMP/sudo.log")"
: > "$TMP/sudo.log"
as_other "$CLI" install 4.55.0 </dev/null
check "installing a present version needs no sudo" "" "$(cat "$TMP/sudo.log")"

# A rev that is also a mathlib4 branch is refused before lake runs mathlib's
# lakefile as OWNER: Lake could resolve the branch instead of the tag.
: > "$TMP/i.log"
rc=0; PATH="$ISTUB:$PATH" LEAN_CACHE_BUILD_LOCK_DIR="$TMP" LSREMOTE_BRANCH=1 \
  LAKE_LOG="$TMP/i.log" "$CLI" install 4.57.0 >/dev/null 2>&1 || rc=$?
check "install refuses a rev that is also a branch" "1" "$rc"
check "refused install never ran lake"             "0" "$(grep -c . "$TMP/i.log")"

# (d) `use`'s foreground auto-install bail (fix in cmd_use) and its overrides,
# exercised offline via the stubs: a plain foreground call bails (75) and
# provisions nothing; force-wait overrides the bail and installs to completion.
# HOME/BUILDS are redirected so wire_elan and seeding never touch the real home.
mkdir -p "$TMP/ihome"
UFG="$TMP/usefg"; mkdir -p "$UFG"; gitq "$UFG" init -q
pin v4.57.0 "$UFG"; printf 'name="p"\n' > "$UFG/lakefile.toml"
gitc "$UFG" add -A; gitc "$UFG" commit -qm init
rc=0; PATH="$ISTUB:$PATH" LEAN_CACHE_BUILD_LOCK_DIR="$TMP" LEAN_CACHE_BUILDS="$TMP/ibuilds" \
  HOME="$TMP/ihome" CLAUDE_BASH_MODE=foreground "$CLI" use "$UFG" >/dev/null 2>&1 && rc=0 || rc=$?
check "foreground use bails before an offline install too" "75" "$rc"
check "bailed foreground use provisioned nothing"          "no" \
  "$(has_dir "$TMP/cache/lakes/v4-57-0/packages")"
rc=0; PATH="$ISTUB:$PATH" LEAN_CACHE_BUILD_LOCK_DIR="$TMP" LEAN_CACHE_BUILDS="$TMP/ibuilds" \
  HOME="$TMP/ihome" CLAUDE_BASH_MODE=foreground LEAN_CACHE_FORCE_WAIT=1 \
  "$CLI" use "$UFG" >/dev/null 2>&1 || rc=$?
check "force-wait overrides the foreground use bail"       "0" "$rc"
check "force-wait foreground use provisioned the version"  "yes" \
  "$(has_dir "$TMP/cache/lakes/v4-57-0/packages")"

# The same three env states as the build policy, on this second call site: an
# unstamped call under CLAUDECODE is a bounded foreground call and bails; with
# neither variable set there is no guillotine, so it installs.
UCC="$TMP/usecc"; mkdir -p "$UCC"; gitq "$UCC" init -q
pin v4.58.0 "$UCC"; printf 'name="p"\n' > "$UCC/lakefile.toml"
gitc "$UCC" add -A; gitc "$UCC" commit -qm init
rc=0; env -u CLAUDE_BASH_MODE CLAUDECODE=1 PATH="$ISTUB:$PATH" \
  LEAN_CACHE_BUILD_LOCK_DIR="$TMP" LEAN_CACHE_BUILDS="$TMP/ibuilds" \
  HOME="$TMP/ihome" "$CLI" use "$UCC" >/dev/null 2>&1 && rc=0 || rc=$?
check "unstamped use under CLAUDECODE bails"               "75" "$rc"
check "bailed unstamped use provisioned nothing"           "no" \
  "$(has_dir "$TMP/cache/lakes/v4-58-0/packages")"
rc=0; env -u CLAUDE_BASH_MODE -u CLAUDECODE PATH="$ISTUB:$PATH" \
  LEAN_CACHE_BUILD_LOCK_DIR="$TMP" LEAN_CACHE_BUILDS="$TMP/ibuilds" \
  HOME="$TMP/ihome" "$CLI" use "$UCC" >/dev/null 2>&1 || rc=$?
check "use outside the harness installs"                   "0" "$rc"
check "use outside the harness provisioned the version"    "yes" \
  "$(has_dir "$TMP/cache/lakes/v4-58-0/packages")"
}

group_slots() {
new_cache

echo "== slots (hermetic) =="
# `slots` is read-only: probe each lock file with a non-blocking flock and
# report free/held (holder identification is best-effort and not asserted
# here). Uses its own lock dir so it never collides with a concurrent test's
# slot locks.
SLOTS_DIR="$TMP/slotsdir"; mkdir -p "$SLOTS_DIR"
slots_cli() { LEAN_CACHE_BUILD_LOCK_DIR="$SLOTS_DIR" LEAN_CACHE_BUILD_SLOTS=2 "$CLI" slots 2>&1; }

out="$(slots_cli)"; rc=$?
check "slots exits 0 with no locks yet"      "0" "$rc"
check "slots reports the configured count"   "yes" \
  "$(grep -q '^build slots: 2 configured' <<<"$out" && echo yes || echo no)"
check "slots reports slot 0 free"            "yes" \
  "$(grep -qE '^  slot 0: free' <<<"$out" && echo yes || echo no)"
check "slots reports slot 1 free"            "yes" \
  "$(grep -qE '^  slot 1: free' <<<"$out" && echo yes || echo no)"

# Hold slot 0 on a dedicated fd of this shell, then assert the probe sees it held.
exec 200>"$SLOTS_DIR/lean-cache-build-slot.0.lock"
flock -x 200
out="$(slots_cli)"; rc=$?
check "slots exits 0 even with a held slot"  "0" "$rc"
check "slots sees the held slot"             "yes" \
  "$(grep -qE '^  slot 0: held' <<<"$out" && echo yes || echo no)"
check "slots leaves the other slot free"     "yes" \
  "$(grep -qE '^  slot 1: free' <<<"$out" && echo yes || echo no)"
# The probe must release immediately (never leave the fd held past the
# command): a second run sees the same real holder still holding it, not a
# lock our own probe accidentally released or left held.
out2="$(slots_cli)"
check "slots probe doesn't disturb the real holder's lock" "yes" \
  "$(grep -qE '^  slot 0: held' <<<"$out2" && echo yes || echo no)"
flock -u 200; exec 200>&-

out="$(slots_cli)"
check "slots sees the slot free again after release" "yes" \
  "$(grep -qE '^  slot 0: free' <<<"$out" && echo yes || echo no)"

# fs.protected_regular hardening: with the sysctl >=1, an O_CREAT open of a lock
# file another user already created (in sticky world-writable /tmp) fails EACCES
# even at mode 0666 — so the CLI must open an ALREADY-PRESENT lock read-only, no
# O_CREAT. The cross-user uid case can't be simulated single-user, so cover the
# code path: a pre-existing lock still probes free (CLI opened it read-only),
# and one held via a read-only fd (which is all flock(2) needs for LOCK_EX)
# probes held.
prelock="$SLOTS_DIR/lean-cache-build-slot.0.lock"
: > "$prelock"                 # exists before the CLI ever opens it
out="$(slots_cli)"
check "pre-existing lock probes free (opened without O_CREAT)" "yes" \
  "$(grep -qE '^  slot 0: free' <<<"$out" && echo yes || echo no)"

exec 7<"$prelock"; flock -x 7; frc=$?
check "flock -x acquires LOCK_EX on a read-only fd"  "0" "$frc"
out="$(slots_cli)"
check "read-only-fd holder probes as held"           "yes" \
  "$(grep -qE '^  slot 0: held' <<<"$out" && echo yes || echo no)"
flock -u 7; exec 7<&-
out="$(slots_cli)"
check "released read-only-fd lock probes free again"  "yes" \
  "$(grep -qE '^  slot 0: free' <<<"$out" && echo yes || echo no)"
rm -f "$prelock"

out="$(LEAN_CACHE_BUILD_LOCK_DIR="$SLOTS_DIR" LEAN_CACHE_BUILD_SLOTS=0 "$CLI" slots 2>&1)"; rc=$?
check "SLOTS=0 reports serialization disabled" "yes" \
  "$(grep -q 'disabled' <<<"$out" && echo yes || echo no)"
check "SLOTS=0 slots exits 0"                   "0" "$rc"
}

group_noflock() {
new_cache
echo "== no flock(1) on PATH: degrade with a warning, never fail (hermetic) =="
NFPATH="$(no_flock_path)"
# Emulate BSD stat's interface while retaining hermetic GNU-host fixtures.
BSD="$TMP/bsd"; mkdir -p "$BSD"
REAL_STAT="$(command -v stat)"; export REAL_STAT
cat > "$BSD/stat" <<'ST'
#!/usr/bin/env bash
[[ "$1" == -f ]] || exit 1
case "$2" in
  %Su) exec "$REAL_STAT" -c %U "$3" ;;
  %m) exec "$REAL_STAT" -c %Y "$3" ;;
  *) exit 1 ;;
esac
ST
chmod +x "$BSD/stat"
# no_flock_path hides sha1sum along with flock, so the CLI takes its BSD branch
# and calls `shasum -a 1`. On this host shasum ships in perl's core_perl dir,
# which is not on every caller's PATH, so stand it up here instead of depending
# on the ambient one.
REAL_SHA1SUM="$(command -v sha1sum)"; export REAL_SHA1SUM
cat > "$BSD/shasum" <<'SH'
#!/usr/bin/env bash
[[ "$1 $2" == "-a 1" ]] || exit 1
exec "$REAL_SHA1SUM"
SH
chmod +x "$BSD/shasum"
NFPATH="$BSD:$NFPATH"

# cmd_slots: reports serialization unavailable instead of probing locks.
out="$(PATH="$NFPATH" "$CLI" slots 2>&1)"; rc=$?
check "slots exits 0 with no flock on PATH"        "0"   "$rc"
check "slots reports serialization unavailable"    "yes" \
  "$(grep -q 'serialization unavailable' <<<"$out" && echo yes || echo no)"
check "slots warns flock is missing"               "yes" \
  "$(grep -q 'flock(1) not found' <<<"$out" && echo yes || echo no)"

# acquire_build_slot: runs the build unserialized, same as SLOTS=0 — a speed
# note, not a safety warning.
STUB="$TMP/stub"; write_lake_stub "$STUB"
CB="$TMP/nfcold"; new_lake_project "$CB" v4.30.0 C 'def c := 1'
out="$(PATH="$STUB:$NFPATH" LEAN_CACHE_FORCE_WAIT=1 "$CLI" build "$CB" 2>&1)"; rc=$?
check "build succeeds with no flock on PATH"        "0"   "$rc"
check "build warns flock missing and runs unserialized" "yes" \
  "$(grep -q 'flock(1) not found' <<<"$out" \
      && grep -q 'unserialized' <<<"$out" && echo yes || echo no)"

# install: the portable directory mutex guards the version without flock.
ISTUB="$TMP/istub"; mkdir -p "$ISTUB"
cat > "$ISTUB/elan" <<'EL'
#!/usr/bin/env bash
exit 0
EL
chmod +x "$ISTUB/elan"
cat > "$ISTUB/lake" <<'LK'
#!/usr/bin/env bash
if [[ "$1 $2" == "update mathlib" ]]; then
  mkdir -p .lake/packages/mathlib/.lake/build/lib
  printf 'OLE' > .lake/packages/mathlib/.lake/build/lib/M.olean
fi
exit 0
LK
chmod +x "$ISTUB/lake"
write_git_stub "$ISTUB"
out="$(PATH="$ISTUB:$NFPATH" "$CLI" install 4.55.0 2>&1)"; rc=$?
check "install succeeds with no flock on PATH"      "0"   "$rc"
check "install published the version"               "yes" "$(has_dir "$TMP/cache/lakes/v4-55-0/packages")"
check "install used the portable mutex"    "yes" \
  "$(grep -q 'directory mutex' <<<"$out" && echo yes || echo no)"
check "install released the portable mutex" "no" "$(has_dir "$LEAN_CACHE_ROOT/lakes/.v4-55-0.lock.d")"
mkdir "$LEAN_CACHE_ROOT/lakes/.v4-55-0.lock.d"
rc=0; PATH="$ISTUB:$NFPATH" "$CLI" uninstall 4.55.0 >/dev/null 2>&1 || rc=$?
check "portable version mutex blocks uninstall" "1" "$rc"
rmdir "$LEAN_CACHE_ROOT/lakes/.v4-55-0.lock.d"
PATH="$ISTUB:$NFPATH" "$CLI" uninstall 4.55.0 >/dev/null 2>&1
check "uninstall supports BSD stat" "no" "$(has_dir "$LEAN_CACHE_ROOT/lakes/v4-55-0")"

# publish-build uses the same portable mutex as seeding and pruning.
P="$TMP/proj"; new_hooked_project "$P"
rm -rf "$P/.lake/build"; mkdir -p "$P/.lake/build/lib/lean/Proj"; printf 'OLE' > "$P/.lake/build/lib/lean/Proj/A.olean"
c="$(gitc "$P" rev-parse HEAD)"
out="$(PATH="$STUB:$NFPATH" "$CLI" publish-build "$P" 2>&1)"; rc=$?
check "publish-build succeeds with no flock on PATH"  "0"   "$rc"
check "publish-build still stores the build"          "yes" "$(haspub "$c")"
check "publish-build used the portable mutex" "yes" \
  "$(grep -q 'directory mutex' <<<"$out" && echo yes || echo no)"
check "publish released the portable mutex" "no" "$(has_dir "$LEAN_CACHE_BUILDS/.store.lock.d")"
mkdir "$LEAN_CACHE_BUILDS/.store.lock.d"
rc=0; PATH="$NFPATH" "$CLI" seed-build "$P" >/dev/null 2>&1 || rc=$?
check "portable mutex blocks seed" "1" "$rc"
rc=0; PATH="$NFPATH" "$CLI" prune-builds >/dev/null 2>&1 || rc=$?
check "portable mutex blocks prune" "1" "$rc"
rmdir "$LEAN_CACHE_BUILDS/.store.lock.d"
PATH="$NFPATH" "$CLI" seed-build "$P" >/dev/null 2>&1
check "seed released the portable mutex" "no" "$(has_dir "$LEAN_CACHE_BUILDS/.store.lock.d")"
}

group_review_regressions() {
new_cache
STUB="$TMP/stub"; write_lake_stub "$STUB"
export LEAN_CACHE_BUILD_SLOTS=0
M="$TMP/mono"; new_lake_project "$M" v4.30.0 A 'def a := 1'
for p in a b; do
  mkdir -p "$M/$p"
  cp "$M/lean-toolchain" "$M/lakefile.toml" "$M/$p/"
  mkdir -p "$M/$p/.lake/build/lib"
  printf '%s' "$p" > "$M/$p/.lake/build/lib/$p.olean"
done
rm "$M/lean-toolchain" "$M/lakefile.toml"
gitq "$M" add -A; gitq "$M" commit -qm subprojects
PATH="$STUB:$PATH" "$CLI" publish-build "$M" >/dev/null 2>&1
check "subprojects get separate stores" "2" "$(find "$LEAN_CACHE_BUILDS" -name .seed-manifest | wc -l | tr -d ' ')"
"$CLI" seed-build "$M" >/dev/null 2>&1
check "a seeds its own artifact" "a" "$(cat "$M/a/.lake/build/lib/a.olean")"
check "a never receives b artifact" "no" "$([[ -e "$M/a/.lake/build/lib/b.olean" ]] && echo yes || echo no)"
Q="$TMP/sibling"; gitq "$M" worktree add -q "$Q" HEAD
"$CLI" seed-build "$Q" >/dev/null 2>&1
check "subproject key is stable across worktrees" "b" "$(cat "$Q/b/.lake/build/lib/b.olean")"
store="$(find "$LEAN_CACHE_BUILDS" -name a.olean)"; store="${store%/lib/a.olean}"

# Every store operation must respect a reader/writer's lock.
exec 7>"$LEAN_CACHE_BUILDS/.store.lock"; flock 7
for op in seed-build publish-build; do
  rc=0; PATH="$STUB:$PATH" "$CLI" "$op" "$M/a" >/dev/null 2>&1 || rc=$?
  check "$op respects store mutex" "1" "$rc"
done
rc=0; "$CLI" prune-builds --keep-days 0 >/dev/null 2>&1 || rc=$?
check "pruning respects store mutex" "1" "$rc"
flock -u 7; exec 7>&-

exec 7>"$LEAN_CACHE_BUILDS/.store.lock"; flock -s 7
rc=0; "$CLI" seed-build "$M/a" >/dev/null 2>&1 || rc=$?
check "seed proceeds while another reader holds the store" "0" "$rc"
rc=0; PATH="$STUB:$PATH" "$CLI" publish-build "$M/a" >/dev/null 2>&1 || rc=$?
check "publish is excluded by a reader" "1" "$rc"
flock -u 7; exec 7>&-
rc=0; PATH="$STUB:$PATH" "$CLI" publish-build "$M/a" >/dev/null 2>&1 || rc=$?
check "publish proceeds once the reader leaves" "0" "$rc"

# A crashed replacement retains a recoverable prior snapshot.
mv "$store" "$store.old"
"$CLI" seed-build "$M/a" >/dev/null 2>&1
check "seed recovers interrupted replacement" "a" "$(cat "$store/lib/a.olean")"

# Copy failure must leave local artifacts intact, including in a sweep where
# Bash disables errexit inside the dispatched functions.
printf 'trace' > "$store/lib/a.trace"
printf 'local' > "$M/a/.lake/build/lib/local.txt"
mkdir "$TMP/badcopy"
printf '#!/usr/bin/env bash\nexit 1\n' > "$TMP/badcopy/cp"; chmod +x "$TMP/badcopy/cp"
rc=0; PATH="$TMP/badcopy:$PATH" "$CLI" seed-build "$M" >/dev/null 2>&1 || rc=$?
check "seed reports failed copy in sweep" "1" "$rc"
check "failed seed preserves existing build" "local" "$(cat "$M/a/.lake/build/lib/local.txt")"

# Use a build stub that edits tracked input or advances HEAD during the build.
cat > "$STUB/lake" <<'LK'
#!/usr/bin/env bash
if [[ "$REVIEW_CHANGE" == dirty ]]; then
  printf '\n# changed\n' >> lakefile.toml
else
  git -c core.hooksPath=/dev/null -c user.name=t -c user.email=t@t commit --allow-empty -qm advanced
fi
LK
chmod +x "$STUB/lake"
for change in dirty head; do
  rc=0; PATH="$STUB:$PATH" REVIEW_CHANGE="$change" "$CLI" publish-build "$M/a" >/dev/null 2>&1 || rc=$?
  check "publish rejects $change change during build" "1" "$rc"
  gitq "$M" checkout -- a/lakefile.toml
  check "rejected publish preserves stored build" "a" "$(cat "$store/lib/a.olean")"
done

# Uninstall must not remove a version another install holds.
exec 7>"$LEAN_CACHE_ROOT/lakes/.v4-30-0.lock"; flock 7
rc=0; "$CLI" uninstall 4.30.0 >/dev/null 2>&1 || rc=$?
check "uninstall respects install mutex" "1" "$rc"
check "blocked uninstall retains packages" "yes" "$(has_dir "$LEAN_CACHE_ROOT/lakes/v4-30-0/packages")"
flock -u 7; exec 7>&-
}

group_seed() {
new_cache
STUB="$TMP/stub"; write_lake_stub "$STUB"

echo "== build seeding (hermetic) =="
# A fake project with a pre-staged "warm build" tree.
P="$TMP/proj"; new_lake_project "$P" v4.30.0 A 'def a := 1'
pcommit="$(gitc "$P" rev-parse HEAD)"
mkdir -p "$P/.lake/build/lib/lean/Proj" "$P/.lake/build/ir/Proj"
printf 'OLEAN-A'  > "$P/.lake/build/lib/lean/Proj/A.olean"
printf 'TRACE-A'  > "$P/.lake/build/lib/lean/Proj/A.trace"
printf 'IR-A'     > "$P/.lake/build/ir/Proj/A.c"

# publish-build snapshots that tree into the store (lake build is the stub).
PATH="$STUB:$PATH" LAKE_LOG="$TMP/pub.log" "$CLI" publish-build "$P" >/dev/null 2>&1
store="$(find "$LEAN_CACHE_BUILDS" -name .seed-manifest -printf '%h\n' 2>/dev/null | head -1)"
check "publish-build ran lake build first"    "1" "$(grep -c '^lake' "$TMP/pub.log" 2>/dev/null)"
check "publish-build stored the olean"        "OLEAN-A" "$(cat "$store/lib/lean/Proj/A.olean" 2>/dev/null)"
check "stored manifest records the commit"    "commit=$pcommit" "$(grep '^commit=' "$store/.seed-manifest" 2>/dev/null)"
check "store has no group/other-writable file" "0" \
  "$(find "$store" -type f \( -perm -0020 -o -perm -0002 \) 2>/dev/null | wc -l)"
check "stored olean is read-only"             "444" "$(mode "$store/lib/lean/Proj/A.olean")"

# Seed a cold sibling worktree at the SAME commit.
Q="$TMP/q"; gitc "$P" worktree add -q "$Q" HEAD 2>/dev/null
"$CLI" seed-build "$Q" >/dev/null 2>&1
check "seed-build populated the olean"        "OLEAN-A" "$(cat "$Q/.lake/build/lib/lean/Proj/A.olean" 2>/dev/null)"
check "seeded olean is a hardlink to store"   "$(inode "$store/lib/lean/Proj/A.olean")" \
                                              "$(inode "$Q/.lake/build/lib/lean/Proj/A.olean")"
check "seeded olean is read-only"             "444" "$(mode "$Q/.lake/build/lib/lean/Proj/A.olean")"
qti="$(inode "$Q/.lake/build/lib/lean/Proj/A.trace")"
check "seeded trace is a writable copy (not the store inode)" "yes" \
  "$([[ -n "$qti" && "$qti" != "$(inode "$store/lib/lean/Proj/A.trace")" ]] && echo yes || echo no)"

# Replace, not preserve: a stale leftover build (wrong content + an orphan olean
# absent from the store) is fully overwritten by the stored build at this commit.
rm -rf "$Q/.lake/build/lib" "$Q/.lake/build/ir"
mkdir -p "$Q/.lake/build/lib/lean/Proj"
printf 'STALE-A' > "$Q/.lake/build/lib/lean/Proj/A.olean"
printf 'ORPHAN'  > "$Q/.lake/build/lib/lean/Proj/Z.olean"
"$CLI" seed-build "$Q" >/dev/null 2>&1
check "re-seed overwrote the stale olean"      "OLEAN-A" \
  "$(cat "$Q/.lake/build/lib/lean/Proj/A.olean" 2>/dev/null)"
check "re-seed hardlinked the fresh olean to store" "$(inode "$store/lib/lean/Proj/A.olean")" \
                                              "$(inode "$Q/.lake/build/lib/lean/Proj/A.olean")"
check "re-seed dropped the orphan olean"       "no" \
  "$([[ -e "$Q/.lake/build/lib/lean/Proj/Z.olean" ]] && echo yes || echo no)"

# Safety: on a commit mismatch, seed NOTHING (never approximate a stale build).
R="$TMP/r"; mkdir -p "$R/Proj"; gitq "$R" init -q
pin v4.30.0 "$R"; printf 'name="p"\n' > "$R/lakefile.toml"
printf 'def a := 2\n' > "$R/Proj/A.lean"     # different content -> different commit
gitc "$R" add -A; gitc "$R" commit -qm other
"$CLI" seed-build "$R" >/dev/null 2>&1
check "seed-build no-ops on commit mismatch"   "0" \
  "$(find "$R/.lake/build" -name '*.olean' 2>/dev/null | wc -l)"

# refresh seeds the new HEAD even when the overlay slug is already current: a
# checkout can land on a published commit without changing the overlay, yet must
# still pull in the warm build for that commit.
"$CLI" use "$P" >/dev/null 2>&1                   # overlay current for v4-30-0
rm -rf "$P/.lake/build/lib" "$P/.lake/build/ir"
mkdir -p "$P/.lake/build/lib/lean/Proj"
printf 'STALE-A' > "$P/.lake/build/lib/lean/Proj/A.olean"
"$CLI" refresh "$P" >/dev/null 2>&1
check "refresh seeds when overlay already current" "OLEAN-A" \
  "$(cat "$P/.lake/build/lib/lean/Proj/A.olean" 2>/dev/null)"

# refresh must NEVER touch tracked source: an uncommitted edit is work in
# progress, not stale drift, and refresh (fired recurringly by the hooks) must
# leave the working tree exactly as it found it — no git checkout/reset to HEAD.
printf 'def a := 42  -- uncommitted\n' > "$P/Proj/A.lean"
dirty_before="$(gitc "$P" status --porcelain -- Proj/A.lean)"
"$CLI" refresh "$P" >/dev/null 2>&1
"$CLI" refresh "$P" >/dev/null 2>&1
check "refresh keeps the uncommitted source edit" "def a := 42  -- uncommitted" \
  "$(cat "$P/Proj/A.lean" 2>/dev/null)"
check "refresh leaves the dirty state untouched"  "$dirty_before" \
  "$(gitc "$P" status --porcelain -- Proj/A.lean)"
gitc "$P" checkout -q -- Proj/A.lean   # restore for the clean-test below

# clean wipes .lake/build (cold reset) but leaves the package overlay in place.
check "clean: build present before"            "yes" \
  "$([[ -d "$P/.lake/build" ]] && echo yes || echo no)"
ovl_before="$(live_slug "$P")"
"$CLI" clean "$P" >/dev/null 2>&1
check "clean removed .lake/build"              "no" \
  "$([[ -e "$P/.lake/build" ]] && echo yes || echo no)"
check "clean left the package overlay"         "$ovl_before" "$(live_slug "$P")"
rc=0; "$CLI" clean "$TMP" >/dev/null 2>&1 || rc=$?   # non-Lake dir
check "clean on non-Lake dir exits 0"          "0" "$rc"
}

group_commithint() {
new_cache
P="$TMP/proj"; new_hooked_project "$P"

echo "== commit reminder (hermetic) =="

# commit-hint: reminds on a *.lean commit, silent when no *.lean changed.
printf 'def a := 4\n' > "$P/Proj/A.lean"; gitq "$P" add Proj/A.lean; gitq "$P" commit -qm edit2
check "commit-hint does not promise automatic publication" "no" \
  "$(grep -q 'automatically' <<<"$("$CLI" commit-hint "$P" 2>&1)" && echo yes || echo no)"
check "commit-hint reminds on .lean commit"       "yes" \
  "$(grep -q 'publish-build' <<<"$("$CLI" commit-hint "$P" 2>&1)" && echo yes || echo no)"
printf 'y\n' >> "$P/README.md"; gitq "$P" add README.md; gitq "$P" commit -qm doc3
check "commit-hint silent on non-.lean commit"    "" "$("$CLI" commit-hint "$P" 2>&1)"
rc=0; "$CLI" commit-hint "$P" >/dev/null 2>&1 || rc=$?
check "commit-hint exits 0 on non-.lean commit"   "0" "$rc"

# The post-commit hook is installed and delegates to commit-hint.
check "post-commit hook installed"                "yes" \
  "$(grep -ql lean-cache-managed-hook "$P/.git/hooks/post-commit" && echo yes || echo no)"
check "post-commit hook delegates to commit-hint" "yes" \
  "$(grep -ql 'commit-hint' "$P/.git/hooks/post-commit" && echo yes || echo no)"
}

group_greenguard() {
new_cache
STUB="$TMP/stub"; write_lake_stub "$STUB"
P="$TMP/proj"; new_hooked_project "$P"
echo "== publish honesty: dirty trees, non-green builds, green entries (hermetic) =="

# A dirty-tree publish is refused outright: every stored build must be an honest
# snapshot of committed sources.
printf 'def a := 10\n' > "$P/Proj/A.lean"; gitq "$P" add Proj/A.lean; gitq "$P" commit -qm edit7
c7="$(gitc "$P" rev-parse HEAD)"
printf 'def stray := 0\n' > "$P/Stray.lean"                 # untracked source -> dirty tree
rm -rf "$P/.lake/build"; mkdir -p "$P/.lake/build/lib/lean/Proj"; printf 'OLE10' > "$P/.lake/build/lib/lean/Proj/A.olean"
rc=0; out="$(PATH="$STUB:$PATH" "$CLI" publish-build "$P" 2>&1)" || rc=$?
check "dirty-tree publish is refused"           "yes" "$([[ "$rc" -ne 0 ]] && echo yes || echo no)"
check "dirty-tree publish says why"             "yes" \
  "$(grep -q 'dirty tree' <<<"$out" && echo yes || echo no)"
check "dirty-tree publish stores nothing"       "no" "$(haspub "$c7")"
rm -f "$P/Stray.lean"

# A failed build on a clean tree still publishes, stamped tree_clean=0 (non-green):
# it seeds future incremental builds but attests nothing.
PATH="$STUB:$PATH" LAKE_RC=1 "$CLI" publish-build "$P" >/dev/null 2>&1
m7="$(grep -Rl "^commit=$c7$" "$LEAN_CACHE_BUILDS" 2>/dev/null | head -1)"
check "failed build publishes a store entry"    "yes" "$(haspub "$c7")"
check "failed build stamps tree_clean=0"        "tree_clean=0" "$(grep '^tree_clean=' "$m7" 2>/dev/null)"

# seed-build seeds a non-green entry like any other (honest olean/trace pairs).
# A linked worktree is the only honest way to get a second checkout of $c7, and
# `git worktree add` is the single most expensive call in the suite.
if slow "seed-build seeds a non-green entry"; then
  NG="$TMP/ng"; gitc "$P" worktree add -q "$NG" "$c7" 2>/dev/null
  "$CLI" seed-build "$NG" >/dev/null 2>&1
  check "seed-build seeds a non-green entry"      "OLE10" \
    "$(cat "$NG/.lake/build/lib/lean/Proj/A.olean" 2>/dev/null)"
fi

# A stored green build is never overwritten by a later non-green publish at the
# same commit: an interrupted/OOM'd rebuild must not stale the entry.
printf 'def a := 20\n' > "$P/Proj/A.lean"; gitq "$P" add Proj/A.lean; gitq "$P" commit -qm green-guard
c8="$(gitc "$P" rev-parse HEAD)"
rm -rf "$P/.lake/build"; mkdir -p "$P/.lake/build/lib/lean/Proj"; printf 'GREEN8' > "$P/.lake/build/lib/lean/Proj/A.olean"
PATH="$STUB:$PATH" "$CLI" publish-build "$P" >/dev/null 2>&1          # green publish
m8="$(grep -Rl "^commit=$c8$" "$LEAN_CACHE_BUILDS" 2>/dev/null | head -1)"
check "green build stamps tree_clean=1"         "tree_clean=1" "$(grep '^tree_clean=' "$m8" 2>/dev/null)"
printf 'NONGREEN8' > "$P/.lake/build/lib/lean/Proj/A.olean"          # different olean content
rc=0; PATH="$STUB:$PATH" LAKE_RC=1 "$CLI" publish-build "$P" >/dev/null 2>&1 || rc=$?
check "failed publish over green entry succeeds" "0" "$rc"
check "green entry survives a failed re-publish" "tree_clean=1" "$(grep '^tree_clean=' "$m8" 2>/dev/null)"
check "green entry keeps its green olean"       "GREEN8" \
  "$(cat "$(dirname "$m8")/lib/lean/Proj/A.olean" 2>/dev/null)"
}

group_store() {
new_cache

echo "== store retention protects green attestations (hermetic) =="
# Retention keeps the newest build per slug (warmth) AND the newest green build
# per slug (attestation), so a stream of non-green WIP publishes cannot evict the
# newest attestation that a commit compiles. Craft entries with explicit
# published_at so the ordering is deterministic.
RB="$LEAN_CACHE_BUILDS/retain-repo"
mkentry() { # dir published_at tree_clean
  mkdir -p "$1/lib"; printf 'OLE' > "$1/lib/x.olean"
  printf 'slug=s\npublished_at=%s\ntree_clean=%s\n' "$2" "$3" > "$1/.seed-manifest"
}
mkentry "$RB/cX/s" 1000 1     # green, oldest
mkentry "$RB/cY/s" 2000 0     # non-green WIP
mkentry "$RB/cZ/s" 3000 0     # non-green WIP, newest
"$CLI" prune-builds --keep-days 0 >/dev/null 2>&1
check "retention keeps the newest green entry"   "yes" "$([[ -d "$RB/cX/s" ]] && echo yes || echo no)"
check "retention keeps the newest entry"         "yes" "$([[ -d "$RB/cZ/s" ]] && echo yes || echo no)"
check "retention drops middle non-green WIP"     "no"  "$([[ -d "$RB/cY/s" ]] && echo yes || echo no)"

echo "== build-store rotation (hermetic) =="
# Fabricate builds with controlled publish times and check the keep/drop policy.
RB="$LEAN_CACHE_BUILDS/rot-repo"
mkbuild "$RB" newcommit v9-9-9 0    # newest for v9-9-9      -> keep
mkbuild "$RB" midcommit v9-9-9 3    # non-latest, within 7d  -> keep
mkbuild "$RB" oldcommit v9-9-9 10   # non-latest, older 7d   -> prune
mkbuild "$RB" loneold   v8-8-8 30   # only build for v8-8-8  -> newest -> keep
"$CLI" prune-builds --keep-days 7 >/dev/null 2>&1
check "rotation keeps newest per toolchain"      "yes" "$(exists "$RB/newcommit/v9-9-9")"
check "rotation keeps non-latest within window"  "yes" "$(exists "$RB/midcommit/v9-9-9")"
check "rotation drops non-latest past window"    "no"  "$(exists "$RB/oldcommit/v9-9-9")"
check "rotation keeps lone latest even if old"   "yes" "$(exists "$RB/loneold/v8-8-8")"
check "rotation removes emptied commit dir"      "no"  "$(exists "$RB/oldcommit")"

echo "== store size is bounded by recent use (hermetic) =="
STUB="$TMP/stub"; write_lake_stub "$STUB"
P="$TMP/bounded"; new_lake_project "$P" v4.31.0 A 'def a := 1'
mkdir -p "$P/.lake/build/lib"; printf 'OLE' > "$P/.lake/build/lib/A.olean"
PATH="$STUB:$PATH" "$CLI" publish-build "$P" >/dev/null 2>&1
base="$(gitc "$P" rev-parse HEAD)"
bm="$(grep -Rl "^commit=$base$" "$LEAN_CACHE_BUILDS")"; RB="${bm%/*/*/*}"; bslug="${bm%/*}"; bslug="${bslug##*/}"
sed -i "s/^published_at=.*/published_at=$(( $(date +%s) - 6 * 86400 ))/" "$bm"
for age in 1 2 3 4 5; do mkbuild "$RB" "wip$age" "$bslug" "$age"; done
"$CLI" seed-build "$P" >/dev/null 2>&1
gitq "$P" commit -q --allow-empty -m next
PATH="$STUB:$PATH" LEAN_CACHE_BUILD_KEEP_COUNT=3 "$CLI" publish-build "$P" >/dev/null 2>&1
check "publishing bounds the entries of a project" "3" "$(find "$RB" -name .seed-manifest | wc -l | tr -d ' ')"
check "a build seeded from recently stays"         "yes" "$(exists "$RB/$base/$bslug")"
check "the least recently used builds go"          "no" "$(exists "$RB/wip2/$bslug")"

echo "== opportunistic prune on use (hermetic) =="
# `use` rotates the whole build store at most once a day, guarded by a stamp
# file, so a store that stops being published to doesn't accumulate stale
# builds forever without a cron'd prune-builds. `use` runs against a plain
# project; no stub lake is involved.
PU="$TMP/pruneproj"; new_lake_project "$PU" v4.31.0 A 'def a := 1'
UP="$LEAN_CACHE_BUILDS/use-prune-repo"
mkbuild "$UP" upnew v9-9-9 0     # newest -> keep
mkbuild "$UP" upold v9-9-9 10    # non-latest, past the 7-day window -> prune
prune_stamp="$LEAN_CACHE_BUILDS/.last-prune"
rm -f "$prune_stamp"

"$CLI" use "$PU" >/dev/null 2>&1
check "use with no stamp prunes the store"         "no"  "$(exists "$UP/upold/v9-9-9")"
check "use with no stamp creates the stamp"        "yes" "$([[ -f "$prune_stamp" ]] && echo yes || echo no)"

# A fresh stamp (just written above): a newly-eligible stale build is left alone.
mkbuild "$UP" upnew2 v8-8-8 0
mkbuild "$UP" upold2 v8-8-8 10
"$CLI" use "$PU" >/dev/null 2>&1
check "use with a fresh stamp skips pruning"       "yes" "$(exists "$UP/upold2/v8-8-8")"

# An old stamp (>1 day) triggers another prune, and refreshes the stamp.
touch -d "@$(( $(date +%s) - 90000 ))" "$prune_stamp"
"$CLI" use "$PU" >/dev/null 2>&1
check "use with a stale stamp prunes again"        "no"  "$(exists "$UP/upold2/v8-8-8")"
check "use with a stale stamp refreshes the stamp" "yes" \
  "$([[ -n "$(find "$prune_stamp" -mtime -1 2>/dev/null)" ]] && echo yes || echo no)"
}

group_hostslot() {
new_cache
STUB="$TMP/stub"; write_lake_stub "$STUB"
P="$TMP/proj"; new_hooked_project "$P"
# The wrapper cases below are about warm builds, so stage one.
mkdir -p "$P/.lake/build/lib/lean/Proj"; printf 'OLE' > "$P/.lake/build/lib/lean/Proj/A.olean"

echo "== host build slots & lean-cache build (hermetic) =="
# The wrapper runs lake build (with passthrough args) in the project.
: > "$TMP/b.log"
PATH="$STUB:$PATH" LAKE_LOG="$TMP/b.log" "$CLI" build "$P" >/dev/null 2>&1
check "build wrapper runs lake build"           "lake build" "$(cat "$TMP/b.log" 2>/dev/null)"
: > "$TMP/b.log"
PATH="$STUB:$PATH" LAKE_LOG="$TMP/b.log" "$CLI" build "$P" Proj.A >/dev/null 2>&1
check "build wrapper passes extra args to lake" "lake build Proj.A" "$(cat "$TMP/b.log" 2>/dev/null)"
rc=0; PATH="$STUB:$PATH" LAKE_RC=1 "$CLI" build "$P" >/dev/null 2>&1 || rc=$?
check "build wrapper propagates build failure"  "1" "$rc"
# A bare-word target that shares its name with a directory is a lake target,
# never a project path (paths must be "." or contain a slash).
mkdir -p "$P/Aliasing"
: > "$TMP/b.log"
( cd "$P" && PATH="$STUB:$PATH" LAKE_LOG="$TMP/b.log" "$CLI" build Aliasing >/dev/null 2>&1 )
check "build wrapper: bare word is a target, not a path" "lake build Aliasing" "$(cat "$TMP/b.log" 2>/dev/null)"
rm -rf "$P/Aliasing"

# Only cold/full builds take a slot, so the slot machinery is exercised with a
# cold project (no .lake/build, no stored warm build) forced to build to
# completion (force-wait) instead of bailing.
CB="$TMP/coldslot"; mkdir -p "$CB/Proj"; gitc "$CB" init -q
pin v4.30.0 "$CB"; printf 'name="p"\n' > "$CB/lakefile.toml"
printf '.lake/\n' > "$CB/.gitignore"; printf 'def cb := 1\n' > "$CB/Proj/CB.lean"
gitc "$CB" add -A; gitc "$CB" commit -qm init

# All slots busy + zero wait: degrade to an unserialized build with a note.
exec 200>"$TMP/lean-cache-build-slot.0.lock"
flock -x 200
out="$(PATH="$STUB:$PATH" LEAN_CACHE_FORCE_WAIT=1 LEAN_CACHE_BUILD_SLOTS=1 LEAN_CACHE_BUILD_WAIT=0 "$CLI" build "$CB" 2>&1)"; rc=$?
check "contended slot degrades, build still runs" "0" "$rc"
check "contended slot says so"                  "yes" \
  "$(grep -q 'proceeding unserialized' <<<"$out" && echo yes || echo no)"
flock -u 200; exec 200>&-

# LEAN_CACHE_BUILD_SLOTS=0 disables serialization entirely (no slot chatter).
out="$(PATH="$STUB:$PATH" LEAN_CACHE_FORCE_WAIT=1 LEAN_CACHE_BUILD_SLOTS=0 "$CLI" build "$CB" 2>&1)"; rc=$?
check "SLOTS=0 disables serialization"          "0" "$rc"
check "SLOTS=0 emits no slot messages"          "no" \
  "$(grep -q 'build slot' <<<"$out" && echo yes || echo no)"
}

group_policy() {
new_cache
STUB="$TMP/stub"; write_lake_stub "$STUB"
new_policy_projects

echo "== transparent build policy (hermetic) =="
# The shared warm/cold policy behind both `lake build` (via the shim) and
# `lean-cache build`. A warm/incremental build runs immediately; a cold/full one
# serializes and, in a bounded foreground call, bails instead of being killed.

# (a) Warm build runs immediately with no slot, even in a foreground call.
: > "$TMP/pol.log"
out="$(PATH="$STUB:$PATH" CLAUDE_BASH_MODE=foreground LAKE_LOG="$TMP/pol.log" "$CLI" build "$WP" 2>&1)"; rc=$?
check "warm build runs (foreground)"            "1" "$(grep -c '^lake build' "$TMP/pol.log" 2>/dev/null)"
check "warm build exits 0"                      "0" "$rc"
check "warm build takes no slot"                "no" \
  "$(grep -q 'build slot' <<<"$out" && echo yes || echo no)"

# (b) Cold build in a bounded foreground call bails: it does NOT build, and exits
# the distinct bail code.
: > "$TMP/pol.log"
out="$(PATH="$STUB:$PATH" CLAUDE_BASH_MODE=foreground LAKE_LOG="$TMP/pol.log" "$CLI" build "$CP" 2>&1)" && rc=0 || rc=$?
check "cold foreground build runs no lake"       "0" "$(grep -c '^lake build' "$TMP/pol.log" 2>/dev/null)"
check "cold foreground build bails, code 75"     "75" "$rc"

# (c) Cold build with an explicit background mode queues and builds to completion.
: > "$TMP/pol.log"; rc=0
PATH="$STUB:$PATH" CLAUDE_BASH_MODE=background LAKE_LOG="$TMP/pol.log" "$CLI" build "$CP" >/dev/null 2>&1 || rc=$?
check "cold background build runs lake"          "1" "$(grep -c '^lake build' "$TMP/pol.log" 2>/dev/null)"
check "cold background build exits 0"            "0" "$rc"

# (d) With no CLAUDE_BASH_MODE stamp, CLAUDECODE decides. The harness stamps
# backgrounded calls only, and exports CLAUDECODE into every call it launches, so
# unstamped-under-CLAUDECODE is a bounded foreground call and must bail, while
# neither-set is a human terminal or cron with no guillotine and must build.
# Every case sets both variables explicitly, so none of it turns on the ambient
# environment of whoever runs the suite.
: > "$TMP/pol.log"; rc=0
env -u CLAUDE_BASH_MODE -u CLAUDECODE PATH="$STUB:$PATH" LAKE_LOG="$TMP/pol.log" \
  "$CLI" build "$CP" >/dev/null 2>&1 || rc=$?
check "outside the harness: builds (not bail)"   "1" "$(grep -c '^lake build' "$TMP/pol.log" 2>/dev/null)"
check "outside the harness: exits 0"             "0" "$rc"

: > "$TMP/pol.log"
out="$(env -u CLAUDE_BASH_MODE CLAUDECODE=1 PATH="$STUB:$PATH" LAKE_LOG="$TMP/pol.log" \
       "$CLI" build "$CP" 2>&1)" && rc=0 || rc=$?
check "unstamped under CLAUDECODE runs no lake"   "0" "$(grep -c '^lake build' "$TMP/pol.log" 2>/dev/null)"
check "unstamped under CLAUDECODE bails, code 75" "75" "$rc"
rerun="$(printf '%s\n' "$out" | tail -n 1)"
: > "$TMP/pol.log"; rc=0
env -u CLAUDE_BASH_MODE CLAUDECODE=1 PATH="$REPO_DIR/bin:$STUB:$PATH" LAKE_LOG="$TMP/pol.log" \
  bash -c "$rerun" >/dev/null 2>&1 || rc=$?
check "the bail's printed re-run builds in the same mode" "1" "$(grep -c '^lake build' "$TMP/pol.log" 2>/dev/null)"
check "the bail's printed re-run exits 0"                 "0" "$rc"

# The stamp wins over CLAUDECODE: a backgrounded harness call still builds.
: > "$TMP/pol.log"; rc=0
CLAUDECODE=1 CLAUDE_BASH_MODE=background PATH="$STUB:$PATH" LAKE_LOG="$TMP/pol.log" \
  "$CLI" build "$CP" >/dev/null 2>&1 || rc=$?
check "stamped background under CLAUDECODE builds" "1" "$(grep -c '^lake build' "$TMP/pol.log" 2>/dev/null)"
check "stamped background under CLAUDECODE exits 0" "0" "$rc"

# (e) Force-wait (--wait or LEAN_CACHE_FORCE_WAIT=1) builds a cold project to
# completion even in a foreground call — no bail.
: > "$TMP/pol.log"; rc=0
PATH="$STUB:$PATH" CLAUDE_BASH_MODE=foreground LAKE_LOG="$TMP/pol.log" "$CLI" build --wait "$CP" >/dev/null 2>&1 || rc=$?
check "--wait forces cold build (foreground)"    "1" "$(grep -c '^lake build' "$TMP/pol.log" 2>/dev/null)"
check "--wait cold build exits 0"                "0" "$rc"
: > "$TMP/pol.log"; rc=0
PATH="$STUB:$PATH" CLAUDE_BASH_MODE=foreground LEAN_CACHE_FORCE_WAIT=1 LAKE_LOG="$TMP/pol.log" \
  "$CLI" build "$CP" >/dev/null 2>&1 || rc=$?
check "FORCE_WAIT forces cold build (foreground)" "1" "$(grep -c '^lake build' "$TMP/pol.log" 2>/dev/null)"

# (f) A build riding a parent's slot (LEAN_CACHE_BUILD_SLOT_HELD) completes now:
# no re-acquire, and no foreground bail even when cold.
: > "$TMP/pol.log"
out="$(PATH="$STUB:$PATH" CLAUDE_BASH_MODE=foreground LEAN_CACHE_BUILD_SLOT_HELD=1 \
       LAKE_LOG="$TMP/pol.log" "$CLI" build "$CP" 2>&1)"; rc=$?
check "slot-held cold build runs (no bail)"      "1" "$(grep -c '^lake build' "$TMP/pol.log" 2>/dev/null)"
check "slot-held cold build exits 0"             "0" "$rc"
check "slot-held build acquires no new slot"     "no" \
  "$(grep -q 'build slot' <<<"$out" && echo yes || echo no)"

# (g) A stored warm build matching HEAD classifies as warm even with an empty
# .lake/build on disk (a freshly seedable worktree), so it does not bail.
SP="$TMP/stored"; mkdir -p "$SP/Proj"; gitq "$SP" init -q
pin v4.30.0 "$SP"; printf 'name="p"\n' > "$SP/lakefile.toml"
printf '.lake/\n' > "$SP/.gitignore"; printf 'def s := 1\n' > "$SP/Proj/S.lean"
gitc "$SP" add -A; gitc "$SP" commit -qm init
mkdir -p "$SP/.lake/build/lib/lean/Proj"; printf 'OLE' > "$SP/.lake/build/lib/lean/Proj/S.olean"
PATH="$STUB:$PATH" "$CLI" publish-build "$SP" >/dev/null 2>&1
rm -rf "$SP/.lake/build"                 # cold on disk, but a stored build matches HEAD
: > "$TMP/pol.log"; rc=0
PATH="$STUB:$PATH" CLAUDE_BASH_MODE=foreground LAKE_LOG="$TMP/pol.log" "$CLI" build "$SP" >/dev/null 2>&1 || rc=$?
check "stored-warm build classifies as warm (fg)" "1" "$(grep -c '^lake build' "$TMP/pol.log" 2>/dev/null)"
check "stored-warm build does not bail"          "0" "$rc"
}

group_runner() {
new_cache
STUB="$TMP/stub"; write_lake_stub "$STUB"
new_policy_projects

echo "== build runner (hermetic) =="
# A scheduler stand-in: it logs its command, and like a real one starts nothing
# in a call that cannot wait.
export RUNNER_LOG="$TMP/runner.log"
cat > "$TMP/runner" <<'RN'
#!/usr/bin/env bash
echo "$*" >> "$RUNNER_LOG"
[[ "${CLAUDE_BASH_MODE:-}" != foreground ]] || exit 75
exec "$@"
RN
chmod +x "$TMP/runner"
export LEAN_CACHE_BUILD_RUNNER="$TMP/runner"

for proj in "$WP" "$CP"; do
  : > "$RUNNER_LOG"; : > "$TMP/run.log"; rc=0
  PATH="$STUB:$PATH" LAKE_LOG="$TMP/run.log" "$CLI" build "$proj" Proj.X >/dev/null 2>&1 || rc=$?
  check "${proj##*/} build exits 0"                 "0" "$rc"
  check "${proj##*/} build goes through the runner" "$STUB/lake build Proj.X" "$(cat "$RUNNER_LOG")"
  check "${proj##*/} build reaches lake once"       "1" "$(grep -c '^lake build Proj.X' "$TMP/run.log")"
done
check "no build with a runner touches the slots" "" "$(find "$TMP" -maxdepth 1 -name '*slot*.lock')"

: > "$TMP/run.log"; rc=0
out="$(PATH="$STUB:$PATH" CLAUDE_BASH_MODE=foreground LAKE_LOG="$TMP/run.log" "$CLI" build "$WP" 2>&1)" || rc=$?
check "a build the runner does not start exits 75" "75" "$rc"
rerun="$(printf '%s\n' "$out" | tail -n 1)"
rc=0
CLAUDE_BASH_MODE=foreground PATH="$REPO_DIR/bin:$STUB:$PATH" LAKE_LOG="$TMP/run.log" \
  bash -c "$rerun" >/dev/null 2>&1 || rc=$?
check "the printed re-run makes the runner wait"   "0 1" "$rc $(grep -c '^lake build' "$TMP/run.log")"

rc=0
PATH="$STUB:$PATH" LEAN_CACHE_BUILD_RUNNER="env false_runner_missing" "$CLI" publish-build "$WP" >/dev/null 2>&1 || rc=$?
check "publish-build fails when the runner fails"  "1" "$rc"
check "publish-build stores nothing then"          "no" "$(haspub "$(git -C "$WP" rev-parse HEAD)")"

echo "== installed defaults (hermetic) =="
unset LEAN_CACHE_BUILD_RUNNER
mkdir -p "$TMP/inst/bin" "$TMP/inst/lib/lean_global_cache"
install -m 0755 "$CLI" "$TMP/inst/bin/lean-cache"
echo 'BUILD_RUNNER="shipped runner"' > "$TMP/inst/lib/lean_global_cache/defaults.conf"
ln -s "$TMP/inst/bin/lean-cache" "$TMP/linked-lean-cache"
runner_of() { "$TMP/linked-lean-cache" config | sed -n 's/^runner: *//p'; }
check "the CLI reads the defaults shipped with it" "shipped runner" "$(runner_of)"
mkdir -p "$HOME/.config/lean-cache"
printf 'BUILD_RUNNER=nice\n' > "$HOME/.config/lean-cache/lean-cache.conf"
check "the config file overrides the defaults"     "nice" "$(XDG_CONFIG_HOME="$HOME/.config" runner_of)"
check "an empty variable turns the runner off"     "" "$(LEAN_CACHE_BUILD_RUNNER="" runner_of)"
}

group_sharing() {
new_cache
export LEAN_CACHE_BUILD_SLOTS=0

echo "== one cold build per commit (hermetic) =="
# This lake says whether it started cold, writes an olean, and with GATE set
# first reports that it runs and waits to be let on. The gate opens at the second
# build's first line of output, which it prints when it waits and when it builds.
STUB="$TMP/stub"; mkdir -p "$STUB"
cat > "$STUB/lake" <<'LK'
#!/usr/bin/env bash
o=.lake/build/lib/lean/Proj/A.olean
if [[ -e "$o" ]]; then echo "warm $PWD"; else echo "cold $PWD"; fi | tee -a "$LAKE_LOG"
if [[ -n "${GATE:-}" ]]; then echo running > "$GATE.running"; read -r _ < "$GATE.go"; fi
[[ -z "${EDIT:-}" ]] || { cp "$EDIT" "$EDIT.new"; mv "$EDIT.new" "$EDIT"; }
mkdir -p "${o%/*}"; echo olean > "$o"
LK
chmod +x "$STUB/lake"
export LAKE_LOG="$TMP/lake.log" PATH="$STUB:$PATH"

A="$TMP/a"; B="$TMP/b"; new_lake_project "$A" v4.30.0 A 'def a := 1'
gitq "$A" worktree add -q --detach "$B"
mkfifo "$TMP/gate.running" "$TMP/gate.go" "$TMP/b.out"
GATE="$TMP/gate" "$CLI" build "$A" >/dev/null 2>&1 &
first=$!
read -r _ < "$TMP/gate.running"
"$CLI" build "$B" > "$TMP/b.out" 2>&1 &
second=$!
exec 5<"$TMP/b.out"; read -r _ <&5
echo go > "$TMP/gate.go"
cat <&5 >/dev/null; exec 5<&-
wait "$first"; wait "$second"
check "the second worktree starts from the first one's build" "cold $A
warm $B" "$(cat "$LAKE_LOG")"

# fresh_commit: move A to a new commit, cold. Its result is not stored yet.
fresh_commit() {
  echo "def a := $1" > "$A/Proj/A.lean"; gitq "$A" commit -qam "$1"; rm -rf "$A/.lake"
  commit="$(git -C "$A" rev-parse HEAD)"
}
fresh_commit 2
EDIT="$A/Proj/A.lean" "$CLI" build "$A" >/dev/null 2>&1
check "a build whose sources were written meanwhile is not stored" "no" "$(haspub "$commit")"

fresh_commit 3
"$CLI" build "$A" Proj.A >/dev/null 2>&1
gitq "$B" checkout -q --detach "$commit"; rm -rf "$B/.lake"
rc=0; CLAUDE_BASH_MODE=foreground "$CLI" build "$B" >/dev/null 2>&1 || rc=$?
check "a stored build of some targets leaves a full build cold" "75" "$rc"
: > "$LAKE_LOG"; "$CLI" build --wait "$B" >/dev/null 2>&1
check "a cold build starts from those targets"  "warm $B" "$(cat "$LAKE_LOG")"
}

group_shim() {
new_cache
STUB="$TMP/stub"; write_lake_stub "$STUB"
new_policy_projects

echo "== lake shim (hermetic) =="
# The shim, installed alongside lean-cache, must pass non-build subcommands
# straight through to the real lake and route `lake build` through the policy —
# without recursing into itself.
SHIMDIR="$TMP/shimbin"; mkdir -p "$SHIMDIR"
install -m 0755 "$REPO_DIR/bin/lake-shim" "$SHIMDIR/lake"
install -m 0755 "$CLI" "$SHIMDIR/lean-cache"

# (a) A non-build subcommand execs the real lake untouched.
: > "$TMP/shim.log"
( cd "$WP" && PATH="$SHIMDIR:$STUB:$PATH" LAKE_LOG="$TMP/shim.log" lake env >/dev/null 2>&1 ) || true
check "shim passes non-build to the real lake"   "yes" \
  "$(grep -q '^lake env' "$TMP/shim.log" && echo yes || echo no)"

# (b) `lake build` routes through the policy — a warm project builds now.
: > "$TMP/shim.log"
( cd "$WP" && PATH="$SHIMDIR:$STUB:$PATH" LAKE_LOG="$TMP/shim.log" lake build >/dev/null 2>&1 ) || true
check "shim routes build through the policy (warm runs)" "1" \
  "$(grep -c '^lake build' "$TMP/shim.log" 2>/dev/null)"

# (c) The shim resolves the real lake (not itself), so a cold foreground `lake
# build` reaches the policy's bail rather than looping through the shim.
: > "$TMP/shim.log"
out="$( cd "$CP" && PATH="$SHIMDIR:$STUB:$PATH" CLAUDE_BASH_MODE=foreground \
        LAKE_LOG="$TMP/shim.log" lake build 2>&1 )" && rc=0 || rc=$?
check "shim cold foreground build bails, code 75" "75" "$rc"
check "shim cold bail ran no real build"          "0" "$(grep -c '^lake build' "$TMP/shim.log" 2>/dev/null)"
check "shim cold bail names 'lake build' to re-run" "yes" \
  "$(grep -q 'lake build' <<<"$out" && echo yes || echo no)"
}

group_selfheal() {
new_cache
STUB="$TMP/stub"; write_lake_stub "$STUB"

echo "== overlay self-heal on build (hermetic) =="
# A project whose shared-cache overlay has gone dangling (e.g. its version was
# uninstalled from underneath it) must be silently repaired by `build` before
# it runs lake — no manual `lean-cache use` required.
mkpkg "$TMP/cache/lakes/v9-2-0/packages/batteries"
mkpkg "$TMP/cache/lakes/v9-2-0/packages/mathlib" batteries
OV="$TMP/selfheal"; mkdir -p "$OV/Proj"; gitq "$OV" init -q
pin v9.2.0 "$OV"; printf 'name="p"\n' > "$OV/lakefile.toml"
printf '.lake/\n' > "$OV/.gitignore"; printf 'def o := 1\n' > "$OV/Proj/O.lean"
gitc "$OV" add -A; gitc "$OV" commit -qm init
"$CLI" use "$OV" >/dev/null 2>&1
mkdir -p "$OV/.lake/build/lib/lean/Proj" "$OV/.lake/build/ir/Proj"
printf 'OLEAN-O' > "$OV/.lake/build/lib/lean/Proj/O.olean"
printf 'IR-O'    > "$OV/.lake/build/ir/Proj/O.c"
mathlib_target="$(readlink "$OV/.lake/packages/mathlib")"

# (a) overlay present: build runs directly, no repair, and the existing
# incremental .lake/build is left untouched (not wiped by a needless reseed).
: > "$TMP/b.log"
out="$(PATH="$STUB:$PATH" LAKE_LOG="$TMP/b.log" "$CLI" build "$OV" 2>&1)"; rc=$?
check "healthy overlay: build ran lake"           "1" "$(grep -c '^lake build' "$TMP/b.log" 2>/dev/null)"
check "healthy overlay: build exits 0"            "0" "$rc"
check "healthy overlay: no repair message"        "no" \
  "$(grep -qi 'repairing' <<<"$out" && echo yes || echo no)"
check "healthy overlay: mathlib link unchanged"   "$mathlib_target" "$(readlink "$OV/.lake/packages/mathlib")"
check "healthy overlay: build/lib olean intact"   "OLEAN-O" "$(cat "$OV/.lake/build/lib/lean/Proj/O.olean" 2>/dev/null)"
check "healthy overlay: build/ir intact"          "IR-O" "$(cat "$OV/.lake/build/ir/Proj/O.c" 2>/dev/null)"

# (b) overlay dangling: repair runs (re-links to the real shared package), then
# the build proceeds. No stored warm build matches this commit, so the repair's
# own seed-build stays a no-op and .lake/build is left alone too.
ln -sfn "$TMP/cache/lakes/v9-2-0/packages/nonexistent" "$OV/.lake/packages/mathlib"
: > "$TMP/b.log"
out="$(PATH="$STUB:$PATH" LAKE_LOG="$TMP/b.log" "$CLI" build "$OV" 2>&1)"; rc=$?
check "dangling overlay: repair message shown"    "yes" \
  "$(grep -qi 'repairing' <<<"$out" && echo yes || echo no)"
check "dangling overlay: mathlib re-linked"        "$mathlib_target" "$(readlink "$OV/.lake/packages/mathlib")"
check "dangling overlay: mathlib resolves"         "yes" "$([[ -e "$OV/.lake/packages/mathlib" ]] && echo yes || echo no)"
check "dangling overlay: build still ran lake"     "1" "$(grep -c '^lake build' "$TMP/b.log" 2>/dev/null)"
check "dangling overlay: build exits 0"            "0" "$rc"
check "dangling overlay: build/lib olean intact"   "OLEAN-O" "$(cat "$OV/.lake/build/lib/lean/Proj/O.olean" 2>/dev/null)"

# (c) A project with no shared-cache overlay at all (never `use`d) is left
# alone: build must not force one into existence off a bare mathlib-missing
# check — the hooks are what provision a fresh checkout.
NV="$TMP/nooverlay"; mkdir -p "$NV/Proj"; gitq "$NV" init -q
pin v9.2.0 "$NV"; printf 'name="p"\n' > "$NV/lakefile.toml"
printf '.lake/\n' > "$NV/.gitignore"; printf 'def n := 1\n' > "$NV/Proj/N.lean"
gitc "$NV" add -A; gitc "$NV" commit -qm init
: > "$TMP/b.log"
out="$(PATH="$STUB:$PATH" CLAUDE_BASH_MODE=background LAKE_LOG="$TMP/b.log" "$CLI" build "$NV" 2>&1)"; rc=$?
check "no overlay yet: build does not force one"  "no" \
  "$([[ -e "$NV/.lake/packages" ]] && echo yes || echo no)"
check "no overlay yet: build still ran lake"      "1" "$(grep -c '^lake build' "$TMP/b.log" 2>/dev/null)"
check "no overlay yet: build exits 0"             "0" "$rc"
}

group_events() {
new_cache
STUB="$TMP/stub"; write_lake_stub "$STUB"

echo "== event log & stats (hermetic) =="
# Redirect the event log to a throwaway dir and drive a use/seed/publish flow
# (stub lake), asserting each event lands with the right fields. Then check
# that an unusable log dir never breaks a command, and that `stats` summarizes a
# synthetic log deterministically.
export LEAN_CACHE_LOG_DIR="$TMP/eventlog"
evlog="$LEAN_CACHE_LOG_DIR/events.$(id -un).log"

EV="$TMP/evproj"; mkdir -p "$EV/Proj"; gitq "$EV" init -q
pin v4.30.0 "$EV"; printf 'name="e"\n' > "$EV/lakefile.toml"
printf '.lake/\n' > "$EV/.gitignore"
printf 'def a := 1\n' > "$EV/Proj/A.lean"
gitq "$EV" add -A; gitq "$EV" commit -qm init
evcommit="$(gitc "$EV" rev-parse HEAD)"

# use: logs a use event (auto_install=0; v4-30-0 exists in the throwaway cache)
# and, via its trailing seed-build, a seed MISS (nothing stored for this commit).
"$CLI" use "$EV" >/dev/null 2>&1
check "use created this user's log file"       "yes" "$([[ -f "$evlog" ]] && echo yes || echo no)"
check "use event records the slug"             "v4-30-0" "$(ev_field "$evlog" use slug)"
check "use event auto_install=0"               "0" "$(ev_field "$evlog" use auto_install)"
check "seed miss logged on first use"          "0" "$(ev_field "$evlog" seed hit)"

# Another group member can create files in the shared log dir. A planted
# events.<user>.log symlink must not redirect that user's appends.
PL="$TMP/plantlog"; mkdir -p "$PL"; : > "$TMP/victim"
ln -s "$TMP/victim" "$PL/events.$(id -un).log"
LEAN_CACHE_LOG_DIR="$PL" "$CLI" use "$EV" >/dev/null 2>&1
check "log_event does not follow a planted symlink" "0" "$(wc -c < "$TMP/victim")"

# publish: build (stub) to completion and store, logging a publish event.
mkdir -p "$EV/.lake/build/lib/lean/Proj"
printf 'OLEAN-A' > "$EV/.lake/build/lib/lean/Proj/A.olean"
PATH="$STUB:$PATH" "$CLI" publish-build "$EV" >/dev/null 2>&1
check "publish event green=1"                  "1" "$(ev_field "$evlog" publish green)"
check "publish event records the short commit" "${evcommit:0:12}" "$(ev_field "$evlog" publish commit)"

# seed: now a build is stored for this exact commit, so seeding HITS.
"$CLI" seed-build "$EV" >/dev/null 2>&1
check "seed hit logged after a matching publish" "1" "$(ev_field "$evlog" seed hit)"

# An unusable log dir must never break a command. Point LOG_DIR below a regular
# file: mkdir -p fails (ENOTDIR) even for root, so log_event silently no-ops.
printf 'x' > "$TMP/notadir"
evrc=0; LEAN_CACHE_LOG_DIR="$TMP/notadir/sub" "$CLI" use "$EV" >/dev/null 2>&1 || evrc=$?
check "command survives an unusable log dir"   "0" "$evrc"
check "nothing written under the bogus path"   "no" "$([[ -e "$TMP/notadir/sub" ]] && echo yes || echo no)"

# stats: summarize a synthetic multi-field log; an out-of-window event is dropped.
SL="$TMP/statslog"; mkdir -p "$SL"; snow="$(date +%s)"
{
  printf '%s\tu1\tseed\thit=1\trepo=r\tcommit=c\tslug=s\n'          "$snow"
  printf '%s\tu1\tseed\thit=0\trepo=r\tcommit=c\tslug=s\n'          "$snow"
  printf '%s\tu1\tinstall\tslug=s\tsecs=100\tok=1\tforced=0\n'      "$snow"
  printf '%s\tu1\tinstall\tslug=s\tsecs=300\tok=0\tforced=0\n'      "$snow"
  printf '%s\tu1\tverify\tfails=0\twarns=1\tok=1\n'                 "$snow"  # a type the specialized sections don't know
  printf '%s\tu1\tfrobnicate\tx=1\n'                               "$snow"  # a type stats has never heard of
  printf '%s\tu1\tinstall\tslug=s\tsecs=999\tok=1\tforced=0\n' "$(( snow - 30*86400 ))"  # out of window
} > "$SL/events.u1.log"
sout="$(LEAN_CACHE_LOG_DIR="$SL" "$CLI" stats --since 7 2>/dev/null)"
seen() { grep -qE "$2" <<<"$1" && echo yes || echo no; }
check "stats: seed hit rate"       "yes" "$(seen "$sout" 'seed +2 applicable, 1 hit, 1 miss \(50% hit rate\)')"
check "stats: install durations exclude out-of-window" "yes" \
  "$(seen "$sout" 'install +2 run: 1 ok, 1 fail.*median 200, max 300')"
# The per-event counts must be generic: an event type none of the specialized
# sections know (verify) and one stats has never heard of (frobnicate) still
# show up, rather than vanishing.
check "stats: known-but-unspecialized event counted" "yes" "$(seen "$sout" '^  verify +1$')"
check "stats: wholly-unknown event counted"          "yes" "$(seen "$sout" '^  frobnicate +1$')"
}

group_verify() {
new_cache
export LEAN_CACHE_LOG_DIR="$TMP/eventlog"
evlog="$LEAN_CACHE_LOG_DIR/events.$(id -un).log"

echo "== verify (hermetic) =="
# A fresh cache tree with one installed version, planted with one violation per
# check at a time. verify logs an event of its own, which the last two cases
# read back out of this group's event log.
VROOT="$TMP/vcache"
mkdir -p "$VROOT/lakes/v9-1-0/packages/mathlib/.lake/build" \
         "$VROOT/lakes/v9-1-0/packages/batteries" "$VROOT/elan/bin"
: > "$VROOT/lakes/v9-1-0/packages/mathlib/.lake/build/M.olean"
: > "$VROOT/elan/bin/lean"
ln -s ../mathlib "$VROOT/lakes/v9-1-0/packages/batteries/link"
gitc "$VROOT/lakes/v9-1-0/packages/batteries" init -q
gitc "$VROOT/lakes/v9-1-0/packages/batteries" config core.fileMode false
chmod -R u=rwX,go=rX "$VROOT"  # the install baseline, so a loose umask can't fake a violation
chmod -R a-w "$VROOT/lakes/v9-1-0/packages"   # installed package trees are sealed

VELANSTUB="$TMP/velanstub"; mkdir -p "$VELANSTUB"
cat > "$VELANSTUB/elan" <<'EL'
#!/usr/bin/env bash
# Matches VROOT exactly: one toolchain, one cache dir, nothing orphaned.
case "$1 $2" in
  "toolchain list") printf 'leanprover/lean4:v9.1.0 (default)\n' ;;
  *) exit 0 ;;
esac
EL
chmod +x "$VELANSTUB/elan"
run_verify() { PATH="$VELANSTUB:$PATH" LEAN_CACHE_ROOT="$VROOT" "$CLI" verify "$@"; }

rc=0; out="$(run_verify 2>&1)" || rc=$?
check "clean cache verifies ok (exit 0)"    "0" "$rc"
check "clean cache: no FAIL lines"          "no" "$(grep -q FAIL <<<"$out" && echo yes || echo no)"
check "clean cache: no warn lines"          "no" "$(grep -q '  warn  ' <<<"$out" && echo yes || echo no)"

chmod -R u+w "$VROOT/lakes/v9-1-0/packages"
rc=0; out="$(run_verify 2>&1)" || rc=$?
check "unsealed package tree -> exit 0 (warn only)" "0" "$rc"
check "unsealed package tree warning names v9-1-0" "yes" \
  "$(grep '  warn  ' <<<"$out" | grep -q 'v9-1-0' && echo yes || echo no)"
check "clean cache: oleans check passes"    "yes" "$(grep -q 'mathlib oleans present' <<<"$out" && echo yes || echo no)"

# Violation 1: a group-writable file trips the single-writer invariant itself.
chmod g+w "$VROOT/lakes/v9-1-0/packages/mathlib/.lake/build/M.olean"
rc=0; out="$(run_verify 2>&1)" || rc=$?
check "group-writable file -> FAIL, exit 1" "1" "$rc"
check "group-writable file flagged"         "yes" "$(grep -qi 'group/other-writable path' <<<"$out" && echo yes || echo no)"
chmod g-w "$VROOT/lakes/v9-1-0/packages/mathlib/.lake/build/M.olean"

# Violation 2: an installed version with no mathlib oleans.
mkdir -p "$VROOT/lakes/v9-2-0/packages/mathlib/.lake/build"
rc=0; out="$(run_verify 2>&1)" || rc=$?
check "missing oleans -> FAIL, exit 1"      "1" "$rc"
check "missing oleans names the slug"       "yes" \
  "$(grep -q 'v9-2-0: no mathlib oleans' <<<"$out" && echo yes || echo no)"
rm -rf "$VROOT/lakes/v9-2-0"

# Violation 3: ownership. Hermetic without root — declare a bogus numeric
# OWNER so every real file (owned by us) reads as "not owned by $OWNER".
rc=0; out="$(PATH="$VELANSTUB:$PATH" LEAN_CACHE_ROOT="$VROOT" LEAN_CACHE_OWNER=999999 "$CLI" verify 2>&1)" || rc=$?
check "ownership mismatch -> FAIL, exit 1"  "1" "$rc"
check "ownership mismatch flagged"          "yes" "$(grep -qi 'not owned by 999999' <<<"$out" && echo yes || echo no)"

# Violation 4: fileMode untracked on a package repo -> warn, not FAIL.
gitc "$VROOT/lakes/v9-1-0/packages/batteries" config --unset core.fileMode
rc=0; out="$(run_verify 2>&1)" || rc=$?
check "unset fileMode -> exit 0 (warn only)" "0" "$rc"
check "unset fileMode names the remedy"      "yes" "$(grep -qi 'fix-filemode' <<<"$out" && echo yes || echo no)"
gitc "$VROOT/lakes/v9-1-0/packages/batteries" config core.fileMode false

# Violation 5: an elan toolchain with no matching cache dir -> warn.
OELANSTUB="$TMP/oelanstub"; mkdir -p "$OELANSTUB"
cat > "$OELANSTUB/elan" <<'EL'
#!/usr/bin/env bash
case "$1 $2" in
  "toolchain list") printf 'leanprover/lean4:v9.1.0 (default)\nleanprover/lean4:v9.9.9\n' ;;
  *) exit 0 ;;
esac
EL
chmod +x "$OELANSTUB/elan"
rc=0; out="$(PATH="$OELANSTUB:$PATH" LEAN_CACHE_ROOT="$VROOT" "$CLI" verify 2>&1)" || rc=$?
check "orphan elan toolchain -> exit 0 (warn only)" "0" "$rc"
check "orphan elan toolchain flagged"               "yes" \
  "$(grep -qi 'orphan elan toolchain leanprover/lean4:v9.9.9' <<<"$out" && echo yes || echo no)"

# Violation 6: a cache dir with no matching elan toolchain -> warn.
NELANSTUB="$TMP/nelanstub"; mkdir -p "$NELANSTUB"
cat > "$NELANSTUB/elan" <<'EL'
#!/usr/bin/env bash
case "$1 $2" in
  "toolchain list") printf '' ;;
  *) exit 0 ;;
esac
EL
chmod +x "$NELANSTUB/elan"
rc=0; out="$(PATH="$NELANSTUB:$PATH" LEAN_CACHE_ROOT="$VROOT" "$CLI" verify 2>&1)" || rc=$?
check "orphan cache dir -> exit 0 (warn only)" "0" "$rc"
check "orphan cache dir flagged"               "yes" \
  "$(grep -qi 'orphan cache dir .*v9-1-0' <<<"$out" && echo yes || echo no)"

# Violation 7: install scratch older than a day -> warn; a fresh one is skipped
# (it may be an in-flight install). chmod go-w: mkdir honors the ambient umask
# (e.g. group-writable under umask 002), which would otherwise trip check 2
# (permissions) and mask the scratch check this scenario targets.
mkdir -p "$VROOT/lakes/.build.v9-1-0.stale"; chmod go-w "$VROOT/lakes/.build.v9-1-0.stale"
touch -d '2 days ago' "$VROOT/lakes/.build.v9-1-0.stale"
rc=0; out="$(run_verify 2>&1)" || rc=$?
check "stale install scratch -> exit 0 (warn only)" "0" "$rc"
check "stale install scratch flagged"               "yes" \
  "$(grep -qi 'stale install scratch' <<<"$out" && echo yes || echo no)"
rm -rf "$VROOT/lakes/.build.v9-1-0.stale"

mkdir -p "$VROOT/lakes/.build.v9-1-0.fresh"; chmod go-w "$VROOT/lakes/.build.v9-1-0.fresh"
rc=0; out="$(run_verify 2>&1)" || rc=$?
check "fresh install scratch not flagged"    "0" "$rc"
check "fresh install scratch not flagged (2)" "no" \
  "$(grep -qi 'stale install scratch' <<<"$out" && echo yes || echo no)"
rm -rf "$VROOT/lakes/.build.v9-1-0.fresh"

check "verify logs a verify event"       "yes" "$(grep -q $'\tverify\t' "$evlog" 2>/dev/null && echo yes || echo no)"
check "verify event records the clean run" "1" "$(ev_field "$evlog" verify ok)"

echo "== fix-perms (hermetic) =="
# fix-perms re-normalizes a version tree's permissions — the remedy for verify's
# group/other-writable FAIL. OWNER == caller here (no sudo), so it runs in place.
# Plant a group-writable file, confirm verify FAILs, then fix-perms cleans it and
# verify goes green. run_verify/VROOT are still set up from the section above.
fpfile="$VROOT/lakes/v9-1-0/packages/mathlib/scripts/bench.txt"
mkdir -p "$(dirname "$fpfile")"; : > "$fpfile"; chmod g+w "$fpfile"
rc=0; out="$(run_verify 2>&1)" || rc=$?
check "drifted group-writable file -> verify FAIL" "1" "$rc"
check "verify FAIL names fix-perms as the remedy"  "yes" \
  "$(grep -qi 'fix-perms' <<<"$out" && echo yes || echo no)"

LEAN_CACHE_ROOT="$VROOT" "$CLI" fix-perms >/dev/null 2>&1
check "fix-perms cleared the group-writable bit" "no" \
  "$(find "$VROOT/lakes" ! -type l -perm -0020 -print -quit | grep -q . && echo yes || echo no)"
rc=0; out="$(run_verify 2>&1)" || rc=$?
check "verify green again after fix-perms"       "0" "$rc"

# A single-version fix-perms targets just that version; an unknown version errors.
chmod g+w "$fpfile"
LEAN_CACHE_ROOT="$VROOT" "$CLI" fix-perms v9.1.0 >/dev/null 2>&1
check "fix-perms <version> cleaned the named version" "no" \
  "$(find "$VROOT/lakes/v9-1-0" ! -type l -perm -0020 -print -quit | grep -q . && echo yes || echo no)"
rc=0; LEAN_CACHE_ROOT="$VROOT" "$CLI" fix-perms v9.9.9 >/dev/null 2>&1 || rc=$?
check "fix-perms of an uninstalled version fails"    "1" "$rc"
}

group_deploy() {
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
DROOT="$TMP/cache"; DBIN="$TMP/bin/lean-cache"; DCONF="$TMP/lean-cache.conf"
cat > "$DCONF" <<EOF
OWNER=$(id -un)
GROUP=$(id -gn)
ROOT=$DROOT
BIN=$DBIN
INSTALL_LAKE_SHIM=1
EOF

run_deploy() {
  LEAN_CACHE_CONF="$DCONF" \
    "$REPO_DIR/deploy.sh" >/dev/null 2>&1
}
echo "== deployment (hermetic) =="
rc=0; run_deploy || rc=$?
check "deploy exits 0"                              "0" "$rc"
check "deploy installs the complete CLI"            "yes" "$(cmp -s "$CLI" "$DBIN" && echo yes || echo no)"
check "deploy installs the complete lake shim"      "yes" "$(cmp -s "$REPO_DIR/bin/lake-shim" "$TMP/bin/lake" && echo yes || echo no)"
check "installed CLI is executable"                 "755" "$(mode "$DBIN")"
check "installed shim is executable"                "755" "$(mode "$TMP/bin/lake")"
check "deploy creates cache root with required mode" "2755" "$(mode "$DROOT")"
check "deploy creates lakes with required mode"     "2755" "$(mode "$DROOT/lakes")"
check "deploy creates elan with required mode"      "2755" "$(mode "$DROOT/elan")"
check "deploy creates log dir setgid+sticky"        "3775" "$(mode "$DROOT/log")"
check "deployed CLI reads the deployment config"    "$DROOT" \
  "$(LEAN_CACHE_CONF="$DCONF" "$DBIN" config | awk '$1=="root:"{print $2}')"
check "deploy provisions no cache versions"         "0" \
  "$(find "$DROOT/lakes" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')"

# A repeat must repair executable contents and modes without changing behavior.
printf 'damaged\n' >> "$DBIN"; chmod 0700 "$DBIN"
rc=0; run_deploy || rc=$?
check "deploy is safely rerunnable"                  "0" "$rc"
check "rerun repairs CLI contents"                   "yes" "$(cmp -s "$CLI" "$DBIN" && echo yes || echo no)"
check "rerun repairs CLI mode"                       "755" "$(mode "$DBIN")"

# Turning the shim off removes only our marked shim. A foreign executable in
# the same slot is never deleted.
printf 'INSTALL_LAKE_SHIM=0\n' >> "$DCONF"
run_deploy
check "disabling shim removes managed shim"          "no" "$([[ -e "$TMP/bin/lake" ]] && echo yes || echo no)"
printf '#!/usr/bin/env bash\necho foreign\n' > "$TMP/bin/lake"; chmod +x "$TMP/bin/lake"
run_deploy
check "disabling shim preserves foreign lake"       "foreign" "$("$TMP/bin/lake")"
printf 'INSTALL_LAKE_SHIM=1\n' >> "$DCONF"
rc=0; run_deploy || rc=$?
check "enabling shim over a foreign lake fails"     "1" "$rc"
check "enabling shim preserves foreign lake"        "foreign" "$("$TMP/bin/lake")"

# The owner guard must fire before creating any destination.
BADROOT="$TMP/bad-cache"; BADBIN="$TMP/bad-bin/lean-cache"
rc=0; LEAN_CACHE_CONF=/nonexistent LEAN_CACHE_OWNER=not-the-current-user \
  LEAN_CACHE_GROUP="$(id -gn)" LEAN_CACHE_ROOT="$BADROOT" LEAN_CACHE_BIN="$BADBIN" \
  "$REPO_DIR/deploy.sh" >/dev/null 2>&1 || rc=$?
check "deploy rejects the wrong owner"               "1" "$rc"
check "wrong-owner deploy writes nothing"            "no" "$([[ -e "$BADROOT" || -e "$BADBIN" ]] && echo yes || echo no)"
}

group_compat() {
new_cache
echo "== dependency compatibility (hermetic) =="
# A project shares a cached package only when its lake-manifest.json pins the
# cached revision and the package's shared dependencies are shared too. Lake
# updates a linked package whose revision differs in place, inside the cache.
linked() { [[ -L "$1/.lake/packages/$2" ]] && echo yes || echo no; }
swap_rev() { # swap_rev <manifest> <old> <new>
  sed "s|$2|$3|" "$1" > "$1.new" && mv "$1.new" "$1"
}
CACHE30="$TMP/cache/lakes/v4-30-0/packages"
ML30="$(cat "$CACHE30/mathlib/.git/HEAD")"; BT30="$(cat "$CACHE30/batteries/.git/HEAD")"
OTHER="$(printf '%040d' 7)"
CP="$TMP/compat"; new_lake_project "$CP" v4.30.0 A 'def a := 1'
"$CLI" use "$CP" >/dev/null 2>&1
check "matching manifest shares mathlib"   "yes" "$(linked "$CP" mathlib)"
check "matching manifest shares batteries" "yes" "$(linked "$CP" batteries)"

swap_rev "$CP/lake-manifest.json" "$ML30" "$OTHER"
gitc "$CP" commit -qam "move mathlib"
check "a commit moving the mathlib pin unshares mathlib" "no"  "$(linked "$CP" mathlib)"
check "batteries stays shared"                          "yes" "$(linked "$CP" batteries)"
out="$("$CLI" use "$CP" 2>&1)"
check "use reports mathlib with both revisions" "yes" \
  "$(grep mathlib <<<"$out" | grep "${OTHER:0:12}" | grep -q "${ML30:0:12}" && echo yes || echo no)"
st="$("$CLI" status "$CP" 2>&1)"
check "status lists batteries as a linkable package" "yes" "$(grep -q '^  batteries ' <<<"$st" && echo yes || echo no)"
check "status reports mathlib with both revisions" "yes" \
  "$(grep mathlib <<<"$st" | grep "${OTHER:0:12}" | grep -q "${ML30:0:12}" && echo yes || echo no)"

swap_rev "$CP/lake-manifest.json" "$OTHER" "$ML30"
swap_rev "$CP/lake-manifest.json" "$BT30" "$OTHER"
"$CLI" use "$CP" >/dev/null 2>&1
check "an unshared dependency unshares its dependent" "no" "$(linked "$CP" mathlib)"
check "the mismatched dependency is unshared"         "no" "$(linked "$CP" batteries)"

swap_rev "$CP/lake-manifest.json" "$OTHER" "$BT30"
"$CLI" use "$CP" >/dev/null 2>&1
check "control: restored manifest shares mathlib again" "yes" "$(linked "$CP" mathlib)"
swap_rev "$CP/lake-manifest.json" "example.invalid/mathlib" "example.invalid/fork/mathlib"
out="$("$CLI" use "$CP" 2>&1)"
check "the cached revision under another URL is unshared" "no" "$(linked "$CP" mathlib)"
check "use reports mathlib with both URLs" "yes" \
  "$(grep mathlib <<<"$out" | grep 'example.invalid/fork/mathlib' | grep -q "'https://example.invalid/mathlib'" && echo yes || echo no)"
swap_rev "$CP/lake-manifest.json" "example.invalid/fork/mathlib" "example.invalid/mathlib"
rm "$CP/lake-manifest.json"
"$CLI" use "$CP" >/dev/null 2>&1
check "no manifest: mathlib unshared"   "no" "$(linked "$CP" mathlib)"
check "no manifest: batteries unshared" "no" "$(linked "$CP" batteries)"

gitq "$CP" checkout -q -- lake-manifest.json
mkdir -p "$CP/.lake/packages/mathlib"; : > "$CP/.lake/packages/mathlib/own"
"$CLI" use "$CP" >/dev/null 2>&1
check "a project-local package directory is kept (cmd_use's real-directory check)" "yes" \
  "$([[ -f "$CP/.lake/packages/mathlib/own" ]] && echo yes || echo no)"
}

group_seal() {
new_cache
echo "== sealed package trees (hermetic) =="
# Installed packages are read-only for their owner too, so a consumer's Lake,
# `lake exe cache get` or rm -rf through an overlay link cannot rewrite them.
SSTUB="$TMP/sstub"; mkdir -p "$SSTUB"
printf '#!/usr/bin/env bash\nexit 0\n' > "$SSTUB/elan"
cat > "$SSTUB/lake" <<'LK'
#!/usr/bin/env bash
echo "lake $*" >> "${LAKE_LOG:-/dev/null}"
if [[ "$1 $2" == "update mathlib" ]]; then
  mkdir -p .lake/packages/mathlib/.lake/build/lib
  printf '%s' "${OLEAN_CONTENT:-OLE}" > .lake/packages/mathlib/.lake/build/lib/M.olean
  git -C .lake/packages/mathlib init -q
  printf 'src\n' > .lake/packages/mathlib/Mathlib.lean
  git -C .lake/packages/mathlib add Mathlib.lean
  git -C .lake/packages/mathlib -c user.name=t -c user.email=t@t commit -qm v
  git -C .lake/packages/mathlib checkout -q --detach
  git -C .lake/packages/mathlib remote add origin https://example.invalid/mathlib
fi
exit 0
LK
chmod +x "$SSTUB/elan" "$SSTUB/lake"; write_git_stub "$SSTUB"
SPK="$TMP/cache/lakes/v4-61-0/packages"
PATH="$SSTUB:$PATH" LAKE_LOG="$TMP/i61.log" "$CLI" install 4.61.0 >/dev/null 2>&1
check "install publishes the version" "yes" "$(has_dir "$SPK/mathlib")"
check "control: a fresh install runs lake" "yes" "$(grep -q '^lake update' "$TMP/i61.log" && echo yes || echo no)"
check "installed tree has no owner-writable path" "" "$(find "$SPK" -perm -0200 -print -quit)"
check "install untracks file modes in the sealed repo" "false" \
  "$(git -C "$SPK/mathlib" config --get core.fileMode)"
if [[ "$(id -u)" -ne 0 ]]; then
  SP="$TMP/sealproj"; new_lake_project "$SP" v4.61.0 A 'def a := 1'
  "$CLI" use "$SP" >/dev/null 2>&1
  check "control: the project links the sealed mathlib" "$SPK/mathlib" "$(readlink "$SP/.lake/packages/mathlib")"
  rm -rf "$SP/.lake/packages/mathlib/" 2>/dev/null || true
  check "rm -rf through the overlay link leaves the cache (seal_packages)" "OLE" \
    "$(cat "$SPK/mathlib/.lake/build/lib/M.olean" 2>/dev/null)"
else
  note "skip: root bypasses file modes"
fi
rc=0; PATH="$SSTUB:$PATH" OLEAN_CONTENT=NEW "$CLI" install --force 4.61.0 >/dev/null 2>&1 || rc=$?
check "install --force replaces a sealed tree" "0:NEW" "$rc:$(cat "$SPK/mathlib/.lake/build/lib/M.olean")"
check "install --force leaves no scratch" "0" \
  "$(find "$TMP/cache/lakes/v4-61-0" -maxdepth 1 -name '.packages.*' | wc -l | tr -d ' ')"
check "replacement tree is sealed" "" "$(find "$SPK" -perm -0200 -print -quit)"
chmod u+w "$SPK/mathlib/.git" "$SPK/mathlib/.git/config"
git -C "$SPK/mathlib" config --unset core.fileMode
chmod u-w "$SPK/mathlib/.git" "$SPK/mathlib/.git/config"
"$CLI" fix-filemode >/dev/null 2>&1
check "fix-filemode works on a sealed repo" "false" "$(git -C "$SPK/mathlib" config --get core.fileMode)"
check "fix-filemode leaves the repo sealed" "" "$(find "$SPK/mathlib/.git" "$SPK/mathlib/.git/config" -maxdepth 0 -perm -0200 -print)"
chmod -R u+w "$SPK/mathlib/.lake"
"$CLI" fix-perms 4.61.0 >/dev/null 2>&1
check "fix-perms re-seals a version" "" "$(find "$SPK" -perm -0200 -print -quit)"
PATH="$SSTUB:$PATH" "$CLI" uninstall 4.61.0 >/dev/null 2>&1
check "uninstall removes a sealed tree" "no" "$(has_dir "$TMP/cache/lakes/v4-61-0")"

mkdir -p "$TMP/cache/lakes"
exec 7>"$TMP/cache/lakes/.v4-62-0.lock"; flock 7
mkfifo "$TMP/inst.fifo"; : > "$TMP/i62.log"
( PATH="$SSTUB:$PATH" LEAN_CACHE_LOCK_WAIT=600 LAKE_LOG="$TMP/i62.log" \
    "$CLI" install 4.62.0 > "$TMP/inst.fifo" 2>&1 7>&- ) &
ipid=$!
exec 6<"$TMP/inst.fifo"
while IFS= read -r line <&6; do [[ "$line" == *"waiting for lock"* ]] && break; done
mkdir -p "$TMP/cache/lakes/v4-62-0/packages/mathlib"
flock -u 7; exec 7>&-
cat <&6 >/dev/null; exec 6<&-
rc=0; wait "$ipid" || rc=$?
check "a waiting install succeeds"                "0" "$rc"
check "a waiting install reuses the finished tree (cmd_install's post-lock recheck)" "0" "$(grep -c '^lake' "$TMP/i62.log")"
}

group_unuse() {
new_cache
echo "== unuse and core.hooksPath (hermetic) =="
UP="$TMP/unuse"; new_hooked_project "$UP"
H="$UP/.git/hooks"
printf '#!/bin/sh\nexit 0\n' > "$H/pre-commit"
mkdir -p "$UP/.lake/packages/extra"
check "control: use linked mathlib" "v4-30-0" "$(live_slug "$UP")"
check "control: use installed the post-checkout hook" "yes" "$([[ -e "$H/post-checkout" ]] && echo yes || echo no)"
"$CLI" unuse "$UP" >/dev/null 2>&1
check "unuse removes shared links"         "no"  "$([[ -L "$UP/.lake/packages/mathlib" ]] && echo yes || echo no)"
check "unuse keeps project-local packages" "yes" "$(has_dir "$UP/.lake/packages/extra")"
for h in post-checkout reference-transaction post-commit; do
  check "unuse removes the $h hook" "no" "$([[ -e "$H/$h" ]] && echo yes || echo no)"
done
check "unuse leaves a foreign hook" "yes" "$([[ -e "$H/pre-commit" ]] && echo yes || echo no)"

HP="$TMP/hookspath"; new_lake_project "$HP" v4.30.0 A 'def a := 1'
gitq "$HP" config core.hooksPath .githooks
"$CLI" use "$HP" >/dev/null 2>&1
check "use writes no hook into core.hooksPath (install_hooks' hooksPath guard)" "no" "$([[ -e "$HP/.githooks" ]] && echo yes || echo no)"
check "use writes no hook into .git/hooks"     "no" "$([[ -e "$HP/.git/hooks/post-checkout" ]] && echo yes || echo no)"
check "use still overlays with core.hooksPath set" "v4-30-0" "$(live_slug "$HP")"
}

group_extra() {
new_cache
echo "== extra packages (hermetic) =="
XSTUB="$TMP/xstub"; mkdir -p "$XSTUB"
printf '#!/usr/bin/env bash\nexit 0\n' > "$XSTUB/elan"
# Every fabricated mathlib has the same commit, so one extra package's manifest
# can pin the mathlib of every release here.
cat > "$XSTUB/lake" <<'LK'
#!/usr/bin/env bash
echo "lake $* in ${PWD##*/}" >> "$LAKE_LOG"
if [[ "$1 $2" == "update mathlib" ]]; then
  mkdir -p .lake/packages/mathlib/.lake/build/lib; cd .lake/packages/mathlib
  echo OLE > .lake/build/lib/M.olean
  export GIT_AUTHOR_DATE='2026-01-01T00:00:00Z' GIT_COMMITTER_DATE='2026-01-01T00:00:00Z'
  git init -q; printf '.lake/\n' > .gitignore; git add .gitignore
  git -c user.name=t -c user.email=t@t commit -qm v; git checkout -q --detach
  git remote add origin https://example.invalid/mathlib
elif [[ "$*" == build ]]; then
  [[ -f .lake/packages/mathlib/.lake/build/lib/M.olean ]] || exit 1
  mkdir -p .lake/build/lib; echo EXTRA > .lake/build/lib/X.olean
  exit "${EXTRA_RC:-0}"
fi
exit 0
LK
chmod +x "$XSTUB/elan" "$XSTUB/lake"; write_git_stub "$XSTUB"
xcli() { PATH="$XSTUB:$PATH" LAKE_LOG="$TMP/x.log" "$CLI" "$@" >/dev/null 2>&1; }
XL="$TMP/cache/lakes"; XP="$XL/v4-70-0/packages"
xcli install 4.70.0

XU="$TMP/upstream"; mkdir -p "$XU"; gitq "$XU" init -q
xtag() { # xtag <version> <mathlib rev>: release the extra package for a version
  printf 'leanprover/lean4:v%s\n' "$1" > "$XU/lean-toolchain"
  printf '{"packages": [{"url": "https://example.invalid/mathlib", "type": "git", "rev": "%s", "name": "mathlib"}], "name": "extra"}\n' "$2" > "$XU/lake-manifest.json"
  gitq "$XU" add -A; gitq "$XU" commit -qm "v$1"; gitq "$XU" tag "v$1"
}
ML="$(cat "$XP/mathlib/.git/HEAD")"
xtag 4.70.0 "$ML"; xtag 4.71.0 "$ML"; xtag 4.31.0 "$ML"; xtag 4.73.0 "$ML"
gitq "$XU" branch v4.73.0

: > "$TMP/x.log"; before="$(inode "$XP/mathlib")"
rc=0; xcli add-package 4.70.0 "$XU" || rc=$?
check "add-package publishes the tag's checkout with its build" "0:$(gitq "$XU" rev-parse 'v4.70.0^{commit}'):EXTRA" \
  "$rc:$(cat "$XP/extra/.git/HEAD"):$(cat "$XP/extra/.lake/build/lib/X.olean")"
check "add-package only builds the package"          "lake build in extra" "$(cat "$TMP/x.log")"
check "add-package keeps the cached mathlib"         "$before:$ML" "$(inode "$XP/mathlib"):$(cat "$XP/mathlib/.git/HEAD")"
check "add-package leaves the tree sealed"           "" "$(find "$XP" -perm -0200 -print -quit)"
check "add-package leaves no scratch"                "" "$(find "$XL" -name '.build.*' -print -quit)"
XC="$TMP/xproj"; new_lake_project "$XC" v4.70.0 A 'def a := 1'
printf '{"packages": [{"url": "https://example.invalid/mathlib", "type": "git", "rev": "%s", "name": "mathlib"}, {"url": "%s", "type": "git", "rev": "%s", "name": "extra"}], "name": "p"}\n' \
  "$ML" "$XU" "$(cat "$XP/extra/.git/HEAD")" > "$XC/lake-manifest.json"
xcli use "$XC"
check "use links the added package"                  "$XP/extra" "$(readlink "$XC/.lake/packages/extra")"

rc=0; xcli install --force 4.70.0 || rc=$?
check "install --force keeps the package"            "0:no:yes" \
  "$rc:$([[ "$(inode "$XP/mathlib")" == "$before" ]] && echo yes || echo no):$(has_dir "$XP/extra/.lake/build")"
before="$(inode "$XP/mathlib")"
rc=0; EXTRA_RC=1 xcli install --force 4.70.0 || rc=$?
check "install --force keeps the old tree when the package fails to build" "1:$before:yes" \
  "$rc:$(inode "$XP/mathlib"):$(has_dir "$XP/extra")"

rc=0; xcli install 4.71.0 || rc=$?
check "a new release includes the package"           "0:yes" "$rc:$(has_dir "$XL/v4-71-0/packages/extra/.lake/build")"
rc=0; xcli install 4.72.0 || rc=$?
check "a release that the package has no tag for installs without it" "0:yes:no" \
  "$rc:$(has_dir "$XL/v4-72-0/packages/mathlib"):$(has_dir "$XL/v4-72-0/packages/extra")"
rc=0; xcli install 4.73.0 || rc=$?
check "a release whose package tag is also a branch installs without it" "0:yes:no" \
  "$rc:$(has_dir "$XL/v4-73-0/packages/mathlib"):$(has_dir "$XL/v4-73-0/packages/extra")"

: > "$TMP/x.log"
rc=0; xcli add-package 4.73.0 "$XU" || rc=$?
check "add-package refuses a tag that is also a branch" "1:no" "$rc:$(has_dir "$XL/v4-73-0/packages/extra")"
rc=0; xcli add-package 4.31.0 "$XU" || rc=$?
check "add-package refuses a package pinning another mathlib" "1:no" "$rc:$(has_dir "$XL/v4-31-0/packages/extra")"
check "a refused package runs no Lake code"          "" "$(cat "$TMP/x.log")"
}

# ------------------------------------------------------------------ runner ---
# Groups are hermetic, so they run concurrently; their output is buffered and
# replayed in declaration order so a parallel run reads like a serial one.
SUITES=(review_regressions static deploy compat seal extra unuse overlay_reset overlay_pick overlay_file overlay_hooks overlay_uninst multiproj hookmono pinnedroot elanwire elancmds install slots noflock seed commithint greenguard store hostslot policy runner sharing shim selfheal events verify)
# Deferred to the nightly tier: end-to-end round-trips whose core behaviour a
# fast-tier group already covers, and which the deploy gate should not pay for.
# No whole group currently qualifies; see the `if slow ...` cases for the
# nightly tier's single-case markers.
NIGHTLY_SUITES=()
if [[ "$RUN_SLOW" == 1 ]]; then SUITES+=(${NIGHTLY_SUITES[@]:+"${NIGHTLY_SUITES[@]}"}); fi
OUT="$(mktemp -d)"; trap 'rm -rf "$OUT"' EXIT
# Groups are dominated by process spawning and short git calls rather than by
# sustained CPU, so running them all at once beats capping at core count.
JOBS="${TEST_JOBS:-${#SUITES[@]}}"

run_group() { # run_group <name> — buffer the group's output, record its status
  local g="$1" rc=0
  ( group_"$g"; exit "$fail" ) > "$OUT/$g.log" 2>&1 || rc=$?
  printf '%s' "$rc" > "$OUT/$g.rc"
}

for g in "${SUITES[@]}"; do
  # bash 3.2 has no `wait -n` (wait for the next job to finish, whichever it
  # is); poll the running-job count instead.
  while (( $(jobs -rp | wc -l) >= JOBS )); do sleep 0.2; done
  run_group "$g" &
done
wait

for g in "${SUITES[@]}"; do
  cat "$OUT/$g.log"
  [[ "$(cat "$OUT/$g.rc")" == 0 ]] || fail=1
done

echo
if [[ "$RUN_SLOW" != 1 ]]; then
  skipped="$(cat "$OUT"/*.log | grep -c 'skip (nightly):' || true)"
  echo "nightly tier not run: ${#NIGHTLY_SUITES[@]} group(s), $skipped case(s) — MOONWELL_RUN_SLOW=1 runs them"
fi
if [[ "$fail" -eq 0 ]]; then echo "ALL TESTS PASSED"; else echo "TESTS FAILED"; fi
exit "$fail"

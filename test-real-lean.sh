#!/usr/bin/env bash
# Optional offline integration test. Pass an installed Lean toolchain directory.
# Runs real Lake/Lean with isolated HOME, cache and projects; downloads nothing.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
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
      exec "${_private_scratch[@]}" run -- bash "$SCRIPT_DIR/test-real-lean.sh" "$@"
  fi
  "${_private_scratch[@]}" verify
fi
unset _scratch_bin _scratch_py _private_scratch
CLI="$SCRIPT_DIR/bin/lean-cache"
TC="$(cd "${1:?usage: bash test-real-lean.sh /path/to/toolchain}" && pwd)"
[[ -x "$TC/bin/lake" && -x "$TC/bin/lean" ]] || exit 2
T="$(mktemp -d)"; trap 'chmod -R u+w "$T" 2>/dev/null; rm -rf "$T"' EXIT
export HOME="$T/home" LEAN_CACHE_CONF="$T/no-config" LEAN_CACHE_ROOT="$T/cache" \
  LEAN_CACHE_BUILDS="$T/builds" LEAN_CACHE_BUILD_SLOTS=0 \
  LEAN_CACHE_REAL_LAKE="$TC/bin/lake" PATH="$TC/bin:$PATH"
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
mkdir -p "$HOME" "$T/project/Proj"
P="$T/project"; Q="$T/sibling"
version="$(lean --version)"; version="${version#Lean (version }"; version="${version%%,*}"
printf 'leanprover/lean4:v%s\n' "$version" > "$P/lean-toolchain"
printf '.lake/\n' > "$P/.gitignore"
printf 'name = "p"\ndefaultTargets = ["Proj"]\n[[lean_lib]]\nname = "Proj"\n' > "$P/lakefile.toml"
printf 'def value : Nat := 1\n' > "$P/Proj/A.lean"
printf 'import Proj.A\nexample : value = 1 := rfl\n' > "$P/Proj.lean"
git -C "$P" init -q
git -C "$P" add .
git -C "$P" -c user.name=test -c user.email=test@example.com commit -qm init
# Lake generates its manifest on first build. Commit it before publishing.
(cd "$P" && "$TC/bin/lake" build)
git -C "$P" add lake-manifest.json
git -C "$P" -c user.name=test -c user.email=test@example.com commit -qm manifest
"$CLI" publish-build "$P"
store_olean="$(find "$LEAN_CACHE_BUILDS" -path '*/lib/lean/Proj/A.olean' -print)"
[[ -f "$store_olean" ]]
cp "$store_olean" "$T/original.olean"
git -C "$P" -c core.hooksPath=/dev/null worktree add -q "$Q" HEAD
"$CLI" seed-build "$Q"
[[ "$store_olean" -ef "$Q/.lake/build/lib/lean/Proj/A.olean" ]]
"$CLI" build --wait "$Q"
# Rebuilding a seeded olean must replace its inode, not modify the store.
printf 'def value : Nat := 2\n' > "$Q/Proj/A.lean"
printf 'import Proj.A\nexample : value = 2 := rfl\n' > "$Q/Proj.lean"
"$CLI" build --wait "$Q"
[[ ! "$store_olean" -ef "$Q/.lake/build/lib/lean/Proj/A.olean" ]]
cmp "$store_olean" "$T/original.olean"
# A source error after seeding must not replay as a successful build.
printf 'import Proj.A\nexample : value = 3 := rfl\n' > "$Q/Proj.lean"
if "$CLI" build --wait "$Q"; then
  echo 'FAIL: invalid proof passed after seeding' >&2; exit 1
fi
# Shared packages: a project pinning the cached revision shares it and builds
# without writing to the cache; a project pinning another revision, or the
# same revision under another URL, gets its own clone and leaves the cache
# untouched. The dependency is a local git repo, so nothing is downloaded.
g() { git -C "$1" -c user.name=test -c user.email=test@example.com "${@:2}"; }
U="$T/upstream-dep"; mkdir -p "$U"
printf 'name = "dep"\n[[lean_lib]]\nname = "Dep"\n' > "$U/lakefile.toml"
cp "$P/lean-toolchain" "$U/"
printf 'def depVal : Nat := 1\n' > "$U/Dep.lean"
g "$U" init -q; g "$U" add -A; g "$U" commit -qm A; A="$(g "$U" rev-parse HEAD)"
printf 'def depVal : Nat := 2\n' > "$U/Dep.lean"; g "$U" commit -qam B; B="$(g "$U" rev-parse HEAD)"
slug="v${version//./-}"; SH="$LEAN_CACHE_ROOT/lakes/$slug/packages"
mkdir -p "$SH"; git clone -q "$U" "$SH/dep"; g "$SH/dep" checkout -q --detach "$A"
(cd "$SH/dep" && "$TC/bin/lake" build Dep)
"$CLI" fix-perms "$version"
[[ -z "$(find "$SH" -perm -0200 -print -quit)" ]]
consumer() { # consumer <dir> <url> <rev> <expected depVal>
  mkdir -p "$1"
  printf 'name = "c"\ndefaultTargets = ["C"]\n[[lean_lib]]\nname = "C"\n[[require]]\nname = "dep"\ngit = "%s"\nrev = "%s"\n' "$2" "$3" > "$1/lakefile.toml"
  cp "$P/lean-toolchain" "$1/"; printf '.lake/\n' > "$1/.gitignore"
  printf 'import Dep\nexample : depVal = %s := rfl\n' "$4" > "$1/C.lean"
  (cd "$1" && "$TC/bin/lake" update >/dev/null 2>&1); rm -rf "$1/.lake"
  g "$1" init -q; g "$1" add -A; g "$1" commit -qm init
}
touch "$T/before-consumers"
consumer "$T/c-match" "$U" "$A" 1
"$CLI" use "$T/c-match"
[[ -L "$T/c-match/.lake/packages/dep" ]]
"$CLI" build --wait "$T/c-match"
consumer "$T/c-rev" "$U" "$B" 2
"$CLI" use "$T/c-rev"
[[ ! -L "$T/c-rev/.lake/packages/dep" ]]
"$CLI" build --wait "$T/c-rev"
consumer "$T/c-url" "file://$U" "$A" 1
"$CLI" use "$T/c-url"
[[ ! -L "$T/c-url/.lake/packages/dep" ]]
"$CLI" build --wait "$T/c-url"
[[ "$(g "$SH/dep" rev-parse HEAD)" == "$A" ]]
[[ -z "$(find "$SH" -newer "$T/before-consumers" -print -quit)" ]]
echo 'REAL LEAN TEST PASSED' 

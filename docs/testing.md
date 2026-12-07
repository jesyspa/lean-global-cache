# Testing

Read this before you add a case to `test.sh` or change how long it runs.
`test.sh` is the stub suite: it replaces `lake` with a stub and needs no
network. `test-real-lean.sh` builds with a real Lean toolchain.

## Where it runs

Both scripts need only bash, git, python3 and coreutils, and CI
(`.github/workflows/ci.yml`) runs both on Linux. On a host where the bots
deployment library is installed (found through `BOTS_HOST_SOURCE_ROOT`,
`BOTS_LIB` or its default path), both re-run themselves inside that library's
private scratch directory; elsewhere they run directly.

## Tiers

`test.sh` runs the push tier by default, which is what CI and deploys run. `BOTS_RUN_SLOW=1 ./test.sh` adds the nightly tier for full
coverage. The push tier ends by saying how many cases it deferred.

Two markers put a case in the nightly tier:

- A whole group: add its name to `NIGHTLY_SUITES` instead of `SUITES`.
- A single case: wrap it in `if slow "<description>"; then ... fi`.

Defer a case only when its end-to-end run through the CLI is slow and a
push-tier case already covers the same behaviour, so that the nightly case
guards a variant and never the core path.

## Groups

Every section of the suite is a group function (`group_<name>`), listed in
`SUITES`. The runner executes groups concurrently, buffers each one's output, and
replays it in declaration order, so a parallel run reads like a serial one.
`TEST_JOBS=1 ./test.sh` runs one group at a time when a failure needs untangling.

A group is hermetic. `new_cache` gives it its own cache root, build store, `HOME`
and build-slot lock dir, so no group can observe another's state — or the
host's real cache, or its build slots. It also sets `LEAN_CACHE_LOCK_WAIT=0`, so
a contended lock fails at once; a case that tests waiting sets it back and
orders its steps on the waiter's `waiting for lock` line. A new group calls `new_cache`
first, then builds every fixture it needs; sharing a fixture across groups is
what makes them serial again.

## Fixtures

`new_lake_project`, `new_hooked_project` and `new_policy_projects` build the
standard project shapes; `write_lake_stub` writes the stub `lake` that stands in
for every build. No case runs a real Lean build or touches the network.

`pin` writes a project's `lean-toolchain` and a `lake-manifest.json` that pins
the revisions the fixture cache holds; `mkpkg` makes a cached package a
detached git checkout with its own manifest. Package trees `install` seals are
read-only, so cleanup makes them writable before removing them.

`gitc` runs git with the lean-cache-managed hooks live; `gitq` disables them.
Fixture plumbing goes through `gitq` — a commit or checkout in a `use`d repo
re-enters the CLI through the hooks, which costs more than the git call itself.
Use `gitc` where the hook firing is the thing under test.

## Real Lean integration

Run `bash test-real-lean.sh /path/to/installed/toolchain` to exercise a real
Lake build without downloads. The script isolates HOME, the cache, and both
worktrees. It checks warm replay, hardlinked olean replacement during an edit,
store immutability, and rejection of an invalid proof after seeding. It then
builds three projects against a sealed cached dependency: one pinning the
cached revision shares it, and two pinning another revision or URL get their
own clones, with the cache unchanged. The dependency is a local git
repository, so the script needs no network.

The stub suite emulates BSD stat and missing `sha1sum`/`flock` to cover the
portable helpers. This does not replace running on native macOS.

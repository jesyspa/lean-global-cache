# Design

Read this before changing `bin/lean-cache`, or to judge what its safety rests
on. [README.md](README.md) covers usage, configuration and user-visible
limitations.

## Problem

`ROOT` holds one package tree per Mathlib release (`lakes/<slug>/packages/`)
and, on a shared host, the Lean toolchains (`elan/`). A group-writable cache that
every user writes into fails in two ways:

1. **Clobbering.** `lake update`, `git checkout` or `lake exe cache get` inside a
   shared package checkout changes it for everyone.
2. **Permissions.** Files belong to whoever published them, under that session's
   umask, so one restrictive umask makes a version unreadable to everyone else.

## Model: single writer

One user, the configured `OWNER`, owns and mutates the package cache. By default
`OWNER` is the current user and no sudo is involved. A shared host names a
dedicated user, and the other users only read.

The CLI resolves its settings itself so that it installs as one file.
`lib/config.sh` repeats that resolution for `deploy.sh` and the admin scripts;
keep the two in sync. Their defaults for `BIN` differ: the CLI uses its own path,
`lib/config.sh` uses `~/.local/bin/lean-cache`.

`install` and `fix-perms` force `umask 022` and *seal* package trees
(`seal_packages`): `u=rX,go=rX` on every file and directory, plus setgid on
directories. Sealing makes readability independent of the caller's umask and
makes the tree read-only to `OWNER` too, so the owner's own project build cannot
rewrite it through an overlay link. The version directory above a tree stays
owner-writable, so that `install --force` and `uninstall` can replace the tree.
Code that removes a sealed tree must call `unseal_tree` first.

Sealing guards against accidents only: a process running as `OWNER` can `chmod`
the tree back, and root ignores modes. Users who share a Unix account can modify
each other's worktrees and build store.

`admin/migrate-ownership.sh` is the one-time root step that brings an existing
tree under this model. It gives it to `OWNER`, strips ACLs and removes
group/other write. It also deletes the versions listed in its `DROP` array, so
read that list before running it.

### Security boundary on shared hosts

Read this when granting sudo access or changing code that runs as the owner. The
privileged identity is the cache `OWNER`; the CLI never asks to run as root.

`require_owner` re-execs the installed `BIN` with `sudo -u "$OWNER"` for these
commands. It adds `-n` unless stdin is a terminal, so where sudo needs a password it
asks a person for it and fails at once for an agent or script. When the caller is
already `OWNER` it only changes directory to `/`:

| Command | Work done as `OWNER` |
|---|---|
| `install` | install a toolchain, run Mathlib's Lake code, publish packages |
| `add-package` | run the named package's Lake code, publish it, record its URL |
| `uninstall` | remove packages and toolchain |
| `set-default-toolchain` | write elan's default toolchain |
| `fix-filemode` | change Git configuration in cached repositories |
| `fix-perms` | re-seal package trees |

Other commands run as the caller, and `use` runs `install` when the version is
missing. An `install` of a version that is already present returns before it needs
`OWNER`, unless `--force` is given. The host's sudo policy decides who may act as
`OWNER`; this repository installs no sudo rule.

**Required invariant:** a caller's `PATH`, environment, version argument or
writable log path must not select code that runs as `OWNER`. This holds only if
unprivileged users cannot replace any of the following: the installed CLI and its
parent directories, the config file, the owner's shell and Git configuration, the
command search directories (including `$ELAN_HOME/bin`), the toolchains,
Mathlib's release code, `lakes/extra-packages`, and the release code of the
packages it lists. The config file is shell code. The owner account and
administrators are inside the trust boundary; consuming projects are outside it.

Controls and their limits:

- **Environment.** The host's sudo policy must set `env_reset` and `secure_path`.
  The script uses `#!/bin/bash`, resets `PATH` when `SUDO_USER`
  is set, and prepends `$ELAN_HOME/bin`. The re-exec changes directory to `/` and
  passes arguments but no environment overrides.
- **The `PATH` reset is not sufficient alone.** The script sources the config and
  runs `id` before it resets `PATH`. Without `secure_path`, a caller's `PATH`
  can choose the `id` that runs as `OWNER`.
- **Configuration provenance is unchecked.** The CLI does not check who can write
  the config file it sources. The sudo policy must keep caller variables from
  selecting the owner's config or search paths, so inspect local `env_keep` rules
  and the owner account's config when granting access.
- **`add-package` is the exception.** Its URL argument selects code that runs as
  `OWNER`, now and in later installs, so permission to run it as `OWNER` is
  permission to run anything as `OWNER`. A sudo rule that lets users run
  `install` without a password must not cover `add-package`. `rev_is_tag`
  applies to the package as it does to Mathlib, and the build uses that tag's
  commit even if a branch of the same name appears after the check.
- **Version argument.** `normalize_version` restricts its syntax, and
  `rev_is_tag` requires a tag in the fixed mathlib4 repository with no
  branch of the same name, because `lake update` runs that revision's lakefile.
  Lake resolves the name again afterwards, so the check does not pin a commit.
  Release tags and upstream code are trusted.
- **Event log.** `log_event` creates a missing file with noclobber and appends
  only to a regular, non-symlink file owned by the executing user. The check and
  the open are separate, so safety also depends on directory permissions. Log
  contents are parsed by `stats`, never executed.
- **Build-slot lock files.** `install` and `add-package` open them in a world-writable temporary
  directory as `OWNER`, and create a missing one with mode `0666`. Against a
  symlink planted at a free slot name this relies on the kernel's
  `fs.protected_symlinks`.
- **Self-update.** The timer that `admin/setup-standalone.sh` installs
  fast-forwards the owner's clone to the upstream `main`, runs its `test.sh` and
  then its `deploy.sh`, all as `OWNER`. Whoever can push to that branch controls what
  runs as `OWNER`.

These statements describe the code in this repository, not any host's active sudo
policy or file permissions.

### Why consumers only need to read

A project's `.lake/packages` links into the shared tree, and its own build goes
to its `.lake/build`. `lake update`, `cache get` and the dependency build happen
once, in `install` or `add-package`.

Lake does write into a package when the project's manifest disagrees with it. On
a revision mismatch it runs `git fetch` and `git checkout` in the package
directory, and on a URL mismatch it first deletes the directory's contents.
Through a link, that lands in the shared tree. So `use` links only packages the
manifest pins at the cached revision and URL, the git hooks re-plan when the
manifest changes, and sealing turns anything that slips through into a permission
error.

## Version normalization

`normalize_version` strips the toolchain prefix and `v`, expands `major.minor` to
`major.minor.0`, and rejects anything that is not then `X.Y.Z[-suffix]`. So a
version argument cannot carry a path or an option into a command run as `OWNER`.
It sets:

| Global | Example | Used for |
|---|---|---|
| `TCVER` | `v4.30.0` | display |
| `TOOLCHAIN` | `leanprover/lean4:v4.30.0` | elan, `lean-toolchain` |
| `REV` | `v4.30.0` | Mathlib git revision |
| `SLUG` | `v4-30-0` | cache directory name |

## `install`

`cmd_install` re-execs as `OWNER`, takes the version lock and then a host build
slot (see [Build slots](#build-slots)), and installs the toolchain if missing. It
builds in a scratch project under `lakes/`, on the destination's filesystem so
that publication is a rename. A second install of the same version waits for the
lock, then finds the version present and returns; `--force` rebuilds regardless.

In the scratch project:

1. `rev_is_tag` for Mathlib and for each URL in `lakes/extra-packages` (see
   [Extra packages](#extra-packages)), then `lake update mathlib`.
2. `lake exe cache get`. A nonzero exit is tolerated, because Lake's post-update
   hook may have fetched everything already.
3. Abort unless Mathlib oleans exist.
4. `lake build Mathlib`, plus `widgetJsAll` when ProofWidgets is present and
   `@importGraph/graph` when importGraph declares that target (`lake build
   --no-build` exits 0 or 3 for it). Lake would otherwise try to write these
   outputs, which `cache get` does not provide, into a read-only tree in a
   consumer project. A failure here is fatal.
5. `build_extra_package` for each extra package that has the tag.
6. `ignore_filemode`, because sealing flips exec bits and Git would report local
   changes. Then `seal_packages`, then the move into place.

Replacing an existing tree uses `mv --exchange` (coreutils 9.5 or later), so that
consumers never see the destination missing. Without it, two renames leave a
short window with no tree.

A nested install skips the slot when `LEAN_CACHE_BUILD_SLOT_HELD` is set. sudo's
`env_reset` drops that variable, so a re-execed install can queue behind its
caller's slot until `LEAN_CACHE_BUILD_WAIT` expires, then runs unserialized.

## Extra packages

`cmd_add_package` adds a package to an installed release under the version lock
and a build slot. `lakes/extra-packages` lists the URLs added so far, one per
line, for all releases; `install` reads it.

`build_extra_package` serves both commands. It clones the package's tag `REV`
and builds the clone as the root project, with the cached packages linked into
its `.lake/packages`. It never runs `lake update`: `plan_overlay` must be able to
link every git dependency in the package's own manifest, or the build is refused.
So Lake has nothing to fetch or check out, and the cached packages keep their
revisions. `add-package` also seals the installed tree before it builds.

The finished checkout is sealed in the scratch directory and moved into the
sealed `packages/`, whose top directory is writable only during that rename.

A package that the release already holds must survive `install --force`: if its
tag is gone or it does not build, the install fails and the old tree stays. For
any other release, `install` reports the package and publishes without it,
because every project on that release needs its Mathlib.

## `uninstall`

Under the version lock, `cmd_uninstall` removes the whole `lakes/<slug>`
directory, refusing if `OWNER` does not own it. When the cache owns its elan
(`ELAN_HOME` is `ROOT/elan`), it also removes the toolchain, unless that is
elan's default, because removing the default breaks elan. It warns that projects
pinning a removed toolchain no longer build; it cannot find them. In the caller's
own elan it leaves the toolchain and prints the command to remove it.

The packages and the toolchain are removed independently, so running it again
finishes a partial removal.

## Consumer overlay

`.lake/packages` is a real, project-owned directory holding one symlink per
shared package, whether from Mathlib's closure or added with `add-package`. Lake
clones packages outside the shared set next to the links, so
projects with extra dependencies never conflict in the shared tree.

`use` replaces a symlink at `.lake/packages` itself (or, with `--clean`, whatever
is there). It removes links into the current `$LAKES` that the plan does not
include, so a toolchain change repoints cleanly. A real directory under a package
name is the project's override and stays.

### Which packages are linked

`plan_overlay` links a cached package only when all of these hold:

- the project's `lake-manifest.json` has a git entry with that name, whose `rev`
  equals the cached checkout's HEAD and whose `url` equals its `origin`;
- every cached package it depends on, according to its own manifest, is linked
  too, applied until nothing changes, because it was built against those
  versions;
- the manifest's `packagesDir`, if given, is `.lake/packages`.

A project without a manifest links nothing. A project on another Mathlib commit
gets its own Mathlib and everything that depends on it, and can still share other
packages whose pins match.

After linking, `use` writes `.lake/lean-cache-overlay`: the shared directory and
a hash of the manifest. `refresh` compares this stamp with the current state to
decide whether to re-plan.

`unuse` removes the links, the stamp and lean-cache's hooks. The hooks are shared
by all worktrees of the repository, so removing them affects every one.

### Repos with several Lake projects

`is_lake_project` requires a `lean-toolchain` and a `lakefile.toml` or
`lakefile.lean` in the same directory. When a path fails it, `use` (without a
version), `unuse`, `refresh`, `seed-build`, `clean` and `publish-build` sweep for
projects beneath it (`find_lake_projects`: depth 6, skipping `.lake` and `.git`).
If there are none, they fall back to the path itself under each command's looser
check. A repository root often has a `lean-toolchain` for editors but no
lakefile; judging it by the pin alone would leave the real projects below without
an overlay. An explicit version names one target, so `use <version>` does not
sweep.

`run_on_subprojects` runs each project in a subshell, so a `die` ends only that
project. Its callers invoke it as `... || rc=$?`, which disables `set -e` inside:
commands whose failure must stop the work need an explicit `|| return 1`.

The sweep is one `find` per `refresh` on a non-project path, including from the
frequent `reference-transaction` hook.

### Toolchains and `~/.elan`

`ELAN_DIR` names the toolchain store if set. Otherwise a configured `ROOT` means
`ROOT/elan`, and the default personal cache uses the caller's `ELAN_HOME` or
`~/.elan`.

Bare `lean`, `lake` and editors look in `~/.elan`, so when the cache owns its
elan, `use` (not `refresh`) runs `wire_elan` to link `~/.elan` to it. A symlink
needs no shell configuration and also serves tools that ignore `PATH`.
`wire_elan` creates a missing link, and repoints one that dangles or targets the
`elan` directory of another lean-cache root (one with a `lakes/` sibling). It
never replaces a real directory or any other link, because that is the user's own
install. Consumers use the shared toolchains read-only, so an uncached toolchain
or `elan self update` fails until the owner installs it.

A temporary `LEAN_CACHE_ROOT` with an `elan/` directory counts as a lean-cache
root, so **anything that runs `use` against a temporary root must isolate `HOME`
too**, as `test.sh` does.

Outside a project, a shared `ELAN_HOME` has no default toolchain until
`set-default-toolchain` sets one. It requires an installed version, because
`elan default` would otherwise download one into the shared tree.

### Git hooks

The overlay must be re-planned whenever `lean-toolchain` or `lake-manifest.json`
changes: a stale link to a package the new manifest pins elsewhere lets Lake
check out that revision inside the shared tree. `use` installs three hooks in the
directory `git rev-parse --git-path hooks` names. With `core.hooksPath` set, that
directory belongs to something else, and `use` installs none.

- `post-checkout`, for branch and commit checkouts, not file checkouts.
- `reference-transaction`, the only stock hook that also fires on
  `git reset --hard` and `git cherry-pick`. It fires on nearly every ref update,
  so it exits unless a HEAD or local-branch update is `committed`.
- `post-commit`, which prints the publish reminder.

The first two run `lean-cache refresh` and discard its output and exit status.
`refresh` is cheap when the stamp matches, never installs a missing version, and
skips non-Lean directories. `use`, `unuse` and `refresh` set
`LEAN_CACHE_NO_HOOK`, which every hook honours, so they cannot recurse.

Hooks are stubs, so a CLI upgrade changes their behaviour without rewriting them.
`HOOK_SENTINEL` marks them; `hook_is_ours` also accepts a hook containing
`Re-establish the .lake/packages overlay`. `use` regenerates only hooks it owns.
lean-cache installs no `pre-push` hook, and `use` and `refresh` delete one that
carries its mark, so that no build stands between a commit and a push.

### Repairing a dangling overlay

`refresh` reads only the stamp, so it cannot see that a linked version was
uninstalled. `lean-cache build`, and so bare `lake build` through the shim, runs
`use` first when `overlay_broken` finds a dangling link into the cache.

Keep that condition narrow. `use` seeds, which replaces `.lake/build/{lib,ir}`
and would destroy the incremental state of an ordinary rebuild. A project with no
overlay is unprovisioned rather than broken, and is left alone.

## Build seeding

`.lake/build` is per worktree, so without help every fresh worktree builds the
whole project, even when a sibling has already built the same commit.

### The build store

```
<BUILDS>/<repo>-v2-<hash>/<commit-sha>/<slug>/{lib,ir,.seed-manifest,.last-used}
```

The hash covers the shared git directory and the project's path inside the
repository, so linked worktrees share entries and sibling projects do not. Build
files are mode `444`, directories `755`. The modification time of `.last-used`
is when a worktree last seeded from the entry.

The store is **per user**, unlike the package cache. Build snapshots are
reproducible and never mutated, and a separate cache owner could not read the
user's worktrees to publish them. `seed-build` refuses a store entry that the
caller does not own.

### `publish-build`

`cmd_publish_build` requires a clean tree (`tree_clean_for_build`: no tracked
changes and no untracked `.lean`, lakefile or toolchain file). It takes a build
slot even for a warm build (none with a build runner), runs `lake build`, and
stores the result with
`store_build`, which copies `lib` and `ir` to `$BUILDS/.incoming.*` without
holding the store lock. It checks HEAD and cleanliness again after the build and
after the copy. These checks do not isolate the build, so do not edit or build in
that worktree meanwhile.

It then takes the store lock exclusively and renames the snapshot into place. The
previous entry stays as `<slug>.old` until the rename succeeds;
`recover_build_store` restores it after an interrupted publish.

The manifest's `tree_clean` field records whether the build was **green**
(`lake build` exited 0). A failed build is still stored, since its olean and
trace pairs speed up the next build, but it never overwrites a green entry for
the same commit. `complete=0` marks a **partial** build, of chosen targets only.
It is never green, and only `lock_cold_commit` seeds from it: a worktree seeded
from it is still mostly cold, but would look warm to `is_cold_build`.

### Rotation

`prune_builds_under` keeps, per project and toolchain, the newest entry and the
newest green entry for as long as the store exists. Newest means publish time,
not git history. The green exception stops a run of failed work-in-progress
publishes from evicting the last build known to compile.

Any other entry stays only while it is among the `BUILD_KEEP_COUNT` (6) most
recently used of its project and toolchain, and was used in the last
`BUILD_KEEP_DAYS` (7) days. Publishing and seeding both count as use. So a
project holds at most `BUILD_KEEP_COUNT` + 2 entries per toolchain, however many
commits are built.

The order is by use because seeding needs an exact commit: worktrees keep
starting from a few base commits, while the build of an intermediate commit is
rarely used after the next one. Ordering by publish time would let a run of
intermediate commits evict the base that new worktrees start from.

Pruning holds the store lock exclusively and `seed-build` reads under the shared
lock, so no entry disappears while it is being copied.

It runs for one repository after `publish-build`, and for the whole store from
`prune-builds`, which also removes `.incoming.*` leftovers and `.building/` files
older than a day.
`use` runs `prune-builds` at most once a day, without waiting for the lock.

### `seed-build`

`use` and `refresh` call `cmd_seed_build`, so a checkout that lands on a
published commit seeds even when the overlay is current. `build` calls it for a
worktree without oleans. It acts only on an exact
match of commit and toolchain, in an entry the caller owns with no group- or
other-writable files.

It copies into a temporary directory under `.lake/build` while holding the store
lock in shared mode, then replaces `lib` and `ir`, so a failed copy leaves the
existing build intact. It replaces rather than merges: a reused worktree usually
carries a stale build, and keeping that forces the rebuild seeding exists to
avoid. A matching HEAD does not mean an unedited tree, but Lake's own freshness
checks rebuild whatever differs.

The two kinds of file must be treated differently:

- `*.olean` files are **hardlinked** from the store. They are most of the size,
  and `lean` replaces an olean with a new file rather than writing into it
  (`test-real-lean.sh` checks this). Across filesystems they are copied.
- Everything else (`.trace`, `.hash`, `.ilean`, `.c`, …) is **copied** writable.
  Lake rewrites these in place, so they must never be links into the store.

`clean` removes `.lake/build` and leaves the overlay. It does nothing off a Lake
project, so a script that recycles worktrees can always call it.

### Cold builds of one commit

Worktrees at the same commit often start a cold build together, and each would
compile the same modules. `lock_cold_commit` lets one of them build at a time. It
locks `$BUILDS/.building/<repo>.<commit>.<slug>.lock`, and a build that had to
wait seeds from the entry the holder stored. A holder that stored nothing leaves
the next waiter to build cold. Without `flock(1)` nothing waits.

`run_cold_build` stores the holder's result with `store_build`. The build is an
ordinary `lake build`, whose user may edit files while it runs, so `store_build`
also refuses the result if any tracked file was written since the build started.
A failure to store never fails the build. A worktree with uncommitted changes
waits and seeds too, but does not keep the lock, because its result cannot be
stored under the commit.

A cold build waits before it takes a slot or enters the build runner, so waiters
occupy neither. The wait has no limit: the kernel releases the lock when the
holder exits.

### No git operation builds

Commits are often intermediate states, and no git operation should pay for a
build it did not ask for. `post-commit` calls `commit-hint`, which prints a
reminder to publish when the commit touched `*.lean`.

## Build slots

Concurrent cold builds oversubscribe a machine so that all of them crawl. Most
builds are warm, and queueing those would only add delay, so the policy
(`run_build_policied`) queues **cold builds** only. A build is cold when
`.lake/build` holds no oleans and no stored build matches HEAD and the toolchain.

A slot is a `flock` on `lean-cache-build-slot.N.lock` in
`LEAN_CACHE_BUILD_LOCK_DIR`, else `TMPDIR`, else `/tmp`, so only processes that
resolve the same directory share slots. There are `LEAN_CACHE_BUILD_SLOTS` of
them (default 2; 0 disables the queue).

Queueing degrades rather than block work: after `LEAN_CACHE_BUILD_WAIT` seconds
(default 3600), or without `flock(1)`, the build runs unserialized with a note.
The holder keeps the slot on fd 8 until it exits and exports
`LEAN_CACHE_BUILD_SLOT_HELD`, so that child builds use it instead of deadlocking.
`install`, `add-package` and `publish-build` take slots too.

Under Linux's `fs.protected_regular`, opening another user's lock file in `/tmp`
with `O_CREAT` fails. `acquire_build_slot` therefore opens an existing lock
read-only, which `flock` accepts.

### Build runner

`BUILD_RUNNER` is a command prefix that replaces the slots, for a host with its
own job scheduler. `through_runner` puts it in front of every `lake build`, warm
ones included, since a scheduler can only account for the builds it sees. In
`install` those are the final Mathlib build and the builds of extra packages; the
downloads before them run directly.

- The runner sees plain `lake build` arguments and the project as its current
  directory, without git's hook variables, so it can recognize repeated builds.
- It gets `CLAUDE_BASH_MODE=background` when `LEAN_CACHE_FORCE_WAIT` is set.
- It gets `LEAN_CACHE_BUILD_SLOT_HELD`, so a build inside the build runs directly
  instead of waiting for its parent.
- Exit codes 75 and 125–127 mean that lake did not run. `publish-build` then
  stores nothing, and on 75 `build` prints the command to run in the background.

The foreground rule below still applies to cold builds, because a runner that
starts a build at once does not make it shorter.

### Cold builds in a foreground agent call

Claude Code kills a foreground Bash call that exceeds its timeout, which a cold
build easily does. `in_bounded_foreground` decides whether a call is exposed:

| `CLAUDE_BASH_MODE` | `CLAUDECODE` | Treated as |
|---|---|---|
| `background` | any | unbounded: build |
| `foreground` | any | bounded: bail |
| unset | set | bounded: bail |
| unset | unset | terminal, cron, script: build |

Claude Code sets `CLAUDECODE`. `CLAUDE_BASH_MODE` has to come from the harness
setup, for example a hook that marks backgrounded calls. Treating an unmarked
call as foreground is the safe error: bailing costs a re-run, while a killed
build leaves a half-written `.lake/build`. The call's timeout is not read.

A bail prints the caller's command prefixed with `LEAN_CACHE_FORCE_WAIT=1`, so
that the printed command builds when it runs in the background or with a long
timeout, and exits `BUILD_BAIL_CODE` (75), distinct from a build failure. `--wait`, `LEAN_CACHE_FORCE_WAIT=1` or a slot already held
by a parent make the build run instead. `use` applies the same rule before
auto-installing a version; an explicit `install` never bails.

### The `lake` shim

`bin/lake-shim`, installed as `lake` ahead of the real one on `PATH`, makes bare
`lake build` follow this policy. It sends a command whose first argument is
`build` to `lean-cache build` and `exec`s the real `lake` for everything else,
including the language server. It finds the real `lake` as the first one on
`PATH` without the `LEAN_CACHE_LAKE_SHIM` marker (else `elan which lake`), and
passes it down in `LEAN_CACHE_REAL_LAKE` so the build cannot re-enter the shim.
The policy itself stays in the CLI.

`run_lake_build` unsets the `GIT_*` variables that git exports into hooks. Left
set in a linked worktree, they make the `git` processes Lake spawns inspect the
project's repository instead of the dependency's, so Lake concludes the
dependency URL changed and tries to re-clone into the read-only cache.

## Locks

| Lock | Mode | Holders | Wait, then fail |
|---|---|---|---|
| `lakes/.<slug>.lock` | exclusive | `install`, `add-package`, `uninstall` | 3600 s |
| `$BUILDS/.store.lock` | shared | `seed-build` | 300 s |
| `$BUILDS/.store.lock` | exclusive | `store_build`, pruning | 300 s |

`LEAN_CACHE_LOCK_WAIT` overrides both waits. These locks protect correctness, so
unlike build slots and the lock on a cold commit (fd 7) they fail rather than
degrade. They use fd 9: take them in a
subshell (as `cmd_seed_build`, `store_build` and `cmd_prune_builds` do) so
they are released on return. Background helpers must close fds 7, 8 and 9.

Without `flock(1)` a lock is a `mkdir` directory (`<lock>.d`), always exclusive
and removed by an `EXIT` trap, so **a new `EXIT` trap must call
`release_mutex`**. A killed holder leaves the directory behind. All concurrent
users of a cache must have the same lock mechanism.

## Event log

`stats` reports from it whether seeding and slots do anything in practice. Each
line is `epoch<TAB>user<TAB>event<TAB>key=value…`; values must contain no tabs or
newlines.

| Event | Fields | When |
|---|---|---|
| `install` | `slug secs ok forced` | an `EXIT` trap, set once the scratch project exists; earlier failures log nothing |
| `use` | `slug auto_install` | an overlay is built |
| `seed` | `hit repo commit slug` | seeding applies; `hit=0` means no stored build |
| `publish` | `repo commit slug green secs` | a build finishes publishing, or loses to a stored green one |
| `bail` | `where=build\|use\|runner` | exit 75 |
| `shared` | `wait` | a cold build waited for another worktree's build of its commit |
| `slot` | `wait outcome` | a cold build had to wait, or gave up and ran unserialized |
| `verify` | `fails warns ok` | each `verify` |

`stats` counts unknown event names too.

Each user writes only `$LOG_DIR/events.<user>.log`, so concurrent writers need no
lock. An install that re-execs logs as `OWNER`; the `use` that triggered it logs
as the caller. `deploy.sh` creates the directory with mode `3775` and group
`GROUP`: setgid so files inherit the group, sticky so members cannot remove each
other's. Members can still plant a symlink under another's file name, which the
kernel's symlink protection does not cover in a directory that is not
world-writable; hence the checks in `log_event`.

Logging is telemetry. `log_event` always succeeds and drops the event when it
cannot write, and nothing may depend on it.

## `verify`

`verify` re-checks what `install` establishes and nothing enforces afterwards. It
takes no lock and no privilege, and writes only its event-log line, so it is safe
to run from cron beside an install.

- **FAIL** (exit 1): a version without Mathlib oleans, a group- or
  other-writable path, or a path not owned by `OWNER`.
- **warn** (exit 0): an owner-writable package tree, `core.fileMode` unset,
  toolchains and version directories out of step, or install scratch older than
  a day (younger scratch may belong to a running install).

The checks on writability, ownership and toolchains include `ELAN_HOME` only when
the cache owns it. `fix-perms [version]` re-seals package trees. It leaves elan's
tree alone, because elan manages it and rewriting its modes is riskier than the
drift. `fix-filemode` sets `core.fileMode=false`.

## Deployment

`deploy.sh` runs as `OWNER`. It installs the CLI to `BIN` by rename, so a running
invocation never reads a half-written script. With `INSTALL_LAKE_SHIM=1` it
installs the shim beside it and fails rather than replace a different `lake`;
otherwise it removes a shim it finds there. It creates `ROOT`, `ROOT/lakes`,
`ROOT/elan` (mode `2755`) and `LOG_DIR`. It installs no Mathlib versions: `use`
does that on demand.

`MOONWELL_DEPLOY_OUT` is a hook for the maintainer's deployment system, which depends
on a private library. When set, `deploy.sh` calls that library and, for a `BIN`
in the system's shared binary directory, writes the executables to the output
directory for the system to publish. Leave it unset otherwise.

`admin/setup-standalone.sh` and its self-update run `deploy.sh` as `OWNER`.
Their `GROUP` is the owner's own group, so on such a host only `OWNER` can write
to the event log directory, and other users' events are not recorded.

`test.sh` uses stub `lake` and `elan` and no network; `test-real-lean.sh` checks
seeding and package sharing with a real toolchain. See
[docs/testing.md](docs/testing.md).

## Known limitations

User-facing ones are in
[README.md](README.md#platforms-and-limitations). In the implementation:

- `post-commit` does not sweep: in a repository of several Lake projects whose
  root has no `lean-toolchain`, commits print no publish reminder.

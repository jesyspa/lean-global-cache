# Design

## Problem

`ROOT` holds a per-version mathlib package cache (`lakes/<slug>/packages/`)
and, on a shared host, the Lean toolchains (`elan/`). A group-writable cache
that every agent writes into directly has two failure modes:

1. **Clobbering.** A bot running `lake update`, `git checkout`, or `lake exe
   cache get` inside the *shared* package checkouts mutates them for everyone:
   checking out the wrong mathlib rev corrupts the cache the others are using.
2. **Permission lottery.** Each version ends up owned by whoever published it,
   under whatever umask that session happened to have. A single publish under
   umask 077 leaves all ~8200 of a version's oleans mode 600 and the whole
   version unreadable to the rest of the group, repairable only by hand.

## Portability / configuration

The single-writer model is opt-in via configuration. `OWNER`, `GROUP`, `ROOT`,
`BIN`, and `INSTALL_LAKE_SHIM` are resolved at runtime with the precedence env
var > config file > built-in default. The config file is `LEAN_CACHE_CONF` if
set (used exclusively), else the first of `~/.config/lean-cache/lean-cache.conf`,
`/etc/lean-cache/lean-cache.conf`, or the legacy `/etc/lean-cache.conf`.

The built-in defaults target a **single-user host**: `OWNER` is the current
user, `ROOT` is `~/.local/share/lean-global-cache`, no config file is needed.
Because `require_owner` no-ops when the caller already IS `OWNER`, a single-user
host never invokes sudo and needs no sudoers rule or admin scripts.

A shared host sets e.g. `OWNER=hostbot GROUP=bots ROOT=/opt/bots/lean
BIN=/opt/bots/bin/lean-cache` in the config file. The admin scripts read the
same file so the sudoers rule always matches the CLI.

## Model: single writer

Exactly one user — the configured `OWNER` — owns and mutates the cache.
Every file is `OWNER`-owned and **not group-writable**. Other group members can
only read. This is enforced two ways:

- One-time root migration (`admin/migrate-ownership.sh`) takes ownership,
  strips the per-file ACLs, and removes group/other write.
- All mutation flows through the `lean-cache` CLI, which forces `umask 022` and
  seals every package tree it publishes: `u=rX,go=rX` on every file and
  directory, setgid on directories. The version directory above it stays
  owner-writable so `install --force` and `uninstall` can replace it. Sealing
  makes readability independent of the caller's umask. It also makes the
  shared tree read-only to its owner, so an owner's own project build cannot
  rewrite it through an overlay link either.

Sealing guards against accidents only. Any process running as `OWNER` can
`chmod` the tree back, and root ignores modes. Consumers running as other
users cannot write to it. Agents that share a Unix user are not isolated from
each other: each can modify the others' worktrees and build store.

### Security boundary on shared hosts

Use this section when granting sudo access or changing owner-side execution.
The privileged identity here is the cache `OWNER`, with that account's file
and execution permissions; the CLI does not request root execution.

`bin/lean-cache::require_owner` re-execs the installed `BIN` using
`sudo -n -u "$OWNER"` for these entry points:

| Command / entry point | Owner-side work |
|---|---|
| `install` / `cmd_install` | provision a toolchain, execute mathlib's Lake code, publish packages |
| `uninstall` / `cmd_uninstall` | remove packages and toolchain |
| `set-default-toolchain` / `cmd_set_default` | write elan's default toolchain setting |
| `fix-filemode` / `cmd_fix_filemode` | change cached repositories' Git configuration |
| `fix-perms` / `cmd_fix_perms` | normalize cached package permissions |

When the caller is already `OWNER`, `require_owner` returns without sudo.
Other commands run as the caller; `use` can invoke `install` when a pinned
version is missing. `admin/install-sudoers.sh` grants group members passwordless access to
the table's commands at the configured `BIN`. The separate
`admin/setup-standalone.sh` grants all local users access to `install`,
`uninstall`, and `fix-filemode`; its rule does not grant the other entries.

Required invariant: caller-controlled `PATH`, environment, revision arguments,
and writable log paths must not select code executed as `OWNER`. Trust the
installed CLI and its parent directories, owner-side shell configuration,
command search directories (including `$ROOT/elan/bin`), toolchains, and
mathlib release code only when unprivileged consumers cannot replace them.
Configuration is executable shell code. The owner account and administrators
are inside this trust boundary; consuming project code is outside it.

Source-verified controls and limits:

- Both sudoers generators pin the executable path and set `env_reset` and
  `secure_path`. `bin/lean-cache` uses `#!/bin/bash`, resets `PATH` when
  `SUDO_USER` is present, and prepends the shared elan bin directory. The
  re-exec changes directory to `/` and forwards command arguments without
  explicitly forwarding environment overrides.
- Config resolution at CLI startup sources a shell file and resolves `OWNER`,
  `GROUP`, and `ME` with external `id` calls before the CLI's `PATH` reset.
  Therefore that reset alone does not enforce the invariant: without the
  sudoers `secure_path`, an inherited caller `PATH` can select early `id`
  execution as `OWNER`. The generated rule supplies this protection; the CLI
  fallback is insufficient on its own.
- Owner-side config selection and environment overrides use the normal
  [configuration mechanism](README.md#configuration). The CLI does not
  independently check their provenance or permissions. Effective sudo policy
  must prevent caller overrides from selecting owner-side configuration or
  executable search paths; inspect local environment-preservation rules and
  the owner account's config as part of granting access.
- `normalize_version` restricts version syntax. Before `lake update`,
  `cmd_install` calls `mathlib_rev_is_tag` against the fixed mathlib4 URL,
  requiring a tag with no same-named branch. Lake then resolves that name;
  the check does not pin an immutable commit across the lookup and fetch.
  Release tags, upstream code, and owner-side Git configuration remain trusted.
- `log_event` treats telemetry as best-effort data: it creates a missing file
  with noclobber and appends only after checking that the path is a regular,
  non-symlink file owned by the executing user. These are pathname checks
  followed by a separate open, not an atomic guarantee against replacement.
  Safety depends on directory ownership and permissions preventing callers
  from replacing an accepted file or its parent directories. Log contents are
  read by `cmd_stats`, not executed.

These observations describe repository code, not an audit of a host's active
sudo policy, environment filtering, filesystem permissions, or upstream code.

### Why read-only is enough for consumers

A consuming project overlays its `.lake/packages` onto the shared
`lakes/<slug>/packages` (see "Consumer overlay" below). Lake reads mathlib's
prebuilt oleans from the shared tree but writes the project's *own* build
artifacts into the project-local `.lake/build`. Nothing in a normal consumer
build needs to write into the shared `packages/`. The operations that would
write there — `lake update`, `cache get!`, dependency rebuilds — happen once,
at install time, performed by the owner.

Lake does write into a linked package when the project's manifest disagrees
with it. `PackageEntry.materialize` compares the package's git HEAD with the
manifest revision; on a mismatch it runs `git fetch` and `git checkout` in the
package directory, and when the manifest URL differs it deletes the directory's
contents first. Through an overlay link those writes would land in the shared
tree. `use` therefore links only packages the manifest pins at the cached
revision (see "Consumer overlay"), and sealing turns any remaining attempt into
a permission error. `lake exe cache get` in an overlaid project finds the
shared oleans present and writes nothing to the shared tree.

## `install` internals

`lean-cache install <version>`:

1. Re-exec as `OWNER` if needed; `umask 022`; take the per-version lock and a
   host build slot (`acquire_build_slot`), so the replay build in step 7
   serializes with policied cold builds instead of thrashing alongside them. A
   nested install riding a parent's slot (`LEAN_CACHE_BUILD_SLOT_HELD`) skips
   re-acquiring, so a `use`-triggered auto-install inside a slotted build never
   deadlocks; the slot degrades to unserialized rather than blocking. A
   concurrent install of the same version waits for the lock
   (`LEAN_CACHE_LOCK_WAIT`, default 3600 seconds), then finds the version
   installed and returns.
2. `elan toolchain install leanprover/lean4:<version>` into `ELAN_HOME`.
3. Build in a temp project **on the same filesystem** as the destination (so
   the final move is atomic): a `lean-toolchain` pinned to the version and a
   `lakefile.toml` requiring `mathlib` at `rev = v<version>`.
4. `lake update mathlib` — resolves mathlib + its dependency closure (batteries,
   aesop, Qq, proofwidgets, importGraph, plausible, LeanSearchClient) into a
   flat `.lake/packages`.
5. `lake exe cache get` — downloads mathlib's prebuilt oleans (covers the whole
   dependency closure).
6. Integrity check: abort unless mathlib oleans are actually present.
7. Set `core.fileMode=false` in each package repository and seal the tree
   (sealing refreshes each repository's index so git sees no mode changes),
   then atomically move it into `lakes/<slug>/packages`. A `--force` rebuild finds the destination already populated and
   swaps the new tree in with `mv --exchange` (renameat2 `RENAME_EXCHANGE`,
   coreutils ≥9.5) — a single atomic swap, so a concurrent consumer never sees
   the destination missing or a dangling overlay through it — falling back to a
   two-mv sequence (with a brief absent window) where `--exchange` is
   unsupported.

Idempotent: a version that already exists is a no-op.

## `uninstall` internals

`lean-cache uninstall <version>`:

1. Re-exec as `OWNER` if needed and acquire the same version mutex as install.
2. Remove `lakes/<slug>/packages` if present (refusing if it's not
   owner-owned, same as `install`).
3. When the cache owns its elan (`ELAN_HOME` is `ROOT/elan`), remove the elan
   toolchain if present. A cache using the caller's own elan leaves the
   toolchain there, since other projects may use it, and prints the
   `elan toolchain uninstall` command. The default toolchain is also left
   alone in which case it's left alone (with a note): removing the
   default breaks `elan` for every other toolchain too. A project pinning the
   removed toolchain via `lean-toolchain` prints a warning, since `lean-cache`
   has no way to enumerate which projects pin it.

Each artifact (lake cache, toolchain) is removed independently and reported
separately, so a re-run on a half-removed version (e.g. lake cache already
gone, toolchain still lingering) finishes the job rather than early-returning.
It's a no-op only when neither artifact exists.

## Consumer overlay

`lean-cache use` does **not** make `.lake/packages` a single symlink to the
shared tree. Instead it builds an *overlay*: `.lake/packages` is a real
directory holding one symlink per shared package
(`.lake/packages/mathlib -> .../lakes/<slug>/packages/mathlib`, etc.). The
directory itself is project-owned and writable, so a project that requires
packages beyond mathlib's closure lets `lake` clone those in alongside the
symlinks; they live in the project, not the shared cache, so they never collide
with another project's revs. This was chosen over installing extras into the
shared cache precisely to avoid cross-project conflicts.

`use` is idempotent and version-aware:

- A legacy whole-directory symlink (or `--clean`) is replaced with a fresh
  overlay.
- Symlinks into any shared cache that the current plan does not include are
  removed, so a toolchain bump repoints cleanly and removed packages
  disappear.
- A package name the project provides as its own *real* directory is treated as
  an intentional override/extra and left untouched.

### Which packages are linked

`plan_overlay` reads the project's `lake-manifest.json` and links a cached
package only when:

- the manifest has a git entry with that name whose `rev` equals the cached
  checkout's HEAD and whose `url` equals the cached checkout's `origin` URL;
- every cached package it depends on (from that package's own
  `lake-manifest.json`) is linked too; a package whose cached dependency is
  not shared was built against a different dependency and is dropped, and the
  check repeats until nothing changes;
- the manifest's `packagesDir` is `.lake/packages`.

A project without a manifest links nothing. `use` prints each excluded package
with the reason, and `status` repeats it. Lake then clones the excluded
packages into the project's real `.lake/packages`, as it would without
lean-cache. The cache holds mathlib at the release tag matching the
toolchain, so a project on another mathlib commit links nothing.

After linking, `use` writes `.lake/lean-cache-overlay`, which records the
shared directory and a hash of the manifest. `refresh` compares it with the
current state to decide whether to re-plan.

`unuse` removes the links into the cache, the stamp and lean-cache's git
hooks, and leaves `.lake/build` and project-local packages alone. The project
then behaves like a stock Lake project.

### Repos with several Lake projects

`is_lake_project()` decides whether a path is a Lake project: it requires
`lakefile.toml` or `lakefile.lean` **and** `lean-toolchain` in the same
directory. That is the gate for whether `use` (with no version given),
`refresh`, `seed-build`, `clean`, and `publish-build` treat a path as a direct
target.

A path that fails the gate is swept instead. `find_lake_projects` looks
*beneath* it for directories that are Lake projects by the same strict check,
depth-limited (`-maxdepth 6`) and pruning `.lake` (a project's own dependency
checkouts, which would otherwise surface as spurious nested "projects") and
`.git`. `run_on_subprojects` re-invokes the command on each one found, in a
subshell per project so one project's `die` aborts only that project's sweep
entry, not the others. If the sweep finds nothing below the path either, each
command falls back to treating the path itself as the target on the strength
of its `lean-toolchain` alone, so a directory carrying only a pin and no
children still works.

The sweep is what makes a repo laid out as several independent Lake projects
(`examples/`, `homework/hw00/`, `homework/hw01/`) work without per-project
wiring, including the common shape where the root carries a `lean-toolchain`
pin — so bare `lean` and editor tooling at the root resolve *some* toolchain —
but no lakefile of its own. Judging that root by its pin alone would overlay
the root and leave the real projects below it with no overlay at all, and
opening one of those in an editor makes Lake clone mathlib and its whole
closure from the network instead of reading the shared cache (hundreds of MB;
666 MB for one observed subproject).

`use` skips the sweep whenever a version is given explicitly: a version names
one direct target, not "apply this version everywhere below." The
post-checkout and reference-transaction hook bodies call `lean-cache refresh`
unconditionally rather than guarding on a `lean-toolchain` at the root, so a
pin-less root reaches `refresh`'s own discovery instead of being skipped a
layer earlier.

Cost: a path that fails `is_lake_project` pays one bounded, `.lake`/`.git`-
pruned `find` per `refresh` invocation, including from the high-frequency
`reference-transaction` hook. A path that satisfies it is unaffected — that
check short-circuits before any discovery runs.

### Wiring elan to the shared toolchain

Which elan the cache uses depends on configuration. `ELAN_DIR`
(`LEAN_CACHE_ELAN_DIR`) names it explicitly. Otherwise a configured `ROOT`
(environment or config file) keeps toolchains in `ROOT/elan`, and the default
personal cache uses the caller's `ELAN_HOME` or `~/.elan`, so a machine with
Lean installed gains no second toolchain store. `use` wires `~/.elan` only
when the cache owns its elan (`ELAN_HOME` is `ROOT/elan`).

`lean-cache` runs its own `lean`/`lake` against the shared `ELAN_HOME`
(`ROOT/elan`), but bare `lean`/`lake` and the editor's Lean server resolve elan
the usual way — via `$HOME/.elan/bin` on `PATH`, or by looking straight at
`~/.elan` — and would otherwise miss the shared toolchain (or be shadowed by a
stale personal elan). So `use` makes `~/.elan` a **symlink to `ROOT/elan`**: no
shell-rc edits, and it also catches tools that hardcode `~/.elan` and ignore
`PATH`. The shared tree stays owner-only (`2755`), so a consumer runs its
toolchains read-only and cannot pollute it — the same read-only-is-enough
argument as the package overlay. In steady state (toolchain already cached and
pinned via `lean-toolchain`) elan never needs to write, so the read-only home is
transparent; an uncached toolchain or `self update` fails loudly, which is the
owner's job to resolve.

`wire_elan` creates a missing `~/.elan` link. It repoints an existing link
only when the link dangles or points at the `elan` directory of another
lean-cache root (a directory with a `lakes/` sibling), which is how `~/.elan`
follows a moved `ROOT`. It leaves a link to anything else, and a real
`~/.elan` directory, in place with a note: replacing a user's own install
needs their consent. `check-env` compares by `realpath`, so a symlinked
`~/.elan` reads as correctly wired and a genuine shadow is flagged.

A `LEAN_CACHE_ROOT` pointing at a temporary tree is a lean-cache root, so
`use` repoints `~/.elan` at it. Anything that runs `use` against a temporary
root must isolate `HOME` as well; `test.sh` exports a throwaway `HOME` before
its first `use` for this reason.

Inside a project the `lean-toolchain` file selects the toolchain, so wiring is
all a consumer needs. *Outside* any project, bare `lean`/`lake` fall back to
elan's default toolchain, which a fresh shared `ELAN_HOME` does not set — so they
error with "no default toolchain configured". `set-default-toolchain <version>`
sets it (owner-only, re-execs as `OWNER`, and requires the version already
installed so `elan default` cannot download an uncached toolchain into the shared
tree behind `install`'s back). It is optional: the cache is fully usable for
project work without a default.

### Keeping the overlay fresh across git operations

The overlay depends on `lean-toolchain` (which version's tree) and on
`lake-manifest.json` (which packages may be linked). A commit that changes
either needs the overlay re-planned: a stale link to a package the new
manifest pins elsewhere would let Lake check out the new revision inside the
shared tree. `use` installs git hooks that re-plan automatically. They all
funnel through `lean-cache refresh`, which compares the overlay stamp
(`.lake/lean-cache-overlay`: shared directory and manifest hash) with the
current state and runs `use` only on a difference. The check reads one small
file and hashes the manifest, so it is cheap enough to run on every ref
update.

Hooks go in the directory `git rev-parse --git-path hooks` names. With
`core.hooksPath` set, that directory belongs to whatever manages it, so `use`
installs no hooks and says so; the user can call `lean-cache refresh` from
their own hook. Three hooks are installed:

- **post-checkout** — `git checkout` / `switch` / `worktree add`.
- **reference-transaction** — the only stock hook that also fires on
  `git reset --hard` and `git cherry-pick`, which post-checkout never sees. It
  fires on nearly every ref update (and several times per operation), so the
  hook itself filters to the `committed` phase of a HEAD-or-local-branch update
  and otherwise exits immediately; `refresh`'s staleness check is the second
  cheap gate. Because it also covers rebase and `commit --amend` (both move a
  local branch), no separate `post-rewrite` hook is installed.
- **post-commit** — prints a reminder when a commit touches `*.lean` that the
  warm build can be published (see "Publishing a warm build"). Cheap: it exits
  after a single `diff-tree` when no `*.lean` changed, and honours
  `LEAN_CACHE_NO_COMMIT_HINT`.

The two overlay hooks no-op outside a Lean project and while the CLI is
mid-overlay (`LEAN_CACHE_NO_HOOK`), so they can never recurse through their own
ref updates.

### Self-healing a dangling overlay on build

`refresh`'s staleness check only reads the overlay stamp — it never checks
whether the links still resolve. That is enough for the version and manifest
changes it exists for, but it means a version
`uninstall`ed out from under a worktree that still points at it (or an overlay
otherwise mangled by hand) would look "current" to `refresh` forever, so the
hooks alone would never repair it. `lean-cache build` (and, via the shim, bare
`lake build`) covers that gap: before it calls the shared build policy, it
checks whether `.lake/packages` already holds an overlay and, if so, whether
any of its shared-cache symlinks has gone dangling (`overlay_broken`). Only
then does it re-run `use` to repair it; a healthy overlay costs one directory
scan and changes nothing. This makes a manual `lean-cache use` unnecessary to
recover from a broken overlay.

The check deliberately does **not** fire on a project with no overlay yet
(`.lake/packages` absent) — that's not "broken", it's "never provisioned",
and forcing one into existence on every cold build would both mis-provision a
project with no shared-cache dependency and, worse, risk masking the fact that
the hooks never ran. It also must never be unconditional: `use`'s own
`seed-build` replaces `.lake/build/{lib,ir}` when the worktree's HEAD matches
a stored build, which is exactly the incremental build state a plain `lake
build` must never disturb — so the repair is gated strictly on an actual
dangling symlink, never run on the common warm/incremental path.

## Project build seeding

`.lake/packages` (mathlib) is shared, but `.lake/build` — the project's own
oleans — is per-worktree. Every fresh worktree of a repo therefore cold-builds
the entire project cone from scratch, even when a byte-identical warm build
already exists in a sibling worktree at the same commit. On a large project that
is many minutes per worktree, and under multi-instance load (several worktrees
cold-building the same cone at once) it caused repeated long single-file
compiles and memory pressure. Seeding eliminates the redundant work.

### Store

A per-user store under `BUILDS` (default `~/.cache/lean-global-cache/builds`)
holds warm `.lake/build` trees keyed by (repo identity, project-relative path,
exact commit, toolchain slug):

```
<BUILDS>/<repo>-v2-<hash>/<full-commit-sha>/<slug>/{lib,ir,.seed-manifest}
```

`<repo>-v2-<hash>` contains the repository basename and a short hash of its
shared git directory's realpath plus the project's repository-relative path.
The same project in linked worktrees shares a key; sibling projects have
separate entries and retention groups. Only v2 keys are used for lookup. The store is **single-writer, owner-owned, read-only**: dirs
`755`, files `444`, owned by the publishing user.

Unlike the mathlib package cache, this store is **per-user**, not owned by a
fleet-wide cache owner. A project's `.lake/build` is reproducible and the
worktrees that share it belong to one user; the clobbering hazards that made the
package cache single-owner (`lake update` / `cache get` mutating shared
checkouts) do not apply to immutable content-addressed build snapshots. Keeping
it per-user also sidesteps a cross-user wrinkle: the publishing user's worktrees
are not readable by a different cache owner, so an owner-builds-it path would
have to rebuild from scratch. (`BUILDS` is configurable, so a shared
owner-owned store with an owner-path publish remains possible if ever needed.)

### `publish-build`

`lean-cache publish-build [path]` runs `lake build` to completion, then copies
`.lake/build/{lib,ir}` into a scratch directory `$BUILDS/.incoming.*` without
holding any lock. It checks HEAD and tree cleanliness before building, after
building, and after copying. A detected change refuses publication. These
checks are not an isolated build: callers must avoid concurrent source edits
and builds in the publishing worktree. It then takes the build-store lock
exclusively and renames the scratch directory into place. Pruning removes
scratch directories older than a day, which an interrupted publish leaves.

Replacement retains the previous entry in a `.old` directory until the new
entry is installed. Seeders cannot observe the rename interval because they
hold the same lock in shared mode. A failed rename restores the previous entry; seeding,
publishing, and pruning recover a backup left by an interrupted replacement.
The manifest records `published_at` for rotation.

The manifest also records `tree_clean`: 1 when `lake` exited 0 over a tree
carrying nothing that could make its build differ from a fresh checkout of HEAD
(no tracked changes, no untracked `.lean`/lakefile/toolchain files), 0 otherwise.
Only a `tree_clean=1` build attests that the *commit* compiles. A non-green build
is still stored — it is fine to seed from, since Lake re-elaborates anything whose
sources differ — but it never overwrites a stored green build of the same commit,
so an interrupted or failed rebuild cannot demote an entry already known green.

### Rotation

The store would otherwise grow unbounded as `main` advances. The policy: keep
the **newest build per (repo, project, toolchain) indefinitely** — that is "latest main",
the build fresh worktrees will actually seed from — plus the newest *green* build
per toolchain, so a stream of non-green WIP publishes cannot wash out the
attestation that a commit compiles; drop any *other* build published more than
`BUILD_KEEP_DAYS` (default 7) ago. "Latest" is defined by publish time rather
than git topology, which needs no repo access and matches the
workflow (you publish exactly when main advances, so the newest publish is latest
main). `publish-build` rotates the repo it just wrote; `lean-cache prune-builds
[--keep-days N]` applies the policy across the whole store and is safe to cron.

### `seed-build`

`lean-cache seed-build [path]` is called automatically at the end of `use` and
by `refresh` — so both overlay hooks (post-checkout and reference-transaction)
reach it, and a checkout that lands on a published commit seeds even when the
overlay is current. It seeds a worktree's `.lake/build` from the store
**only** when the worktree's HEAD exactly matches a stored build's commit **and**
the toolchain slug matches. On any mismatch — or no stored build — it seeds
nothing and lets the normal cold/incremental build run. It never approximates, so
project entries do not cross commit or toolchain boundaries. Lake still checks
source and dependency freshness when building; matching HEAD alone does not
imply an unmodified working tree.

When HEAD does match, seeding copies into a temporary directory under
`.lake/build` while holding the store lock in shared mode, so several
worktrees seed at once. Only after copying succeeds does
it replace local `lib`/`ir`, dropping orphan artifacts. A copy failure leaves
the existing local build intact. Callers must avoid concurrent builds in the
same worktree while seeding. It does
not preserve an existing build: the worktrees this targets are long-lived and
reused across tenants, so they typically carry a `.lake/build` from an earlier
commit, and preserving it is exactly what forces the full rebuild seeding exists
to avoid. Replacing is safe because the stored tree *is* the true full build of
this exact commit — and if the worktree's sources have since been edited, Lake's
own mtime/hash staleness check re-elaborates the changed modules regardless of
the seeded oleans, so the replacement cannot manufacture a false green.

Two artifact classes are handled differently:

- **`*.olean`** — hardlinked from the read-only store. They are large (the bulk
  of the disk), and `lean` always writes a rebuilt olean via unlink+create (a
  fresh inode), never in place — so a read-only hardlink to the shared store is
  safe: an in-worktree edit can't mutate the shared inode, and a rebuild simply
  replaces the link. The seed first verifies the store is owned by the caller
  and has no group/other-writable file, refusing to link out of a store it
  cannot vouch for.
- **everything else** (`.trace`, `.hash`, `.setup.json`, `.ilean`, `.c`, …) —
  copied as writable, worktree-owned files. Lake rewrites this bookkeeping *in
  place* when it rebuilds a module, so these must never be links back to the
  shared store.

The net effect: a fresh worktree at a stored commit replays the whole project in
seconds instead of cold-building it; editing one `.lean` file rebuilds exactly
that file's cone (its olean replaced with a fresh worktree-owned inode) and
nothing stale slips through.

### `clean`

`lean-cache clean [path]` removes a worktree's `.lake/build`, resetting it to a
cold state. It exists for long-lived worktrees that are recycled across tenants:
such a worktree carries a `.lake/build` from a previous tenant's commit, and the
recycler should `clean` it on handoff so the next tenant starts cold and seeds
cleanly. Seeding already *replaces* a stale build when HEAD lands on a stored
commit, so `clean` is belt-and-suspenders — it also covers the case where the
next checkout is a commit with no stored build, where there is nothing to seed
and the stale leftover would otherwise linger. It leaves `.lake/packages` (the
overlay) alone, since that is just symlinks the hooks refresh, and is a no-op off
a Lake project so a recycler can call it unconditionally.

## Transparent `lake` shim

Instances should run bare `lake build` and the LSP as on stock Lean and never
touch `lean-cache` commands or manage build timeouts. A transparent shim makes
that so. `deploy.sh` installs `bin/lake-shim` as `$(dirname BIN)/lake`. It
takes effect when that directory comes before the real `lake` on `PATH`.

The shim carries a `LEAN_CACHE_LAKE_SHIM` marker and resolves the real `lake` as
the first `lake` on PATH without that marker (falling back to the active elan
toolchain's `lake`), so it never execs itself. Any subcommand other than `build`
— and the LSP's `lake setup-file`/`serve`/… — `exec`s the real lake untouched,
so only full builds are ever policied. `lake build` delegates to `lean-cache
build`, handing down the resolved real-lake path (`LEAN_CACHE_REAL_LAKE`) so the
build underneath never re-enters the shim and recurses. Keeping the policy in the
CLI — the shim is a thin stub, like the git hooks — means one home for it and one
place a fix lands. `lean-cache`'s own `run_lake_build` resolves the real lake the
same way, so a `lake build` it spawns (`publish-build`, `lean-cache build`) also
skips the shim.

## Host-wide build serialization

Concurrent full `lake build`s from several sessions oversubscribe the host —
four cold builds on six cores drive load to ~20 and stretch a 10-line check to
24 minutes — and every build crawls instead of a few finishing fast. But
most builds are *warm* — a fresh worktree seeded from the store, or an
incremental rebuild after an edit — and serializing those would add pointless
queueing to the common, cheap case. So the policy serializes **only cold/full
builds** (the ones that actually thrash), classified cheaply (milliseconds): a
build is cold when no stored warm build matches HEAD **and** `.lake/build` holds
no oleans; anything else is warm. Warm builds run immediately, foreground, with
no slot — indistinguishable from a plain `lake build`. The classification reuses
the exact-(commit, slug) match `seed-build` already computes.

A cold/full build takes a **host build slot** first: one of
`LEAN_CACHE_BUILD_SLOTS` (default 2) world-openable lock files under `/tmp`
(`flock` on `lean-cache-build-slot.N.lock`), so at most that many heavy builds
run at once, each with real parallelism. Serialization degrades, it never blocks
work: a process that cannot get a slot within `LEAN_CACHE_BUILD_WAIT` seconds
(default 3600) — or cannot use the lock files at all — proceeds unserialized with
a note. Waiting and building both emit periodic progress lines, so a session
watching a silent pipe can tell a minutes-long build from a hang. The slot is
held (fd 8) until the process exits; a child build inherits
`LEAN_CACHE_BUILD_SLOT_HELD` and rides the parent's slot rather than deadlocking
on it. `LEAN_CACHE_BUILD_SLOTS=0` disables serialization.

Correctness locks: install and uninstall of a version take
`lakes/.<slug>.lock` exclusively. Seeding takes `$BUILDS/.store.lock` shared;
publishing and pruning take it exclusively. A contended lock prints `waiting
for lock` and waits up to `LEAN_CACHE_LOCK_WAIT` seconds (3600 for the
version lock, 300 for the store), then fails. `use`'s opportunistic prune does
not wait. Without `flock(1)`, build slots run unserialized with a warning, and
the correctness locks are atomic `mkdir` directories (`<lock>.d`), exclusive
for every caller. Directory locks are removed on normal exit. A killed holder
can leave one behind; remove it only after confirming no operation still holds
it. Keep the available lock backend consistent across concurrent invocations.

### Foreground bail on a cold build

A cold/full build takes minutes and cannot finish inside a bounded foreground
tool call — the harness terminates a foreground Bash call that exceeds its
timeout (default ~2 min, max 10) rather than letting it run on or flipping it to
the background.

Which regime a call is in is read from a pair of environment variables, by
`in_bounded_foreground`. The harness stamps `CLAUDE_BASH_MODE=background` onto
backgrounded Bash calls only — stamping every call would echo every command body
back into the session transcript, which the model then pays for twice — and it
exports `CLAUDECODE=1` into every Bash call it launches. So:

| `CLAUDE_BASH_MODE` | `CLAUDECODE` | regime |
| --- | --- | --- |
| `background` | either | background: no guillotine, block to completion |
| unset | set | **foreground**: bounded, bail |
| unset | unset | not a harness shell (human terminal, cron, nested script): no guillotine, block |

Reading unstamped-under-`CLAUDECODE` as foreground is the conservative side of
that ambiguity: a session whose stamping hook is missing or has failed open
bails with re-run instructions rather than being killed mid-build. An explicit
`CLAUDE_BASH_MODE=foreground` is still honoured, so the predicate is correct
against a harness that stamps both directions as well as one that stamps only
background.

The policy reads that regime for a cold build:

- **force-wait** (`LEAN_CACHE_FORCE_WAIT=1`, or `--wait` on `lean-cache build`) —
  acquire a slot and build to completion regardless of regime. This is what
  `publish-build` sets internally, since it must complete synchronously before it
  can snapshot the result.
- **bounded foreground** — do **not** build: print the exact command to re-run
  (backgrounded, so the model is woken on completion, or with a 10-minute
  timeout) and exit a distinct code (75, so a caller can tell "re-run me
  backgrounded" from a build failure). Bailing fast beats being killed mid-build
  with a half-written `.lake/build`.
- **anything else** — acquire a slot and build to completion (the
  wake-on-completion path).

A build already riding a parent's slot (`LEAN_CACHE_BUILD_SLOT_HELD`) short-
circuits all of this and completes in place — the parent already committed to
building, so a nested build must finish, never bail. `lean-cache build` is an
explicit alias for the same policy, useful where the shim is not installed or
where `--wait` is wanted (it maps to force-wait).

`use`'s auto-install applies the same foreground bail. `lean-cache use` on a
not-yet-installed version otherwise launches a multi-minute cold install, which
a bounded foreground call would kill mid-build; so in a bounded foreground call
(and without `LEAN_CACHE_FORCE_WAIT` or a held parent slot) `use` does not start
the install — it prints the `lean-cache install <version>` command to run
backgrounded / with a long timeout and exits `BUILD_BAIL_CODE`. Every other
regime, force-wait, a held slot, and an explicit `lean-cache install` all
proceed to install. The git-hook path (`refresh`) never reaches this — it no-ops
on an uninstalled version rather than provisioning — so a checkout can't trip
the bail either.

Every hook is a thin stub: it does the cheap guards and then `exec`s the CLI
(`refresh`, `commit-hint`), where the actual logic lives. Keeping it in the CLI
rather than inlined in the hook means a fix reaches every already-installed
worktree the moment the CLI is upgraded — no hook regeneration.

`run_lake_build` runs `lake build` with git's hook-injected environment scrubbed
(`env -u GIT_DIR -u GIT_WORK_TREE …`), so a build started from inside a git hook
in a *linked worktree* behaves like a plain interactive one. git exports
`GIT_DIR`/`GIT_WORK_TREE` into its hooks; without scrubbing, the `git` processes
Lake spawns to validate each dependency inherit them and resolve against the
superproject's git dir instead of the package's own checkout. Lake reads back the
superproject's remote URL, decides the package URL "has changed", and tries to
re-clone it — which fails hard against a read-only cache symlink and would
silently re-clone every dependency otherwise. Only the `lake build` is run in the
scrubbed environment; the CLI's own git plumbing stays on the superproject.

Each hook carries a sentinel comment line. Re-running `use` regenerates the
hooks it owns — and upgrades a pre-sentinel legacy `post-checkout` hook in
place — but never overwrites a hook some other tool installed.

The `pre-push` slot is actively kept clear: `use` and `refresh` delete a hook
there that carries our sentinel, and leave a foreign one alone. `refresh` does it
on its cheap path too, so ordinary checkout traffic clears a worktree without
waiting for an explicit `use`. Nothing lean-cache installs stands between a
commit and its push; a build is never the price of pushing.

## Publishing a warm build

Publishing is **explicit**: `lean-cache publish-build` when you want this
worktree's build available to its siblings. Nothing publishes on your behalf, so
no git operation ever pays for a build it didn't ask for.

Commit *reminds*. The `post-commit` hook delegates to `lean-cache commit-hint`,
which prints a one-line note when the commit touched `*.lean`. A reminder rather
than an action, because commit fires on intermediate and WIP states: auto-
publishing there would rebuild repeatedly for commits no one seeds from, and
store partial or non-compiling builds. The note lands at the moment you can judge
whether this commit is worth storing — typically when a branch advances, which is
also when a sibling worktree is most likely to want to seed from it.

## Event log

The warm-build machinery makes strong performance claims — seeding replays a
build in seconds, slots keep cold builds from thrashing the host — with no way to
see whether any of it fires in practice. An append-only event log closes that
gap: `stats` turns it into a seed hit rate, build durations, and slot-wait
counts.

### What is logged

Each event is one tab-separated line —
`epoch<TAB>user<TAB>event<TAB>key=value<TAB>…` — appended to the acting user's
file. The whole set:

- `install` — `slug secs ok forced`. Emitted from an EXIT trap, so a failed
  install (any `die` on the path) still records `ok=0`.
- `use` — `slug auto_install`. `auto_install=1` marks a `use` that provisioned
  the version on first touch.
- `seed` — `hit repo commit slug`. `hit=1` when a stored build matched the
  worktree's exact (commit, slug) and was seeded; `hit=0` when seeding was
  applicable (valid commit+toolchain) but the store held no match. The two
  together are the seed hit rate.
- `publish` — `repo commit slug green secs`.
- `bail` — `where=build|use`, the foreground exit-75 paths that decline to start
  a multi-minute build inside a bounded foreground call.
- `slot` — `wait outcome=acquired|unserialized`, logged only when a cold build
  actually waited for a slot or degraded to unserialized; the instant-acquire
  common case logs nothing.

Attribution follows who acts. `install` re-execs as OWNER, so its event lands in
OWNER's file — correct, OWNER did the build. `use`'s auto-install *trigger* is
logged as the calling user (its own file), while the install it spawns logs
separately as OWNER: the two events attribute the two distinct actors.

### One writer per file

The log dir is shared like the cache, but the file name embeds the writer
(`events.<user>.log`), so every file has exactly one writer. This preserves the
single-writer model that governs the rest of the tree — no file is ever written
by two users — without a lock: concurrent writers touch disjoint files.
Because any group member can create files in the dir, a user could plant
`events.<other>.log` as a symlink before `<other>` first logs. The kernel's
symlink protection does not cover it, since the dir is not world-writable.
`log_event` therefore creates its file with noclobber and appends only to a
regular file it owns.
`deploy.sh` provisions the dir mode `3775` (setgid so files inherit `$GROUP`,
sticky so a group member cannot remove another's file), the first real consumer
of the `GROUP` setting. On a single-user host the dir sits under the user's own
`$ROOT` and the modes are moot. `stats` only reads, and reads every file it can,
so it needs no privilege and no coordination.

### Never break work

Logging is telemetry, not function: it must never fail or slow a build, a hook,
or a push. `log_event` builds the whole line first, then writes it with a single
`>>`; every step is guarded and the helper always returns 0, so a missing or
unwritable log dir, a full disk, or a `date`/`id` that somehow fails just drops
the event silently. Nothing downstream branches on a log write, and no caller
checks its result — the event log can degrade to writing nothing and every other
guarantee in this document still holds.

## `verify`

The event log measures whether the warm-build machinery fires; `verify`
measures whether the cache's own invariants still hold. It re-checks, over the
whole configured cache, everything `install` establishes at write time but
nothing enforces afterward: mathlib oleans present per version, no group- or
other-writable path (the single-writer invariant itself), sealed package trees
(an owner-writable path is a warning), everything owned by `OWNER`,
`core.fileMode=false` on every package repo, elan toolchains and
`lakes/<slug>` dirs in sync in both directions when the cache owns its elan,
and no `.build.*`/
`.packages.incoming.*`/`.packages.old.*` scratch left over from an install
interrupted mid-flight (a fresh one is skipped — it may be a live install).

It is deliberately report-only: unprivileged, takes no lock, and never writes
under the cache, so it can run from cron on any group member's account without
a sudoers rule and without racing a concurrent `install`. Output mirrors
`check-env`'s `ok`/`warn`/`FAIL` lines — a FAIL is a broken invariant a
consumer's build will hit (missing oleans, a writable path); a warn is drift
that degrades ergonomics or signals a half-finished operation (fileMode noise,
an orphaned toolchain/cache-dir pair, stale scratch) without breaking a build
outright. Exit code follows: 0 clean or warnings-only, 1 on any FAIL, so a cron
wrapper can page on the exit code alone. It ends with a `verify` event
(`fails=N warns=N ok=0/1`) in the same log `stats` reads, so a FAIL streak is
visible there too.

The writable-path FAIL and the unsealed warning have one remedy:
`lean-cache fix-perms [version]` re-seals the lake cache (one version or all)
as OWNER; verify's FAIL line names it. It covers `$LAKES` only — elan owns `$ELAN_HOME` and normalizing that
tree wholesale is riskier than the drift is worth. Owner-only, so it re-execs
via the same sudoers rule as `install`/`fix-filemode`.

## Version normalization

A version string is reduced to four canonical forms:

| form        | example                      | used for                |
|-------------|------------------------------|-------------------------|
| `TCVER`     | `v4.30.0`                    | display                 |
| `TOOLCHAIN` | `leanprover/lean4:v4.30.0`   | elan / `lean-toolchain` |
| `REV`       | `v4.30.0`                    | mathlib git rev         |
| `SLUG`      | `v4-30-0`                    | cache directory name    |

Bare `major.minor` is expanded to `major.minor.0`; everything else is taken
verbatim, including `-rcN` suffixes. Inputs that are not `vX.Y.Z[-suffix]` are
rejected — this is also what keeps the sudoers wildcard safe.

## Deployment

`deploy.sh` runs as `OWNER`. On a hostbot handler deployment with `BIN` under
`/opt/bots/bin`, it writes the scripts into `$BOTS_DEPLOY_OUT/bin` for the
handler to publish under substrate's
[host-stage deployment contract](https://github.com/jesyspa-bots/substrate/blob/main/docs/substrate/library-release.md#host-stage-generations).
The handler owns the live shared-bin entries. For standalone installation,
see [Install](README.md#install).

The deployment steps are:

1. installs `bin/lean-cache` to `BIN` (redirected to the handler output when applicable),
2. when `INSTALL_LAKE_SHIM=1`, installs the transparent `lake` shim
   (`bin/lake-shim`) beside the CLI as `lake`, and fails rather than replace a
   `lake` there that is not the shim,
3. ensures `ROOT/{lakes,elan}` exist `2755`,
4. ensures the event-log dir (`LOG_DIR`, default `ROOT/log`) exists `3775`
   (setgid+sticky, group `GROUP`), so any group member writes its own
   `events.<user>.log` but cannot remove another's.

It provisions no versions. Which versions a host holds is host state, and the
cache tree already records it: `lakes/<slug>/packages/` exists for exactly the
installed ones and `lean-cache list` reports them. `use` installs a project's
pinned toolchain the first time it is needed; pruning is manual via
`uninstall`.

`test.sh` runs first in an isolated worktree, against a stub `lake` and a stub
`elan`: version resolution and validation, config resolution and its parity with
`lib/config.sh`, the overlay/hooks scenarios, multi-project discovery, build
seeding, the warm/cold build policy, `slots`, the opportunistic prune on `use`,
the `lake` shim, store rotation and retention, the event log and `stats`,
`verify` and `fix-perms`, manifest-gated linking, sealing, lock sharing and
waiting, `unuse`, and elan wiring. It touches neither the real cache nor the
network, and runs without substrate (as in CI) as well as under it.
`test-real-lean.sh` repeats the build-reuse and package-sharing checks with a
real toolchain.

The suite is split into hermetic groups run in parallel, and into a push tier
(what this deploy gate pays for) and a nightly tier. See `docs/testing.md` for
both, and for how to add a case to either.

`publish-build` / `seed-build` are not part of `deploy.sh`: they are per-user,
per-project operations a bot runs in its own worktrees, not a host-level deploy
step.

## Known limitations / open points

- **commit-hint is not multi-project aware.** `use`, `refresh`, `seed-build`,
  `publish-build`, and `clean` all fall back to sweeping the Lake projects
  beneath a non-project path (see "Repos with several Lake projects" above), but
  `post-commit`/`commit-hint` still checks only the repo root
  (`$root/lean-toolchain`) and no-ops entirely when it isn't a project, so a
  commit touching such a project's `*.lean` prints no publish reminder.
- **Shared cache is the mathlib closure.** `install` provisions mathlib and its
  transitive dependencies. Packages beyond that closure are handled per-project
  by the consumer overlay (above), not added to the shared cache — so they
  cost a few project-local symlinks and a local clone, never a shared-tree
  conflict.
- **Release tags only.** The cache is keyed by toolchain and holds mathlib at
  the matching release tag. A project pinning another mathlib commit, or a
  dependency at another revision, gets its own clone of the affected packages
  (see "Which packages are linked").
- **Lake's artifact cache.** With `LAKE_ARTIFACT_CACHE=true` (or
  `enableArtifactCache`), Lake moves dependency artifacts into its cache and
  fails with `operation not permitted` on a shared tree owned by another
  user. The two cannot currently be combined on a shared host.
- **Seeding races a build in the same worktree.** A checkout hook seeds
  `.lake/build`; a `lake build` running in that worktree at the same moment
  can see a mix. One agent per worktree avoids it.
- **Disk.** Each version is ~7–9 GB. No automatic GC; `uninstall` is manual.
- **Build store rotation.** The warm-build store keeps the newest build per
  (repo, project, toolchain) indefinitely and drops other builds past `BUILD_KEEP_DAYS`
  (default 7), rotated after each `publish-build`, on demand via `prune-builds`,
  and opportunistically at the end of `use` (at most once a day, guarded by a
  `$BUILDS/.last-prune` stamp file) — so a repo that stops being published to
  still gets swept the next time anyone `use`s it, with no cron required. A
  store no one ever `use`s again (and that stopped being published to) still
  keeps its last build indefinitely; a cron `prune-builds` covers that
  edge case if wanted.
- **Toolchain removal.** When the cache owns its elan, `uninstall` removes both
  a version's lake cache and its elan toolchain, independently and idempotently — a re-run on a half-removed
  version finishes whichever side is left. It skips the toolchain (with a note)
  when it is elan's default, since removing that breaks elan, and warns that any
  project pinning the removed toolchain via `lean-toolchain` will no longer
  build; `lean-cache` cannot enumerate project pins, so that warning is a
  caution, not a check.

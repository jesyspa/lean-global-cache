# lean-global-cache

Lightweight shared Lean infrastructure for parallel development and agent
fleets. `lean-cache` keeps one read-only copy of Mathlib and its dependency
closure per Lean release, links it into every worktree that pins the same
revisions, and can seed a fresh worktree's own build from a sibling at the same
commit. It is two Bash scripts on top of stock elan, Lake and git; it does not
replace any of them.

## The problem

A Mathlib project needs Mathlib's sources and prebuilt oleans in
`.lake/packages`: about 7.5 GB per checkout for recent releases. Each new git worktree normally
clones Mathlib again and runs `lake exe cache get`. With several agents each
working in its own worktree, that cost is paid once per agent. Their first
builds of the project itself then start cold at the same moment and compete
for the same cores.

`lean-cache` makes those checkouts share one Mathlib, and keeps everything a
build writes inside the worktree.

| | Where it lives | Shared? |
|---|---|---|
| Mathlib and its dependencies (sources, oleans) | `<root>/lakes/<version>/packages/`, read-only | yes, by symlink, when the revisions match |
| Lean toolchains | your elan (personal cache) or `<root>/elan` (shared host) | yes, as elan already does |
| The project's own build (`.lake/build`) | each worktree | no; optionally seeded from a stored snapshot of the same commit |
| Packages that are not in the cache, or pinned at other revisions | each worktree, cloned by Lake | no |

## Quick start

You need bash, git and [elan](https://github.com/leanprover/elan). The project
must commit its `lake-manifest.json` and pin Mathlib to the release tag that
matches its `lean-toolchain` (for example `rev = "v4.30.0"` with
`leanprover/lean4:v4.30.0`).

```bash
install -m 0755 bin/lean-cache ~/.local/bin/lean-cache    # from a checkout of this repo
cd ~/src/my-mathlib-project
lean-cache use          # first run installs that Mathlib release (minutes, downloads)
lake build              # as usual
git worktree add ../my-mathlib-project-2 && cd ../my-mathlib-project-2
lake build              # the checkout hook already linked Mathlib here
lean-cache status       # what is shared, and why anything is not
```

`~/.local/bin` must be on your `PATH`. The cache goes to
`~/.local/share/lean-global-cache`. A personal cache uses your existing elan
and its toolchains, needs no config file, and never uses sudo.

## Compatibility and safety

**Dependencies.** `use` links a cached package only when the project's
`lake-manifest.json` pins exactly the revision the cache holds, from the same
git URL, and only when
every cached package it depends on is linked too. Otherwise it leaves the
package to Lake, which clones its own copy into the worktree as it would
without lean-cache, and `use` prints why. A project without a manifest shares
nothing. The cache is keyed by toolchain version and holds Mathlib at the
matching release tag, so a project tracking Mathlib `master` gets no sharing.
`refresh`, which the git hooks run, repeats the check whenever the toolchain
or the manifest changes.

Without this check, Lake updates a linked dependency whose revision differs
in place: it runs `git fetch` and `git checkout` inside the shared tree, and
when the URL differs too it deletes the package's contents through the
symlink.

**Isolation.** Installed package trees are read-only for everyone, including
their owner. A consumer's `lake update`, `lake exe cache get!`, or
`rm -rf .lake/packages/mathlib/` fails with a permission error instead of
changing what other worktrees see. Builds write only to the worktree's
`.lake/build`.

This protects against accidents, not against a hostile process. Any process
running as the cache owner can `chmod` the tree back, and root ignores the
modes. On a shared host the cache belongs to a dedicated user. Agents running
as other users then cannot modify it. Agents running as the same Unix user
are not isolated from each other's worktrees or from that user's build store.

**Build reuse.** `publish-build` stores a worktree's `.lake/build` keyed by
repository, project path, exact commit and toolchain. `seed-build`, which
`use` and the checkout hooks call, restores it only on an exact match. It
hardlinks `.olean` files from the read-only store and copies Lake's trace
files, so Lake's own hash checks still rebuild anything whose sources or
dependencies differ. The real-toolchain test (`test-real-lean.sh`) checks
that an edited module is rebuilt into a new file and that an invalid proof
still fails after seeding.

**Concurrency.** Installs of one version are serialized: a second `use` waits
for the first install and then reuses it. Seeding takes the store lock in
shared mode, so many worktrees can seed at once, while publishing and pruning
take it exclusively for a short rename. With `flock(1)` missing (stock macOS),
every lock is exclusive and cold builds are not serialized. An interrupted
install leaves only scratch directories, which the next install removes.

## When to use it

Use it when several checkouts of Mathlib projects on one machine pin the same
Mathlib release: agent fleets, many worktrees of one repository, or courses
with many student projects. Skip it when a project follows Mathlib `master`,
pins a Mathlib commit that is not a release tag, or uses a single checkout.
Skip it too when you need to modify Mathlib in place, or need isolation
between mutually untrusted processes running as the same user.

## How it compares

| Tool | What it shares | Compatibility check |
|---|---|---|
| Lake's artifact cache (`LAKE_ARTIFACT_CACHE`, `enableArtifactCache`) | Build outputs, content-addressed, per toolchain, across all workspaces. Each workspace still clones its dependencies' sources. Experimental and off by default. | Lake's input hashes. |
| Mathlib's `lake exe cache get` | Downloaded olean archives in `~/.cache/mathlib`. Each checkout still unpacks a full copy. | Mathlib's file hashes. |
| [turbo-lean](https://github.com/Th0rgal/turbo-lean) | Hardlinks or copies `.lake/packages` and verified modules of `.lake/build` from the main checkout into a worktree. | Byte-identical manifest, toolchain and Lake config. |
| [RepoProver](https://github.com/facebookresearch/repoprover) | Symlinks `.lake/packages` of every agent worktree to one base project. | None in code; the docs require identical manifests. |
| [Autoform #275](https://github.com/facebookresearch/autoform-bot/issues/275) | Copy-on-write copies of `.lake/packages` from a donor project. Rejects symlinked package directories by design. | Revisions must match the manifest. |
| [texra lean-build-cache](https://github.com/texra-ai/texra-lean-skills) | APFS clones of a warm primary worktree's `.lake`. | Byte-identical manifest, toolchain and lakefile. |

Lake's artifact cache and lean-cache solve different halves. lean-cache shares
dependency sources and oleans; the artifact cache shares build outputs and,
in principle, the project's own modules across worktrees. They do not
currently combine. With Lake 4.33, `LAKE_ARTIFACT_CACHE=true` in a project
whose shared packages belong to another user fails with `failed to cache
artifact: operation not permitted`, because Lake tries to move the cached
dependencies' artifacts into its cache. The combination with a personal cache
is untested.

Tools that refuse symlinked package directories will refuse a lean-cache
overlay. `lake exe cache get` in an overlaid project succeeds without writing
to the shared tree, so instructions that run it first still work.

## Install

### Personal cache

```bash
install -m 0755 bin/lean-cache ~/.local/bin/lean-cache
```

Optional: the `lake` shim routes bare `lake build` through the build-slot
policy below. Install it only if nothing else owns that name in that
directory, and keep the directory ahead of elan's on `PATH`:

```bash
[ -e ~/.local/bin/lake ] || install -m 0755 bin/lake-shim ~/.local/bin/lake
```

`lean-cache check-env` reports how your environment resolves. Before the first
`use` it reports the cache as missing, which is expected.

### Shared host

Copy [`lean-cache.conf.example`](lean-cache.conf.example) to
`/etc/lean-cache/lean-cache.conf` and set `OWNER`, `GROUP`, `ROOT` and `BIN`.
Then run the one-time root steps in [admin/README.md](admin/README.md), and run
`deploy.sh` as `OWNER`. `deploy.sh` never needs root. Root is needed only to
create the owner account, write the config, and install the sudoers rule that
lets group members run `install` and the other owner-only commands as `OWNER`.
[`admin/setup-standalone.sh`](admin/setup-standalone.sh) does all of that in
one step on a fresh host. It also installs an hourly self-update timer, so
read it before running it. [Security boundary on shared
hosts](DESIGN.md#security-boundary-on-shared-hosts) lists what the sudo entry
points trust.

Members of the group never need sudo themselves: when `use` finds a version
missing, it runs `install` as `OWNER` through that sudo rule, non-interactively.

On a shared host the cache owns its elan under `ROOT`. Every user's `use`
links `~/.elan` there when `~/.elan` does not exist yet. It leaves an
existing `~/.elan` directory, or a symlink to anything that is not a
lean-cache root, in place. Git must be 2.46 or later, for the `safe.directory`
pattern `use` adds.

## What `use` changes outside the project

- **Git hooks.** `post-checkout` and `reference-transaction` run
  `lean-cache refresh`, which re-checks the overlay when the checked-out
  toolchain or manifest changes and seeds a stored build for the new commit.
  `post-commit` prints a reminder that `publish-build` can store the build
  (`LEAN_CACHE_NO_COMMIT_HINT=1` silences it). The hooks go in the
  repository's hooks directory, shared by all its worktrees. Each carries a
  marker, and `use` never overwrites a hook without one. With `core.hooksPath`
  set, `use` installs no hooks; run `lean-cache refresh` from your own hook
  instead.
- **`~/.gitconfig`.** On a shared host, `use` adds one `safe.directory` entry
  for the cache, so git accepts repositories another user owns. It says so
  when it does.
- **`~/.elan`.** On a shared host only; see above.
- **Build store.** `~/.cache/lean-global-cache/builds`, written only by
  `publish-build`. `use` prunes old entries; `prune-builds` does so on demand.
- **Event log.** `$LOG_DIR/events.<user>.log`, one line per mutating or
  build-policy operation, read by `stats`.

## Uninstall

1. In each repository: `lean-cache unuse`. It removes the package links and
   lean-cache's hooks. Lake clones dependencies itself on the next build.
2. Remove the binaries: `rm ~/.local/bin/lean-cache`, plus `~/.local/bin/lake`
   if it is the shim (`grep -l LEAN_CACHE_LAKE_SHIM ~/.local/bin/lake`).
3. Remove the data. The package trees are read-only, so make them writable
   first:
   `chmod -R u+w ~/.local/share/lean-global-cache && rm -rf ~/.local/share/lean-global-cache ~/.cache/lean-global-cache`.
   Toolchains in your own elan stay; remove them with
   `elan toolchain uninstall`.
4. Shared hosts only: remove `~/.elan` if it is a symlink into the cache, and
   remove the git entry with
   `git config --global --fixed-value --unset safe.directory '<ROOT>/lakes/*'`.
   The administrator removes `/etc/sudoers.d/lean-cache` and
   `/etc/lean-cache/lean-cache.conf`.

## Commands

`lean-cache --help` prints them all.

| Command | What it does |
|---|---|
| `use [version] [path]` | link the shareable packages, install the hooks, seed a stored build |
| `unuse [path]` | remove the links and hooks again |
| `status [path]` | read-only: shared packages, reasons for the rest, hook and build state |
| `publish-build [path]` | build, then store this worktree's `.lake/build` for its commit |
| `build [--wait] [path]` | `lake build` under the build-slot policy |
| `clean [path]` | remove `.lake/build` |
| `install <version>` / `uninstall <version>` | add or remove a Mathlib release |
| `list` | installed versions and sizes |
| `check-env` | your toolchain wiring |
| `verify` | read-only check of the cache's invariants; exits 1 on a failure |
| `stats [--since DAYS]` | summary of the event log |

`<version>` accepts `4.30`, `4.30.0`, `v4.30.0`, `leanprover/lean4:v4.30.0` or
an RC such as `4.30.0-rc2`. `4.30` means `4.30.0`; there is no "latest patch"
resolution.

A directory that is not itself a Lake project is swept: `use`, `unuse`,
`refresh`, `seed-build`, `publish-build` and `clean` act on every Lake project
beneath it.

### Build slots

With the shim, or through `lean-cache build`, warm and incremental builds
start at once. A cold full build first takes one of `LEAN_CACHE_BUILD_SLOTS`
host-wide slots (default 2), so concurrent sessions do not all compile at
once. `lean-cache slots` shows the holders, and `LEAN_CACHE_BUILD_SLOTS=0`
turns the queue off. Inside a bounded foreground Claude
Code tool call a cold build exits 75 with the command to re-run in the
background; `--wait` or `LEAN_CACHE_FORCE_WAIT=1` builds regardless.

## Configuration

Environment variables override the config file, which overrides the defaults.

| Setting | Env var | Default |
|---|---|---|
| OWNER | `LEAN_CACHE_OWNER` | current user |
| GROUP | `LEAN_CACHE_GROUP` | current group |
| ROOT | `LEAN_CACHE_ROOT` | `~/.local/share/lean-global-cache` |
| ELAN_DIR | `LEAN_CACHE_ELAN_DIR` | `$ROOT/elan` when ROOT is configured, else your `ELAN_HOME` or `~/.elan` |
| BIN | `LEAN_CACHE_BIN` | the running `lean-cache` |
| BUILDS | `LEAN_CACHE_BUILDS` | `~/.cache/lean-global-cache/builds` |
| INSTALL_LAKE_SHIM | `LEAN_CACHE_INSTALL_LAKE_SHIM` | `0` |
| LOG_DIR | `LEAN_CACHE_LOG_DIR` | `$ROOT/log` |
| | `LEAN_CACHE_LOCK_WAIT` | seconds a contended lock waits: 3600 for installs, 300 for the build store |
| | `LEAN_CACHE_AUTO_INSTALL` | `1`; `0` makes `use` fail on a missing version |

`LEAN_CACHE_CONF`, if set, names the only config file read. Otherwise the first
existing one of `~/.config/lean-cache/lean-cache.conf`,
`/etc/lean-cache/lean-cache.conf` and `/etc/lean-cache.conf` is sourced as
shell. `lean-cache config` prints the result.

Under `ROOT`, `lakes/<slug>/packages/` holds one version's packages, where
`<slug>` is the toolchain version with dots replaced by dashes (`v4-30-0`).

## Platforms and limitations

- **Linux** is the supported platform, and the test suite runs there. On
  **macOS** the scripts run under the stock Bash 3.2. There is no `flock(1)`
  there, so cold builds are not serialized and locks are exclusive lock
  directories. A killed process can leave one behind (`<lock>.d`); remove it
  only after confirming its holder has exited. The suite emulates parts of
  macOS but does not run on it. Windows is not supported.
- Symlinks must work on the filesystem holding your projects. The build store
  should be on the same filesystem as your worktrees: seeding hardlinks
  `.olean` files and falls back to copying across filesystems. No
  copy-on-write filesystem is needed.
- One cache entry per Lean release, holding Mathlib at that release's tag.
  Other Mathlib revisions are not cached.
- Each Mathlib version takes about 7.5 GB. Nothing removes versions
  automatically; use `uninstall`.
- `lake update` needs writable dependencies: run `lean-cache unuse` first,
  then `lean-cache use --clean`.
- Concurrent builds in the same worktree, or a checkout while a build runs
  there, can race with seeding. Use one worktree per agent.
- [bench/](bench/README.md) holds an optional benchmark harness. No
  measurements are published yet.

## License

This repository does not yet state a license.

[DESIGN.md](DESIGN.md) covers the internals, the shared-host security boundary
and the remaining design notes. [skills/lean-global-cache](skills/lean-global-cache/SKILL.md)
is an Agent Skill for coding agents
(`npx skills add jesyspa/lean-global-cache --skill lean-global-cache`).

# Worktree provisioning benchmark

An optional harness comparing four ways of giving git worktrees of one Lean
project their mathlib. Nothing else in the repository depends on it.

| Method | Worktree 1 (cold cache) | Later worktrees (warm cache) |
|---|---|---|
| `standard` | Lake clones the deps; `lake exe cache get` | the same; mathlib's download cache is shared |
| `lake-artifact-cache` | `standard` with `LAKE_ARTIFACT_CACHE=true` and a shared `LAKE_CACHE_DIR` | the same |
| `reflink` | `standard` | `cp -a --reflink=always` of worktree 1's `.lake` |
| `lean-cache` | `lean-cache use`, which installs the version; `publish-build` after the first build | `lean-cache use`, which links packages and seeds `.lake/build` |

A method the host cannot run is recorded as `unsupported`: `reflink` needs a
copy-on-write filesystem (such as Btrfs, or XFS with reflink), and
`lake-artifact-cache` needs a Lake that reads `LAKE_ARTIFACT_CACHE`.

## Running

Requires Linux, Python 3.9+, git, curl, `flock` and an `elan` binary.

```bash
bench/run.sh --dry-run                                  # print the plan
bench/run.sh --allow-network --scratch /path/on/target-fs
```

A real run downloads the Lean toolchain and mathlib repeatedly (each trial
starts with empty caches), so it refuses to start without `--allow-network`.
It takes a long time and a lot of disk. Ten concurrent builds that import
mathlib also need a lot of RAM; lower `--counts` on a small host, since
swapping invalidates the timings.

| Option | Default | Meaning |
|---|---|---|
| `--scratch DIR` | required | parent of the run directory; its filesystem is the one measured |
| `--lean TAG` | `v4.33.0` | Lean release, also the mathlib tag the project pins |
| `--methods a,b` | all | subset of the methods |
| `--counts 1,5,10` | `1,5,10` | worktree counts to measure at |
| `--repeats N` | `3` | trials per method; method order rotates between repeats |
| `--elan PATH` | from `PATH` | elan binary copied into the run |
| `--timeout S` | `14400` | limit per step |
| `--sample-interval S` | `0.25` | memory sampling period |
| `--keep` | off | keep trial directories |

Each run creates `lean-bench.*` under `--scratch`, holding `results.json`,
`logs/`, its own toolchain and the generated project. Successful trial
directories are deleted unless `--keep` is given; failed ones stay for
inspection. `results.json` is rewritten as the run progresses. The exit status
is 1 if any trial failed.

## Isolation

Commands run in an environment built from scratch (only proxy variables are
inherited), with `HOME`, `XDG_*`, `MATHLIB_CACHE_DIR`, `TMPDIR`, `ELAN_HOME`,
`LAKE_CACHE_DIR`, `LEAN_CACHE_ROOT`, `LEAN_CACHE_ELAN_DIR` and `LEAN_CACHE_BUILDS` inside the run
directory, and no lean-cache config file. The host's `~/.elan`, `~/.cache` and
shared caches are not used. The `lean-cache` under test is this checkout's
`bin/lean-cache`.

## Methodology

- **Project.** Eight small modules over one base module that imports
  `Mathlib.Tactic`. mathlib is pinned to the release tag matching
  `lean-toolchain`, and every worktree uses the same committed
  `lake-manifest.json`. A `lean-cache` trial fails unless every manifest
  revision equals the revision in the cache and the package is linked from it.
- **Cold and warm** describe the method's own on-disk caches. Each trial starts
  with them empty; worktree 1 fills them. The OS page cache is not dropped.
  Toolchain installation happens before timing for every method.
- **Same build command.** Every method builds with plain `lake build`, without
  the `lake` shim, and with lean-cache's build slots disabled.
- **Concurrent builds.** After the disk measurements, for each count N, a new
  definition (different in each worktree) is appended to the base module of N
  worktrees and `lake build` starts in all of them at once. This measures
  parallel incremental rebuilds of the project, not of mathlib.
- **Lake artifact cache.** This method runs `lake exe cache get` in every
  worktree. It does not measure a workflow that skips that step and relies on
  Lake to restore mathlib from its cache.

## Reading the results

`results.json` records the host (CPU model, usable CPUs, RAM, kernel,
filesystem type), versions (Lean, Lake, elan, git, and lean-cache as a commit
plus script hash), the configuration with manifest revisions,
`toolchain_disk`, and one entry in `trials` per method and repeat. Use only
trials whose `status` is `ok`; `failed` and `unsupported` carry a `reason`.
Compare medians across repeats and report the spread.

Per worktree (`worktrees[]`, split by `cache`: `cold` or `warm`):

| Field | Meaning |
|---|---|
| `provision.seconds` | creating the worktree and its dependencies (commands as in the table above) |
| `first_build.seconds` | first successful `lake build` |
| `ready_seconds` | the sum: from nothing to a green build |
| `publish_build` | `lean-cache` worktree 1 only; extra cost, not part of `ready_seconds` |

Cold times include downloads, so they depend on the network.

Disk (`disk[]`, one per count) covers the whole trial: clone, caches and
worktrees, excluding the toolchain.

- `apparent_bytes` is the sum of file sizes; `allocated_bytes` is the sum of
  allocated blocks. Each inode counts once, so hardlinks are not
  double-counted. `components` splits both by directory; a file hardlinked
  between a cache and a worktree is counted under the cache.
- Neither can see reflinked (shared) extents: both count each copy in full.
  `fs_used_delta_bytes`, the growth in filesystem usage since the trial
  started, does see them. **Use it to compare `reflink` with other methods.**
  It also includes any other writes to that filesystem, so run on an idle or
  dedicated one. Delayed block freeing and compression affect it too.

Concurrent builds (`concurrent[]`): `wall_seconds` is start to last finish;
`total_build_seconds` is the sum of the individual build times.

Memory:

- `peak_tree_pss_bytes` is the sampled peak over all processes of a step (or of
  all concurrent builds), with each shared page divided among its users. Use
  this one to compare methods.
- `peak_tree_rss_bytes` is the same peak summing RSS, which counts shared pages
  (such as mapped `.olean` files) once per process.
- `max_process_rss_bytes` is the kernel's figure for the largest single
  process.

Sampling can miss short spikes, and adds a small load that applies to every
method.

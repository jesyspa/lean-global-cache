# One-time root setup for a shared host

A personal cache needs none of this. On a shared host, one owner account
(`OWNER`) writes the cache, and members of a group (`GROUP`) read it.
`lean-cache install` and the other owner-only commands switch to `OWNER` with
sudo, so only users whom the host's sudo policy lets act as `OWNER` can run
them. These scripts set up the cache and grant nobody sudo access. They read
`OWNER`, `GROUP`, `ROOT` and `BIN` from the same config as the CLI.

[`setup-standalone.sh`](setup-standalone.sh) is the one-run alternative for a
fresh host. It creates the owner, writes the config, installs elan and the
CLI, and makes the cache readable by every local user, not just a group. It
also installs an hourly timer that updates the CLI from this repository.

The manual steps are:

1. Create the `OWNER` account and `GROUP`, and add the users who will run
   Lean to `GROUP`.
2. Run `sudo ./admin/install-config.sh`. It copies
   [`lean-cache.conf.example`](../lean-cache.conf.example) to
   `/etc/lean-cache/lean-cache.conf` and leaves an existing file alone. Edit
   the copy to this host's values before the next step, because until it
   exists the CLI and the other scripts fall back to personal-cache defaults:
   the calling user as owner, and a cache under their home.
3. Run `./deploy.sh` as `OWNER`. It installs the CLI to `BIN` and creates the
   cache tree, and it never needs root.

When `ROOT` already holds a cache that other users can write, run
`sudo ./admin/migrate-ownership.sh` between steps 2 and 3. It deletes the
versions listed in its `DROP` array, so edit that list first. It then makes
`OWNER` own the tree, removes ACLs and write access for everyone else, and
leaves the tree writable by `OWNER`. Run it while no builds are running,
because anything still writing into the cache starts failing. Afterwards, run
`lean-cache fix-perms` as `OWNER` to make the package trees read-only for the
owner too; `lean-cache verify` warns until you do.

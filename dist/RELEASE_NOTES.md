# Tessane Node daemon release notes

## Requirement and skill installation

- The daemon service runs as root again so requirement, skill and MCP installers can write system paths and `/root`; terminal sessions still drop to the unprivileged `tessane-session` account.

## Installed binary location

- The daemon binary now installs at `/var/lib/tessane/bin/tessane-node`, inside the service's writable state directory, with `/usr/local/bin/tessane-node` kept as a symlink. Self-update works with the hardened systemd sandbox.
- An existing Node updates by running `install-node.sh --repair` once as root, which moves the installed binary and updates the service unit.

## Terminal sessions

- Terminal sessions now start with `SHELL=/bin/bash`, so nodes whose session account uses
  `/usr/sbin/nologin` keep their tmux sessions alive instead of failing with "no sessions".

## Updates on installed Nodes

- A newly installed Node now knows where to look for updates. Before this version the service started
  without a release source and never found one.
- A Node installed earlier needs one repair by an operator; see "Repair an installed Node" in
  `daemon/README.md`. The Node keeps its enrollment, repositories and logins.

## Run signals

- Up to 5 quiet minutes in the terminal are normal: a working run sends a `HEARTBEAT` at start, on
  changes and after at most 5 quiet minutes, and the 30-minute silence boundary is unchanged.
- The Node passes on the signals of the runs it hosts and never creates, repeats or schedules a
  `HEARTBEAT` for a run; its own connection check to Swarm is not a run `HEARTBEAT`.
- The signal format is unchanged, so the Node stays compatible with older and newer skills packs.
- Rolling back by reinstalling the previous Node version restores the previous behavior with no
  format or state incompatibility.

## Reliable fleet heal operations

- Requirement and skill install commands now run as root in fresh `systemd-run` transient units with `PrivateTmp=yes`, a dedicated cgroup, runtime timeout and deterministic environment, so stale `/tmp` files and sandbox permissions cannot break installs.
- Preflight checks run before every heal batch: root identity, read-only mounts, free space and inodes, `/tmp` permissions, package manager activity, interrupted `dpkg` state and managed directory permissions, with safe automatic repairs and clear errors.
- Heal steps are journaled under the daemon state directory with command hashes, attempts, exit codes and durations, allowing completed steps to resume and transient network failures to retry with bounded backoff.
- Node-wide heal operations are serialized with an exclusive lock, and failure logs include an actionable category such as timeout, filesystem, permission, package manager or network.
- Heal commands pass shell variables through systemd without early expansion, and successful items record their applied hashes even when another item in the same batch fails.
- Package-manager preflight ignores zombie processes and processes running in other roots such as containers, so unrelated `apt-get` processes do not block installs.
- Daemon self-update now waits for the restarted service to become active and report the expected version before declaring success, restoring the previous binary and restarting it on failure.

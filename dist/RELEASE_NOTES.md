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

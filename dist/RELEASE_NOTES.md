# Tessane Node daemon release notes

## Run signals

- Up to 5 quiet minutes in the terminal are normal: a working run sends a `HEARTBEAT` at start, on
  changes and after at most 5 quiet minutes, and the 30-minute silence boundary is unchanged.
- The Node passes on the signals of the runs it hosts and never creates, repeats or schedules a
  `HEARTBEAT` for a run; its own connection check to Swarm is not a run `HEARTBEAT`.
- The signal format is unchanged, so the Node stays compatible with older and newer skills packs.
- Rolling back by reinstalling the previous Node version restores the previous behavior with no
  format or state incompatibility.

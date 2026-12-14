# Application layer

`sle_app_core.h` exposes the shared connection acceptance predicate.
`terminal.rs` handles line-oriented terminal I/O. The E310 PL gateway and
terminal entry points use the CLI, journal and owner loops in
[software/compatibility](../compatibility/).

The E310 terminal supports two encrypted peers with `--dual-peer`.
Use `--dual-events N` to count additional events per slot after both
peers finish their first encrypted exchanges. Check each client's
WRITE confirmation and NOTIFY against its own slot and sequence.

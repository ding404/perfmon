# User Session and Process History Design

## Goal

Keep SSH terminal session history and observed process lifecycles across
`netmon` restarts, while exposing the data through the existing user panel.
The history is best-effort: the monitor can only observe events while it is
running, and logout/stop times are recorded when a later refresh notices that
the session/process disappeared.

## Scope and interaction

The existing user list remains the first view. Users are sorted online first,
then by newest login descending. Enter opens the selected user's session list;
session rows are sorted by newest login descending. The session list gets its
own cursor and supports Enter to open the selected session's process history.

The session list also supports `t` to show a merged event timeline for the
selected user. The timeline contains login, logout, process-start, and
process-stop events from every session and is sorted by event timestamp
descending. Esc returns one level: timeline/process history → session list →
user list.

The process-history view sorts records by `STARTED` descending and displays
`STARTED`, `STOPPED`, process name, and PID. The session list keeps the existing
summary columns, with dates formatted as `YYYY-MM-DD HH:MM:SS`.

## Data model

The persisted identity of a session is `(username, tty)`. A session contains
multiple login cycles because the same terminal can be reused:

```text
SessionHistory {
    user: String,
    tty: String,
    cycles: Vec<LoginCycle>,
}

LoginCycle {
    login_time: u64,
    logout_time: Option<u64>,
    processes: Vec<ProcessHistory>,
}

ProcessHistory {
    pid: Option<u32>,
    start_ticks: u64,
    comm: String,
    started_at: u64,
    stopped_at: Option<u64>,
}
```

`pid + start_ticks` identifies a process lifetime and prevents PID reuse from
merging separate launches. One observed lifetime is stored once; subsequent
refreshes update it, and disappearance fills `stopped_at`. Processes from
different launches remain separate records.

An active session is the cycle with no logout that matches the current
`(user, tty)` observation. If utmp is unavailable, the existing `/proc`
terminal inference supplies the active session and its best-effort login time.
When a session is no longer observed, its open cycle receives the current
refresh time as logout. On startup, an open historical process/cycle is kept
open until the first refresh determines whether it is still observable; if it
is absent, it is closed at that refresh time.

## Persistence

The store path is `/tmp/netmon-sessions-<uid>.tsv`, where `<uid>` is the
effective numeric uid. The file is private (`0600`) and uses a versioned,
tab-separated format. String fields are encoded as hexadecimal UTF-8 bytes so
tabs, newlines, and percent characters cannot corrupt records. Unknown or
malformed lines are ignored; a missing or unreadable store does not prevent the
monitor from starting.

The store writes through a sibling temporary file, flushes it, applies mode
`0600`, and atomically renames it over the destination. Writes are throttled to
the user refresh cadence, with a final best-effort flush when the sampler
worker exits. At load and save time, records whose relevant event time is more
than three years before the current time are removed. A login cycle is kept if
its login/logout or any process start/stop is within the retention window;
processes and event fields older than the cutoff are pruned independently.

## Sampling flow

Every user refresh performs these operations in order:

1. Read utmp and `/proc` terminal processes, merge active observations by
   `(user, tty)`, and determine the active login cycle for each key.
2. Create a cycle when a newly observed login cannot match an open cycle.
3. Upsert each observed process by `(pid, start_ticks)` into its active cycle.
4. Mark previously open processes not observed in this refresh as stopped.
5. Mark previously open login cycles whose session key is not active as logged
   out.
6. Prune the three-year retention window and atomically persist the store.
7. Build UI rows from both current observations and retained history, so
   offline users and sessions still show their latest login/process data.

The existing `/var/log/lastlog` reader remains a fallback for accounts that
have no session history. It can add an offline user row but does not fabricate
a `pts/N` session or process history.

## Error handling and compatibility

Persistence errors are intentionally non-fatal and do not clear in-memory
history. A corrupt line is skipped rather than discarding valid neighboring
records. The store is local to the effective user and is not a security audit
log. No new runtime dependency is required; the format is implemented with
the standard library and existing libc calls.

## Verification

Unit tests will cover string encoding, round-trip persistence, malformed-line
tolerance, three-year pruning, process PID reuse, lifecycle transitions,
timeline ordering, and cursor/view navigation. The required verification
commands are:

```sh
cargo fmt -- --check
cargo test --target x86_64-unknown-linux-musl --all-targets
cargo clippy --target x86_64-unknown-linux-musl --all-targets -- -D warnings
cargo build --release --target x86_64-unknown-linux-musl
git diff --check
```

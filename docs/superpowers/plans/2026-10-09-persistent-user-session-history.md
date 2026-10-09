# Persistent User Session History Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Persist three years of observed SSH session/process lifecycles across `netmon` restarts and expose session history plus per-user event timelines in the terminal UI.

**Architecture:** Add a dependency-free `session_store` module containing the versioned TSV codec, retention policy, lifecycle state, and testable event model. `ConnSampler` loads one uid-private store, feeds it the active utmp/proc observations every user refresh, and converts retained history into `UserRow` data. The UI gets explicit user/session/history/timeline states and derives sorted display rows from the immutable worker snapshot.

**Tech Stack:** Rust 2021, standard library filesystem/collections, existing `libc`, `ratatui`, and `crossterm`; target `x86_64-unknown-linux-musl`.

**Spec:** `docs/superpowers/specs/2026-10-09-user-session-history-design.md`

## Global Constraints

- Persist to `/tmp/netmon-sessions-<uid>.tsv`, with file mode `0600` and atomic temporary-file replacement.
- Retain at most three years of login/logout and process lifecycle history.
- Merge sessions by `(username, pts/N)` and identify process lifetimes by `pid + start_ticks`.
- Persistence failures and malformed records are non-fatal; valid records must remain readable.
- Do not add serde or another runtime dependency.
- All verification uses `--target x86_64-unknown-linux-musl`.
- A process/session stop time is best-effort and is set when a later refresh no longer observes it.

---

### Task 1: Add the session-history model, TSV codec, and retention policy

**Files:**
- Create: `src/session_store.rs`
- Modify: `src/main.rs` to register `mod session_store;` only if module-level tests need the crate root
- Test: `src/session_store.rs` inline `#[cfg(test)]` module

**Interfaces:**
- Produces `SessionHistory`, `LoginCycle`, `ProcessHistory`, `ObservedSession`, `ObservedProcess`, `SessionStore`, `session_store_path(uid)`, `now_epoch_seconds()`, and `event_time` helpers for later tasks.
- `SessionStore::load(path: PathBuf, now: u64) -> Self` ignores missing/corrupt lines and prunes before returning.
- `SessionStore::save(&mut self, now: u64)` writes the current state atomically and never panics on an I/O failure.
- `SessionStore::observe(&mut self, sessions: &[ObservedSession], processes: &[ObservedProcess], now: u64)` performs the scheme-1 upsert/stop/logout transition.
- `SessionStore::sessions_for_user(&self, user: &str) -> Vec<SessionHistory>` returns cloned rows sorted by latest login descending.

- [ ] **Step 1: Write failing codec and retention tests.** Add tests that construct strings containing tabs/newlines, two login cycles, stopped/open processes, and old records; assert round-trip equality after `encode`/`decode`, malformed lines are skipped, and `prune(cutoff)` removes only records with no retained event at or after the cutoff.

```rust
#[test]
fn tsv_round_trip_preserves_history_and_special_strings() {
    let history = sample_history("alice\tssh\nworker");
    let text = encode_store(std::slice::from_ref(&history));
    assert_eq!(decode_store(&text), vec![history]);
}

#[test]
fn decoder_skips_bad_lines_without_losing_valid_sessions() {
    let valid = encode_store(&[sample_history("alice")]);
    let text = format!("{valid}garbage\ttoo\tfew\n");
    assert_eq!(decode_store(&text).len(), 1);
}

#[test]
fn prune_keeps_a_cycle_when_a_process_event_is_recent() {
    let mut store = SessionStore::from_histories(vec![old_cycle_with_recent_process()]);
    store.prune(1_000);
    assert_eq!(store.sessions[0].cycles.len(), 1);
    assert_eq!(store.sessions[0].cycles[0].processes.len(), 1);
}
```

- [ ] **Step 2: Run the focused tests and confirm the intended missing-symbol failure.**

Run: `cargo test --target x86_64-unknown-linux-musl session_store::tests::tsv_round_trip_preserves_history_and_special_strings -- --exact`

Expected: FAIL because `session_store`, `encode_store`, and the history types do not exist yet.

- [ ] **Step 3: Implement the minimal data model and hex-escaped versioned TSV codec.** Use records for session, login cycle, and process; encode all string fields as lowercase hex UTF-8. Parse each numeric field with checked `parse`, reject invalid timestamps/field counts, and ignore unknown record tags. Keep the codec pure so the tests do not touch `/tmp`.

- [ ] **Step 4: Run the focused tests to verify green.**

Run: `cargo test --target x86_64-unknown-linux-musl session_store::tests:: -- --exact`

Expected: all codec/retention tests pass.

- [ ] **Step 5: Add atomic file I/O and path tests, then run them.** Use `OpenOptions::create_new` for a sibling temporary path, write and `sync_all`, set mode `0600` via `PermissionsExt`, rename, and treat every error as a no-op. Test `session_store_path` uses the effective uid passed to it and that loading a nonexistent path returns an empty store.

Run: `cargo test --target x86_64-unknown-linux-musl session_store::tests:: -- --nocapture`

Expected: all session-store tests pass without creating a repository file.

- [ ] **Step 6: Commit the self-contained store.**

```bash
git add src/session_store.rs src/main.rs
git commit -m "feat: add persistent session history store"
```

### Task 2: Track login cycles and process lifecycles in `ConnSampler`

**Files:**
- Modify: `src/conns.rs` (`SessionProcess`, `UserSession`, `UserRow`, `ConnSampler::new`, `reset`, `refresh_users`, and aggregation helpers)
- Test: `src/conns.rs` inline tests for observation transitions and history-to-row mapping

**Interfaces:**
- Consumes `SessionStore` and its `ObservedSession`/`ObservedProcess` types from Task 1.
- `SessionProcess` gains `pid: Option<u32>` and `stopped_at: Option<u64>` while retaining `started_at` and the internal `start_ticks` identity.
- `UserSession` gains `cycles: Vec<LoginCycle>`; `UserRow` continues to expose latest summary values and its retained session rows.
- `ConnSampler` owns `session_store: SessionStore` and refreshes it before constructing `self.users`.

- [ ] **Step 1: Write failing lifecycle tests.** Test that repeated observations of the same `(user, tty, pid, start_ticks)` produce one process record; a changed `start_ticks` creates a second record; disappearance fills `stopped_at`; disappearing sessions fill `logout_time`; and retained offline rows expose the newest login and newest process even with no current utmp record.

```rust
#[test]
fn observation_tracks_one_lifetime_and_separates_pid_reuse() {
    let mut store = empty_store_for_test();
    let session = observed_session("alice", "pts/2", 100);
    let first = observed_process("alice", "pts/2", 42, 7, 110);
    store.observe(&[session.clone()], &[first.clone()], 120);
    store.observe(&[session], &[first], 130);
    store.observe(&[], &[], 140);
    let history = &store.sessions_for_user("alice")[0];
    assert_eq!(history.cycles[0].processes.len(), 1);
    assert_eq!(history.cycles[0].processes[0].stopped_at, Some(140));
    assert_eq!(history.cycles[0].logout_time, Some(140));
}
```

- [ ] **Step 2: Run the lifecycle test and confirm it fails before integration.**

Run: `cargo test --target x86_64-unknown-linux-musl conns::tests::observation_tracks_one_lifetime_and_separates_pid_reuse -- --exact`

Expected: FAIL because the sampler-facing lifecycle mapping and new fields are not connected.

- [ ] **Step 3: Implement observation integration.** Convert the existing utmp/inferred sessions and `/proc` process list into store observations, select the matching open cycle by `(user, tty, login_time)`, mark unseen open process identities stopped, mark inactive cycles logged out, prune/save, and then build rows from store history plus current online flags. Preserve `/var/log/lastlog` as the fallback for users with no persisted session.

- [ ] **Step 4: Update process discovery and aggregate summaries.** Populate `pid` in `read_all_terminal_processes`, calculate stopped/open display values, make same-name users choose newest login/process history, and keep online users ahead of offline users with login descending ordering.

- [ ] **Step 5: Run all connection tests and the existing suite.**

Run: `cargo test --target x86_64-unknown-linux-musl conns::tests:: -- --nocapture` followed by `cargo test --target x86_64-unknown-linux-musl --all-targets`

Expected: lifecycle tests and all pre-existing tests pass.

- [ ] **Step 6: Commit sampler integration.**

```bash
git add src/conns.rs
git commit -m "feat: persist observed session lifecycles"
```

### Task 3: Add history/timeline view models and deterministic sorting

**Files:**
- Modify: `src/conns.rs` with public UI-facing `SessionEvent`/`SessionEventKind` and cloned history access
- Modify: `src/ui.rs` with process-history, timeline, and session-row sorting helpers
- Test: inline tests in `src/conns.rs` and `src/ui.rs`

**Interfaces:**
- Produces `SessionEvent { tty, kind, timestamp, comm, pid }` and `events_for_user(user: &UserRow) -> Vec<SessionEvent>`.
- `sort_process_history` orders `started_at` descending, then PID/name deterministically.
- `sort_session_events` orders `timestamp` descending, then event kind/tty/name deterministically.

- [ ] **Step 1: Write failing ordering tests.** Build two sessions with login/logout and process start/stop events in shuffled input order; assert process rows sort by `STARTED` descending and the merged event list sorts by event timestamp descending, retaining every event.

```rust
#[test]
fn merged_events_include_all_lifecycle_events_newest_first() {
    let events = events_for_user(&user_with_two_sessions());
    assert_eq!(events.iter().map(|e| e.timestamp).collect::<Vec<_>>(), vec![50, 40, 30, 20]);
    assert_eq!(events.len(), 4);
}
```

- [ ] **Step 2: Run the ordering tests and confirm the expected missing-function failure.**

Run: `cargo test --target x86_64-unknown-linux-musl merged_events_include_all_lifecycle_events_newest_first -- --exact`

Expected: FAIL because the event model and sorting helpers are not implemented.

- [ ] **Step 3: Implement event derivation and sorting.** Emit one event for each login/logout and each process start/stop that has a timestamp. Do not synthesize an event for a missing stop/logout time. Keep all equal-time events using a deterministic secondary order.

- [ ] **Step 4: Run focused UI/conns tests and then format.**

Run: `cargo test --target x86_64-unknown-linux-musl conns::tests:: ui::tests:: -- --nocapture && cargo fmt`

Expected: all focused tests pass and formatting completes.

- [ ] **Step 5: Commit view-model sorting.**

```bash
git add src/conns.rs src/ui.rs
git commit -m "feat: add session history event views"
```

### Task 4: Implement cursor navigation and render the three history views

**Files:**
- Modify: `src/main.rs` (`UserView`, cursors, key handling, reset/toggle behavior)
- Modify: `src/ui.rs` (`render_user_panel`, table renderers, width/overflow handling)
- Test: `src/main.rs` and `src/ui.rs` inline headless rendering/navigation tests

**Interfaces:**
- `App` replaces the implicit selected-user-only state with explicit `UserView` values: `Users`, `Sessions { user }`, `ProcessHistory { user, tty }`, and `Timeline { user }`.
- `user_cursor` is used only by `Users`; `session_cursor` is used only by `Sessions`.
- Keys: Enter users→sessions, Enter sessions→process history, `t` sessions→timeline, Esc backs up one view, `u` returns to users, and ↑/↓ move the active cursor or scroll history rows.

- [ ] **Step 1: Write failing navigation/render tests.** Assert user selection changes `user_cursor`, Enter selects the correct session by the session-list order, Esc returns one level at a time, `t` renders login/logout/process labels, and process history renders both full date-time `STARTED` and `STOPPED` columns without truncating the values.

- [ ] **Step 2: Run the focused tests and confirm they fail.**

Run: `cargo test --target x86_64-unknown-linux-musl user_view -- --nocapture`

Expected: FAIL because the explicit view state and history renderers do not exist.

- [ ] **Step 3: Implement explicit view state and key routing.** Keep connection-panel keys unchanged outside user views. Clamp both cursors after snapshots change, reset them when switching user mode, and ensure Enter on an empty list does nothing.

- [ ] **Step 4: Implement renderers with fixed widths.** Render session history columns `STARTED`, `STOPPED`, `PID`, and `PROCESS`; render timeline columns `TIME`, `TYPE`, `TTY`, `PID`, and `DETAIL`. Use the existing date formatter and `Paragraph`/`Cell` content so long timestamps remain visible in the available panel width.

- [ ] **Step 5: Run all UI tests and the complete test suite.**

Run: `cargo test --target x86_64-unknown-linux-musl --all-targets`

Expected: all tests pass, including headless render snapshots/assertions.

- [ ] **Step 6: Commit navigation and rendering.**

```bash
git add src/main.rs src/ui.rs
git commit -m "feat: browse session and user history"
```

### Task 5: Update documentation and perform the release verification gate

**Files:**
- Modify: `README.md` user-panel and key reference sections
- Modify: `DESIGN.md` runtime architecture, persistence, lifecycle limitations, and UI states

- [ ] **Step 1: Document storage and interaction.** State the `/tmp` path, three-year retention, best-effort stop/logout timestamps, scheme-1 deduplication identity, `Enter`/`Esc`/`t` navigation, and the limitation that events missed while `netmon` is stopped cannot be reconstructed.

- [ ] **Step 2: Run the full verification commands.**

```bash
cargo fmt -- --check
cargo test --target x86_64-unknown-linux-musl --all-targets
cargo clippy --target x86_64-unknown-linux-musl --all-targets -- -D warnings
cargo build --release --target x86_64-unknown-linux-musl
git diff --check
```

Expected: every command exits 0; tests report zero failures; clippy reports no warnings; release build completes for the musl target.

- [ ] **Step 3: Inspect the final diff and commit documentation.**

```bash
git diff --stat HEAD~4..HEAD
git status --short
git add README.md DESIGN.md
git commit -m "docs: describe persistent session history"
```

- [ ] **Step 4: Re-run the verification commands after the final commit and report exact results.**


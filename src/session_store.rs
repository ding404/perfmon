use std::collections::HashMap;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::time::{SystemTime, UNIX_EPOCH};

pub(crate) const RETENTION_SECS: u64 = 3 * 365 * 24 * 60 * 60;

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct SessionHistory {
    pub user: String,
    pub tty: String,
    pub cycles: Vec<LoginCycle>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct LoginCycle {
    pub login_time: u64,
    pub logout_time: Option<u64>,
    pub processes: Vec<ProcessHistory>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct ProcessHistory {
    pub pid: Option<u32>,
    pub start_ticks: u64,
    pub comm: String,
    pub started_at: u64,
    pub stopped_at: Option<u64>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct ObservedSession {
    pub user: String,
    pub tty: String,
    pub login_time: u64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct ObservedProcess {
    pub user: String,
    pub tty: String,
    pub pid: Option<u32>,
    pub start_ticks: u64,
    pub comm: String,
    pub started_at: u64,
}

pub(crate) struct SessionStore {
    pub sessions: Vec<SessionHistory>,
    path: PathBuf,
}

impl SessionStore {
    pub(crate) fn load(path: PathBuf, now: u64) -> Self {
        let sessions = fs::read_to_string(&path)
            .ok()
            .map(|text| decode_store(&text))
            .unwrap_or_default();
        let mut store = Self { sessions, path };
        store.prune(now.saturating_sub(RETENTION_SECS));
        store
    }

    #[cfg(test)]
    pub(crate) fn from_histories(sessions: Vec<SessionHistory>) -> Self {
        Self {
            sessions,
            path: PathBuf::from("/tmp/netmon-session-store-test.tsv"),
        }
    }

    pub(crate) fn save(&mut self, now: u64) {
        self.prune(now.saturating_sub(RETENTION_SECS));
        let text = encode_store(&self.sessions);
        let tmp = self
            .path
            .with_extension(format!("tmp-{}", std::process::id()));
        let result = (|| {
            let mut file = OpenOptions::new().write(true).create_new(true).open(&tmp)?;
            file.write_all(text.as_bytes())?;
            file.sync_all()?;
            file.set_permissions(fs::Permissions::from_mode(0o600))?;
            fs::rename(&tmp, &self.path)
        })();
        if result.is_err() {
            let _ = fs::remove_file(tmp);
        }
    }

    pub(crate) fn observe(
        &mut self,
        sessions: &[ObservedSession],
        processes: &[ObservedProcess],
        now: u64,
    ) {
        let mut active_cycles: HashMap<(String, String), usize> = HashMap::new();
        for observed in sessions {
            let session_index = self.session_index(&observed.user, &observed.tty);
            let cycle_index = self.open_cycle_index(session_index, observed.login_time, now);
            active_cycles.insert((observed.user.clone(), observed.tty.clone()), cycle_index);
        }

        let mut seen_processes = Vec::new();
        for process in processes {
            let key = (process.user.clone(), process.tty.clone());
            let Some(&cycle_index) = active_cycles.get(&key) else {
                continue;
            };
            let session_index = self.session_index(&process.user, &process.tty);
            let cycle = &mut self.sessions[session_index].cycles[cycle_index];
            let existing = cycle.processes.iter_mut().find(|candidate| {
                candidate.pid == process.pid && candidate.start_ticks == process.start_ticks
            });
            if let Some(existing) = existing {
                existing.comm = process.comm.clone();
            } else {
                cycle.processes.push(ProcessHistory {
                    pid: process.pid,
                    start_ticks: process.start_ticks,
                    comm: process.comm.clone(),
                    started_at: process.started_at,
                    stopped_at: None,
                });
            }
            seen_processes.push((session_index, cycle_index, process.pid, process.start_ticks));
        }

        for (session_index, session) in self.sessions.iter_mut().enumerate() {
            for (cycle_index, cycle) in session.cycles.iter_mut().enumerate() {
                for process in &mut cycle.processes {
                    let seen = seen_processes.iter().any(|(s, c, pid, ticks)| {
                        *s == session_index
                            && *c == cycle_index
                            && *pid == process.pid
                            && *ticks == process.start_ticks
                    });
                    if !seen && process.stopped_at.is_none() {
                        process.stopped_at = Some(now);
                    }
                }
            }
        }

        for (session_index, session) in self.sessions.iter_mut().enumerate() {
            let key = (session.user.clone(), session.tty.clone());
            if !active_cycles.contains_key(&key) {
                for cycle in &mut session.cycles {
                    if cycle.logout_time.is_none() {
                        cycle.logout_time = Some(now);
                    }
                }
            } else {
                let active_cycle = active_cycles[&key];
                for (index, cycle) in session.cycles.iter_mut().enumerate() {
                    if index != active_cycle && cycle.logout_time.is_none() {
                        cycle.logout_time = Some(now);
                    }
                }
            }
            let _ = session_index;
        }
        self.prune(now.saturating_sub(RETENTION_SECS));
    }

    pub(crate) fn prune(&mut self, cutoff: u64) {
        for session in &mut self.sessions {
            for cycle in &mut session.cycles {
                cycle.processes.retain(|process| {
                    process.started_at >= cutoff
                        || process.stopped_at.is_some_and(|stopped| stopped >= cutoff)
                });
            }
            session.cycles.retain(|cycle| {
                cycle.login_time >= cutoff
                    || cycle.logout_time.is_some_and(|logout| logout >= cutoff)
                    || !cycle.processes.is_empty()
            });
            session
                .cycles
                .sort_by_key(|cycle| std::cmp::Reverse(cycle.login_time));
        }
        self.sessions.retain(|session| !session.cycles.is_empty());
        self.sessions.sort_by(|a, b| {
            latest_login(b)
                .cmp(&latest_login(a))
                .then_with(|| a.user.cmp(&b.user))
                .then_with(|| a.tty.cmp(&b.tty))
        });
    }

    #[cfg(test)]
    fn sessions_for_user(&self, user: &str) -> Vec<SessionHistory> {
        let mut sessions: Vec<_> = self
            .sessions
            .iter()
            .filter(|session| session.user == user)
            .cloned()
            .collect();
        sessions.sort_by(|a, b| {
            latest_login(b)
                .cmp(&latest_login(a))
                .then_with(|| a.tty.cmp(&b.tty))
        });
        sessions
    }

    fn session_index(&mut self, user: &str, tty: &str) -> usize {
        if let Some(index) = self
            .sessions
            .iter()
            .position(|session| session.user == user && session.tty == tty)
        {
            return index;
        }
        self.sessions.push(SessionHistory {
            user: user.to_string(),
            tty: tty.to_string(),
            cycles: Vec::new(),
        });
        self.sessions.len() - 1
    }

    fn open_cycle_index(&mut self, session_index: usize, login_time: u64, now: u64) -> usize {
        if let Some(index) = self.sessions[session_index]
            .cycles
            .iter()
            .position(|cycle| cycle.logout_time.is_none() && cycle.login_time == login_time)
        {
            return index;
        }
        for cycle in &mut self.sessions[session_index].cycles {
            if cycle.logout_time.is_none() {
                cycle.logout_time = Some(now);
            }
        }
        self.sessions[session_index].cycles.push(LoginCycle {
            login_time,
            logout_time: None,
            processes: Vec::new(),
        });
        self.sessions[session_index].cycles.len() - 1
    }
}

pub(crate) fn session_store_path(uid: u32) -> PathBuf {
    PathBuf::from(format!("/tmp/netmon-sessions-{uid}.tsv"))
}

pub(crate) fn now_epoch_seconds() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_secs())
        .unwrap_or(0)
}

fn latest_login(session: &SessionHistory) -> u64 {
    session
        .cycles
        .iter()
        .map(|cycle| cycle.login_time)
        .max()
        .unwrap_or(0)
}

fn encode_store(sessions: &[SessionHistory]) -> String {
    let mut out = String::new();
    for session in sessions {
        out.push_str(&format!(
            "v1\tS\t{}\t{}\n",
            encode_string(&session.user),
            encode_string(&session.tty)
        ));
        for cycle in &session.cycles {
            out.push_str(&format!(
                "v1\tL\t{}\t{}\t{}\t{}\n",
                encode_string(&session.user),
                encode_string(&session.tty),
                cycle.login_time,
                cycle.logout_time.unwrap_or(0)
            ));
            for process in &cycle.processes {
                out.push_str(&format!(
                    "v1\tP\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\n",
                    encode_string(&session.user),
                    encode_string(&session.tty),
                    cycle.login_time,
                    process.pid.unwrap_or(0),
                    process.start_ticks,
                    encode_string(&process.comm),
                    process.started_at,
                    process.stopped_at.unwrap_or(0)
                ));
            }
        }
    }
    out
}

fn decode_store(text: &str) -> Vec<SessionHistory> {
    let mut sessions = Vec::new();
    for line in text.lines() {
        let fields: Vec<_> = line.split('\t').collect();
        if fields.len() < 2 || fields[0] != "v1" {
            continue;
        }
        match fields[1] {
            "S" if fields.len() == 4 => {
                let (Some(user), Some(tty)) = (decode_string(fields[2]), decode_string(fields[3]))
                else {
                    continue;
                };
                if !sessions
                    .iter()
                    .any(|s: &SessionHistory| s.user == user && s.tty == tty)
                {
                    sessions.push(SessionHistory {
                        user,
                        tty,
                        cycles: Vec::new(),
                    });
                }
            }
            "L" if fields.len() == 6 => {
                let (Some(user), Some(tty), Some(login_time), Some(logout_time)) = (
                    decode_string(fields[2]),
                    decode_string(fields[3]),
                    fields[4].parse::<u64>().ok(),
                    fields[5].parse::<u64>().ok(),
                ) else {
                    continue;
                };
                let session = get_or_create_session(&mut sessions, user, tty);
                if !session
                    .cycles
                    .iter()
                    .any(|cycle| cycle.login_time == login_time)
                {
                    session.cycles.push(LoginCycle {
                        login_time,
                        logout_time: (logout_time != 0).then_some(logout_time),
                        processes: Vec::new(),
                    });
                }
            }
            "P" if fields.len() == 10 => {
                let (
                    Some(user),
                    Some(tty),
                    Some(login_time),
                    Some(pid),
                    Some(start_ticks),
                    Some(comm),
                    Some(started_at),
                    Some(stopped_at),
                ) = (
                    decode_string(fields[2]),
                    decode_string(fields[3]),
                    fields[4].parse::<u64>().ok(),
                    fields[5].parse::<u32>().ok(),
                    fields[6].parse::<u64>().ok(),
                    decode_string(fields[7]),
                    fields[8].parse::<u64>().ok(),
                    fields[9].parse::<u64>().ok(),
                )
                else {
                    continue;
                };
                let session = get_or_create_session(&mut sessions, user, tty);
                let Some(cycle) = session
                    .cycles
                    .iter_mut()
                    .find(|cycle| cycle.login_time == login_time)
                else {
                    continue;
                };
                if !cycle.processes.iter().any(|process| {
                    process.pid == (pid != 0).then_some(pid) && process.start_ticks == start_ticks
                }) {
                    cycle.processes.push(ProcessHistory {
                        pid: (pid != 0).then_some(pid),
                        start_ticks,
                        comm,
                        started_at,
                        stopped_at: (stopped_at != 0).then_some(stopped_at),
                    });
                }
            }
            _ => {}
        }
    }
    sessions
}

fn get_or_create_session(
    sessions: &mut Vec<SessionHistory>,
    user: String,
    tty: String,
) -> &mut SessionHistory {
    if let Some(index) = sessions
        .iter()
        .position(|session| session.user == user && session.tty == tty)
    {
        return &mut sessions[index];
    }
    sessions.push(SessionHistory {
        user,
        tty,
        cycles: Vec::new(),
    });
    sessions.last_mut().unwrap()
}

fn encode_string(value: &str) -> String {
    value
        .as_bytes()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect()
}

fn decode_string(value: &str) -> Option<String> {
    if !value.len().is_multiple_of(2) {
        return None;
    }
    let bytes = (0..value.len())
        .step_by(2)
        .map(|index| u8::from_str_radix(&value[index..index + 2], 16).ok())
        .collect::<Option<Vec<_>>>()?;
    String::from_utf8(bytes).ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_history(user: &str) -> SessionHistory {
        SessionHistory {
            user: user.to_string(),
            tty: "pts/2".to_string(),
            cycles: vec![LoginCycle {
                login_time: 100,
                logout_time: Some(300),
                processes: vec![ProcessHistory {
                    pid: Some(42),
                    start_ticks: 7,
                    comm: "bash\tworker\nnext".to_string(),
                    started_at: 110,
                    stopped_at: Some(200),
                }],
            }],
        }
    }

    fn old_cycle_with_recent_process() -> SessionHistory {
        SessionHistory {
            user: "old".to_string(),
            tty: "pts/9".to_string(),
            cycles: vec![LoginCycle {
                login_time: 10,
                logout_time: Some(20),
                processes: vec![ProcessHistory {
                    pid: Some(1),
                    start_ticks: 1,
                    comm: "sh".to_string(),
                    started_at: 2,
                    stopped_at: Some(1_100),
                }],
            }],
        }
    }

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
        assert_eq!(store.sessions.len(), 1);
        assert_eq!(store.sessions[0].cycles.len(), 1);
        assert_eq!(store.sessions[0].cycles[0].processes.len(), 1);
    }

    #[test]
    fn save_and_load_round_trip_through_a_private_file() {
        let path = std::env::temp_dir().join(format!(
            "netmon-session-store-test-{}-{}.tsv",
            std::process::id(),
            now_epoch_seconds()
        ));
        let mut store = SessionStore {
            sessions: vec![sample_history("alice")],
            path: path.clone(),
        };
        store.save(301);
        let loaded = SessionStore::load(path.clone(), 301);
        assert_eq!(loaded.sessions, store.sessions);
        assert_eq!(
            fs::metadata(&path).unwrap().permissions().mode() & 0o777,
            0o600
        );
        let _ = fs::remove_file(path);
    }

    #[test]
    fn store_path_is_scoped_to_the_effective_uid() {
        assert_eq!(
            session_store_path(1234),
            PathBuf::from("/tmp/netmon-sessions-1234.tsv")
        );
    }

    #[test]
    fn observation_deduplicates_lifetimes_and_closes_missing_records() {
        let mut store = SessionStore::from_histories(Vec::new());
        let session = ObservedSession {
            user: "alice".to_string(),
            tty: "pts/2".to_string(),
            login_time: 100,
        };
        let first = ObservedProcess {
            user: "alice".to_string(),
            tty: "pts/2".to_string(),
            pid: Some(42),
            start_ticks: 7,
            comm: "bash".to_string(),
            started_at: 110,
        };
        store.observe(
            std::slice::from_ref(&session),
            std::slice::from_ref(&first),
            120,
        );
        store.observe(&[session], &[first], 130);
        store.observe(&[], &[], 140);

        let history = &store.sessions_for_user("alice")[0];
        assert_eq!(history.cycles.len(), 1);
        assert_eq!(history.cycles[0].processes.len(), 1);
        assert_eq!(history.cycles[0].processes[0].stopped_at, Some(140));
        assert_eq!(history.cycles[0].logout_time, Some(140));
    }

    #[test]
    fn reused_pid_with_new_start_ticks_creates_a_second_process_record() {
        let mut store = SessionStore::from_histories(Vec::new());
        let session = ObservedSession {
            user: "alice".to_string(),
            tty: "pts/2".to_string(),
            login_time: 100,
        };
        let process = |ticks, started_at| ObservedProcess {
            user: "alice".to_string(),
            tty: "pts/2".to_string(),
            pid: Some(42),
            start_ticks: ticks,
            comm: "sh".to_string(),
            started_at,
        };
        store.observe(std::slice::from_ref(&session), &[process(7, 110)], 120);
        store.observe(&[session], &[process(8, 130)], 140);

        let processes = &store.sessions_for_user("alice")[0].cycles[0].processes;
        assert_eq!(processes.len(), 2);
        assert_eq!(processes[0].stopped_at, Some(140));
        assert_eq!(processes[1].stopped_at, None);
    }
}

use crate::model::{Config, Identity, Release};
use chrono::{DateTime, Duration, Utc};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs::{self, File, OpenOptions};
use std::io::{self, BufReader, BufWriter, Write};
use std::path::{Path, PathBuf};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Retention {
    pub days: u32,
    pub records: u32,
}

impl Default for Retention {
    fn default() -> Self {
        Self {
            days: 90,
            records: 120,
        }
    }
}

impl Retention {
    pub fn new(days: u32, records: u32) -> Result<Self, String> {
        if !(31..=3650).contains(&days) || !(1..=1000).contains(&records) {
            return Err("Enter 31–3650 archive days and 1–1000 records.".into());
        }
        Ok(Self { days, records })
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Entry {
    pub repository: String,
    pub run_id: u64,
    pub attempt: u32,
    #[serde(default)]
    pub number: Option<u64>,
    pub title: String,
    pub url: String,
    pub updated_at: DateTime<Utc>,
    pub status: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub approved_at: Option<DateTime<Utc>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub finished_at: Option<DateTime<Utc>>,
    #[serde(default)]
    pub submitted_at: Option<DateTime<Utc>>,
    #[serde(default)]
    pub waiting_since: Option<DateTime<Utc>>,
    #[serde(default)]
    pub reference: Option<String>,
    #[serde(default)]
    pub sha: Option<String>,
    #[serde(default)]
    pub failed_step: Option<String>,
    #[serde(default)]
    pub files: Vec<String>,
}

impl Entry {
    pub fn status_label(&self) -> &str {
        match self.status.as_str() {
            "success" => "Succeeded",
            "failure" => "Failed",
            "cancelled" => "Cancelled",
            "rejected" => "Rejected",
            "timed_out" => "Timed out",
            "action_required" => "Action required",
            "neutral" => "Neutral",
            "skipped" => "Skipped",
            "stale" => "Stale",
            "startup_failure" => "Startup failed",
            value => value,
        }
    }

    pub fn identity(&self) -> Identity {
        Identity(self.repository.clone(), self.run_id, self.attempt)
    }

    pub fn valid(&self) -> bool {
        let valid_repo = self
            .repository
            .split_once('/')
            .is_some_and(|(owner, name)| {
                owner
                    .as_bytes()
                    .first()
                    .is_some_and(u8::is_ascii_alphanumeric)
                    && owner
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b == b'-')
                    && !name.is_empty()
                    && !matches!(name, "." | "..")
                    && name
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
            });
        if !valid_repo || self.run_id == 0 || self.attempt == 0 || self.number == Some(0) {
            return false;
        }
        let base = format!(
            "https://github.com/{}/actions/runs/{}",
            self.repository, self.run_id
        );
        (self.url == base || self.url == format!("{base}/attempts/{}", self.attempt))
            && terminal(&self.status).is_some()
    }

    pub fn from_release(release: &Release, status: &str, updated_at: DateTime<Utc>) -> Self {
        Self {
            repository: release.repository.clone(),
            run_id: release.run_id,
            attempt: release.attempt,
            number: None,
            title: release.title.clone(),
            url: format!("{}/attempts/{}", release.url, release.attempt),
            updated_at,
            status: status.to_owned(),
            approved_at: None,
            finished_at: None,
            submitted_at: release.submitted_at,
            waiting_since: release.waiting_since,
            reference: None,
            sha: release.sha.clone(),
            failed_step: release.failed_step.clone(),
            files: release.files.clone(),
        }
    }

    pub fn elapsed(&self) -> Option<String> {
        let (start, finish) = (self.approved_at?, self.finished_at?);
        (start <= finish).then(|| crate::progress::elapsed(start, finish))
    }
}

fn first_timestamp(a: Option<DateTime<Utc>>, b: Option<DateTime<Utc>>) -> Option<DateTime<Utc>> {
    a.into_iter().chain(b).min()
}

fn terminal(status: &str) -> Option<&'static str> {
    match status
        .trim()
        .to_ascii_lowercase()
        .replace(' ', "_")
        .as_str()
    {
        "success" | "succeeded" | "signed" => Some("success"),
        "failure" | "failed" => Some("failure"),
        "rejected" => Some("rejected"),
        "cancelled" | "canceled" => Some("cancelled"),
        "timed_out" | "timeout" => Some("timed_out"),
        "action_required" => Some("action_required"),
        "skipped" => Some("skipped"),
        "neutral" => Some("neutral"),
        "stale" => Some("stale"),
        "startup_failure" => Some("startup_failure"),
        _ => None,
    }
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Archive {
    pub retention: Retention,
    pub entries: Vec<Entry>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    approvals: Vec<Approval>,
}

// Keep the accepted review timestamp even if the GUI closes before the workflow finishes.
// GitHub's review list has no approval timestamps. Queue entry and job start times include different intervals.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Approval {
    pub repository: String,
    pub run_id: u64,
    pub attempt: u32,
    pub approved_at: DateTime<Utc>,
}

impl Approval {
    fn key(&self) -> (String, u64, u32) {
        (
            self.repository.to_ascii_lowercase(),
            self.run_id,
            self.attempt,
        )
    }
}

impl Archive {
    pub fn approval_at(&self, id: &Identity) -> Option<DateTime<Utc>> {
        self.approvals
            .iter()
            .find(|a| {
                a.repository.eq_ignore_ascii_case(&id.0) && a.run_id == id.1 && a.attempt == id.2
            })
            .map(|a| a.approved_at)
            .or_else(|| {
                self.entries
                    .iter()
                    .find(|e| e.identity() == *id)?
                    .approved_at
            })
    }

    pub fn folder_for(coordinator: &str) -> io::Result<PathBuf> {
        let root = Config::folder()?;
        let legacy = Config::load()
            .ok()
            .and_then(|c| crate::onboarding::configured_coordinator(&c.worker_checkout));
        Self::queue_folder(&root, coordinator, legacy.as_deref())
    }

    fn queue_folder(root: &Path, coordinator: &str, legacy: Option<&str>) -> io::Result<PathBuf> {
        if !crate::onboarding::valid_repo(coordinator) {
            return Err(io::Error::other(
                "Select a signing queue to open its archive.",
            ));
        }
        // The pre-0.2.5 archive stays at its original location so an older app can still finish a release.
        // Bind it to its original coordinator once. Other queues get independent files and retention locks.
        fs::create_dir_all(root)?;
        let lock = OpenOptions::new()
            .create(true)
            .truncate(false)
            .read(true)
            .write(true)
            .open(root.join("archive.lock"))?;
        lock.lock()?;
        let marker = root.join("archive-coordinator.txt");
        let owner = match fs::read_to_string(&marker) {
            Ok(saved) => Some(saved),
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                if let Some(name) = legacy.filter(|s| crate::onboarding::valid_repo(s)) {
                    let temporary = root.join("archive-coordinator.tmp");
                    fs::write(&temporary, name)?;
                    fs::rename(temporary, marker)?;
                    Some(name.to_owned())
                } else {
                    None
                }
            }
            Err(e) => return Err(e),
        };
        if owner
            .as_deref()
            .is_some_and(|name| name.eq_ignore_ascii_case(coordinator))
        {
            return Ok(root.to_owned());
        }
        let mut path = root.join("queues");
        for part in coordinator.to_ascii_lowercase().split('/') {
            // Prefix reserved Windows device names and encode trailing dots.
            path.push(format!("q-{}", part.replace('.', "%2e")));
        }
        Ok(path)
    }

    pub(super) fn update_at(
        folder: &Path,
        observations: &[Entry],
        retention: Option<Retention>,
        now: DateTime<Utc>,
    ) -> io::Result<Self> {
        Self::transaction(folder, observations, retention, None, now).map(|(archive, _)| archive)
    }

    pub(super) fn transaction(
        folder: &Path,
        observations: &[Entry],
        retention: Option<Retention>,
        approval: Option<Approval>,
        now: DateTime<Utc>,
    ) -> io::Result<(Self, Vec<Entry>)> {
        fs::create_dir_all(folder)?;
        // All instances hold the same OS file lock for the entire read/merge/replace transaction.
        // Dropping the handle on error or process exit releases it. Never delete the lock file.
        let lock = OpenOptions::new()
            .create(true)
            .truncate(false)
            .read(true)
            .write(true)
            .open(folder.join("archive.lock"))?;
        lock.lock()?;
        let target = folder.join("archive.json");
        let previous: Self = match File::open(&target) {
            Ok(file) => serde_json::from_reader(BufReader::new(file))?,
            Err(error) if error.kind() == io::ErrorKind::NotFound => Self::default(),
            Err(error) => return Err(error),
        };
        let mut current = previous.clone();
        // Version 0.1.0 accepted lower positive values for this Windows account. Upgrade
        // those settings in the same transaction, so later workers see the new minimum.
        if (1..=3650).contains(&current.retention.days)
            && (1..=1000).contains(&current.retention.records)
        {
            current.retention.days = current.retention.days.max(31);
        }
        let completed = current.apply(observations, retention, approval, now)?;
        if current != previous {
            let temporary = folder.join("archive.json.tmp");
            // A crash may have left the uncommitted file from the last writer.
            match fs::remove_file(&temporary) {
                Ok(()) => {}
                Err(error) if error.kind() == io::ErrorKind::NotFound => {}
                Err(error) => return Err(error),
            }
            let result = (|| {
                let file = File::create_new(&temporary)?;
                let mut writer = BufWriter::new(&file);
                serde_json::to_writer(&mut writer, &current)?;
                writer.flush()?;
                drop(writer);
                file.sync_all()?;
                drop(file);
                fs::rename(&temporary, &target)
            })();
            if result.is_err() {
                let _ = fs::remove_file(&temporary);
            }
            result?;
        }
        Ok((current, completed))
    }

    pub fn merge(
        &mut self,
        observations: &[Entry],
        retention: Option<Retention>,
        now: DateTime<Utc>,
    ) -> io::Result<()> {
        self.apply(observations, retention, None, now).map(|_| ())
    }

    pub fn apply(
        &mut self,
        observations: &[Entry],
        retention: Option<Retention>,
        approval: Option<Approval>,
        now: DateTime<Utc>,
    ) -> io::Result<Vec<Entry>> {
        let limit = retention.unwrap_or(self.retention);
        Retention::new(limit.days, limit.records).map_err(io::Error::other)?;
        let mut attempts = BTreeMap::new();
        for observation in self.entries.iter().chain(observations) {
            if !observation.valid() {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "Invalid terminal signing request in archive.",
                ));
            }
            let key = (
                observation.repository.to_ascii_lowercase(),
                observation.run_id,
                observation.attempt,
            );
            let mut incoming = observation.clone();
            incoming.status = terminal(&observation.status)
                .expect("validated terminal status")
                .into();
            if let Some(previous) = attempts.remove(&key) {
                incoming = merge_attempt(previous, incoming);
            }
            attempts.insert(key, incoming);
        }
        let mut starts: BTreeMap<_, Approval> = BTreeMap::new();
        for a in self.approvals.iter().chain(approval.as_ref()) {
            starts
                .entry(a.key())
                .and_modify(|old| old.approved_at = old.approved_at.min(a.approved_at))
                .or_insert_with(|| a.clone());
        }
        for (key, entry) in &mut attempts {
            if let Some(finished_at) = entry.finished_at {
                if let Some(start) = starts.remove(key) {
                    entry.approved_at = first_timestamp(entry.approved_at, Some(start.approved_at));
                }
                entry.updated_at = finished_at;
            }
        }
        let cutoff = now - Duration::days(i64::from(limit.days));
        let mut retained: Vec<_> = attempts.into_values().collect();
        retained.sort_unstable_by(|a, b| {
            b.updated_at
                .cmp(&a.updated_at)
                .then_with(|| a.repository.cmp(&b.repository))
                .then_with(|| b.run_id.cmp(&a.run_id))
                .then_with(|| b.attempt.cmp(&a.attempt))
        });
        let recent = retained.partition_point(|e| e.updated_at >= cutoff);
        retained.truncate(recent.max(limit.records as usize));
        let known: std::collections::BTreeSet<_> = self
            .entries
            .iter()
            .filter(|e| e.elapsed().is_some())
            .map(Entry::identity)
            .collect();
        let completed = retained
            .iter()
            .filter(|e| e.elapsed().is_some() && !known.contains(&e.identity()))
            .cloned()
            .collect();
        // A GitHub workflow can wait or run for up to 35 days after approval. Allow the full
        // retention interval after that for the workstation to reconnect and observe completion.
        self.approvals = starts
            .into_values()
            .filter(|a| a.approved_at >= cutoff - Duration::days(35))
            .collect();
        self.entries = retained;
        self.retention = limit;
        Ok(completed)
    }
}

fn merge_attempt(old: Entry, new: Entry) -> Entry {
    let (mut latest, earlier) = if old.updated_at > new.updated_at {
        (old, new)
    } else {
        (new, old)
    };
    latest.number = latest.number.or(earlier.number);
    latest.approved_at = first_timestamp(latest.approved_at, earlier.approved_at);
    latest.finished_at = latest.finished_at.or(earlier.finished_at);
    latest.submitted_at = latest.submitted_at.or(earlier.submitted_at);
    latest.reference = latest.reference.or(earlier.reference);
    latest.sha = latest.sha.or(earlier.sha);
    latest.waiting_since = latest.waiting_since.or(earlier.waiting_since);
    if latest.title.is_empty() {
        latest.title = earlier.title;
    }
    if latest.files.is_empty() {
        latest.files = earlier.files;
    }
    // GitHub can expose an operator rejection as a generic failure or cancellation.
    let same_rejection = matches!(
        (latest.status.as_str(), earlier.status.as_str()),
        ("rejected", "failure" | "cancelled") | ("failure" | "cancelled", "rejected")
    );
    if same_rejection || latest.status == earlier.status {
        // A second observation of the same terminal outcome must not restart retention.
        latest.updated_at = earlier.updated_at;
        if same_rejection {
            latest.status = "rejected".into();
        }
        latest.failed_step = latest.failed_step.or(earlier.failed_step);
    }
    if earlier
        .url
        .ends_with(&format!("/attempts/{}", latest.attempt))
    {
        latest.url = earlier.url;
        latest.repository = earlier.repository;
    }
    latest
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use std::sync::{
        Arc, Barrier,
        atomic::{AtomicU32, Ordering},
    };
    use std::thread;

    fn at(day: i64) -> DateTime<Utc> {
        DateTime::from_timestamp(1_798_070_400 + day * 86_400, 0).unwrap()
    }

    fn entry(id: u64, attempt: u32, day: i64, result: &str) -> Entry {
        Entry {
            repository: "fixture/source".into(),
            run_id: id,
            attempt,
            number: Some(id),
            title: format!("Rehearsal #{id}"),
            url: format!("https://github.com/fixture/source/actions/runs/{id}/attempts/{attempt}"),
            updated_at: at(day),
            status: result.into(),
            approved_at: None,
            finished_at: None,
            submitted_at: Some(at(day - 1)),
            waiting_since: None,
            reference: Some("main".into()),
            sha: None,
            failed_step: None,
            files: vec!["demo.exe".into()],
        }
    }

    struct Folder(PathBuf);

    #[test]
    fn the_old_archive_and_approval_timing_stay_with_the_original_queue() {
        let temp = Folder::create();
        let first = Archive::queue_folder(&temp.0, "Org/Release", Some("Org/Release")).unwrap();
        let second = Archive::queue_folder(&temp.0, "org/next", Some("org/next")).unwrap();
        assert_eq!(first, temp.0);
        assert_ne!(first, second);
        assert_eq!(
            Archive::queue_folder(&temp.0, "ORG/RELEASE", None).unwrap(),
            first
        );
        let request = entry(42, 1, 5, "failure");
        Archive::update_at(&first, std::slice::from_ref(&request), None, at(6)).unwrap();
        let isolated = Archive::update_at(&second, &[], None, at(6)).unwrap();
        assert!(isolated.entries.is_empty() && isolated.approval_at(&request.identity()).is_none());
        assert_ne!(
            Archive::queue_folder(&temp.0, "org/next.", None).unwrap(),
            second
        );
        assert!(Archive::queue_folder(&temp.0, "../next", None).is_err());
    }

    impl Folder {
        fn create() -> Self {
            static NEXT: AtomicU32 = AtomicU32::new(0);
            loop {
                let path = std::env::temp_dir().join(format!(
                    "signbouncer-archive-test-{}-{}",
                    std::process::id(),
                    NEXT.fetch_add(1, Ordering::Relaxed)
                ));
                match fs::create_dir(&path) {
                    Ok(()) => return Self(path),
                    Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {}
                    Err(e) => panic!("Could not create archive fixture: {e}"),
                }
            }
        }
    }

    impl Drop for Folder {
        fn drop(&mut self) {
            fs::remove_dir_all(&self.0).expect("remove archive fixture");
        }
    }

    #[test]
    fn historical_failures_survive_successful_reruns_and_stale_refreshes() {
        let mut failed = entry(5, 1, 2, "failure");
        failed.failed_step = Some("Check environment".into());
        let passed = entry(5, 2, 4, "success");
        let mut archive = Archive::default();
        archive
            .merge(&[passed.clone(), failed.clone()], None, at(5))
            .unwrap();
        let mut incomplete = failed.clone();
        incomplete.updated_at = at(3);
        incomplete.title.clear();
        incomplete.failed_step = None;
        incomplete.files.clear();
        incomplete.number = None;
        incomplete.url = "https://github.com/fixture/source/actions/runs/5".into();
        archive.merge(&[incomplete], None, at(5)).unwrap();
        assert_eq!(archive.entries, [passed, failed]);
    }

    #[test]
    fn repeated_rejection_or_generic_failure_cannot_extend_retention() {
        let mut first = entry(5, 1, 1, "failure");
        first.failed_step = Some("Operator approval".into());
        let later = entry(5, 1, 10, "rejected");
        let duplicate = entry(5, 1, 20, "cancelled");
        let mut archive = Archive::default();
        archive
            .merge(&[first.clone(), later, duplicate], None, at(21))
            .unwrap();
        assert_eq!(archive.entries.len(), 1);
        assert_eq!(archive.entries[0].status, "rejected");
        assert_eq!(archive.entries[0].updated_at, first.updated_at);
        assert_eq!(archive.entries[0].failed_step, first.failed_step);
        archive
            .merge(
                &[entry(10, 1, 32, "success")],
                Some(Retention::new(31, 1).unwrap()),
                at(33),
            )
            .unwrap();
        assert_eq!(archive.entries[0].run_id, 10);
        assert_eq!(archive.entries.len(), 1);
    }

    #[test]
    fn stores_latest_outcome_and_ignores_uncertain_or_unrelated_links() {
        let success = entry(9, 2, 6, "success");
        let mut old_failure = entry(9, 2, 4, "failure");
        old_failure.failed_step = Some("outdated".into());
        let mut archive = Archive::default();
        archive
            .merge(&[success.clone(), old_failure], None, at(10))
            .unwrap();
        assert_eq!(archive.entries, std::slice::from_ref(&success));
        let mut bad = success.clone();
        bad.status = "in_progress".into();
        assert!(!bad.valid());
        let mut unsafe_link = success.clone();
        for url in [
            "https://example.com/fixture/source/actions/runs/9",
            "https://github.com/fixture/other/actions/runs/9",
            "https://github.com/fixture/source/actions/runs/8",
            "https://github.com/fixture/source/actions/runs/9/attempts/1",
            "https://github.com/fixture/source/actions/runs/9?next=/unrelated",
        ] {
            unsafe_link.url = url.into();
            assert!(!unsafe_link.valid());
        }
        let initial = archive.clone();
        assert!(archive.merge(&[bad], None, at(10)).is_err());
        assert_eq!(archive, initial);
    }

    #[test]
    fn retention_limits_apply_on_count_and_age_and_survive_restart() {
        assert_eq!(Retention::default(), Retention::new(90, 120).unwrap());
        for (days, records) in [(0, 120), (30, 120), (3651, 120), (90, 0), (90, 1001)] {
            assert!(Retention::new(days, records).is_err());
        }
        let tmp = Folder::create();
        let limit = Retention::new(31, 2).unwrap();
        let data: Vec<_> = (1..=35u64)
            .map(|id| entry(id, 1, if id <= 33 { 10 } else { 16 }, "success"))
            .collect();
        let archive = Archive::update_at(&tmp.0, &data, Some(limit), at(20)).unwrap();
        assert_eq!(archive.entries.len(), 35);
        assert_eq!(archive.entries[0].run_id, 35);
        assert_eq!(archive.entries[34].run_id, 1);
        let reloaded = Archive::update_at(&tmp.0, &[], None, at(42)).unwrap();
        assert_eq!(reloaded.retention, limit);
        assert_eq!(reloaded.entries, [data[34].clone(), data[33].clone()]);
        assert_eq!(
            Archive::update_at(&tmp.0, &[], None, at(100))
                .unwrap()
                .entries,
            reloaded.entries
        );
        let stored: Archive =
            serde_json::from_slice(&fs::read(tmp.0.join("archive.json")).unwrap()).unwrap();
        assert_eq!(stored, reloaded);
    }

    #[test]
    fn a_busy_day_keeps_every_attempt_and_both_limits_must_be_exceeded() {
        let mut archive = Archive::default();
        let recent: Vec<_> = (1..=121).map(|id| entry(id, 1, 9, "success")).collect();
        archive.merge(&recent, None, at(10)).unwrap();
        assert_eq!(archive.entries.len(), 121);
        archive.merge(&[], None, at(100)).unwrap();
        assert_eq!(archive.entries.len(), 120);
        assert_eq!(archive.entries.last().unwrap().run_id, 2);
    }

    #[test]
    fn valid_legacy_retention_below_the_floor_is_upgraded_on_disk() {
        let tmp = Folder::create();
        let file = tmp.0.join("archive.json");
        fs::write(
            &file,
            br#"{"retention":{"days":7,"records":12},"entries":[]}"#,
        )
        .unwrap();
        let upgraded = Archive::update_at(&tmp.0, &[], None, at(5)).unwrap();
        assert_eq!(upgraded.retention, Retention::new(31, 12).unwrap());
        assert_eq!(
            serde_json::from_slice::<Archive>(&fs::read(&file).unwrap()).unwrap(),
            upgraded
        );
    }

    #[test]
    fn concurrent_writers_keep_all_attempts_and_preserve_damaged_history() {
        let tmp = Folder::create();
        let barrier = Arc::new(Barrier::new(5));
        thread::scope(|scope| {
            for attempt in 1..=4 {
                let ready = barrier.clone();
                let folder = &tmp.0;
                scope.spawn(move || {
                    ready.wait();
                    Archive::update_at(folder, &[entry(5, attempt, 2, "failure")], None, at(3))
                        .unwrap();
                });
            }
            barrier.wait();
        });
        let archive = Archive::update_at(&tmp.0, &[], None, at(4)).unwrap();
        let attempts: Vec<_> = archive.entries.iter().map(|e| e.attempt).collect();
        assert_eq!(attempts, [4, 3, 2, 1]);
        let path = tmp.0.join("archive.json");
        fs::write(&path, b"{\"entries\":[]}").unwrap();
        assert!(Archive::update_at(&tmp.0, &[entry(9, 1, 3, "success")], None, at(4)).is_err());
        assert_eq!(fs::read(path).unwrap(), br#"{"entries":[]}"#);
    }

    #[test]
    fn restart_then_backfill_records_elapsed_once_for_the_approved_attempt() {
        let tmp = Folder::create();
        let approved = at(2) + Duration::seconds(19);
        let start = Approval {
            repository: "fixture/source".into(),
            run_id: 5,
            attempt: 2,
            approved_at: approved,
        };
        let arrived = |observations: &[Entry], approval| {
            Archive::transaction(&tmp.0, observations, None, approval, at(4)).unwrap()
        };
        let identity = Identity(start.repository.clone(), 5, 2);
        let (pending, trace) = arrived(&[], Some(start.clone()));
        assert!(trace.is_empty());
        assert_eq!(pending.approval_at(&identity), Some(approved));
        assert!(
            pending
                .approval_at(&Identity(start.repository.clone(), 5, 1))
                .is_none()
        );
        let mut second_round = start;
        second_round.approved_at += Duration::seconds(180);
        assert!(arrived(&[], Some(second_round)).1.is_empty());
        let mut first_attempt = entry(5, 1, 1, "failure");
        first_attempt.finished_at = Some(at(1));
        assert!(arrived(&[first_attempt], None).1.is_empty());
        let mut success = entry(5, 2, 2, "success");
        success.finished_at = Some(approved + Duration::seconds(244));
        let (saved, trace) = arrived(std::slice::from_ref(&success), None);
        assert_eq!(trace.len(), 1);
        assert_eq!(trace[0].elapsed().as_deref(), Some("4m 4s"));
        assert_eq!(trace[0].approved_at, Some(approved));
        assert_eq!(trace[0].updated_at, success.finished_at.unwrap());
        assert!(saved.approvals.is_empty());
        assert_eq!(saved.approval_at(&identity), Some(approved));
        assert!(arrived(std::slice::from_ref(&success), None).1.is_empty());
        assert_eq!(arrived(&[], None).0, saved);
    }

    #[test]
    fn legacy_history_loads_without_inferring_an_approval_time() {
        let tmp = Folder::create();
        let old = entry(3, 1, 1, "success");
        assert!(old.submitted_at.is_some());
        fs::write(
            tmp.0.join("archive.json"),
            serde_json::to_vec(&serde_json::json!({
                "retention":{"days":90,"records":120}, "entries":[old]
            }))
            .unwrap(),
        )
        .unwrap();
        let (saved, trace) = Archive::transaction(&tmp.0, &[], None, None, at(2)).unwrap();
        assert!(saved.entries[0].elapsed().is_none());
        assert!(trace.is_empty());
        let mut inconsistent = old;
        inconsistent.approved_at = Some(at(2));
        inconsistent.finished_at = Some(at(1));
        assert!(inconsistent.elapsed().is_none());
    }
}

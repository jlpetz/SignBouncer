use crate::model::{Config, Identity, Release};
use chrono::{DateTime, Duration, Utc};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs::{self, File, OpenOptions};
use std::io::{self, BufReader, BufWriter, Write};
use std::path::Path;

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
        if !(1..=3650).contains(&days) || !(1..=1000).contains(&records) {
            return Err("Enter 1–3650 archive days and 1–1000 records.".into());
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
            submitted_at: release.submitted_at,
            waiting_since: release.waiting_since,
            reference: None,
            sha: None,
            failed_step: release.failed_step.clone(),
            files: release.files.clone(),
        }
    }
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
}

impl Archive {
    pub fn load() -> io::Result<Self> {
        Self::update(&[], None)
    }

    pub fn update(observations: &[Entry], retention: Option<Retention>) -> io::Result<Self> {
        Self::update_at(&Config::folder()?, observations, retention, Utc::now())
    }

    fn update_at(
        folder: &Path,
        observations: &[Entry],
        retention: Option<Retention>,
        now: DateTime<Utc>,
    ) -> io::Result<Self> {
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
        current.merge(observations, retention, now)?;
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
        Ok(current)
    }

    pub fn merge(
        &mut self,
        observations: &[Entry],
        retention: Option<Retention>,
        now: DateTime<Utc>,
    ) -> io::Result<()> {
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
        let cutoff = now - Duration::days(i64::from(limit.days));
        let mut retained: Vec<_> = attempts
            .into_values()
            .filter(|r| r.updated_at > cutoff)
            .collect();
        retained.sort_unstable_by(|a, b| {
            b.updated_at
                .cmp(&a.updated_at)
                .then_with(|| a.repository.cmp(&b.repository))
                .then_with(|| b.run_id.cmp(&a.run_id))
                .then_with(|| b.attempt.cmp(&a.attempt))
        });
        retained.truncate(limit.records as usize);
        self.entries = retained;
        self.retention = limit;
        Ok(())
    }
}

fn merge_attempt(old: Entry, new: Entry) -> Entry {
    let (mut latest, earlier) = if old.updated_at > new.updated_at {
        (old, new)
    } else {
        (new, old)
    };
    latest.number = latest.number.or(earlier.number);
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
            submitted_at: Some(at(day - 1)),
            waiting_since: None,
            reference: Some("main".into()),
            sha: None,
            failed_step: None,
            files: vec!["demo.exe".into()],
        }
    }

    struct Folder(PathBuf);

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
            .merge(&[], Some(Retention::new(20, 3).unwrap()), at(21))
            .unwrap();
        assert!(archive.entries.is_empty());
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
        for (days, records) in [(0, 1), (3651, 1), (1, 0), (1, 1001)] {
            assert!(Retention::new(days, records).is_err());
        }
        let tmp = Folder::create();
        let limit = Retention::new(15, 2).unwrap();
        let data: Vec<_> = [1, 10, 12, 18]
            .into_iter()
            .map(|d| entry(d as u64, 1, d, "success"))
            .collect();
        let archive = Archive::update_at(&tmp.0, &data, Some(limit), at(20)).unwrap();
        assert_eq!(archive.entries, [data[3].clone(), data[2].clone()]);
        let reloaded = Archive::update_at(&tmp.0, &[], None, at(27)).unwrap();
        assert_eq!(reloaded.retention, limit);
        assert_eq!(reloaded.entries, [data[3].clone()]);
        let stored: Archive =
            serde_json::from_slice(&fs::read(tmp.0.join("archive.json")).unwrap()).unwrap();
        assert_eq!(stored, reloaded);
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
}

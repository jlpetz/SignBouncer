use chrono::{DateTime, Duration, Utc};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};
use std::{env, fs, io};

#[derive(Clone, Debug, Default, Deserialize, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Config {
    pub worker_checkout: String,
    pub worker_name: String,
}

impl Config {
    pub fn initial() -> Self {
        Self {
            worker_name: env::var("COMPUTERNAME").unwrap_or_default(),
            ..Default::default()
        }
    }

    pub fn folder() -> io::Result<PathBuf> {
        env::var_os("LOCALAPPDATA")
            .map(|p| PathBuf::from(p).join("SignBouncer"))
            .ok_or_else(|| io::Error::other("Windows did not supply LocalAppData."))
    }

    pub fn load() -> io::Result<Self> {
        Self::load_from(&Self::folder()?)
    }

    pub(crate) fn load_from(folder: &Path) -> io::Result<Self> {
        let legacy = folder.with_file_name("SigningApp");
        // The old root may also contain a launcher's pin file and preview binaries. Migrate only app-owned data.
        if legacy.is_dir() {
            fs::create_dir_all(folder)?;
            let settings = folder.join("settings.json");
            if !settings.try_exists()? {
                let old = legacy.join("settings.json");
                if old.is_file() {
                    match fs::hard_link(&old, &settings) {
                        Ok(()) => {}
                        Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {}
                        Err(error) => return Err(error),
                    }
                }
            }
            let logs = legacy.join("logs");
            let new_logs = folder.join("logs");
            let history = if new_logs.try_exists()? {
                new_logs.join("SigningApp")
            } else {
                new_logs
            };
            if logs.is_dir() && !history.try_exists()? {
                match fs::rename(&logs, &history) {
                    Ok(()) => {}
                    Err(_) if history.is_dir() => {}
                    Err(error) => return Err(error),
                }
            }
        }
        match fs::read(folder.join("settings.json")) {
            Ok(value) => Ok(serde_json::from_slice(&value)?),
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(Self::initial()),
            Err(e) => Err(e),
        }
    }

    pub fn validate(&self) -> Result<(), String> {
        if !Path::new(&self.worker_checkout).is_absolute() {
            return Err("Enter the absolute path of the private worker checkout.".into());
        }
        let name = self.worker_name.as_bytes();
        if name.len() > 64
            || !name.first().is_some_and(u8::is_ascii_alphanumeric)
            || !name
                .iter()
                .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(b))
        {
            return Err("Use up to 64 letters, digits, dots, hyphens or underscores for the worker name. Start with a letter or digit.".into());
        }
        Ok(())
    }
}

#[derive(Clone, Debug, Eq, Hash, Ord, PartialEq, PartialOrd)]
pub struct Identity(pub String, pub u64, pub u32);

impl std::fmt::Display for Identity {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{} · run {} · attempt {}", self.0, self.1, self.2)
    }
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Release {
    pub repository: String,
    pub run_id: u64,
    pub attempt: u32,
    pub title: String,
    #[serde(default)]
    pub sha: Option<String>,
    pub reference: Option<String>,
    pub waiting_since: Option<DateTime<Utc>>,
    pub submitted_at: Option<DateTime<Utc>>,
    pub url: String,
    #[serde(default)]
    pub changes_url: Option<String>,
    pub files: Vec<String>,
    #[serde(default)]
    pub failed_step: Option<String>,
    #[serde(default)]
    pub kind: String,
    #[serde(default)]
    pub can_dismiss: bool,
    #[serde(default)]
    pub batches: crate::progress::Batches,
    #[serde(default)]
    pub batch: String,
    #[serde(default)]
    pub is_tag: bool,
    #[serde(default)]
    pub has_progress: bool,
}

impl Release {
    pub fn retryable(&self) -> bool {
        self.failed_step.is_some()
            || matches!(self.kind.as_str(), "Retry" | "SetupFailure" | "Interrupted")
    }

    pub fn identity(&self) -> Identity {
        Identity(self.repository.clone(), self.run_id, self.attempt)
    }

    pub fn valid(&self) -> bool {
        let parts = self.repository.split('/').collect::<Vec<_>>();
        parts.len() == 2
            && parts.iter().all(|p| {
                !p.is_empty()
                    && *p != "."
                    && *p != ".."
                    && p.bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
            })
            && self.run_id > 0
            && self.attempt > 0
            && self.url
                == format!(
                    "https://github.com/{}/actions/runs/{}",
                    self.repository, self.run_id
                )
    }

    pub fn changes_link(&self) -> Option<&str> {
        let url = self.changes_url.as_deref()?;
        let target = url.strip_prefix(&format!("https://github.com/{}/", self.repository))?;
        let allowed = ["compare/", "commit/", "pull/"]
            .iter()
            .any(|kind| target.starts_with(kind));
        (allowed
            && !target.contains("..//")
            && !target.split('/').any(|p| p == ".." || p == ".")
            && url
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b":/.-_~%".contains(&c)))
        .then_some(url)
    }

    pub fn changes_target(&self) -> Option<crate::review_link::Target> {
        crate::review_link::Target::new(
            &self.repository,
            self.sha.as_deref()?,
            self.reference.as_deref(),
            self.submitted_at,
        )
    }
}

#[derive(Clone, Debug, Deserialize)]
#[serde(tag = "type", rename_all = "lowercase")]
pub enum Event {
    Retention {
        days: u32,
        records: u32,
        #[serde(rename = "canEdit")]
        can_edit: bool,
    },
    Status {
        connected: bool,
        account: Option<String>,
        worker: Option<String>,
        message: String,
        coordinator: Option<String>,
        #[serde(rename = "checkoutHead")]
        checkout_head: Option<String>,
        #[serde(rename = "coordinatorHead")]
        coordinator_head: Option<String>,
        #[serde(rename = "compatibilityError")]
        compatibility_error: Option<String>,
        #[serde(default, rename = "policyUpdateRequired")]
        policy_update_required: bool,
        #[serde(rename = "requiredAppVersion")]
        required_app_version: Option<String>,
    },
    Item(Box<Release>),
    Progress(Box<crate::progress::Update>),
    Archived(Box<crate::archive::Entry>),
    Trace {
        repository: Option<String>,
        #[serde(rename = "runId")]
        run_id: Option<u64>,
        attempt: Option<u32>,
        message: String,
        #[serde(default)]
        terminal: bool,
        at: Option<DateTime<Utc>>,
        #[serde(rename = "githubAt")]
        github_at: Option<DateTime<Utc>>,
    },
}

#[derive(Clone, Debug)]
pub struct Line {
    pub queue: String,
    pub at: DateTime<Utc>,
    pub github_at: Option<DateTime<Utc>>,
    pub text: String,
    pub request: Option<Identity>,
}

impl Line {
    pub fn message(
        &self,
        stamp: impl FnOnce(DateTime<Utc>) -> String,
    ) -> std::borrow::Cow<'_, str> {
        match self.github_at {
            Some(at) => format!("{} · GitHub {}", self.text, stamp(at)).into(),
            None => self.text.as_str().into(),
        }
    }
}

pub fn age(at: Option<DateTime<Utc>>, now: DateTime<Utc>) -> String {
    let Some(at) = at else {
        return "Unknown".into();
    };
    let mins = (now - at).num_minutes().max(0);
    match mins {
        0 => "<1m".into(),
        1..60 => format!("{mins}m"),
        60..1440 => format!("{}h {}m", mins / 60, mins % 60),
        _ => format!("{}d {}h", mins / 1440, (mins % 1440) / 60),
    }
}

pub fn sample(now: DateTime<Utc>) -> (Vec<Release>, Vec<Line>) {
    let mut releases: Vec<Release> = [
        (
            "northstar-labs/orbit",
            "Orbit Desktop 2.4.0",
            7826,
            18,
            31,
            vec!["orbit.exe", "orbit-setup.exe"],
        ),
        (
            "northstar-labs/relay",
            "Relay Agent 1.8.2",
            7903,
            6,
            19,
            vec!["relay-agent.exe"],
        ),
        (
            "northstar-labs/orbit",
            "Orbit CLI 2.4.0",
            7981,
            2,
            11,
            vec!["orbit-cli.exe"],
        ),
    ]
    .into_iter()
    .map(|(repo, title, id, waiting, submitted, files)| Release {
        repository: repo.to_string(),
        run_id: id,
        attempt: 1,
        title: title.to_string(),
        sha: Some(format!("{id:040x}")),
        waiting_since: Some(now - Duration::minutes(waiting)),
        submitted_at: Some(now - Duration::minutes(submitted)),
        url: format!("https://github.com/{repo}/actions/runs/{id}"),
        changes_url: Some(format!("https://github.com/{repo}/compare/v1.0.0...v1.1.0")),
        batches: crate::progress::Batches {
            app: vec![files[0].to_owned()],
            setup: files.iter().skip(1).map(|s| s.to_string()).collect(),
        },
        batch: "app".into(),
        has_progress: true,
        files: files.into_iter().map(str::to_owned).collect(),
        failed_step: None,
        ..Default::default()
    })
    .collect();
    releases.push(Release {
        repository: "northstar-labs/relay".into(),
        run_id: 7764,
        attempt: 1,
        title: "Relay CLI 1.8.1".into(),
        waiting_since: Some(now - Duration::days(1)),
        submitted_at: Some(now - Duration::days(1) - Duration::minutes(4)),
        url: "https://github.com/northstar-labs/relay/actions/runs/7764".into(),
        changes_url: Some("https://github.com/northstar-labs/relay/compare/v1.8.0...v1.8.1".into()),
        files: vec!["relay-cli.exe".into()],
        failed_step: Some("Authorize the private signing request".into()),
        kind: "SetupFailure".into(),
        can_dismiss: true,
        ..Default::default()
    });
    let signed = Identity("northstar-labs/relay".into(), 7798, 1);
    let events = [
        (34, None, "Connected to GitHub as release-operator."),
        (
            32,
            Some(signed.clone()),
            "Approved Relay Agent 1.8.1. Waiting for hosted request validation.",
        ),
        (31, Some(signed.clone()), "The private runner picked up Relay Agent 1.8.1."),
        (
            30,
            Some(signed.clone()),
            "Local signing step started. The worker checks the request and shows you the file list before using the key.",
        ),
        (
            29,
            Some(signed.clone()),
            "GitHub verified the signed EXE and resumed installer packaging.",
        ),
        (
            27,
            Some(signed),
            "GitHub verified the signed installer. Relay Agent 1.8.1 completed.",
        ),
        (18, Some(releases[0].identity()), "Orbit Desktop 2.4.0 entered the signing queue."),
        (6, Some(releases[1].identity()), "Relay Agent 1.8.2 entered the signing queue."),
        (2, Some(releases[2].identity()), "Orbit CLI 2.4.0 entered the signing queue."),
        (0, None, "Listening for signing requests."),
    ]
    .into_iter()
    .map(|(mins, request, text)| Line {
        queue: "northstar-labs/signing".into(),
        at: now - Duration::minutes(mins),
        github_at: None,
        request,
        text: text.into(),
    })
    .collect();
    (releases, events)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn migrates_settings_and_history_without_overwriting_new_preferences() {
        let base = std::env::temp_dir().join(format!(
            "signbouncer-migration-{}-{}",
            std::process::id(),
            Utc::now().timestamp_nanos_opt().unwrap()
        ));
        let old = base.join("SigningApp");
        let new = base.join("SignBouncer");
        let existing = Config {
            worker_checkout: r"C:\Work\signer".into(),
            worker_name: "WORKSTATION".into(),
        };
        let updated = Config {
            worker_name: "NEW-HOST".into(),
            ..existing.clone()
        };
        fs::create_dir_all(old.join("logs")).unwrap();
        fs::create_dir_all(old.join("previews")).unwrap();
        fs::write(
            old.join("settings.json"),
            serde_json::to_vec(&existing).unwrap(),
        )
        .unwrap();
        fs::write(old.join("logs/2025-05-01.log"), b"previous").unwrap();
        assert_eq!(Config::load_from(&new).unwrap(), existing);
        assert!(old.join("previews").is_dir() && !new.join("previews").exists());
        assert_eq!(
            fs::read(new.join("logs/2025-05-01.log")).unwrap(),
            b"previous"
        );
        fs::create_dir_all(old.join("logs")).unwrap();
        fs::write(
            old.join("settings.json"),
            serde_json::to_vec(&existing).unwrap(),
        )
        .unwrap();
        fs::write(
            new.join("settings.json"),
            serde_json::to_vec(&updated).unwrap(),
        )
        .unwrap();
        fs::write(old.join("logs/2025-05-01.log"), b"other copy").unwrap();
        assert_eq!(Config::load_from(&new).unwrap(), updated);
        assert_eq!(
            fs::read(new.join("logs/SigningApp/2025-05-01.log")).unwrap(),
            b"other copy"
        );
        assert_eq!(
            fs::read(new.join("logs/2025-05-01.log")).unwrap(),
            b"previous"
        );
        assert_eq!(Config::load_from(&new).unwrap(), updated);
        fs::remove_dir_all(base).unwrap();
    }
    #[test]
    fn missing_queue_time_and_build_age() {
        let now = Utc::now();
        assert_eq!(age(None, now), "Unknown");
        assert_eq!(age(Some(now - Duration::minutes(97)), now), "1h 37m");
    }
    #[test]
    fn validate_links_and_run_identity() {
        let mut r = sample(Utc::now()).0.remove(0);
        assert!(r.valid());
        assert!(r.changes_link().is_some());
        r.changes_url = Some("https://example.org/commit/main".into());
        assert!(r.changes_link().is_none());
        r.run_id += 1;
        assert!(!r.valid());
    }
}

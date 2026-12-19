use crate::{backend::Job, onboarding::valid_repo};
use chrono::{DateTime, Utc};
use serde::Deserialize;
use std::env;
use std::fmt::Write;
use std::io::Read;
use std::os::windows::{io::AsRawHandle, process::CommandExt};
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::mpsc;
use std::thread;
use std::time::Duration;
use windows_sys::Win32::System::Threading::CREATE_NO_WINDOW;

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Target {
    repository: String,
    sha: String,
    reference: Option<String>,
    submitted_at: Option<DateTime<Utc>>,
}

impl Target {
    pub(crate) fn new(
        repository: &str,
        sha: &str,
        reference: Option<&str>,
        submitted_at: Option<DateTime<Utc>>,
    ) -> Option<Self> {
        (valid_repo(repository) && sha.len() == 40 && sha.bytes().all(|b| b.is_ascii_hexdigit()))
            .then(|| Self {
                repository: repository.into(),
                sha: sha.into(),
                reference: reference.filter(|s| !s.is_empty()).map(str::to_owned),
                submitted_at,
            })
    }

    pub(crate) fn resolve(&self) -> String {
        self.resolve_with(release_history)
    }

    fn resolve_with(&self, lookup: impl FnOnce(&str) -> Option<Vec<PublishedRelease>>) -> String {
        let base = format!("https://github.com/{}", self.repository);
        if let (Some(reference), Some(cutoff)) = (&self.reference, self.submitted_at)
            && let Some(history) = lookup(&self.repository)
            && let Some(previous) = history
                .iter()
                .rev()
                .filter(|release| {
                    !release.draft
                        && release.published_at.is_some_and(|at| at < cutoff)
                        && !release.tag_name.is_empty()
                        && release.tag_name != *reference
                })
                .max_by_key(|release| release.published_at)
        {
            let tag = encode_tag(&previous.tag_name);
            return format!("{base}/compare/{tag}...{}", self.sha);
        }
        format!("{base}/commit/{}", self.sha)
    }
}

#[derive(Deserialize)]
struct PublishedRelease {
    draft: bool,
    tag_name: String,
    published_at: Option<DateTime<Utc>>,
}

fn encode_tag(tag: &str) -> String {
    let mut encoded = String::with_capacity(tag.len());
    for byte in tag.bytes() {
        if byte.is_ascii_alphanumeric() || b"-._~".contains(&byte) {
            encoded.push(char::from(byte));
        } else {
            write!(encoded, "%{byte:02X}").expect("writing to a string");
        }
    }
    encoded
}

fn release_history(repository: &str) -> Option<Vec<PublishedRelease>> {
    // Use the operator's configured PATH. Windows' implicit executable search can also
    // pick up a gh.exe beside the portable app or in the current working directory.
    let exe = env::split_paths(&env::var_os("PATH")?)
        .filter(|dir| dir.is_absolute())
        .map(|dir| dir.join("gh.exe"))
        .find(|path| path.is_file())?;
    let mut command = history_command(&exe, repository);
    let output = bounded_output(&mut command, Duration::from_secs(8))?;
    serde_json::from_slice(&output).ok()
}

fn history_command(exe: &Path, repository: &str) -> Command {
    let mut command = Command::new(exe);
    command
        .args(["api", "--hostname", "github.com", "--method", "GET"])
        .arg(format!("repos/{repository}/releases?per_page=100"))
        .args(["--jq", "map({draft, tag_name, published_at})"])
        .env("GH_PROMPT_DISABLED", "1")
        .env("GH_NO_UPDATE_NOTIFIER", "1")
        .env("GH_NO_EXTENSION_UPDATE_NOTIFIER", "1");
    for name in [
        "GH_TOKEN",
        "GITHUB_TOKEN",
        "GH_ENTERPRISE_TOKEN",
        "GITHUB_ENTERPRISE_TOKEN",
        "GH_DEBUG",
    ] {
        command.env_remove(name);
    }
    command
}

fn bounded_output(command: &mut Command, timeout: Duration) -> Option<Vec<u8>> {
    const LIMIT: u64 = 1024 * 1024;
    let job = Job::new().ok()?;
    let mut child = command
        .creation_flags(CREATE_NO_WINDOW)
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .stdout(Stdio::piped())
        .spawn()
        .ok()?;
    if job.attach(child.as_raw_handle()).is_err() {
        let _ = child.kill();
        let _ = child.wait();
        return None;
    }
    // Drain while gh is running. Dropping the job on timeout or excess output
    // also terminates any CLI credential helper that inherited its output pipe.
    let (sender, receiver) = mpsc::sync_channel(1);
    thread::Builder::new()
        .spawn(move || {
            let mut data = Vec::new();
            let mut stdout = child.stdout.take()?.take(LIMIT + 1);
            let size = stdout.read_to_end(&mut data).ok()?;
            if size <= LIMIT as usize && child.wait().ok()?.success() {
                sender.send(data).ok()?;
            }
            Some(())
        })
        .ok()?;
    receiver.recv_timeout(timeout).ok()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const SHA: &str = "0123456789abcdef0123456789abcdef01234567";

    fn target() -> Target {
        Target::new(
            "acme/app",
            SHA,
            Some("v2"),
            Some("2026-12-01T12:00:00Z".parse().unwrap()),
        )
        .unwrap()
    }

    #[test]
    fn compares_to_latest_prior_published_release_and_escapes_its_tag() {
        let entries = [
            ("older", false, Some("2026-01-01T00:00:00Z")),
            ("release/β+1#2%", false, Some("2026-12-01T11:00:00Z")),
            ("v2", false, Some("2026-12-01T11:30:00Z")),
            ("draft", true, Some("2026-12-01T11:41:00Z")),
            ("unpublished", false, None),
            ("same-time", false, Some("2026-12-01T12:00:00Z")),
            ("newer", false, Some("2026-12-01T12:01:00Z")),
        ];
        let url = target().resolve_with(|repo| {
            assert_eq!(repo, "acme/app");
            let releases = entries.map(
                |(tag, draft, date)| json!({"tag_name": tag, "draft": draft, "published_at": date}),
            );
            serde_json::from_value(json!(releases)).ok()
        });
        assert_eq!(
            url,
            format!("https://github.com/acme/app/compare/release%2F%CE%B2%2B1%232%25...{SHA}")
        );
    }

    #[test]
    fn falls_back_to_exact_commit_on_lookup_failure_or_missing_history() {
        let commit = format!("https://github.com/acme/app/commit/{SHA}");
        assert_eq!(target().resolve_with(|_| None), commit);
        assert_eq!(target().resolve_with(|_| Some(Vec::new())), commit);
        let legacy = Target::new("acme/app", SHA, None, None).unwrap();
        assert_eq!(
            legacy.resolve_with(|_| panic!("no lookup for incomplete metadata")),
            commit
        );
        assert!(Target::new("acme/../app", SHA, None, None).is_none());
        assert!(Target::new("acme/app", "not-a-commit", None, None).is_none());
    }

    #[test]
    fn command_uses_operator_login_and_a_single_github_com_page() {
        let command = history_command(Path::new(r"C:\GitHub CLI\gh.exe"), "acme/app");
        let args = command.get_args().collect::<Vec<_>>();
        assert_eq!(
            args,
            [
                "api",
                "--hostname",
                "github.com",
                "--method",
                "GET",
                "repos/acme/app/releases?per_page=100",
                "--jq",
                "map({draft, tag_name, published_at})"
            ]
        );
        let env = command
            .get_envs()
            .collect::<std::collections::BTreeMap<_, _>>();
        for name in [
            "GH_TOKEN",
            "GITHUB_TOKEN",
            "GH_ENTERPRISE_TOKEN",
            "GITHUB_ENTERPRISE_TOKEN",
            "GH_DEBUG",
        ] {
            assert_eq!(env.get(std::ffi::OsStr::new(name)), Some(&None));
        }
        assert_eq!(
            env[std::ffi::OsStr::new("GH_PROMPT_DISABLED")],
            Some("1".as_ref())
        );
    }

    #[test]
    fn captures_success_and_bounds_slow_or_oversized_children_offline() {
        fn run(script: &str, timeout: Duration) -> Option<Vec<u8>> {
            let mut command = Command::new("pwsh.exe");
            command.args(["-NoProfile", "-NonInteractive", "-Command", script]);
            bounded_output(&mut command, timeout)
        }
        let timeout = Duration::from_secs(10);
        assert_eq!(run("[Console]::Write('ok')", timeout).unwrap(), b"ok");
        assert!(run("exit 1", timeout).is_none());
        assert!(run("[Console]::Write('x' * 1048577)", timeout).is_none());
        assert!(run("Start-Sleep -Seconds 30", Duration::from_millis(150)).is_none());
    }
}

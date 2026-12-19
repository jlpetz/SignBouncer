use crate::archive::{Entry, Retention};
use crate::model::{Config, Event, Release};
use serde_json::{Value, json};
use std::collections::{BTreeMap, VecDeque};
use std::io::{BufRead, BufReader, Write};
use std::os::windows::{io::AsRawHandle, process::CommandExt};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use windows_sys::Win32::Foundation::{CloseHandle, HANDLE};
use windows_sys::Win32::System::JobObjects::*;
use windows_sys::Win32::System::Threading::CREATE_NO_WINDOW;

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Mode {
    Status,
    Queue,
    Setup,
    Sign,
    Reject,
    Retry,
    RetryFromArchive,
    Dismiss,
}

impl Mode {
    pub fn name(self) -> &'static str {
        match self {
            Self::Status => "Status",
            Self::Queue => "Queue",
            Self::Setup => "Setup",
            Self::Sign => "Sign",
            Self::Reject => "Reject",
            Self::Retry | Self::RetryFromArchive => "Retry",
            Self::Dismiss => "Dismiss",
        }
    }
}

// The child waits for a JSON line until it has joined our Windows job. This also preserves
// literal Unicode paths and avoids evaluating any repository name, file path or operator input.
const START: &str = r#"
$ErrorActionPreference = 'Stop'
[Console]::InputEncoding = [Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
if ($PSVersionTable.PSVersion -lt [version]'7.6') { throw 'Install PowerShell 7.6 or later.' }
$body = [Console]::ReadLine() | ConvertFrom-Json
$parameters = [Console]::ReadLine() | ConvertFrom-Json -AsHashtable -DateKind String
& ([scriptblock]::Create($body)) @parameters
if (!$?) { exit 1 }
"#;
// Only the compiled-in worker source goes in the first JSON line. Operator and GitHub data travel as separate parameters.
const WORKER: &str = concat!(
    "param($p)\n",
    include_str!("../tools/WorkerCompatibility.ps1"),
    "\n",
    include_str!("../tools/SigningArchive.ps1"),
    r#"
& {
"#,
    include_str!("../tools/GuiWorker.ps1"),
    r#"
} @p
if (!$?) { exit 1 }
exit 0
"#
);

// Completed attempts without a signing job are immutable, too. Cache their IDs for this session only.
// The worker includes the trusted private policy commit in each key so a revised allowlist is rescanned.
static ARCHIVE_SKIPPED: Mutex<VecDeque<String>> = Mutex::new(VecDeque::new());
static ARCHIVE_PAGES: Mutex<BTreeMap<String, u32>> = Mutex::new(BTreeMap::new());

pub struct Job {
    handle: HANDLE,
    stopped: AtomicBool,
}
// The job handle is process-wide. Arc keeps it alive during assignments and termination.
unsafe impl Send for Job {}
unsafe impl Sync for Job {}
impl Drop for Job {
    fn drop(&mut self) {
        unsafe {
            CloseHandle(self.handle);
        }
    }
}
impl Job {
    pub fn new() -> Result<Arc<Self>, String> {
        unsafe {
            let handle = CreateJobObjectW(std::ptr::null(), std::ptr::null());
            if handle.is_null() {
                return Err(std::io::Error::last_os_error().to_string());
            }
            let job = Arc::new(Self {
                handle,
                stopped: AtomicBool::new(false),
            });
            let mut limits = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
            limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            if SetInformationJobObject(
                handle,
                JobObjectExtendedLimitInformation,
                std::ptr::from_ref(&limits).cast(),
                size_of_val(&limits) as u32,
            ) == 0
            {
                return Err(std::io::Error::last_os_error().to_string());
            }
            Ok(job)
        }
    }
    pub fn stop(&self) {
        self.stopped.store(true, Ordering::SeqCst);
        unsafe {
            TerminateJobObject(self.handle, 1);
        }
    }
    pub(crate) fn attach(&self, handle: HANDLE) -> Result<(), String> {
        if unsafe { AssignProcessToJobObject(self.handle, handle) } == 0 {
            Err(format!(
                "Windows could not isolate the worker process: {}",
                std::io::Error::last_os_error()
            ))
        } else {
            Ok(())
        }
    }
}

pub fn run(
    mode: Mode,
    config: &Config,
    coordinator: &str,
    items: &[Release],
    job: &Job,
    emit: impl FnMut(Event),
) -> Result<(), String> {
    if !crate::onboarding::valid_repo(coordinator) {
        return Err("Select a queue with a verified coordinator in Queues.".into());
    }
    let mut args = json!({"Mode":mode.name(),"WorkerCheckout":config.worker_checkout,"WorkerName":config.worker_name,"ExpectedCoordinator":coordinator});
    if mode == Mode::Queue {
        args["WithRetention"] = true.into();
    }
    if items.iter().any(|r| !r.valid()) {
        return Err("The request contains an invalid GitHub run identity.".into());
    }
    if mode == Mode::Sign {
        if items.is_empty() {
            return Err("Select a release before signing.".into());
        }
        args["Selections"] = Value::Array(
            items
                .iter()
                .map(|r| {
                    json!({
                        "repository": r.repository, "runId": r.run_id, "attempt": r.attempt,
                        "sha": r.sha, "batch": r.batch,
                    })
                })
                .collect(),
        );
    }
    if let [r] = items {
        args["Repository"] = Value::from(r.repository.clone());
        args["RunId"] = r.run_id.into();
        args["Attempt"] = r.attempt.into();
        if mode == Mode::RetryFromArchive
            && let Some(sha) = &r.sha
        {
            args["Sha"] = sha.clone().into();
        }
        if mode == Mode::RetryFromArchive {
            args["FromArchive"] = true.into();
        }
    }
    run_command(args, mode == Mode::Status, false, job, emit)
}

pub fn cancel_signing(
    config: &Config,
    target: &crate::progress::CancelTarget,
    job: &Job,
) -> Result<(), String> {
    let args = json!({
        "Mode": "CancelSigning", "WorkerCheckout": config.worker_checkout, "WorkerName": config.worker_name,
        "ExpectedCoordinator": target.queue, "Repository": target.id.0, "RunId": target.id.1,
        "Attempt": target.id.2, "Sha": target.sha, "Batch": target.batch, "PrivateRunId": target.private_run,
    });
    run_command(args, false, false, job, |_| {})
}

pub fn set_retention(
    config: &Config,
    coordinator: &str,
    expected: Retention,
    proposed: Retention,
    job: &Job,
) -> Result<Retention, String> {
    let args = json!({"Mode":"Retention","WorkerCheckout":config.worker_checkout,"WorkerName":config.worker_name,"ExpectedCoordinator":coordinator,
        "ExpectedDays":expected.days,"ExpectedRecords":expected.records,
        "ArchiveDays":proposed.days,"ArchiveRecords":proposed.records});
    let mut confirmed = None;
    let mut detail = None;
    let result = run_command(args, false, false, job, |event| match event {
        Event::Retention { days, records, .. } => {
            confirmed = Retention::new(days, records).ok();
        }
        Event::Trace { message, .. } => {
            detail = Some(message);
        }
        _ => {}
    });
    result.map_err(|err| detail.unwrap_or(err))?;
    confirmed.filter(|value| *value == proposed).ok_or_else(|| {
        "The coordinator did not confirm the requested retention settings. Refresh Waiting.".into()
    })
}

pub fn run_archive(
    config: &Config,
    coordinator: &str,
    retention: Retention,
    known: Option<&[Entry]>,
    job: &Job,
    emit: impl FnMut(Event),
) -> Result<(), String> {
    Retention::new(retention.days, retention.records)?;
    let cached: Vec<_> = known
        .unwrap_or_default()
        .iter()
        .filter(|entry| entry.number.is_some() && entry.finished_at.is_some() && entry.valid())
        .map(|entry| {
            json!({"repository": entry.repository, "runId": entry.run_id,
            "attempt": entry.attempt, "updatedAt": entry.updated_at})
        })
        .collect();
    let skipped = ARCHIVE_SKIPPED
        .lock()
        .map_err(|_| "Archive cache unavailable.")?
        .clone();
    let pages = ARCHIVE_PAGES
        .lock()
        .map_err(|_| "Archive pagination unavailable.")?
        .clone();
    let local_file = if known.is_none() {
        Some(
            crate::archive::Archive::folder_for(coordinator)
                .map_err(|e| e.to_string())?
                .join("archive.json"),
        )
    } else {
        None
    };
    let args = json!({"Mode":"Archive", "WorkerCheckout":config.worker_checkout, "WorkerName":config.worker_name, "ExpectedCoordinator":coordinator,
        "ArchiveDays":retention.days, "ArchiveRecords":retention.records, "ArchiveKnown":cached, "ArchiveSkipped":skipped,
        "ArchivePages":pages, "UseLocalArchive":known.is_none(), "ArchiveFile":local_file});
    run_command(args, false, true, job, emit)
}

fn run_command(
    mut args: Value,
    require_status: bool,
    archive: bool,
    job: &Job,
    mut emit: impl FnMut(Event),
) -> Result<(), String> {
    if job.stopped.load(Ordering::SeqCst) {
        return Err("Stopped before starting the worker.".into());
    }
    let mut child = Command::new("pwsh.exe")
        .args([
            "-NoLogo",
            "-NoProfile",
            "-NonInteractive",
            "-Command",
            START,
        ])
        .creation_flags(CREATE_NO_WINDOW)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("Could not start PowerShell 7.6 or later: {e}"))?;
    if let Err(e) = job.attach(child.as_raw_handle()) {
        let _ = child.kill();
        let _ = child.wait();
        return Err(e);
    }
    let result = (|| {
        if job.stopped.load(Ordering::SeqCst) {
            return Err("Stopped before sending the request.".into());
        }
        let mut stdin = child.stdin.take().ok_or("Missing worker input pipe.")?;
        args["AppVersion"] = env!("CARGO_PKG_VERSION").into();
        writeln!(stdin, "{}", json!(WORKER)).map_err(|e| e.to_string())?;
        writeln!(stdin, "{}", json!({"p":args})).map_err(|e| e.to_string())?;
        drop(stdin);
        let out = child.stdout.take().ok_or("Missing worker output pipe.")?;
        let err = child.stderr.take().ok_or("Missing worker error pipe.")?;
        let error_reader = thread::spawn(move || {
            // Drain the entire pipe even when native tools emit verbose diagnostics.
            let mut last = String::new();
            for line in BufReader::new(err).lines().map_while(Result::ok) {
                if !line.trim().is_empty() {
                    last = line.chars().take(1000).collect();
                }
            }
            last
        });
        let mut status_seen = false;
        let mut failure_detail = None;
        for line in BufReader::new(out).lines() {
            let line = line.map_err(|e| e.to_string())?;
            if line.trim().is_empty() {
                continue;
            }
            let record: Value = serde_json::from_str(&line).map_err(|e| {
                format!("Invalid worker response ({e}). Check the adapter version.")
            })?;
            if archive
                && matches!(
                    record["type"].as_str(),
                    Some("archiveSkipped" | "archivePage")
                )
            {
                let key = record["key"]
                    .as_str()
                    .filter(|s| {
                        s.len() <= 320
                            && s.bytes()
                                .all(|b| b.is_ascii_alphanumeric() || b":#._/-".contains(&b))
                    })
                    .ok_or("Invalid archive cache identity.")?;
                if record["type"] == "archivePage" {
                    let page = record["page"]
                        .as_u64()
                        .and_then(|n| u32::try_from(n).ok())
                        .filter(|n| *n >= 2)
                        .ok_or("Invalid archive page.")?;
                    let mut pages = ARCHIVE_PAGES
                        .lock()
                        .map_err(|_| "Archive pagination unavailable.")?;
                    if page == 2 {
                        pages.remove(key);
                    } else {
                        if pages.len() >= 256 && !pages.contains_key(key) {
                            pages.pop_first();
                        }
                        pages.insert(key.to_owned(), page);
                    }
                    continue;
                }
                let mut skipped = ARCHIVE_SKIPPED
                    .lock()
                    .map_err(|_| "Archive cache unavailable.")?;
                if !skipped.iter().any(|s| s == key) {
                    if skipped.len() >= 4096 {
                        skipped.pop_front();
                    }
                    skipped.push_back(key.to_owned());
                }
                continue;
            }
            let event: Event = serde_json::from_value(record).map_err(|e| {
                format!("Invalid worker response ({e}). Check the adapter version.")
            })?;
            if matches!(event, Event::Item(ref item) if !item.valid()) {
                return Err("Worker returned a mismatched run URL or identifier.".into());
            }
            if matches!(event, Event::Archived(ref entry) if !archive || !entry.valid())
                || (archive && !matches!(event, Event::Archived(_) | Event::Trace { .. }))
            {
                return Err("Invalid signing archive response.".into());
            }
            status_seen |= matches!(event, Event::Status { .. });
            match &event {
                Event::Trace {
                    message, terminal, ..
                } if *terminal || archive => {
                    failure_detail = Some(message.clone());
                }
                Event::Status {
                    connected: false,
                    message,
                    ..
                } if require_status => {
                    failure_detail = Some(message.clone());
                }
                _ => {}
            }
            emit(event);
        }
        let status = child.wait().map_err(|e| e.to_string())?;
        let error = error_reader.join().unwrap_or_default();
        if !status.success() {
            return Err(if let Some(message) = failure_detail {
                message
            } else if error.is_empty() {
                format!("Worker exited with {status}. See the trace for the failed stage.")
            } else {
                error
            });
        }
        if require_status && !status_seen {
            return Err("The worker returned no connection status.".into());
        }
        Ok(())
    })();
    if result.is_err() {
        job.stop();
        let _ = child.wait();
    }
    result
}

pub fn open_url(url: &str) -> Result<(), String> {
    // The caller supplies a validated HTTPS GitHub run, commit or comparison link.
    shell_open(std::ffi::OsStr::new(url))
}

pub fn open_log(path: &std::path::Path) -> Result<(), String> {
    // The caller supplies only the local log folder or the logger's current file.
    if !path.is_absolute() || !path.exists() {
        return Err(format!(
            "The log location is unavailable: {}",
            path.display()
        ));
    }
    shell_open(path.as_os_str())
}

fn shell_open(target: &std::ffi::OsStr) -> Result<(), String> {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::UI::{Shell::ShellExecuteW, WindowsAndMessaging::SW_SHOWNORMAL};
    let value: Vec<u16> = target.encode_wide().chain([0]).collect();
    let verb: Vec<u16> = "open".encode_utf16().chain([0]).collect();
    let result = unsafe {
        ShellExecuteW(
            std::ptr::null_mut(),
            verb.as_ptr(),
            value.as_ptr(),
            std::ptr::null(),
            std::ptr::null(),
            SW_SHOWNORMAL,
        )
    };
    let code = result as isize;
    if code <= 32 {
        Err(format!(
            "Windows could not open {} (shell error {code}).",
            target.to_string_lossy()
        ))
    } else {
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn embedded_archive_worker_fits_a_windows_command_line() {
        // CreateProcessW includes the executable path, switches, quoting and trailing NUL.
        assert!(START.encode_utf16().count() + START.matches('"').count() + 1024 < 32767);
    }

    #[test]
    #[ignore = "Set SIGNBOUNCER_ARCHIVE_TEST_CHECKOUT to a trusted private coordinator for this read-only live check"]
    fn read_only_archive_from_configured_checkout() {
        let checkout = std::env::var("SIGNBOUNCER_ARCHIVE_TEST_CHECKOUT")
            .expect("configure the test checkout");
        let config = Config {
            worker_checkout: checkout,
            worker_name: "ARCHIVE-TEST".to_owned(),
        };
        let mut entries = Vec::new();
        let job = Job::new().unwrap();
        let coordinator =
            crate::onboarding::configured_coordinator(&config.worker_checkout).unwrap();
        run_archive(
            &config,
            &coordinator,
            Retention::default(),
            Some(&[]),
            &job,
            |event| {
                if let Event::Archived(entry) = event {
                    entries.push(*entry);
                }
            },
        )
        .unwrap();
        assert!(entries.iter().all(Entry::valid));
        let first_count = entries.len();
        run_archive(
            &config,
            &coordinator,
            Retention::default(),
            Some(&entries),
            &job,
            |event| {
                assert!(
                    !matches!(event, Event::Archived(_)),
                    "unexpected change during repeat snapshot"
                );
            },
        )
        .unwrap();
        println!("Read {first_count} archived signing attempts and refreshed the same checkout.");
    }

    #[test]
    fn embedded_worker_treats_the_checkout_as_literal_input() {
        let missing = format!(
            "signbouncer missing path ${{x}} 'quote' λ {}",
            std::process::id()
        );
        let config = Config {
            worker_checkout: std::env::temp_dir()
                .join(&missing)
                .to_string_lossy()
                .into_owned(),
            worker_name: "FIXTURE-WORKER".into(),
        };
        let mut events = Vec::new();
        let job = Job::new().unwrap();
        let result = run(Mode::Status, &config, "fixture/queue", &[], &job, |event| {
            events.push(event)
        });
        assert!(result.is_err());
        let [
            Event::Status {
                connected: false,
                worker: Some(worker),
                message,
                ..
            },
        ] = events.as_slice()
        else {
            panic!("expected a disconnected status, received {events:?} ({result:?})");
        };
        assert_eq!(worker, &config.worker_name);
        assert!(message.contains(&missing), "{message}");
        assert_eq!(result.unwrap_err(), *message);
        let mut traces = Vec::new();
        let failure = run(
            Mode::Setup,
            &config,
            "fixture/queue",
            &[],
            &Job::new().unwrap(),
            |event| traces.push(event),
        )
        .unwrap_err();
        assert!(
            matches!(traces.last(), Some(Event::Trace { message, terminal: true, .. }) if message == &failure && message.contains(&missing))
        );
    }
}

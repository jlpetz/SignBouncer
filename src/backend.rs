use crate::model::{Config, Event, Release};
use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Write};
use std::os::windows::{io::AsRawHandle, process::CommandExt};
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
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
}

impl Mode {
    pub fn name(self) -> &'static str {
        match self {
            Self::Status => "Status",
            Self::Queue => "Queue",
            Self::Setup => "Setup",
            Self::Sign => "Sign",
            Self::Reject => "Reject",
        }
    }
}

// The child waits for a JSON line until it has joined our Windows job. This also preserves
// literal Unicode paths and avoids evaluating any repository name, file path or operator input.
const START: &str = concat!(
    r#"
$ErrorActionPreference = 'Stop'
[Console]::InputEncoding = [Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
if ($PSVersionTable.PSVersion -lt [version]'7.6') { throw 'Install PowerShell 7.6 or later.' }
$line = [Console]::ReadLine()
if (!$line) { exit 1 }
$p = ConvertFrom-Json -InputObject $line -AsHashtable
& {
"#,
    include_str!("../tools/GuiWorker.ps1"),
    r#"
} @p
if (!$?) { exit 1 }
exit 0
"#
);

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
    fn attach(&self, handle: HANDLE) -> Result<(), String> {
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
    item: Option<&Release>,
    job: &Job,
    mut emit: impl FnMut(Event),
) -> Result<(), String> {
    if job.stopped.load(Ordering::SeqCst) {
        return Err("Stopped before starting the worker.".into());
    }
    let mut args = json!({"Mode":mode.name(),"WorkerCheckout":config.worker_checkout,"WorkerName":config.worker_name});
    if let Some(r) = item {
        if !r.valid() {
            return Err("The request contains an invalid GitHub run identity.".into());
        }
        args["Repository"] = Value::from(r.repository.clone());
        args["RunId"] = Value::from(r.run_id);
        args["Attempt"] = Value::from(r.attempt);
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
        writeln!(stdin, "{args}").map_err(|e| e.to_string())?;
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
        for line in BufReader::new(out).lines() {
            let line = line.map_err(|e| e.to_string())?;
            if line.trim().is_empty() {
                continue;
            }
            let event: Event = serde_json::from_str(&line).map_err(|e| {
                format!("Invalid worker response ({e}). Check the adapter version.")
            })?;
            if matches!(event, Event::Item(ref item) if !item.valid()) {
                return Err("Worker returned a mismatched run URL or identifier.".into());
            }
            status_seen |= matches!(event, Event::Status { .. });
            emit(event);
        }
        let status = child.wait().map_err(|e| e.to_string())?;
        let error = error_reader.join().unwrap_or_default();
        if !status.success() {
            return Err(if error.is_empty() {
                format!("Worker exited with {status}. See the trace for the failed stage.")
            } else {
                error
            });
        }
        if mode == Mode::Status && !status_seen {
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
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::UI::{Shell::ShellExecuteW, WindowsAndMessaging::SW_SHOWNORMAL};
    // The caller supplies a validated HTTPS GitHub run, commit or comparison link.
    let value: Vec<u16> = std::ffi::OsStr::new(url).encode_wide().chain([0]).collect();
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
    if result as isize <= 32 {
        Err("Windows could not open this link.".into())
    } else {
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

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
        let result = run(Mode::Status, &config, None, &job, |event| {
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
            panic!("expected the embedded adapter's disconnected status");
        };
        assert_eq!(worker, &config.worker_name);
        assert!(message.contains(&missing), "{message}");
    }
}

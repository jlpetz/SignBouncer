use std::ffi::OsString;
use std::os::windows::ffi::OsStringExt;
use std::os::windows::process::CommandExt;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use windows_sys::Win32::System::SystemInformation::GetSystemDirectoryW;
use windows_sys::Win32::System::Threading::CREATE_NO_WINDOW;

const LATEST: &str = concat!(env!("CARGO_PKG_REPOSITORY"), "/releases/latest");
const TAG_PREFIX: &str = concat!(env!("CARGO_PKG_REPOSITORY"), "/releases/tag/v");
const VERSION: &str = env!("CARGO_PKG_VERSION");
pub const RELEASES: &str = concat!(env!("CARGO_PKG_REPOSITORY"), "/releases");

#[derive(Clone, Debug, PartialEq)]
pub enum Status {
    Checking,
    Current,
    Available(String),
    Unavailable,
}

impl Status {
    pub fn title(&self, demo: bool) -> String {
        let suffix = if demo { " — Demo" } else { "" };
        let status = match self {
            Self::Checking => "Checking for updates".into(),
            Self::Current => "Up to date".into(),
            Self::Available(version) => format!("Update available v{version}"),
            Self::Unavailable => "Update check unavailable".into(),
        };
        format!("SignBouncer v{VERSION}{suffix} — {status}")
    }

    pub fn release_url(&self) -> Option<String> {
        if let Self::Available(version) = self {
            return Some(format!("{TAG_PREFIX}{version}"));
        }
        None
    }
}

fn version(input: &str) -> Option<[u64; 3]> {
    let mut parts = input.split('.');
    let mut numbers = [0; 3];
    for n in &mut numbers {
        let part = parts.next()?;
        if part.is_empty()
            || !part.bytes().all(|b| b.is_ascii_digit())
            || (part.len() > 1 && part.starts_with('0'))
        {
            return None;
        }
        *n = part.parse().ok()?;
    }
    parts.next().is_none().then_some(numbers)
}

pub fn meets_minimum(candidate: &str, min: &str) -> bool {
    version(candidate)
        .zip(version(min))
        .is_some_and(|(candidate, min)| candidate >= min)
}

fn compare(current: &str, redirect: &str) -> Option<Status> {
    let latest = redirect.strip_prefix(TAG_PREFIX)?;
    Some(if version(latest)? > version(current)? {
        Status::Available(latest.to_owned())
    } else {
        Status::Current
    })
}

pub fn check() -> Status {
    // Match TMR's unauthenticated release check. Windows supplies curl.exe in its system directory.
    let mut path = [0_u16; 512];
    // SAFETY: the buffer remains writable for its stated length throughout the call.
    let size = unsafe { GetSystemDirectoryW(path.as_mut_ptr(), path.len() as u32) } as usize;
    if size == 0 || size >= path.len() {
        return Status::Unavailable;
    }
    let curl = PathBuf::from(OsString::from_wide(&path[..size])).join("curl.exe");
    Command::new(curl)
        .args([
            "--disable",
            "--proto",
            "=https",
            "--head",
            "--fail",
            "--silent",
            "--max-time",
            "5",
            "--output",
            "NUL",
            "--write-out",
            "%{redirect_url}",
            "--user-agent",
            "SignBouncer",
            LATEST,
        ])
        .creation_flags(CREATE_NO_WINDOW)
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()
        .filter(|output| output.status.success())
        .and_then(|output| compare(VERSION, std::str::from_utf8(&output.stdout).ok()?))
        .unwrap_or(Status::Unavailable)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn compares_public_stable_tags_numerically_and_opens_only_the_exact_release() {
        let url = format!("{TAG_PREFIX}0.2.10");
        let newer = compare("0.2.9", &url).unwrap();
        assert_eq!(newer.release_url().as_deref(), Some(url.as_str()));
        assert_eq!(compare("0.2.10", &url), Some(Status::Current));
        assert_eq!(compare("1.0.0", &url), Some(Status::Current));
        for url in [
            "https://example.com/releases/tag/v1.0.0".to_owned(),
            format!("{TAG_PREFIX}3.0.0-rc1"),
            format!("{TAG_PREFIX}3.0"),
            format!("{TAG_PREFIX}3.0.0?foo"),
        ] {
            assert!(compare("0.2.9", &url).is_none());
        }
    }
}

use crate::model::Config;
use chrono::{DateTime, FixedOffset, Local, Utc};
use log::{Level, LevelFilter, Log, Metadata, Record};
use std::fs::{File, OpenOptions};
use std::io::Write;
use std::path::PathBuf;
use std::sync::Mutex;

static JOURNAL: Journal = Journal(Mutex::new(None));

struct Journal(Mutex<Option<(PathBuf, File)>>);

// Use the offset at the event instant, including across daylight-saving changes. The same
// millisecond presentation applies to whole-second GitHub events and higher-precision local events.
fn stamp(at: DateTime<FixedOffset>) -> String {
    at.format("%Y-%m-%dT%H:%M:%S%.3f%:z").to_string()
}

pub fn local_stamp(at: DateTime<Utc>) -> String {
    stamp(at.with_timezone(&Local).fixed_offset())
}

fn write_line(
    out: &mut impl Write,
    observed: &str,
    level: Level,
    text: &str,
) -> std::io::Result<()> {
    writeln!(out, "{observed} {level} {text}")
}

pub fn start() {
    if log::set_logger(&JOURNAL).is_ok() {
        log::set_max_level(LevelFilter::Info);
    }
}

pub fn folder() -> std::io::Result<PathBuf> {
    Ok(Config::folder()?.join("logs"))
}

pub fn current_file() -> Option<PathBuf> {
    Some(JOURNAL.0.lock().ok()?.as_ref()?.0.clone())
}

impl Log for Journal {
    fn enabled(&self, metadata: &Metadata<'_>) -> bool {
        metadata.target() == "signbouncer::worker" && metadata.level() <= Level::Info
    }

    fn log(&self, record: &Record<'_>) {
        if !self.enabled(record.metadata()) {
            return;
        }
        let Ok(mut guard) = self.0.lock() else {
            return;
        };
        let observed = Local::now();
        let Ok(folder) = folder() else { return };
        let path = folder.join(format!("{}.log", observed.format("%Y-%m-%d")));
        if guard.as_ref().is_none_or(|(old, _)| *old != path) {
            let file = std::fs::create_dir_all(folder)
                .and_then(|()| OpenOptions::new().create(true).append(true).open(&path));
            *guard = file.ok().map(|file| (path, file));
        }
        if let Some((_, file)) = guard.as_mut() {
            let text = record.args().to_string().replace(['\r', '\n'], " ");
            if write_line(file, &stamp(observed.fixed_offset()), record.level(), &text).is_err() {
                *guard = None;
            }
        }
    }

    fn flush(&self) {
        if let Ok(mut guard) = self.0.lock()
            && let Some((_, file)) = guard.as_mut()
        {
            let _ = file.flush();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn saved_line_starts_with_local_time_then_level_and_event_time() {
        let observed =
            stamp(DateTime::parse_from_rfc3339("2026-12-19T15:51:05.7639851+11:00").unwrap());
        let sydney = FixedOffset::east_opt(11 * 3600).unwrap();
        let event = stamp(
            DateTime::parse_from_rfc3339("2026-12-19T04:51:01Z")
                .unwrap()
                .with_timezone(&sydney),
        );
        let mut line = Vec::new();
        write_line(
            &mut line,
            &observed,
            Level::Info,
            &format!("event={event} queue=example/signing"),
        )
        .unwrap();
        assert_eq!(
            String::from_utf8(line).unwrap(),
            "2026-12-19T15:51:05.763+11:00 INFO event=2026-12-19T15:51:01.000+11:00 queue=example/signing\n"
        );
    }

    #[test]
    fn timestamps_use_fixed_milliseconds_and_the_offset_at_the_event() {
        for (value, expected) in [
            ("2026-12-19T15:25:12+11:00", "2026-12-19T15:25:12.000+11:00"),
            (
                "2026-04-05T02:00:00.1+10:00",
                "2026-04-05T02:00:00.100+10:00",
            ),
            (
                "2026-12-19T04:25:16.981142400Z",
                "2026-12-19T04:25:16.981+00:00",
            ),
            (
                "2026-01-01T23:59:59.9999999-03:30",
                "2026-01-01T23:59:59.999-03:30",
            ),
        ] {
            assert_eq!(
                stamp(DateTime::parse_from_rfc3339(value).unwrap()),
                expected
            );
        }
        let github = DateTime::parse_from_rfc3339("2026-12-19T04:25:12Z").unwrap();
        let sydney_offset = FixedOffset::east_opt(11 * 3600).unwrap();
        assert_eq!(
            stamp(github.with_timezone(&sydney_offset)),
            "2026-12-19T15:25:12.000+11:00"
        );
        assert_eq!(
            local_stamp(github.to_utc()),
            stamp(github.with_timezone(&Local).fixed_offset())
        );
    }
}

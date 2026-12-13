use crate::model::Config;
use chrono::Local;
use log::{Level, LevelFilter, Log, Metadata, Record};
use std::fs::{File, OpenOptions};
use std::io::Write;
use std::path::PathBuf;
use std::sync::Mutex;

static JOURNAL: Journal = Journal(Mutex::new(None));

struct Journal(Mutex<Option<(PathBuf, File)>>);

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
            if writeln!(file, "{} {} {text}", observed.to_rfc3339(), record.level()).is_err() {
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

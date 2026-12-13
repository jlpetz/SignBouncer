use crate::model::Config;
use chrono::Local;
use log::{Level, LevelFilter, Log, Metadata, Record};
use std::fs::{File, OpenOptions};
use std::io::Write;
use std::sync::Mutex;

static JOURNAL: Journal = Journal(Mutex::new(None));

struct Journal(Mutex<Option<(String, File)>>);

pub fn start() {
    if log::set_logger(&JOURNAL).is_ok() {
        log::set_max_level(LevelFilter::Info);
    }
}

pub fn writing() -> bool {
    JOURNAL.0.lock().is_ok_and(|f| f.is_some())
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
        let day = observed.format("%Y-%m-%d").to_string();
        if guard.as_ref().is_none_or(|(key, _)| *key != day) {
            let file = Config::folder().and_then(|p| {
                let logs = p.join("logs");
                std::fs::create_dir_all(&logs)?;
                OpenOptions::new()
                    .create(true)
                    .append(true)
                    .open(logs.join(format!("{day}.log")))
            });
            *guard = file.ok().map(|f| (day, f));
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

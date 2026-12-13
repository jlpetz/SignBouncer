use crate::archive::{Archive, Entry, Retention};
use crate::backend::{self, Job};
use crate::model::{Config, Event, Identity, Release};
use crate::views::{bold, card, horizontal, muted, txt};
use crate::{Console, Msg, Page};
use chrono::{Local, Utc};
use std::rc::Rc;
use std::sync::Arc;
use std::time::{Duration, Instant};
use windows_reactor::*;

const PAGE_SIZE: usize = 20;
const SYNC_INTERVAL: Duration = Duration::from_secs(15 * 60);

#[derive(Clone)]
pub(super) enum Message {
    Prune,
    Synced(u64, Vec<Entry>, Result<(), String>),
    OpenBuild(Identity),
    ShowTrace(Identity),
    Page(usize),
    Days(String),
    Records(String),
    Save,
}

pub(super) struct History {
    data: Archive,
    days: String,
    records: String,
    message: String,
    settings_message: String,
    last_sync: Option<Instant>,
    sync_job: Option<Arc<Job>>,
    generation: u64,
    page: usize,
    prune_timer: Option<ComponentTimer>,
}

impl History {
    pub fn new(demo: bool) -> Self {
        let (data, message) = if demo {
            (demo_history(), String::new())
        } else {
            match Archive::load() {
                Ok(data) => (data, String::new()),
                Err(e) => (
                    Archive::default(),
                    format!("Cannot read the local archive. {e}"),
                ),
            }
        };
        Self {
            days: data.retention.days.to_string(),
            records: data.retention.records.to_string(),
            data,
            message,
            settings_message: String::new(),
            last_sync: None,
            sync_job: None,
            generation: 0,
            page: 0,
            prune_timer: None,
        }
    }

    pub fn stop(&mut self) {
        if let Some(job) = self.sync_job.take() {
            self.generation += 1;
            job.stop();
        }
    }

    pub fn invalidate(&mut self) {
        self.last_sync = None;
    }

    pub fn schedule_prune(&mut self, cx: &ComponentContext<Console>) {
        self.prune_timer = Some(cx.set_timeout(SYNC_INTERVAL, Msg::Archive(Message::Prune)));
    }

    fn save(
        &mut self,
        entries: &[Entry],
        retention: Option<Retention>,
        demo: bool,
    ) -> Result<(), String> {
        if demo {
            self.data
                .merge(entries, retention, Utc::now())
                .map_err(|e| e.to_string())?;
        } else {
            self.data = Archive::update(entries, retention).map_err(|e| e.to_string())?;
        }
        self.page = self
            .page
            .min(self.data.entries.len().saturating_sub(1) / PAGE_SIZE);
        Ok(())
    }

    // A failed setup row comes from a completed GitHub job. Persist that observation now even if the
    // operator retries it immediately. A disappearance, a PIN prompt or an adapter error is not a run outcome.
    pub fn observe_failures(&mut self, releases: &[Release], demo: bool) {
        let entries: Vec<_> = releases
            .iter()
            .filter_map(|r| {
                r.failed_step.as_ref()?;
                let at = r.waiting_since?;
                if self.data.entries.iter().any(|e| {
                    e.identity() == r.identity() && e.failed_step.is_some() && !e.files.is_empty()
                }) {
                    return None;
                }
                Some(Entry::from_release(r, "failure", at))
            })
            .collect();
        if !entries.is_empty()
            && let Err(e) = self.save(&entries, None, demo)
        {
            self.message = format!("Cannot save the failed request to the local archive. {e}");
        }
    }

    pub fn sync(
        &mut self,
        config: &Config,
        demo: bool,
        force: bool,
        cx: &ComponentContext<Console>,
    ) {
        if demo
            || self.sync_job.is_some()
            || (!force && self.last_sync.is_some_and(|t| t.elapsed() < SYNC_INTERVAL))
        {
            return;
        }
        // Also expire local records while GitHub or the private checkout is unavailable.
        if let Err(e) = self.save(&[], None, false) {
            self.message = format!("Cannot read or update the local archive. {e}");
            return;
        }
        self.last_sync = Some(Instant::now());
        if config.validate().is_err() {
            self.message = "Connect a worker in Setup to sync release history from GitHub.".into();
            return;
        }
        let job = match Job::new() {
            Ok(job) => job,
            Err(e) => {
                self.message = e;
                return;
            }
        };
        self.message = "Checking GitHub for completed signing requests…".into();
        self.sync_job = Some(Arc::clone(&job));
        self.generation += 1;
        let generation = self.generation;
        let config = config.clone();
        let known = self.data.entries.clone();
        let retention = self.data.retention;
        cx.spawn_background(move |_| {
            let mut entries = Vec::new();
            let result = backend::run_archive(&config, retention, &known, &job, |e| {
                if let Event::Archived(entry) = e {
                    entries.push(*entry);
                }
            });
            Msg::Archive(Message::Synced(generation, entries, result))
        });
    }
}

fn demo_history() -> Archive {
    let now = Utc::now();
    let mut data = Archive::default();
    let records = [
        (
            "northstar-labs/relay",
            7798,
            1,
            "Relay Agent 1.8.1",
            27,
            "success",
        ),
        (
            "northstar-labs/orbit",
            7652,
            2,
            "Orbit Desktop 2.3.0",
            900,
            "success",
        ),
        (
            "northstar-labs/orbit",
            7652,
            1,
            "Orbit Desktop 2.3.0",
            940,
            "failure",
        ),
    ]
    .map(|(repo, run_id, attempt, title, minutes, status)| {
        let completed = now - chrono::Duration::minutes(minutes);
        let release = Release {
            repository: repo.into(),
            run_id,
            attempt,
            title: title.into(),
            url: format!("https://github.com/{repo}/actions/runs/{run_id}"),
            changes_url: None,
            submitted_at: Some(completed - chrono::Duration::minutes(20)),
            waiting_since: None,
            files: vec![],
            failed_step: (status == "failure")
                .then(|| "Authorize the private signing request".into()),
        };
        Entry::from_release(&release, status, completed)
    });
    data.merge(&records, None, now)
        .expect("Demo archive entries are valid");
    data
}

pub(super) fn update(s: &mut Console, msg: Message, cx: &ComponentContext<Console>) {
    let h = &mut s.history;
    match msg {
        Message::Prune => {
            if let Err(e) = h.save(&[], None, s.demo) {
                h.message = format!("Cannot apply the archive retention limits. {e}");
            }
            h.schedule_prune(cx);
        }
        Message::Synced(generation, entries, result) if h.generation == generation => {
            h.sync_job = None;
            let changed_during_sync = h.last_sync.is_none();
            h.message = match (h.save(&entries, None, s.demo), result) {
                (Err(e), _) => format!("Could not save release history. {e}"),
                (Ok(()), Err(e)) => format!(
                    "Some GitHub history could not be synced. Saved requests are available below. {e}"
                ),
                (Ok(()), Ok(())) => {
                    format!("Last checked {}", Local::now().format("%Y-%m-%d %H:%M"))
                }
            };
            if changed_during_sync {
                h.sync(&s.config, s.demo, false, cx);
            }
        }
        Message::Synced(..) => {}
        Message::Days(days) => {
            h.days = days;
            h.settings_message.clear();
        }
        Message::Records(records) => {
            h.records = records;
            h.settings_message.clear();
        }
        Message::Save => {
            let limits = h
                .days
                .trim()
                .parse()
                .ok()
                .zip(h.records.trim().parse().ok())
                .ok_or_else(|| "Enter whole numbers for both limits.".to_string())
                .and_then(|(d, r)| Retention::new(d, r));
            match limits.and_then(|limits| h.save(&[], Some(limits), s.demo)) {
                Ok(()) => {
                    let Retention { records, days } = h.data.retention;
                    let attempts = if records == 1 { "attempt" } else { "attempts" };
                    let age = if days == 1 { "day" } else { "days" };
                    h.settings_message = format!(
                        "Saved. Keeping up to {records} {attempts} from the last {days} {age}."
                    );
                    h.stop();
                    h.invalidate();
                    h.sync(&s.config, s.demo, false, cx);
                }
                Err(e) => h.settings_message = e,
            }
        }
        Message::Page(page) => {
            h.page = page.min(h.data.entries.len().saturating_sub(1) / PAGE_SIZE);
        }
        Message::OpenBuild(id) => {
            if let Some(entry) = h
                .data
                .entries
                .iter()
                .find(|e| e.identity() == id && e.valid())
            {
                let url = format!(
                    "https://github.com/{}/actions/runs/{}/attempts/{}",
                    entry.repository, entry.run_id, entry.attempt
                );
                if s.demo {
                    h.message = format!("Demo build link · {url}");
                } else if let Err(e) = backend::open_url(&url) {
                    h.message = e;
                }
            }
        }
        Message::ShowTrace(id) => {
            if s.lines
                .iter()
                .any(|line| line.request.as_ref() == Some(&id))
            {
                let _ = cx.sender().send(Msg::Page(Page::Trace));
                let _ = cx.sender().send(Msg::TraceFilter(Some(id)));
            }
        }
    }
}

fn button(label: &str, message: Message, cx: &ViewContext<Console>) -> Button {
    Button::new()
        .content(label)
        .on_click(cx.message(Msg::Archive(message)))
}

pub(super) fn settings(s: &Console, cx: &ViewContext<Console>) -> View {
    let h = &s.history;
    let fields = Grid::new()
        .columns([GridLength::STAR, GridLength::STAR])
        .column_spacing(12.)
        .children((
            TextBox::new()
                .header("Maximum age in days")
                .text(&h.days)
                .automation_id("archive-days")
                .on_text_changed(
                    cx.callback(|v: Rc<str>| Msg::Archive(Message::Days(v.to_string()))),
                ),
            TextBox::new()
                .header("Maximum number of attempts")
                .text(&h.records)
                .automation_id("archive-records")
                .on_text_changed(
                    cx.callback(|v: Rc<str>| Msg::Archive(Message::Records(v.to_string()))),
                )
                .grid_column(1),
        ));
    let mut rows: Vec<View> = vec![
        bold("Archive retention", 20.).into(),
        txt("The defaults keep 90 days and 120 attempts. Save to apply both limits to this Windows account’s archive. Older attempts are removed first. GitHub keeps its own run history.",14.).into(),
        fields.into(),
        button("Save retention", Message::Save, cx).style(ButtonStyle::Accent).into(),
    ];
    if !h.settings_message.is_empty() {
        rows.push(
            muted(&h.settings_message)
                .is_text_selection_enabled(true)
                .into(),
        );
    }
    card(StackPanel::new().spacing(12.).children(rows)).into()
}

pub(super) fn view(s: &Console, cx: &ViewContext<Console>) -> View {
    let h = &s.history;
    let count = h.data.entries.len();
    let mut rows: Vec<View> = vec![
        bold(
            format!(
                "{count} archived {}",
                if count == 1 { "attempt" } else { "attempts" }
            ),
            19.,
        )
        .into(),
    ];
    if !h.message.is_empty() {
        rows.push(muted(&h.message).is_text_selection_enabled(true).into());
    }
    if count == 0 {
        rows.push(
            card(txt(
                "Completed signing attempts appear here, including failed and cancelled requests.",
                14.,
            ))
            .into(),
        );
    }
    for entry in h
        .data
        .entries
        .iter()
        .skip(h.page * PAGE_SIZE)
        .take(PAGE_SIZE)
    {
        let status = match entry.status.as_str() {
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
        };
        let mut fields: Vec<View> = vec![
            bold(&entry.title, 17.)
                .is_text_selection_enabled(true)
                .into(),
            txt(
                format!(
                    "{status} · {}",
                    entry
                        .updated_at
                        .with_timezone(&Local)
                        .format("%Y-%m-%d %H:%M:%S")
                ),
                14.,
            )
            .is_text_selection_enabled(true)
            .into(),
            muted(format!(
                "{} · Run {} · Attempt {}",
                entry.repository,
                entry.number.unwrap_or(entry.run_id),
                entry.attempt
            ))
            .is_text_selection_enabled(true)
            .into(),
        ];
        if let Some(step) = &entry.failed_step {
            fields.push(txt(step, 14.).is_text_selection_enabled(true).into());
        }
        let id = entry.identity();
        let mut links: Vec<View> = vec![
            button("Build", Message::OpenBuild(id.clone()), cx)
                .style(ButtonStyle::TextLink)
                .into(),
        ];
        if s.lines
            .iter()
            .any(|line| line.request.as_ref() == Some(&id))
        {
            links.push(
                button("Trace", Message::ShowTrace(id), cx)
                    .style(ButtonStyle::TextLink)
                    .into(),
            );
        }
        rows.push(
            card(
                Grid::new()
                    .columns([GridLength::STAR, GridLength::Auto])
                    .column_spacing(8.)
                    .children((
                        StackPanel::new().spacing(4.).children(fields),
                        horizontal().children(links).grid_column(1),
                    )),
            )
            .into(),
        );
    }
    if count > PAGE_SIZE {
        let pages = count.div_ceil(PAGE_SIZE);
        rows.push(
            horizontal()
                .children((
                    button("Previous", Message::Page(h.page.saturating_sub(1)), cx)
                        .is_enabled(h.page > 0),
                    txt(format!("Page {} of {pages}", h.page + 1), 14.)
                        .vertical_alignment(VerticalAlignment::Center),
                    button("Next", Message::Page(h.page + 1), cx).is_enabled(h.page + 1 < pages),
                ))
                .into(),
        );
    }
    StackPanel::new().spacing(10.).children(rows).into()
}

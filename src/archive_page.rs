use crate::archive::{Approval, Archive, Entry, Retention};
use crate::backend::{self, Job};
use crate::model::{Config, Event, Identity, Release};
use crate::release_filter::Filter;
use crate::views::{bold, card, horizontal, muted, release_filter_box, txt};
use crate::{Console, Msg, Page};
use chrono::{DateTime, Local, Utc};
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
    RetrySigning(String, Identity),
    ShowTrace(Identity),
    Filter(String),
    Page(usize),
    Days(String),
    Records(String),
    Save,
    SavedPolicy(u64, Result<Retention, String>),
    UseLatestPolicy,
}

#[derive(Clone, Copy, Default, PartialEq)]
enum Policy {
    #[default]
    Unknown,
    Legacy,
    Shared {
        limits: Retention,
        can_edit: bool,
    },
}

pub(super) struct History {
    coordinator: String,
    folder: Option<std::path::PathBuf>,
    data: Archive,
    days: String,
    records: String,
    message: String,
    settings_message: String,
    last_sync: Option<Instant>,
    sync_job: Option<Arc<Job>>,
    generation: u64,
    filter: String,
    page: usize,
    prune_timer: Option<ComponentTimer>,
    policy: Policy,
    edit_base: Option<Retention>,
    policy_job: Option<Arc<Job>>,
    policy_generation: u64,
}

impl Drop for History {
    fn drop(&mut self) {
        if let Some(job) = self.policy_job.take() {
            job.stop();
        }
    }
}

impl History {
    pub fn new(demo: bool, coordinator: &str) -> Self {
        let folder = (!demo && !coordinator.is_empty())
            .then(|| Archive::folder_for(coordinator))
            .transpose();
        let (data, message) = if demo && coordinator == "northstar-labs/signing" {
            (demo_history(), String::new())
        } else {
            match folder
                .as_ref()
                .map_err(ToString::to_string)
                .and_then(|path| {
                    path.as_ref()
                        .map(|p| Archive::update_at(p, &[], None, Utc::now()))
                        .transpose()
                        .map_err(|e| e.to_string())
                }) {
                Ok(data) => (data.unwrap_or_default(), String::new()),
                Err(e) => (
                    Archive::default(),
                    format!("Cannot read the local archive. {e}"),
                ),
            }
        };
        Self {
            coordinator: coordinator.to_owned(),
            folder: folder.ok().flatten(),
            days: data.retention.days.to_string(),
            records: data.retention.records.to_string(),
            data,
            message,
            settings_message: String::new(),
            last_sync: None,
            sync_job: None,
            generation: 0,
            filter: String::new(),
            page: 0,
            prune_timer: None,
            policy: Policy::Unknown,
            edit_base: None,
            policy_job: None,
            policy_generation: 0,
        }
    }

    #[cfg(test)]
    pub fn reset_coordinator(&mut self) {
        if let Some(job) = self.policy_job.take() {
            job.stop();
        }
        self.policy_generation += 1;
        self.policy = Policy::Unknown;
        self.edit_base = None;
        self.load_fields(self.data.retention);
        self.settings_message.clear();
    }

    pub fn switch(&mut self, demo: bool, coordinator: &str) {
        self.stop();
        let generation = self.generation + 1;
        let policy_generation = self.policy_generation + 1;
        let timer = self.prune_timer.take();
        *self = Self::new(demo, coordinator);
        self.generation = generation;
        self.policy_generation = policy_generation;
        self.prune_timer = timer;
    }

    pub fn saving_policy(&self) -> bool {
        self.policy_job.is_some()
    }

    pub fn policy_generation(&self) -> u64 {
        self.policy_generation
    }

    pub fn approval_at(&self, id: &Identity) -> Option<DateTime<Utc>> {
        self.data.approval_at(id)
    }

    pub fn waiting_visible(&self, release: &Release) -> bool {
        let id = release.identity();
        self.data.entries.iter().all(|entry| {
            if entry.run_id != id.1 || !entry.repository.eq_ignore_ascii_case(&id.0) {
                return true;
            }
            if entry.attempt != id.2 {
                return entry.attempt < id.2;
            }
            release.retryable()
                && matches!(entry.status.as_str(), "failure" | "cancelled" | "timed_out")
        })
    }

    pub fn set_legacy_coordinator(&mut self) {
        self.policy = Policy::Legacy;
    }

    fn load_fields(&mut self, retention: Retention) {
        self.days = retention.days.to_string();
        self.records = retention.records.to_string();
        self.edit_base = None;
    }

    pub fn observe_retention(&mut self, limits: Retention, can_edit: bool, demo: bool) {
        if self.policy_job.is_some() {
            return;
        }
        if self.edit_base.is_none() {
            self.load_fields(limits);
        }
        if self.data.retention != limits {
            if let Err(error) = self.save(&[], Some(limits), demo) {
                self.settings_message = format!(
                    "Could not apply the coordinator settings to the local archive. {error}"
                );
            } else {
                self.invalidate();
            }
        }
        self.policy = Policy::Shared { limits, can_edit };
    }

    fn dirty(&mut self) {
        self.edit_base = self.edit_base.or(Some(match self.policy {
            Policy::Shared { limits, .. } => limits,
            _ => self.data.retention,
        }));
        self.settings_message.clear();
    }

    fn can_save(&self, s: &Console) -> bool {
        if self.policy_job.is_some() {
            return false;
        }
        match self.policy {
            Policy::Unknown => s.demo || s.config.worker_checkout.is_empty(),
            Policy::Legacy => true,
            Policy::Shared { limits, can_edit } => {
                s.connected && can_edit && self.edit_base.is_none_or(|base| base == limits)
            }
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

    fn matching_entries(&self) -> impl Iterator<Item = &Entry> {
        let filter = Filter::new(&self.filter);
        self.data
            .entries
            .iter()
            .filter(move |e| filter.matches_entry(e))
    }

    fn can_retry_entry(&self, entry: &Entry, now: DateTime<Utc>) -> bool {
        matches!(entry.status.as_str(), "failure" | "cancelled" | "timed_out")
            && entry.valid()
            && entry.failed_step.as_deref().is_none_or(|step| {
                let job = step.split(" / ").next().unwrap_or(step);
                !matches!(job, "build" | "package" | "verify" | "publish")
            })
            && entry.submitted_at.unwrap_or(entry.updated_at) > now - chrono::Duration::days(30)
            && !self.data.entries.iter().any(|other| {
                other.repository == entry.repository
                    && other.run_id == entry.run_id
                    && other.attempt > entry.attempt
            })
    }

    fn set_filter(&mut self, filter: String) {
        if self.filter != filter {
            self.filter = filter;
            self.page = 0;
        }
    }

    fn set_page(&mut self, page: usize) {
        self.page = if page == 0 {
            0
        } else {
            page.min(self.matching_entries().count().saturating_sub(1) / PAGE_SIZE)
        };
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
            let folder = self
                .folder
                .as_deref()
                .ok_or("Select a queue with an available archive.")?;
            self.data = Archive::update_at(folder, entries, retention, Utc::now())
                .map_err(|e| e.to_string())?;
        }
        self.set_page(self.page);
        Ok(())
    }

    fn record(
        &mut self,
        entries: &[Entry],
        approval: Option<Approval>,
        demo: bool,
    ) -> Result<Vec<Entry>, String> {
        let completed = if demo {
            self.data
                .apply(entries, None, approval, Utc::now())
                .map_err(|e| e.to_string())?
        } else {
            let folder = self
                .folder
                .as_deref()
                .ok_or("Select a queue with an available archive.")?;
            let (archive, completed) =
                Archive::transaction(folder, entries, None, approval, Utc::now())
                    .map_err(|e| e.to_string())?;
            self.data = archive;
            completed
        };
        self.set_page(self.page);
        Ok(completed)
    }

    /// Only a confirmed review and a terminal source workflow event contribute to elapsed time.
    pub fn observe_progress(
        &mut self,
        release: &Release,
        update: &crate::progress::Update,
        demo: bool,
    ) -> Result<Option<(Identity, DateTime<Utc>, String)>, String> {
        let id = Identity(update.repository.clone(), update.run_id, update.attempt);
        if id != release.identity() {
            return Err("The timing event belongs to a different signing attempt.".into());
        }
        let approval = update
            .approved_at
            .filter(|_| self.approval_at(&id).is_none())
            .map(|at| Approval {
                repository: update.repository.clone(),
                run_id: update.run_id,
                attempt: update.attempt,
                approved_at: at,
            });
        let terminal = update
            .finished_at
            .zip(update.conclusion.as_deref())
            .filter(|_| update.phase == crate::progress::Phase::Complete)
            .map(|(at, status)| {
                let mut entry = Entry::from_release(release, status, at);
                entry.finished_at = Some(at);
                entry.failed_step = None;
                entry
            });
        if approval.is_none() && terminal.is_none() {
            return Ok(None);
        }
        let completed = self.record(terminal.as_slice(), approval, demo)?;
        Ok(completed
            .iter()
            .find(|e| e.identity() == id)
            .and_then(completion_trace))
    }

    // A retryable row comes from a failed GitHub signing job. Persist that observation now even if the
    // operator retries it immediately. A disappearance, a PIN prompt or an adapter error is not a run outcome.
    pub fn observe_failures(&mut self, releases: &[Release], demo: bool) {
        let entries: Vec<_> = releases
            .iter()
            .filter_map(|r| {
                if !r.retryable() {
                    return None;
                }
                let at = r.waiting_since?;
                if self.data.entries.iter().any(|e| {
                    e.identity() == r.identity()
                        && (r.failed_step.is_none() || e.failed_step.is_some())
                        && !e.files.is_empty()
                }) {
                    return None;
                }
                let status = if r.kind == "Interrupted" {
                    "cancelled"
                } else {
                    "failure"
                };
                Some(Entry::from_release(r, status, at))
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
            || self.coordinator.is_empty()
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
        let coordinator = self.coordinator.clone();
        let retention = self.data.retention;
        cx.spawn_background(move |_| {
            let mut entries = Vec::new();
            let result = backend::run_archive(&config, &coordinator, retention, None, &job, |e| {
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
            ..Default::default()
        };
        let mut entry = Entry::from_release(&release, status, completed);
        entry.approved_at = Some(completed - chrono::Duration::seconds(248));
        entry.finished_at = Some(completed);
        entry
    });
    data.merge(&records, None, now)
        .expect("Demo archive entries are valid");
    data
}

fn completion_trace(e: &Entry) -> Option<(Identity, DateTime<Utc>, String)> {
    Some((
        e.identity(),
        e.finished_at?,
        format!(
            "{} · {} · Elapsed since approval {}. {}",
            e.title,
            e.status,
            e.elapsed()?,
            e.url
        ),
    ))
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
            let mut completed = Vec::new();
            h.message = match h.record(&entries, None, s.demo) {
                Err(e) => format!("Could not save release history. {e}"),
                Ok(rows) => {
                    completed = rows;
                    match result {
                        Err(e) => format!(
                            "Some GitHub history could not be synced. Saved requests are available below. {e}"
                        ),
                        Ok(()) => {
                            format!("Last checked {}", Local::now().format("%Y-%m-%d %H:%M"))
                        }
                    }
                }
            };
            if changed_during_sync {
                h.sync(&s.config, s.demo, false, cx);
            }
            for (id, at, text) in completed.iter().rev().filter_map(completion_trace) {
                s.trace_for(Some(id), at, text);
            }
        }
        Message::Synced(..) => {}
        Message::Days(days) => {
            if h.policy_job.is_some() || h.days == days {
                return;
            }
            h.dirty();
            h.days = days;
        }
        Message::Records(records) => {
            if h.policy_job.is_some() || h.records == records {
                return;
            }
            h.dirty();
            h.records = records;
        }
        Message::Save => {
            if h.policy_job.is_some() {
                return;
            }
            let limits = h
                .days
                .trim()
                .parse()
                .ok()
                .zip(h.records.trim().parse().ok())
                .ok_or_else(|| "Enter whole numbers for both limits.".to_string())
                .and_then(|(d, r)| Retention::new(d, r));
            let limits = match limits {
                Ok(v) => v,
                Err(e) => {
                    h.settings_message = e;
                    return;
                }
            };
            if let Policy::Shared {
                limits: current,
                can_edit,
            } = h.policy
            {
                if !s.connected || !can_edit || h.edit_base.is_some_and(|base| base != current) {
                    return;
                }
                let job = match Job::new() {
                    Ok(job) => job,
                    Err(e) => {
                        h.settings_message = e;
                        return;
                    }
                };
                h.policy_job = Some(Arc::clone(&job));
                h.policy_generation += 1;
                let generation = h.policy_generation;
                let config = s.config.clone();
                let coordinator = h.coordinator.clone();
                h.settings_message = "Saving the private coordinator policy…".into();
                cx.spawn_background(move |_| {
                    Msg::Archive(Message::SavedPolicy(
                        generation,
                        backend::set_retention(&config, &coordinator, current, limits, &job),
                    ))
                });
                return;
            }
            if h.policy == Policy::Unknown && !s.demo && !s.config.worker_checkout.is_empty() {
                return;
            }
            match h.save(&[], Some(limits), s.demo) {
                Ok(()) => {
                    h.load_fields(limits);
                    h.settings_message = "Saved the local archive retention settings.".into();
                    h.stop();
                    h.invalidate();
                    h.sync(&s.config, s.demo, false, cx);
                }
                Err(e) => h.settings_message = e,
            }
        }
        Message::SavedPolicy(generation, result) if generation == h.policy_generation => {
            h.policy_job = None;
            h.policy_generation += 1;
            match result {
                Ok(limits) => {
                    h.stop();
                    h.load_fields(limits);
                    h.settings_message =
                        "Saved the retention policy for this coordinator and its signing workers."
                            .into();
                    h.observe_retention(limits, true, s.demo);
                    h.invalidate();
                    h.sync(&s.config, s.demo, false, cx);
                }
                Err(error) => {
                    h.settings_message = format!(
                        "Could not confirm the shared retention update. Refresh Waiting to check the coordinator before retrying. {error}"
                    );
                }
            }
        }
        Message::SavedPolicy(..) => {}
        Message::UseLatestPolicy => {
            if let Policy::Shared { limits, .. } = h.policy {
                h.load_fields(limits);
                h.settings_message.clear();
            }
        }
        Message::Filter(value) => h.set_filter(value),
        Message::Page(page) => h.set_page(page),
        Message::RetrySigning(queue, id) => {
            if !crate::waiting_queues::is_active(s, &queue)
                || !s.signing_enabled()
                || s.review.is_some()
                || s.active.is_some()
                || s.onboarding.busy()
            {
                return;
            }
            let h = &s.history;
            let Some(e) = h
                .data
                .entries
                .iter()
                .find(|e| e.identity() == id && h.can_retry_entry(e, Utc::now()))
            else {
                return;
            };
            let release = Release {
                repository: e.repository.clone(),
                run_id: e.run_id,
                attempt: e.attempt,
                sha: e.sha.clone(),
                title: e.title.clone(),
                url: format!(
                    "https://github.com/{}/actions/runs/{}",
                    e.repository, e.run_id
                ),
                ..Default::default()
            };
            s.start(backend::Mode::RetryFromArchive, Some(release), cx);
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
                .any(|line| line.queue == h.coordinator && line.request.as_ref() == Some(&id))
            {
                let _ = cx.sender().send(Msg::Page(Page::Trace));
                let _ = cx
                    .sender()
                    .send(Msg::TraceFilter(Some((h.coordinator.clone(), id))));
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
    let edit = h.policy_job.is_none()
        && match h.policy {
            Policy::Unknown => s.demo || s.config.worker_checkout.is_empty(),
            Policy::Legacy => true,
            Policy::Shared { can_edit, .. } => can_edit && s.connected,
        };
    let fields = Grid::new()
        .columns([GridLength::STAR, GridLength::STAR])
        .column_spacing(12.)
        .children((
            TextBox::new()
                .header("Keep attempts for at least this many days")
                .is_enabled(edit)
                .text(&h.days)
                .automation_id("archive-days")
                .on_text_changed(
                    cx.callback(|v: Rc<str>| Msg::Archive(Message::Days(v.to_string()))),
                ),
            TextBox::new()
                .header("Keep at least this many newest attempts")
                .is_enabled(edit)
                .text(&h.records)
                .automation_id("archive-records")
                .on_text_changed(
                    cx.callback(|v: Rc<str>| Msg::Archive(Message::Records(v.to_string()))),
                )
                .grid_column(1),
        ));
    let mut rows: Vec<View> = vec![
        bold("Archive retention", 20.).into(),
        txt("An attempt is removed only when it is BOTH older than the selected age AND outside the newest selected count. The 31-day minimum covers GitHub’s 30-day workflow rerun window, keeping a dismissed attempt hidden while it can still be retried.",14.).is_text_selection_enabled(true).into(),
        fields.into(),
    ];
    let scope = match h.policy {
        Policy::Unknown if s.demo || s.config.worker_checkout.is_empty() => {
            "Local archive settings. A connected coordinator can supply its shared settings."
        }
        Policy::Unknown => {
            "Refresh Waiting to load retention settings from the private coordinator."
        }
        Policy::Legacy => {
            "These settings apply to this Windows account. Update the private coordinator to share dismissal retention across workers."
        }
        Policy::Shared {
            can_edit: false, ..
        } => {
            "The private coordinator supplies these settings for its workers and dismissal records. Editing requires write access to that repository."
        }
        Policy::Shared { .. } if !s.connected => {
            "Reconnect to change the coordinator settings. Previously saved settings apply offline."
        }
        Policy::Shared { .. } => {
            "Saving updates the private coordinator’s dismissal policy and the local archives of workers connected to it."
        }
    };
    rows.push(muted(scope).is_text_selection_enabled(true).into());
    let conflict = matches!(h.policy, Policy::Shared {limits,..} if h.edit_base.is_some_and(|base| base != limits));
    if conflict {
        rows.push(txt("Another change was saved while you were editing. Load the latest settings before editing again.", 14.).into());
        rows.push(button("Load latest settings", Message::UseLatestPolicy, cx).into());
    }
    rows.push(
        button("Save retention", Message::Save, cx)
            .is_enabled(h.can_save(s))
            .style(ButtonStyle::Accent)
            .into(),
    );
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
    let entries: Vec<_> = h.matching_entries().collect();
    let count = entries.len();
    let total = h.data.entries.len();
    let noun = if total == 1 { "attempt" } else { "attempts" };
    let heading = if h.filter.trim().is_empty() {
        format!("{total} archived {noun}")
    } else {
        format!("{count} of {total} archived {noun}")
    };
    let mut rows: Vec<View> = vec![
        release_filter_box(
            &h.filter,
            "archive",
            |value| Msg::Archive(Message::Filter(value)),
            cx,
        ),
        bold(heading, 19.).into(),
    ];
    if !h.message.is_empty() {
        rows.push(muted(&h.message).is_text_selection_enabled(true).into());
    }
    if count == 0 {
        let message = if total == 0 {
            "Completed signing attempts appear here, including failed and cancelled requests."
        } else {
            "No archived attempts match this filter."
        };
        rows.push(card(txt(message, 14.)).into());
    }
    for entry in entries.into_iter().skip(h.page * PAGE_SIZE).take(PAGE_SIZE) {
        let status = entry.status_label();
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
        let elapsed = match entry.elapsed() {
            Some(elapsed) => format!("Elapsed since approval · {elapsed}"),
            None => "Elapsed since approval · unavailable".into(),
        };
        fields.push(txt(elapsed, 14.).is_text_selection_enabled(true).into());
        if let Some(step) = &entry.failed_step {
            fields.push(txt(step, 14.).is_text_selection_enabled(true).into());
        }
        let id = entry.identity();
        let mut links: Vec<View> = vec![
            button("Build", Message::OpenBuild(id.clone()), cx)
                .style(ButtonStyle::TextLink)
                .into(),
        ];
        if h.can_retry_entry(entry, Utc::now()) {
            links.push(
                button(
                    "Retry signing",
                    Message::RetrySigning(h.coordinator.clone(), id.clone()),
                    cx,
                )
                .is_enabled(
                    s.signing_enabled()
                        && s.active.is_none()
                        && s.review.is_none()
                        && !s.onboarding.busy(),
                )
                .into(),
            );
        }
        if s.lines
            .iter()
            .any(|line| line.queue == h.coordinator && line.request.as_ref() == Some(&id))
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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::progress::{Phase, Update};

    #[test]
    fn archive_filters_all_pages_and_clamps_the_page_after_refresh() {
        let mut h = History::new(true, "northstar-labs/signing");
        let base = h.data.entries[0].clone();
        h.data.entries = (0..=PAGE_SIZE * 2)
            .map(|i| {
                let mut entry = base.clone();
                entry.run_id = 90_000 + i as u64;
                entry.url = format!(
                    "https://github.com/{}/actions/runs/{}/attempts/{}",
                    entry.repository, entry.run_id, entry.attempt
                );
                entry.title = if i < PAGE_SIZE { "Build" } else { "Rehearsal" }.into();
                entry
            })
            .collect();

        h.set_page(2);
        assert_eq!(h.page, 2);
        h.set_filter("Rehearsal".into());
        assert_eq!(h.page, 0);
        assert_eq!(h.matching_entries().count(), PAGE_SIZE + 1);
        assert_eq!(
            h.matching_entries().next().unwrap().run_id,
            90_000 + PAGE_SIZE as u64
        );
        h.set_page(usize::MAX);
        assert_eq!(h.page, 1);

        h.data.entries.pop();
        h.save(&[], None, true).unwrap();
        assert_eq!(h.page, 0);
        h.set_filter("no such attempt".into());
        assert_eq!(h.matching_entries().count(), 0);
        h.set_filter(String::new());
        assert_eq!(h.matching_entries().count(), PAGE_SIZE * 2);
    }

    #[test]
    fn shared_policy_changes_preserve_the_draft_and_require_a_fresh_base() {
        let mut h = History::new(true, "northstar-labs/signing");
        let old = Retention::default();
        let new = Retention::new(60, 3).unwrap();
        h.observe_retention(old, true, true);
        h.dirty();
        h.days = "45".into();
        h.observe_retention(new, false, true);
        assert_eq!(h.data.retention, new);
        assert_eq!(h.days, "45");
        assert_eq!(h.edit_base, Some(old));
        assert!(matches!(h.policy, Policy::Shared { limits,can_edit:false } if limits == new));
        h.reset_coordinator();
        assert_eq!(h.edit_base, None);
        assert_eq!(h.days, "60");
        assert!(matches!(h.policy, Policy::Unknown));
    }

    #[test]
    fn terminal_progress_hides_stale_waiting_rows_while_other_releases_continue() {
        let now = Utc::now();
        let mut h = History::new(true, "example/signing");
        let (releases, _) = crate::model::sample(now);
        let (done, other) = (&releases[0], &releases[1]);
        let mut terminal = crate::progress::State::new(done, now).demo_next(done);
        terminal.phase = crate::progress::Phase::Complete;
        terminal.finished_at = Some(now);
        terminal.approved_at = Some(now - chrono::Duration::seconds(74));
        terminal.conclusion = Some("success".into());
        h.observe_progress(done, &terminal, true).unwrap();

        let mut waiting = vec![done.clone(), other.clone()];
        waiting.retain(|r| h.waiting_visible(r));
        assert_eq!(
            waiting.iter().map(Release::identity).collect::<Vec<_>>(),
            [other.identity()]
        );
        assert!(!h.waiting_visible(done)); // A later stale refresh cannot restore the successful attempt.
        assert!(h.waiting_visible(&Release {
            attempt: done.attempt + 1,
            ..done.clone()
        }));
        assert!(!h.waiting_visible(&Release {
            kind: "Retry".into(),
            ..done.clone()
        }));
        let entry = h
            .data
            .entries
            .iter()
            .find(|e| e.identity() == done.identity())
            .unwrap();
        assert_eq!(entry.elapsed().as_deref(), Some("1m 14s"));

        let mut interrupted = terminal;
        interrupted.run_id = other.run_id;
        interrupted.repository.clone_from(&other.repository);
        interrupted.attempt = other.attempt;
        interrupted.conclusion = Some("cancelled".into());
        h.observe_progress(other, &interrupted, true).unwrap();
        assert!(!h.waiting_visible(other));
        assert!(h.waiting_visible(&Release {
            kind: "Interrupted".into(),
            ..other.clone()
        }));
    }

    #[test]
    fn failed_post_dispatch_attempt_enters_archive_before_dismissal_or_backfill() {
        let now = Utc::now();
        let mut h = History::new(true, "northstar-labs/signing");
        let mut release = crate::model::sample(now).0.remove(0);
        release.kind = "Retry".into();
        release.failed_step = None;
        release.waiting_since = Some(now);
        let id = release.identity();
        h.observe_failures(&[release], true);
        let entry = h.data.entries.iter().find(|e| e.identity() == id).unwrap();
        assert_eq!(entry.status, "failure");
        assert!(entry.finished_at.is_none());
        assert!(entry.elapsed().is_none());
    }

    #[test]
    fn archive_retry_respects_outcome_age_and_newer_attempts() {
        let now = Utc::now();
        let mut h = History::new(true, "northstar-labs/signing");
        let mut release = crate::model::sample(now).0.remove(0);
        release.kind = "Interrupted".into();
        release.waiting_since = Some(now);
        h.observe_failures(std::slice::from_ref(&release), true);
        let entry = h
            .data
            .entries
            .iter()
            .find(|e| e.identity() == release.identity())
            .unwrap()
            .clone();
        assert_eq!(entry.status, "cancelled");
        assert!(h.can_retry_entry(&entry, now));
        assert!(!h.can_retry_entry(&entry, now + chrono::Duration::days(31)));
        let mut rejected = entry.clone();
        rejected.status = "rejected".into();
        assert!(!h.can_retry_entry(&rejected, now));
        let mut failed_build = entry.clone();
        failed_build.failed_step = Some("verify / Check the installed files".into());
        assert!(!h.can_retry_entry(&failed_build, now));
        let mut next = release.clone();
        next.attempt += 1;
        h.data
            .entries
            .push(Entry::from_release(&next, "success", now));
        assert!(!h.can_retry_entry(&entry, now));
    }

    #[test]
    fn live_duration_matches_final_trace_and_archived_elapsed_across_rounds() {
        let mut history = History::new(true, "northstar-labs/signing");
        let now = Utc::now();
        let release = crate::model::sample(now).0.remove(0);
        let mut event = Update {
            repository: release.repository.clone(),
            run_id: release.run_id,
            attempt: release.attempt,
            phase: Phase::Dispatch,
            batch: "app".into(),
            at: now,
            approved_at: Some(now),
            finished_at: None,
            conclusion: None,
            diagnostic: None,
            private_run_id: None,
        };
        assert!(
            history
                .observe_progress(&release, &event, true)
                .unwrap()
                .is_none()
        );
        event.batch = "setup".into();
        event.at += chrono::Duration::seconds(120);
        assert!(
            history
                .observe_progress(&release, &event, true)
                .unwrap()
                .is_none()
        );
        event.phase = Phase::Complete;
        event.at += chrono::Duration::seconds(144);
        event.finished_at = Some(event.at);
        event.conclusion = Some("success".into());
        let (id, observed, text) = history
            .observe_progress(&release, &event, true)
            .unwrap()
            .unwrap();
        let archived = history
            .data
            .entries
            .iter()
            .find(|e| e.identity() == id)
            .unwrap();
        assert_eq!(archived.elapsed().as_deref(), Some("4m 24s"));
        assert!(text.contains("Elapsed since approval 4m 24s"));
        assert_eq!(observed, event.at);
        assert!(
            history
                .observe_progress(&release, &event, true)
                .unwrap()
                .is_none()
        );
        event.attempt += 1;
        assert!(history.observe_progress(&release, &event, true).is_err());
    }
}

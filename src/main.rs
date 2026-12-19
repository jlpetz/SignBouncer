#![windows_subsystem = "windows"]

mod app_update;
mod appearance;
mod archive;
mod archive_page;
mod backend;
mod card_probe;
mod demo_scenes;
mod display_time;
mod journal;
mod model;
mod onboarding;
mod progress;
mod projects;
mod queue_certificate;
mod queues;
mod release_filter;
mod setup_bundle;
mod views;
mod waiting_queues;

use backend::{Job, Mode};
use chrono::{DateTime, Utc};
use model::{Config, Event, Identity, Line, Release};
use progress::CancelTarget;
use std::collections::{BTreeMap, HashSet, VecDeque};
use std::sync::Arc;
use std::time::Duration;
use windows_reactor::*;

#[derive(Clone, Copy, Debug, PartialEq)]
enum Page {
    Waiting,
    Archive,
    Projects,
    Queues,
    Trace,
    Setup,
}
#[derive(Clone, PartialEq)]
struct Options {
    demo: bool,
    page: Option<Page>,
    scene: Option<demo_scenes::Scene>,
}
#[derive(Clone)]
enum Msg {
    WindowSize(WindowSize),
    Certificate(queue_certificate::Message),
    Queues(queues::Message),
    CheckAppUpdate,
    AppUpdateResult(app_update::Status),
    OpenAppRelease,
    OpenCompatibleReleases,
    Refresh,
    Archive(archive_page::Message),
    Projects(projects::Message),
    Onboarding(onboarding::Message),
    Tick,
    Page(Page),
    Listening,
    Checkout(String),
    Name(String),
    Setup,
    WaitingFilter(String),
    WaitingQueues(waiting_queues::Message),
    Choose(String, Identity, bool),
    Review(String, Mode),
    Retry(String, Identity),
    Dismiss(String, Identity),
    ProgressTick,
    ReviewCancellation(CancelTarget),
    KeepSigning,
    CancelAttempt(CancelTarget),
    CancelResult(u64, CancelTarget, Result<(), String>),
    Confirm(String),
    Back,
    Stop,
    Link(String, Identity, bool),
    TraceFilter(Option<(String, Identity)>),
    OpenLogFolder,
    OpenLogFile,
    Event(u64, Option<Identity>, Event),
    Finished(u64, Result<(), String>),
}

struct Console {
    queues: queues::State,
    sidebar_height: f64,
    worker_generation: u64,
    certificate: queue_certificate::State,
    app_update: app_update::Status,
    app_update_timer: Option<ComponentTimer>,
    history: archive_page::History,
    projects: projects::State,
    onboarding: onboarding::State,
    demo: bool,
    page: Page,
    config: Config,
    draft: Config,
    connected: bool,
    compatibility_error: Option<String>,
    required_app_version: Option<String>,
    account: String,
    status: String,
    notice: String,
    listening: bool,
    timer: Option<ComponentTimer>,
    progress: BTreeMap<Identity, progress::State>,
    signing_failures: BTreeMap<Identity, String>,
    cancel_review: Option<CancelTarget>,
    cancel_job: Option<(CancelTarget, Arc<Job>)>,
    progress_timer: Option<ComponentTimer>,
    releases: Vec<Release>,
    incoming: Vec<Release>,
    queue_retention: Option<(archive::Retention, bool)>,
    queue_policy_generation: u64,
    waiting_filter: String,
    waiting_queues: waiting_queues::State,
    selected: HashSet<Identity>,
    review: Option<(Mode, Vec<Release>)>,
    batch: VecDeque<Release>,
    active: Option<(Mode, Option<Release>)>,
    job: Option<Arc<Job>>,
    stopped: bool,
    lines: VecDeque<Line>,
    first_line: u64,
    trace_filter: Option<(String, Identity)>,
    trace_scroll: ElementRef<ScrollView>,
}

impl Drop for Console {
    fn drop(&mut self) {
        self.history.stop();
        if let Some((_, job)) = &self.cancel_job {
            job.stop();
        }
        if let Some(job) = &self.job {
            job.stop();
        }
    }
}

fn selected_for_review<'a>(
    releases: &'a [Release],
    selected: &'a HashSet<Identity>,
    query: &'a str,
) -> impl Iterator<Item = &'a Release> {
    let filter = crate::release_filter::Filter::new(query);
    releases.iter().filter(move |r| {
        !r.retryable() && selected.contains(&r.identity()) && filter.matches_release(r)
    })
}

impl Console {
    fn active_coordinator(&self) -> &str {
        self.queues.active().map_or("", |p| p.coordinator.as_str())
    }

    fn can_switch_queue(&self) -> bool {
        matches!(self.active, None | Some((Mode::Status | Mode::Queue, _)))
            && self.review.is_none()
            && self.batch.is_empty()
            && !self.onboarding.busy()
            && !self.projects.locked()
            && !self.certificate.busy()
            && !self.history.saving_policy()
    }

    fn reset_queue(&mut self, config: Config) {
        self.worker_generation += 1;
        if let Some(job) = self.job.take() {
            job.stop();
        }
        self.active = None;
        self.timer = None;
        self.progress.clear();
        self.cancel_review = None;
        self.cancel_job = None;
        self.progress_timer = None;
        self.signing_failures.clear();
        self.selected.clear();
        self.review = None;
        self.batch.clear();
        self.incoming.clear();
        self.queue_retention = None;
        self.releases.clear();
        self.stopped = false;
        self.connected = false;
        self.compatibility_error = None;
        self.required_app_version = None;
        self.account.clear();
        self.notice.clear();
        self.status = "Checking signing queue".into();
        self.draft = config.clone();
        self.config = config;
        let queue = self.active_coordinator().to_owned();
        self.history.switch(self.demo, &queue);
        self.projects.switch(self.demo, &queue);
        // Keep the monotonically increasing revision generation so a late template check cannot
        // populate the newly selected queue. Discard old forms and any unsubmitted credentials.
        self.onboarding
            .switch_queue(&self.config.worker_checkout, &queue);
        self.certificate.reset();
        if self.demo {
            self.releases = waiting_queues::demo_releases(&queue, Utc::now());
            self.connected = !queue.is_empty();
        }
        if queue.is_empty() {
            self.status = "Choose a signing queue".into();
        } else {
            self.trace(Utc::now(), format!("Selected signing queue {queue}."));
        }
    }

    fn switch_queue(&mut self, config: Config, cx: &ComponentContext<Self>) {
        self.reset_queue(config);
        if !self.active_coordinator().is_empty() && self.config.validate().is_ok() {
            self.refresh(cx);
            let _ = cx
                .sender()
                .send(Msg::Certificate(queue_certificate::Message::Check));
            if self.page == Page::Projects {
                projects::update(self, projects::Message::Refresh, cx);
            }
        } else {
            if let Some(profile) = self.queues.active() {
                self.draft = profile.config.clone();
            }
            self.page = Page::Queues;
        }
    }

    fn signing_enabled(&self) -> bool {
        self.connected
            && !self.certificate.busy()
            && self.compatibility_error.is_none()
            && !self.projects.locked()
            && !self.projects.needs_worker_update
    }
    fn retain_visible_selection(&mut self) {
        if !self.selected.is_empty() {
            self.selected = selected_for_review(
                &self.releases,
                &self.selected,
                waiting_queues::queue_query(&self.waiting_filter, waiting_queues::active(self)),
            )
            .map(Release::identity)
            .collect();
        }
    }

    fn trace(&mut self, at: DateTime<Utc>, text: impl Into<String>) {
        self.trace_for(None, at, text);
    }

    fn trace_for(&mut self, request: Option<Identity>, at: DateTime<Utc>, text: impl Into<String>) {
        let queue = self.active_coordinator().to_owned();
        self.trace_queue(&queue, request, at, None, text);
    }

    fn trace_queue(
        &mut self,
        queue: &str,
        request: Option<Identity>,
        at: DateTime<Utc>,
        github_at: Option<DateTime<Utc>>,
        text: impl Into<String>,
    ) {
        let line = Line {
            at,
            text: text.into(),
            github_at,
            request,
            queue: queue.to_owned(),
        };
        if !self.demo {
            let text = line.message(journal::local_stamp);
            if let Some(id) = &line.request {
                log::info!(target: "signbouncer::worker", "event={} queue={queue} repo={} run={} attempt={} {text}", journal::local_stamp(at), id.0, id.1, id.2);
            } else {
                log::info!(target: "signbouncer::worker", "event={} queue={queue} {text}", journal::local_stamp(at));
            }
        }
        if self.lines.len() >= 500 {
            self.lines.pop_front();
            self.first_line += 1;
        }
        self.lines.push_back(line);
    }

    fn issue(&mut self, text: impl Into<String>) {
        self.issue_for(None, text);
    }

    fn issue_for(&mut self, request: Option<Identity>, text: impl Into<String>) {
        let text = text.into();
        self.trace_for(request, Utc::now(), &text);
        self.notice = text;
    }

    fn schedule(&mut self, cx: &ComponentContext<Self>) {
        self.timer = None;
        if !self.demo
            && self.listening
            && self.active.is_none()
            && self.review.is_none()
            && !self.projects.locked()
            && self.config.validate().is_ok()
        {
            self.timer = Some(cx.set_timeout(Duration::from_secs(30), Msg::Tick));
        }
    }

    fn start(&mut self, mode: Mode, item: Option<Release>, cx: &ComponentContext<Self>) {
        if self.active.is_some()
            || self.onboarding.busy()
            || self.projects.locked()
            || self.certificate.busy()
        {
            return;
        }
        if matches!(
            mode,
            Mode::Sign | Mode::Reject | Mode::Retry | Mode::RetryFromArchive | Mode::Dismiss
        ) && !self.signing_enabled()
        {
            self.batch.clear();
            self.schedule(cx);
            return;
        }
        if matches!(
            mode,
            Mode::Sign
                | Mode::Setup
                | Mode::Reject
                | Mode::Retry
                | Mode::RetryFromArchive
                | Mode::Dismiss
        ) && let Err(error) = self
            .queues
            .active()
            .ok_or_else(|| "Select a signing queue.".to_owned())
            .and_then(|profile| self.queues.verified(profile, self.demo))
        {
            self.batch.clear();
            self.issue(error);
            self.schedule(cx);
            return;
        }
        self.timer = None;
        self.worker_generation += 1;
        let generation = self.worker_generation;
        let mut requests: Vec<_> = item.into_iter().collect();
        if mode == Mode::Sign {
            requests.extend(self.batch.drain(..));
        }
        let single = match requests.as_slice() {
            [r] => Some(r.clone()),
            _ => None,
        };
        self.active = Some((mode, single.clone()));
        if mode == Mode::Queue {
            self.projects.begin_queue();
            self.queue_retention = None;
            self.queue_policy_generation = self.history.policy_generation();
        }
        self.progress.clear();
        if mode == Mode::Sign {
            let now = Utc::now();
            for r in &requests {
                let mut state = progress::State::new(r, now);
                state.approved = self.history.approval_at(&r.identity());
                self.progress.insert(r.identity(), state);
            }
            self.progress_timer = Some(cx.set_timeout(Duration::from_secs(1), Msg::ProgressTick));
        }
        self.stopped = false;
        let previous = self.status.clone();
        self.status = match mode {
            Mode::Status => "Checking GitHub connection".into(),
            Mode::Queue => "Refreshing waiting requests".into(),
            Mode::Setup => "Checking worker tools and registration".into(),
            Mode::Sign => "Signing in progress".into(),
            Mode::Reject => "Rejecting the selected request".into(),
            Mode::Retry | Mode::RetryFromArchive => "Reopening the signing request".into(),
            Mode::Dismiss => "Dismissing the failed attempt from Waiting".into(),
        };
        for r in &requests {
            self.trace_for(
                Some(r.identity()),
                Utc::now(),
                format!("{} requested for {}.", mode.name(), r.identity()),
            );
        }
        if requests.is_empty() && (mode == Mode::Setup || previous.is_empty()) {
            self.trace(Utc::now(), self.status.clone());
        }
        if self.demo {
            match mode {
                Mode::Status | Mode::Setup => {
                    self.connected = true;
                    self.account = "release-operator".into();
                    if self.onboarding.updates.revisions.is_none() {
                        let revisions = onboarding::updates::Revisions::new(
                            &self.config.worker_checkout,
                            self.active_coordinator().to_owned(),
                            "a".repeat(40),
                            "b".repeat(40),
                        );
                        onboarding::updates::set_revisions(self, revisions, cx);
                    }
                }
                Mode::Sign => return,
                Mode::Reject | Mode::Retry | Mode::RetryFromArchive | Mode::Dismiss => {
                    if let Some(r) = &single {
                        self.trace_for(
                            Some(r.identity()),
                            Utc::now(),
                            format!(
                                "Demo simulated {} for {}.",
                                mode.name().to_lowercase(),
                                r.title
                            ),
                        );
                        self.releases
                            .retain(|release| release.identity() != r.identity());
                    }
                }
                Mode::Queue => {
                    self.incoming = self.releases.clone();
                }
            }
            _ = cx.sender().send(Msg::Finished(generation, Ok(())));
            return;
        }
        let job = match Job::new() {
            Ok(v) => v,
            Err(e) => {
                _ = cx.sender().send(Msg::Finished(generation, Err(e)));
                return;
            }
        };
        self.job = Some(Arc::clone(&job));
        let config = self.config.clone();
        let sender = cx.completion();
        let request = single.as_ref().map(Release::identity);
        let coordinator = self.active_coordinator().to_owned();
        cx.spawn_background(move |_| {
            Msg::Finished(
                generation,
                backend::run(mode, &config, &coordinator, &requests, &job, |e| {
                    let _ = sender
                        .clone()
                        .complete(Msg::Event(generation, request.clone(), e));
                }),
            )
        });
    }

    fn current_cancel_target(&self, target: &CancelTarget) -> bool {
        if !waiting_queues::is_active(self, &target.queue) {
            return false;
        }
        self.progress
            .get(&target.id)
            .and_then(|p| {
                let release = self.releases.iter().find(|r| r.identity() == target.id)?;
                p.cancel_target(&target.queue, release)
            })
            .as_ref()
            == Some(target)
    }

    fn cancel_attempt(&mut self, target: CancelTarget, cx: &ComponentContext<Self>) {
        if self.cancel_review.take().as_ref() != Some(&target)
            || self.cancel_job.is_some()
            || !self.current_cancel_target(&target)
        {
            return;
        }
        let generation = self.worker_generation;
        let job = match Job::new() {
            Ok(job) => job,
            Err(error) => {
                self.issue_for(Some(target.id), error);
                return;
            }
        };
        self.cancel_job = Some((target.clone(), Arc::clone(&job)));
        if self.demo {
            let _ = cx
                .sender()
                .send(Msg::CancelResult(generation, target, Ok(())));
            return;
        }
        let config = self.config.clone();
        cx.spawn_background(move |_| {
            let result = backend::cancel_signing(&config, &target, &job);
            Msg::CancelResult(generation, target, result)
        });
    }

    fn tick_progress(&mut self, cx: &ComponentContext<Self>) {
        if self.progress.is_empty() {
            return;
        }
        if self.demo {
            if self.progress.values().all(|p| p.outcome.is_some()) {
                self.releases
                    .retain(|r| !self.progress.contains_key(&r.identity()));
                self.finish(Ok(()), cx);
                return;
            }
            let mut occupied = self.progress.values().any(progress::State::using_worker);
            for r in &self.releases {
                let Some(p) = self
                    .progress
                    .get(&r.identity())
                    .filter(|p| p.outcome.is_none())
                else {
                    continue;
                };
                let mut update = p.demo_next(r);
                if p.cancel_requested {
                    update.phase = progress::Phase::Complete;
                    update.conclusion = Some("cancelled".into());
                    update.finished_at = Some(update.at);
                } else if update.phase == progress::Phase::Prepare {
                    if occupied {
                        continue;
                    }
                    occupied = true;
                }
                let _ = cx.sender().send(Msg::Event(
                    self.worker_generation,
                    Some(r.identity()),
                    Event::Progress(Box::new(update)),
                ));
            }
        }
        self.progress_timer = Some(cx.set_timeout(Duration::from_secs(1), Msg::ProgressTick));
    }
    fn refresh(&mut self, cx: &ComponentContext<Self>) {
        if self.active.is_some() || self.review.is_some() {
            return;
        }
        if !self.demo
            && let Err(e) = self.config.validate()
        {
            self.page = Page::Setup;
            self.issue(e);
            return;
        }
        self.notice.clear();
        self.start(Mode::Status, None, cx);
    }

    fn finish(&mut self, result: Result<(), String>, cx: &ComponentContext<Self>) {
        self.job = None;
        let completed = std::mem::take(&mut self.progress);
        self.cancel_review = None;
        // A cancellation may race normal workflow completion; its generation-bound reply cannot
        // change a later batch. Let an already submitted GitHub request finish on its own.
        self.cancel_job = None;
        for (id, p) in &completed {
            self.selected.remove(id);
            if let Some(detail) = &p.diagnostic {
                self.signing_failures.insert(id.clone(), detail.clone());
            }
        }
        self.progress_timer = None;
        let Some((mode, item)) = self.active.take() else {
            return;
        };
        if self.projects.locked() && matches!(mode, Mode::Status | Mode::Queue) {
            self.incoming.clear();
            self.status = if self.listening {
                "Listening"
            } else {
                "Paused"
            }
            .into();
            return;
        }
        if matches!(mode, Mode::Status | Mode::Queue)
            && onboarding::updates::after_poll(self, result.is_ok() && !self.stopped, cx)
        {
            return;
        }
        if matches!(
            mode,
            Mode::Sign | Mode::Reject | Mode::Retry | Mode::RetryFromArchive | Mode::Dismiss
        ) {
            self.history.invalidate();
        }
        if self.stopped {
            self.batch.clear();
            self.incoming.clear();
            self.status = "Stopped".into();
            self.issue_for(
                item.as_ref().map(Release::identity),
                "Local work stopped. Check the GitHub run for any approval already sent.",
            );
        } else if let Err(err) = result {
            self.batch.clear();
            self.incoming.clear();
            if matches!(mode, Mode::Status | Mode::Queue | Mode::Setup) {
                self.connected = false;
            }
            self.status = "Needs attention".into();
            self.issue_for(
                item.as_ref().map(Release::identity),
                format!(
                    "{} failed. {}",
                    mode.name(),
                    item.as_ref()
                        .and_then(|r| self.signing_failures.get(&r.identity()))
                        .cloned()
                        .unwrap_or(err)
                ),
            );
        } else {
            match mode {
                Mode::Status => {
                    if self.connected && self.projects.needs_worker_update {
                        self.releases.clear();
                        self.status = "Waiting for worker policy update".into();
                    } else if self.connected && self.compatibility_error.is_some() {
                        self.releases.clear();
                        self.status = "Signing paused for a compatibility update".into();
                    } else if self.connected {
                        self.incoming.clear();
                        self.start(Mode::Queue, None, cx);
                        return;
                    } else {
                        self.status = "Disconnected".into();
                    }
                }
                Mode::Queue => {
                    if !self.demo
                        && self.queue_policy_generation == self.history.policy_generation()
                    {
                        if let Some((limits, can_edit)) = self.queue_retention.take() {
                            self.history.observe_retention(limits, can_edit, false);
                        } else {
                            self.history.set_legacy_coordinator();
                        }
                    }
                    self.incoming.retain(|r| self.history.waiting_visible(r));
                    self.signing_failures
                        .retain(|id, _| self.incoming.iter().any(|r| &r.identity() == id));
                    waiting_queues::sort_releases(&mut self.incoming);
                    self.releases = std::mem::take(&mut self.incoming);
                    self.history.observe_failures(&self.releases, self.demo);
                    self.history.sync(&self.config, self.demo, false, cx);
                    self.retain_visible_selection();
                    self.status = if self.listening {
                        "Listening"
                    } else {
                        "Paused"
                    }
                    .into();
                }
                Mode::Setup => {
                    self.trace(Utc::now(), "Worker checks finished.");
                    self.page = Page::Waiting;
                    self.refresh(cx);
                    return;
                }
                Mode::Sign => {
                    self.refresh(cx);
                    return;
                }
                Mode::Reject | Mode::Retry | Mode::RetryFromArchive | Mode::Dismiss => {
                    if let Some(r) = item {
                        self.trace_for(
                            Some(r.identity()),
                            Utc::now(),
                            format!(
                                "{} completed for {} · run {}.",
                                mode.name(),
                                r.title,
                                r.run_id
                            ),
                        );
                        self.selected.remove(&r.identity());
                    }
                    if let Some(next) = self.batch.pop_front() {
                        self.start(mode, Some(next), cx);
                        return;
                    }
                    if mode == Mode::RetryFromArchive {
                        self.page = Page::Waiting;
                    }
                    self.refresh(cx);
                    return;
                }
            }
        }
        self.schedule(cx);
    }
}

impl Component for Console {
    type Input = Options;
    type Message = Msg;
    fn create(input: &Options, cx: &ComponentContext<Self>) -> Self {
        let mut queues = if input.demo {
            queues::State::demo()
        } else {
            queues::State::load()
        };
        let config = queues.startup_config(input.demo);
        let draft = queues
            .active()
            .map_or_else(|| config.clone(), |p| p.config.clone());
        let default_page = if !queues.feedback.is_empty() {
            Page::Queues
        } else if config.worker_checkout.is_empty() {
            Page::Setup
        } else {
            Page::Waiting
        };
        let (mut releases, lines) = if input.demo {
            model::sample(Utc::now())
        } else {
            (vec![], vec![])
        };
        waiting_queues::sort_releases(&mut releases);
        let mut console = Self {
            sidebar_height: 740.,
            worker_generation: 0,
            certificate: queue_certificate::State::new(input.demo),
            app_update: app_update::Status::Checking,
            app_update_timer: None,
            history: archive_page::History::new(
                input.demo,
                queues.active().map_or("", |p| p.coordinator.as_str()),
            ),
            projects: projects::State::new(input.demo),
            onboarding: onboarding::State::from_checkout(&config.worker_checkout),
            demo: input.demo,
            page: input.page.unwrap_or(default_page),
            queues,
            draft,
            config,
            connected: input.demo,
            compatibility_error: None,
            required_app_version: None,
            account: if input.demo {
                "release-operator".into()
            } else {
                String::new()
            },
            status: if input.demo {
                "Listening".into()
            } else {
                "Setup required".into()
            },
            notice: String::new(),
            listening: true,
            timer: None,
            progress: BTreeMap::new(),
            signing_failures: BTreeMap::new(),
            cancel_review: None,
            cancel_job: None,
            progress_timer: None,
            releases,
            incoming: Vec::new(),
            queue_retention: None,
            queue_policy_generation: 0,
            waiting_filter: String::new(),
            waiting_queues: waiting_queues::State::default(),
            selected: HashSet::new(),
            review: None,
            batch: VecDeque::new(),
            active: None,
            job: None,
            stopped: false,
            lines: lines.into(),
            first_line: 0,
            trace_filter: None,
            trace_scroll: ElementRef::new(),
        };
        if input.demo {
            let patch = env!("CARGO_PKG_VERSION_PATCH").parse::<u64>().unwrap();
            console.app_update = app_update::Status::Available(format!(
                "{}.{}.{}",
                env!("CARGO_PKG_VERSION_MAJOR"),
                env!("CARGO_PKG_VERSION_MINOR"),
                patch + 1
            ));
        } else {
            cx.spawn_background(|_| Msg::AppUpdateResult(app_update::check()));
        }
        if input.demo && input.scene.is_none() {
            let revision = onboarding::updates::Revisions::new(
                &console.config.worker_checkout,
                console.active_coordinator().to_owned(),
                "a".repeat(40),
                "b".repeat(40),
            );
            onboarding::updates::set_revisions(&mut console, revision, cx);
        }
        if !input.demo {
            console.history.schedule_prune(cx);
        }
        if !input.demo && !console.config.worker_checkout.is_empty() {
            let _ = cx.sender().send(Msg::Refresh);
        }
        if console.page == Page::Projects {
            let _ = cx.sender().send(Msg::Projects(projects::Message::Refresh));
        }
        let _ = cx
            .sender()
            .send(Msg::Certificate(queue_certificate::Message::Tick));
        waiting_queues::profiles_changed(&mut console, cx);
        if let Some(scene) = input.scene {
            scene.show(&mut console, cx);
        }
        console
    }

    fn update(&mut self, msg: Msg, cx: &ComponentContext<Self>) {
        match msg {
            Msg::Event(generation, _, _) | Msg::Finished(generation, _)
                if generation != self.worker_generation => {}
            Msg::WindowSize(size) => self.sidebar_height = size.height.max(0.),
            Msg::Queues(message) => queues::update(self, message, cx),
            Msg::Certificate(message) => queue_certificate::update(self, message, cx),
            Msg::CheckAppUpdate => {
                if !self.demo && self.app_update != app_update::Status::Checking {
                    self.app_update_timer = None;
                    self.app_update = app_update::Status::Checking;
                    cx.spawn_background(|_| Msg::AppUpdateResult(app_update::check()));
                }
            }
            Msg::AppUpdateResult(result) => {
                self.app_update = result;
                self.app_update_timer =
                    Some(cx.set_timeout(Duration::from_hours(24), Msg::CheckAppUpdate));
            }
            Msg::OpenAppRelease => {
                if let Some(url) = self.app_update.release_url() {
                    if self.demo {
                        self.notice = format!("Demo release link · {url}");
                    } else if let Err(e) = backend::open_url(&url) {
                        self.issue(e);
                    }
                }
            }
            Msg::OpenCompatibleReleases => {
                if self.compatibility_error.is_some()
                    && !self.demo
                    && let Err(e) = backend::open_url(app_update::RELEASES)
                {
                    self.issue(e);
                }
            }
            Msg::Archive(message) => {
                let synced = matches!(message, archive_page::Message::Synced(..));
                archive_page::update(self, message, cx);
                if synced {
                    // A separate archive refresh can finish before a stale Waiting query returns.
                    // Keep a tracked request until its own terminal event records the final timing.
                    self.releases.retain(|r| {
                        self.progress.contains_key(&r.identity()) || self.history.waiting_visible(r)
                    });
                    self.retain_visible_selection();
                }
            }
            Msg::Projects(message) => projects::update(self, message, cx),
            Msg::Onboarding(action) => onboarding::update(self, action, cx),
            Msg::Page(page) => {
                if self.page == Page::Projects && page != Page::Projects {
                    projects::leave(self, cx);
                }
                self.page = page;
                if page == Page::Projects {
                    projects::update(self, projects::Message::Refresh, cx);
                }
                if page == Page::Archive && !self.onboarding.updates.mutating() {
                    self.history.sync(&self.config, self.demo, false, cx);
                }
            }
            Msg::TraceFilter(request) => self.trace_filter = request,
            Msg::OpenLogFolder | Msg::OpenLogFile => {
                if self.demo {
                    return;
                }
                let target = match msg {
                    Msg::OpenLogFolder => journal::folder().map_err(|e| e.to_string()),
                    _ => journal::current_file()
                        .ok_or_else(|| "This session has not written a log file yet.".into()),
                };
                if let Err(e) = target.and_then(|path| backend::open_log(&path)) {
                    self.issue(e);
                }
            }
            Msg::Refresh if self.page == Page::Archive => {
                if !self.onboarding.updates.mutating() {
                    self.history.sync(&self.config, self.demo, true, cx);
                }
            }
            Msg::Refresh => {
                waiting_queues::refresh(self, cx);
                self.refresh(cx);
            }
            Msg::Tick => self.refresh(cx),
            Msg::WaitingQueues(message) => waiting_queues::update(self, message, cx),
            Msg::Listening => {
                self.listening = !self.listening;
                self.trace(
                    Utc::now(),
                    if self.listening {
                        "Started listening for requests."
                    } else {
                        "Paused automatic refresh."
                    },
                );
                if self.listening {
                    waiting_queues::refresh(self, cx);
                    self.refresh(cx);
                } else {
                    waiting_queues::pause(self);
                    self.timer = None;
                    if self.active.is_none() {
                        self.status = "Paused".into();
                    }
                }
            }
            Msg::Checkout(value) => self.draft.worker_checkout = value,
            Msg::Name(value) => self.draft.worker_name = value,
            Msg::Setup => {
                if !self.can_switch_queue() || self.active.is_some() {
                    return;
                }
                if let Err(e) = self.draft.validate() {
                    self.issue(e);
                    return;
                }
                let config = self.draft.clone();
                if let Err(e) = self.queues.save_worker(config.clone(), self.demo) {
                    self.issue(format!("Cannot save worker settings. {e}"));
                    return;
                }
                self.reset_queue(config);
                self.start(Mode::Setup, None, cx);
                waiting_queues::profiles_changed(self, cx);
            }
            Msg::WaitingFilter(value) => {
                if self.review.is_none() && self.waiting_filter != value {
                    self.waiting_filter = value;
                    self.retain_visible_selection();
                }
            }
            Msg::Choose(queue, id, on) => {
                if waiting_queues::is_active(self, &queue)
                    && self.signing_enabled()
                    && self.active.is_none()
                    && self.review.is_none()
                {
                    if on {
                        let filter = crate::release_filter::Filter::new(
                            waiting_queues::queue_query(&self.waiting_filter, &queue),
                        );
                        if self.releases.iter().any(|r| {
                            r.identity() == id && !r.retryable() && filter.matches_release(r)
                        }) {
                            self.selected.insert(id);
                        }
                    } else {
                        self.selected.remove(&id);
                    }
                }
            }
            Msg::Review(queue, mode) => {
                if !waiting_queues::is_active(self, &queue)
                    || !self.signing_enabled()
                    || self.active.is_some()
                    || self.review.is_some()
                    || self.onboarding.busy()
                {
                    return;
                }
                if mode == Mode::Sign
                    && let Some(issue) = queue_certificate::approval_issue(self)
                {
                    self.issue(issue);
                    return;
                }
                let items: Vec<_> = selected_for_review(
                    &self.releases,
                    &self.selected,
                    waiting_queues::queue_query(&self.waiting_filter, &queue),
                )
                .cloned()
                .collect();
                if !items.is_empty() {
                    self.timer = None;
                    self.review = Some((mode, items));
                }
            }
            Msg::Retry(ref queue, ref id) | Msg::Dismiss(ref queue, ref id) => {
                let dismiss = matches!(msg, Msg::Dismiss(..));
                if waiting_queues::is_active(self, queue)
                    && self.signing_enabled()
                    && self.active.is_none()
                    && self.review.is_none()
                    && !self.onboarding.busy()
                    && let Some(r) = self
                        .releases
                        .iter()
                        .find(|r| {
                            r.identity() == *id && r.retryable() && (!dismiss || r.can_dismiss)
                        })
                        .cloned()
                {
                    self.start(
                        if dismiss { Mode::Dismiss } else { Mode::Retry },
                        Some(r),
                        cx,
                    );
                }
            }
            Msg::Back => {
                self.review = None;
                self.schedule(cx);
            }
            Msg::Confirm(queue) => {
                if !waiting_queues::is_active(self, &queue) || !self.signing_enabled() {
                    return;
                }
                if matches!(self.review, Some((Mode::Sign, _)))
                    && let Some(issue) = queue_certificate::approval_issue(self)
                {
                    self.issue(issue);
                    return;
                }
                if let Some((mode, items)) = self.review.take() {
                    self.batch = items.into();
                    if let Some(r) = self.batch.pop_front() {
                        self.notice.clear();
                        self.start(mode, Some(r), cx);
                    }
                }
            }
            Msg::ReviewCancellation(target) => {
                if self.cancel_job.is_none() && self.current_cancel_target(&target) {
                    self.cancel_review = Some(target);
                }
            }
            Msg::KeepSigning => self.cancel_review = None,
            Msg::CancelAttempt(target) => self.cancel_attempt(target, cx),
            Msg::CancelResult(generation, target, result) => {
                if generation == self.worker_generation
                    && self
                        .cancel_job
                        .as_ref()
                        .is_some_and(|(key, _)| *key == target)
                {
                    self.cancel_job = None;
                    match result {
                        Ok(()) => {
                            if self.current_cancel_target(&target)
                                && let Some(p) = self.progress.get_mut(&target.id)
                            {
                                p.cancel_requested = true;
                            }
                            self.trace_for(Some(target.id), Utc::now(), format!(
                                "Cancellation requested for the {} signing job. Waiting for GitHub to report the release outcome.", target.batch));
                        }
                        Err(e) => self.issue_for(
                            Some(target.id),
                            format!("Could not cancel the {} signing job. {e}", target.batch),
                        ),
                    }
                }
            }
            Msg::Stop => {
                self.batch.clear();
                if let Some(job) = &self.job {
                    self.stopped = true;
                    job.stop();
                    self.trace_for(
                        self.active
                            .as_ref()
                            .and_then(|(_, r)| r.as_ref())
                            .map(Release::identity),
                        Utc::now(),
                        "Stopping local work for this selection. GitHub may still be running a release.",
                    );
                } else if self.demo && self.active.is_some() {
                    self.stopped = true;
                    self.finish(Ok(()), cx);
                }
            }
            Msg::Link(queue, id, changes) => {
                if let Some(r) = waiting_queues::link(self, &queue, &id) {
                    let url = if changes {
                        r.changes_link()
                    } else {
                        Some(r.url.as_str())
                    };
                    if let Some(url) = url {
                        if self.demo {
                            self.issue(format!("Demo link: {url}"));
                        } else if let Err(e) = backend::open_url(url) {
                            self.issue(e);
                        }
                    }
                }
            }
            Msg::Event(
                _,
                request,
                Event::Trace {
                    message,
                    at,
                    github_at,
                    repository,
                    run_id,
                    attempt,
                    ..
                },
            ) => {
                let at = at.unwrap_or_else(Utc::now);
                let request = match (repository, run_id, attempt) {
                    (Some(repo), Some(run), Some(attempt)) => {
                        let id = Identity(repo, run, attempt);
                        if !self.progress.contains_key(&id)
                            || request.as_ref().is_some_and(|expected| expected != &id)
                        {
                            return;
                        }
                        Some(id)
                    }
                    (None, None, None) => request,
                    _ => return,
                };
                if let Some(id) = &request
                    && let Some(p) = self.progress.get_mut(id)
                {
                    p.last_trace = Some(message.clone());
                }
                let queue = self.active_coordinator().to_owned();
                self.trace_queue(&queue, request, at, github_at, message)
            }
            Msg::Event(_, request, Event::Progress(update)) => {
                let id = Identity(update.repository.clone(), update.run_id, update.attempt);
                if request.as_ref().is_some_and(|expected| expected != &id) {
                    return;
                }
                if let Some(progress) = self.progress.get_mut(&id)
                    && let Some(r) = self.releases.iter().find(|r| r.identity() == id).cloned()
                    && r.batches.rounds().any(|(batch, _)| batch == update.batch)
                {
                    let changed = progress.apply(&r, &update);
                    let terminal = changed && update.phase == progress::Phase::Complete;
                    if changed && !terminal {
                        let mut line = format!(
                            "{} · Step {}",
                            progress.heading(&r),
                            progress.current(&self.config.worker_name)
                        );
                        if let Some(detail) = &progress.diagnostic {
                            line.push_str("  ");
                            line.push_str(detail);
                        }
                        self.trace_for(Some(id.clone()), update.at, line);
                    }
                    if self.cancel_review.as_ref().is_some_and(|target| {
                        target.id == id && !self.current_cancel_target(target)
                    }) {
                        self.cancel_review = None;
                    }
                    if terminal {
                        self.selected.remove(&id);
                        self.releases.retain(|release| release.identity() != id);
                    }
                    match self.history.observe_progress(&r, &update, self.demo) {
                        Ok(Some((id, at, text))) => self.trace_for(Some(id), at, text),
                        Ok(None) => {}
                        Err(e) => {
                            self.issue_for(Some(id), format!("Could not save release timing. {e}"))
                        }
                    }
                }
            }
            Msg::Event(
                _,
                _,
                Event::Retention {
                    days,
                    records,
                    can_edit,
                },
            ) => {
                if matches!(self.active, Some((Mode::Queue, _)))
                    && let Ok(limits) = archive::Retention::new(days, records)
                {
                    self.queue_retention = Some((limits, can_edit));
                }
            }
            Msg::ProgressTick => self.tick_progress(cx),
            Msg::Event(
                _,
                _,
                Event::Status {
                    connected,
                    account,
                    worker,
                    message,
                    coordinator,
                    checkout_head,
                    coordinator_head,
                    compatibility_error,
                    policy_update_required,
                    required_app_version,
                },
            ) => {
                let account = account.unwrap_or_default();
                if self.connected != connected
                    || self.account != account
                    || self.active.as_ref().is_some_and(|(m, _)| *m == Mode::Setup)
                {
                    self.trace(
                        Utc::now(),
                        if let Some(w) = worker {
                            format!("{w} · {message}")
                        } else {
                            message.clone()
                        },
                    );
                }
                self.connected = connected;
                self.account = account;
                if connected && matches!(self.active, Some((Mode::Status, _))) {
                    self.compatibility_error = compatibility_error;
                    self.projects.needs_worker_update = policy_update_required;
                    self.required_app_version = required_app_version;
                    if self.compatibility_error.is_some() || policy_update_required {
                        self.review = None;
                        self.selected.clear();
                        self.batch.clear();
                    }
                    let revisions = coordinator
                        .zip(checkout_head)
                        .zip(coordinator_head)
                        .and_then(|((repo, local), main)| {
                            onboarding::updates::Revisions::new(
                                &self.config.worker_checkout,
                                repo,
                                local,
                                main,
                            )
                        });
                    if self.onboarding.updates.revisions != revisions {
                        self.certificate.revision_changed();
                    }
                    onboarding::updates::set_revisions(self, revisions, cx);
                }
                if !connected {
                    self.notice = message;
                }
            }
            Msg::Event(_, _, Event::Item(item)) => {
                if self.projects.queue_allows(&item.repository)
                    && !self
                        .incoming
                        .iter()
                        .any(|r| r.identity() == item.identity())
                {
                    self.incoming.push(*item);
                }
            }
            // Archive sync receives records on its own read-only channel.
            Msg::Event(_, _, Event::Archived(_)) => {}
            Msg::Finished(_, result) => self.finish(result, cx),
        }
    }
    fn view(&self, _: &Options, cx: &mut ViewContext<Self>) -> View {
        views::console(self, cx)
    }
}

fn main() {
    let args: Vec<_> = std::env::args().skip(1).collect();
    if args.as_slice() == ["--read-signing-card"] {
        std::process::exit(card_probe::child_main());
    }
    let options = Options {
        demo: args.iter().any(|a| a == "--demo"),
        scene: demo_scenes::Scene::from_args(&args).unwrap_or_else(|message| {
            eprintln!("{message}");
            std::process::exit(2)
        }),
        page: args
            .windows(2)
            .find(|p| p[0] == "--page")
            .and_then(|p| match p[1].as_str() {
                "waiting" => Some(Page::Waiting),
                "archive" => Some(Page::Archive),
                "projects" => Some(Page::Projects),
                "queues" => Some(Page::Queues),
                "trace" => Some(Page::Trace),
                "setup" => Some(Page::Setup),
                _ => None,
            }),
    };
    if !options.demo {
        journal::start();
    }
    if let Err(e) = App::run_component::<Console>(options) {
        use windows_sys::Win32::UI::WindowsAndMessaging::{MB_ICONERROR, MessageBoxW};
        let msg:Vec<_>=format!("Unable to open SignBouncer. Install Windows App Runtime 2 (x64), version 2.6.4 or later.\n\n{e}").encode_utf16().chain([0]).collect();
        let title: Vec<_> = "SignBouncer".encode_utf16().chain([0]).collect();
        unsafe {
            MessageBoxW(
                std::ptr::null_mut(),
                msg.as_ptr(),
                title.as_ptr(),
                MB_ICONERROR,
            );
        }
    }
}

#[cfg(test)]
mod waiting_tests {
    use super::*;

    #[test]
    fn filtering_drops_hidden_and_failed_selections_without_reselecting_on_clear() {
        let (mut releases, _) = model::sample(Utc::now());
        releases[2].kind = "Retry".into();
        let selected: HashSet<_> = releases.iter().map(Release::identity).collect();
        let visible: HashSet<_> = selected_for_review(&releases, &selected, "Orbit")
            .map(Release::identity)
            .collect();
        assert_eq!(visible, HashSet::from([releases[0].identity()]));
        let cleared: Vec<_> = selected_for_review(&releases, &visible, "")
            .map(Release::identity)
            .collect();
        assert_eq!(cleared, vec![releases[0].identity()]);
    }
}

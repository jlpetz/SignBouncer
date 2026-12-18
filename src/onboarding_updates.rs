use super::{run, valid_repo};
use crate::{Console, Msg, Page, backend, backend::Mode};
use serde::Deserialize;
use serde_json::json;
use std::time::{Duration, Instant};
use windows_reactor::ComponentContext;

const RECHECK: Duration = Duration::from_secs(15 * 60);

#[derive(Clone, PartialEq, Eq)]
pub(crate) struct Revisions {
    pub repo: String,
    pub local: String,
    pub main: String,
    checkout: String,
}

impl Revisions {
    pub(crate) fn new(checkout: &str, repo: String, local: String, main: String) -> Option<Self> {
        let sha = |s: &str| {
            s.len() == 40
                && s.bytes()
                    .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
        };
        (valid_repo(&repo) && sha(&local) && sha(&main) && !checkout.is_empty()).then(|| Self {
            repo,
            local,
            main,
            checkout: checkout.to_owned(),
        })
    }

    fn review_url(&self) -> String {
        format!(
            "https://github.com/{}/compare/{}...{}",
            self.repo, self.local, self.main
        )
    }

    fn valid_pr(&self, url: &str) -> bool {
        url.strip_prefix(&format!("https://github.com/{}/pull/", self.repo))
            .is_some_and(|id| {
                !id.starts_with('0')
                    && id.bytes().all(|b| b.is_ascii_digit())
                    && id.parse::<u64>().is_ok()
            })
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Operation {
    Check,
    Sync,
    Apply,
    Propose,
}

impl Operation {
    fn code(self) -> &'static str {
        match self {
            Self::Check => "check-template",
            Self::Sync => "update-worker",
            Self::Apply => "apply-template",
            Self::Propose => "propose-template",
        }
    }
    fn label(self) -> &'static str {
        match self {
            Self::Check => "Worker update check",
            Self::Sync => "Local worker update",
            Self::Apply => "Coordinator and local worker update",
            Self::Propose => "Create a worker update pull request",
        }
    }
}

#[derive(Clone, Copy, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub(crate) enum TemplateStatus {
    Current,
    Available,
    Customized,
}

#[derive(Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Plan {
    template_status: TemplateStatus,
    pub(super) files: Vec<String>,
    pub(super) customized: Vec<String>,
    pub(super) bundle_version: String,
    review_id: String,
    pub(super) can_write: bool,
}

impl Plan {
    fn valid(&self) -> bool {
        let mut seen = std::collections::HashSet::new();
        self.review_id.len() == 64
            && self
                .review_id
                .bytes()
                .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
            && crate::app_update::meets_minimum(env!("CARGO_PKG_VERSION"), &self.bundle_version)
            && self.files.iter().chain(&self.customized).all(|f| {
                !f.is_empty()
                    && !f.chars().any(char::is_control)
                    && seen.insert(f.to_ascii_lowercase())
            })
            && match self.template_status {
                TemplateStatus::Current => self.files.is_empty() && self.customized.is_empty(),
                TemplateStatus::Available => !self.files.is_empty(),
                TemplateStatus::Customized => self.files.is_empty() && !self.customized.is_empty(),
            }
    }
}

#[derive(Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Report {
    message: String,
    pull_request: Option<String>,
    #[serde(default)]
    pull_requests: Vec<String>,
    #[serde(default)]
    review_required: bool,
    #[serde(default)]
    deferred: bool,
    #[serde(skip)]
    plan: Option<Plan>,
}

impl Report {
    fn parse(output: &str, rev: &Revisions, op: Operation) -> Result<Self, String> {
        let mut report: Self = serde_json::from_str(output)
            .map_err(|_| "The update tool returned an unreadable result.".to_owned())?;
        if let Some(first) = &report.pull_request
            && report.pull_requests.is_empty()
        {
            report.pull_requests.push(first.clone());
        }
        if report.message.trim().is_empty()
            || (op == Operation::Propose && report.pull_request.is_none())
            || report.pull_request.as_ref() != report.pull_requests.first()
            || report.pull_requests.iter().any(|url| !rev.valid_pr(url))
        {
            return Err(
                "The update tool returned an invalid result for the selected coordinator.".into(),
            );
        }
        if op == Operation::Check {
            let plan: Plan = serde_json::from_str(output)
                .map_err(|_| "The worker check did not return the reviewed file list.")?;
            if !plan.valid() {
                return Err(
                    "The worker check returned an invalid file list or version. Check again."
                        .into(),
                );
            }
            report.plan = Some(plan);
        }
        Ok(report)
    }
}

#[derive(Clone)]
pub(crate) enum Message {
    Open,
    Review,
    PullRequest(String),
    ViewProjectFiles,
    Run(Operation, u64),
    Done(u64, Operation, Result<Report, String>),
}

#[derive(Default)]
pub(crate) struct State {
    pub revisions: Option<Revisions>,
    pub(super) plan: Option<Plan>,
    pub(super) checked: String,
    pub outcome: String,
    pub(super) pull_requests: Vec<String>,
    pub(super) needs_review: bool,
    checked_at: Option<Instant>,
    retry_at: Option<Instant>,
    failures: u32,
    // One successful write per observed revision pair. A refresh will report the new commits.
    completed: Option<Operation>,
    pub running: Option<Operation>,
    queued: Option<Operation>,
    pub(super) generation: u64,
}

impl State {
    pub(super) fn replace_revisions(&mut self, revisions: Option<Revisions>) {
        let same_queue = self
            .revisions
            .as_ref()
            .zip(revisions.as_ref())
            .is_some_and(|(old, new)| old.checkout == new.checkout && old.repo == new.repo);
        self.revisions = revisions;
        self.generation += 1;
        self.queued = None;
        self.running = None;
        self.plan = None;
        self.checked.clear();
        if !same_queue {
            self.outcome.clear();
        }
        self.needs_review = false;
        self.checked_at = None;
        self.retry_at = None;
        self.failures = 0;
        self.completed = None;
        self.pull_requests.clear();
    }

    pub(crate) fn mutating(&self) -> bool {
        self.queued.is_some() || self.running.is_some_and(|op| op != Operation::Check)
    }

    pub(crate) fn differs(&self) -> bool {
        self.revisions.as_ref().is_some_and(|r| r.local != r.main)
    }

    pub(crate) fn can_run(&self, op: Operation) -> bool {
        self.revisions.is_some()
            && self.running.is_none()
            && self.queued.is_none()
            && match op {
                Operation::Check => true,
                Operation::Sync => self.differs() && self.completed != Some(op),
                Operation::Apply | Operation::Propose => {
                    self.plan
                        .as_ref()
                        .is_some_and(|p| p.can_write && !p.files.is_empty())
                        && match op {
                            Operation::Propose => {
                                self.needs_review && self.pull_requests.is_empty()
                            }
                            _ => !self.needs_review && self.completed != Some(op),
                        }
                }
            }
    }

    pub(super) fn primary(&self) -> Option<Operation> {
        if self
            .plan
            .as_ref()
            .is_some_and(|p| p.can_write && !p.files.is_empty())
            && !self.needs_review
            && self.completed != Some(Operation::Apply)
        {
            Some(Operation::Apply)
        } else if self.differs()
            && !matches!(self.completed, Some(Operation::Sync | Operation::Apply))
        {
            Some(Operation::Sync)
        } else {
            None
        }
    }

    fn automatic(&self, now: Instant) -> Option<Operation> {
        if self.revisions.is_none()
            || self.queued.is_some()
            || self.running.is_some()
            || self.retry_at.is_some_and(|retry| now < retry)
        {
            return None;
        }
        if self.plan.is_none()
            || self
                .checked_at
                .is_none_or(|at| now.duration_since(at) >= RECHECK)
        {
            return Some(Operation::Check);
        }
        self.primary()
    }

    fn postpone(&mut self, now: Instant) {
        let minutes = (1_u64 << self.failures.min(4)).min(15);
        self.failures = self.failures.saturating_add(1);
        self.retry_at = Some(now + Duration::from_secs(minutes * 60));
    }

    pub(super) fn retry_minutes(&self, now: Instant) -> Option<u64> {
        self.retry_at
            .filter(|at| *at > now)
            .map(|at| at.duration_since(now).as_secs().div_ceil(60).max(1))
    }

    pub(crate) fn notice(&self, policy_required: bool) -> Option<&'static str> {
        if matches!(self.running, Some(Operation::Apply | Operation::Sync)) {
            Some("Updating the worker for this queue. Signing resumes when the update finishes.")
        } else if policy_required {
            Some(
                "Update required before signing. SignBouncer will download the coordinator’s signing policy when this PC is idle.",
            )
        } else if self.failures > 0 {
            Some("Worker update deferred. Open Worker updates for the reason and retry time.")
        } else if self.needs_review {
            Some(
                "A worker update needs review on GitHub. The current worker version supports signing.",
            )
        } else if self.differs() {
            Some(
                "This PC will download the coordinator changes when idle. The current worker version supports signing.",
            )
        } else if self.plan.as_ref().is_some_and(|p| !p.files.is_empty()) {
            Some(
                "A worker update is available for this queue. The current worker version supports signing.",
            )
        } else {
            None
        }
    }
}

pub(super) fn activity_block(s: &Console) -> Option<&'static str> {
    if matches!(s.active, Some((Mode::Sign, _))) || !s.batch.is_empty() {
        Some("Signing is in progress. Worker updates resume when this batch finishes.")
    } else if s.review.is_some() {
        Some("Finish or close the open release approval before updating the worker.")
    } else if s.certificate.reviewing() {
        Some("Finish or cancel the certificate review before updating the worker.")
    } else if s.onboarding.pending.is_some() {
        Some("Finish or cancel the open setup confirmation before updating the worker.")
    } else if s.certificate.busy()
        || s.onboarding.busy
        || s.projects.locked()
        || s.history.saving_policy()
        || !matches!(s.active, None | Some((Mode::Status | Mode::Queue, _)))
    {
        Some("Finish the current worker operation before updating.")
    } else {
        None
    }
}

fn automatic(s: &mut Console, cx: &ComponentContext<Console>) -> bool {
    if !s.listening
        || !s.connected
        || s.compatibility_error.is_some()
        || activity_block(s).is_some()
    {
        return false;
    }
    let Some(op) = s.onboarding.updates.automatic(Instant::now()) else {
        return false;
    };
    if op == Operation::Check || s.active.is_none() {
        begin(s, op, cx);
        return op != Operation::Check && s.onboarding.updates.running.is_some();
    }
    false
}

pub(crate) fn set_revisions(
    s: &mut Console,
    revisions: Option<Revisions>,
    cx: &ComponentContext<Console>,
) {
    if s.onboarding.updates.revisions != revisions {
        let queued = s.onboarding.updates.queued.is_some();
        s.onboarding.updates.replace_revisions(revisions);
        if queued {
            s.onboarding.updates.outcome = "The coordinator revision changed. Review the latest revisions before applying an update.".into();
        }
    }
    automatic(s, cx);
}

fn begin(s: &mut Console, op: Operation, cx: &ComponentContext<Console>) {
    if op != Operation::Check {
        let verified = s
            .queues
            .active()
            .ok_or_else(|| "Select a signing queue before updating.".to_owned())
            .and_then(|profile| {
                let expected = s.onboarding.updates.revisions.as_ref();
                if expected.is_none_or(|r| {
                    !r.repo.eq_ignore_ascii_case(&profile.coordinator)
                        || r.checkout != profile.config.worker_checkout
                }) {
                    return Err(
                        "The active signing queue changed. Check the worker update again.".into(),
                    );
                }
                s.queues.verified(profile, s.demo)
            });
        if let Err(error) = verified {
            s.onboarding.updates.postpone(Instant::now());
            s.onboarding.updates.outcome = error.clone();
            s.issue(error);
            s.schedule(cx);
            return;
        }
    }
    let state = &mut s.onboarding.updates;
    let Some(rev) = state.revisions.clone() else {
        return;
    };
    state.generation += 1;
    let generation = state.generation;
    let review_id = state.plan.as_ref().map(|p| p.review_id.clone());
    let demo_plan = s.demo.then(|| state.plan.clone()).flatten();
    let demo_prs = state.pull_requests.clone();
    state.running = Some(op);
    if op == Operation::Check {
        state.checked =
            "Checking this PC, the coordinator and the worker files included with this app…".into();
    } else {
        s.timer = None;
        s.history.stop();
        state.outcome = match op {
            Operation::Sync => "Downloading the coordinator’s reviewed revision to this PC…",
            Operation::Apply => "Checking for changes, then updating the coordinator and this PC…",
            _ => "Preparing a pull request for your GitHub review…",
        }
        .into();
    }
    let demo = s.demo;
    if op != Operation::Check {
        let files = state
            .plan
            .as_ref()
            .filter(|_| op != Operation::Sync)
            .map(|p| p.files.join(", "))
            .unwrap_or_default();
        let mut audit = format!(
            "{} started for {} · this PC {} · coordinator {}.",
            op.label(),
            rev.repo,
            &rev.local[..7],
            &rev.main[..7]
        );
        if !files.is_empty() {
            audit.push_str(&format!(" Reviewed files: {files}."));
        }
        s.trace(chrono::Utc::now(), audit);
    }
    cx.spawn_background(move |_| {
        let result = if demo {
            let plan = (op == Operation::Check).then(|| demo_plan.unwrap_or_else(demo_update));
            let pull_requests = match op {
                Operation::Propose => vec![format!("https://github.com/{}/pull/42", rev.repo)],
                Operation::Check => demo_prs,
                _ => Vec::new(),
            };
            Ok(Report {
                message: match op {
                    Operation::Check => "Checked the sample coordinator.",
                    Operation::Sync => "Downloaded the sample coordinator’s files to this PC.",
                    Operation::Apply => "Updated the sample coordinator and this PC.",
                    Operation::Propose => "Demo private pull request prepared.",
                }.into(),
                plan,
                pull_request: pull_requests.first().cloned(),
                pull_requests,
                review_required: false,
                deferred: false,
            })
        } else {
            let payload = json!({"action":op.code(), "appVersion":env!("CARGO_PKG_VERSION"), "checkout":rev.checkout, "coordinator":rev.repo,
                "checkoutHead":rev.local, "coordinatorHead":rev.main,"reviewId":review_id});
            run(payload).and_then(|output| Report::parse(&output, &rev, op))
        };
        Msg::Onboarding(super::Message::Updates(Message::Done(generation, op, result)))
    });
}

fn demo_update() -> Plan {
    Plan {
        template_status: TemplateStatus::Available,
        files: vec!["SigningProgress.ps1".into(), "SigningTools.ps1".into()],
        customized: Vec::new(),
        bundle_version: include_str!("../template/signer/signbouncer-worker.json")
            .parse::<serde_json::Value>()
            .expect("bundled worker marker")["templateVersion"]
            .as_str()
            .expect("worker version")
            .to_owned(),
        review_id: "c".repeat(64),
        can_write: true,
    }
}

pub(crate) fn after_poll(s: &mut Console, ok: bool, cx: &ComponentContext<Console>) -> bool {
    let Some(op) = s.onboarding.updates.queued.take() else {
        return ok && automatic(s, cx);
    };
    if ok
        && s.connected
        && s.compatibility_error.is_none()
        && activity_block(s).is_none()
        && s.onboarding.updates.can_run(op)
    {
        begin(s, op, cx);
        return true;
    }
    s.onboarding.updates.outcome = "Refresh the connection and review the latest coordinator revisions before trying the update again.".into();
    false
}

pub(crate) fn update(s: &mut Console, msg: Message, cx: &ComponentContext<Console>) {
    let blocked = activity_block(s);
    let state = &mut s.onboarding.updates;
    match msg {
        Message::Open if !s.onboarding.busy && s.review.is_none() => {
            s.page = Page::Setup;
            s.onboarding.task = super::Task::Updates;
            s.onboarding.pending = None;
            s.onboarding.reader_token.clear();
            s.onboarding.outcome.clear();
        }
        Message::Review | Message::PullRequest(_) | Message::ViewProjectFiles => {
            let Some(rev) = &state.revisions else { return };
            let url = if matches!(msg, Message::Review) && rev.local != rev.main {
                rev.review_url()
            } else if matches!(msg, Message::ViewProjectFiles) {
                format!("https://github.com/{}/tree/{}", rev.repo, rev.main)
            } else if let Message::PullRequest(url) = &msg
                && state.pull_requests.contains(url)
                && rev.valid_pr(url)
            {
                url.clone()
            } else {
                return;
            };
            if s.demo {
                state.outcome = format!("Demo link · {url}");
            } else if let Err(e) = backend::open_url(&url) {
                state.outcome = e;
            }
        }
        Message::Run(op, displayed) => {
            if !s.connected
                || s.compatibility_error.is_some()
                || displayed != state.generation
                || blocked.is_some()
                || !state.can_run(op)
            {
                return;
            }
            state.retry_at = None;
            if matches!(s.active, Some((Mode::Status | Mode::Queue, _))) && op != Operation::Check {
                state.queued = Some(op);
                state.outcome = "Waiting for the current queue refresh to finish…".into();
            } else if s.active.is_none() || op == Operation::Check {
                begin(s, op, cx);
            }
        }
        Message::Done(generation, op, result)
            if generation == state.generation && state.running == Some(op) =>
        {
            let now = Instant::now();
            state.running = None;
            let succeeded = result.is_ok();
            match result {
                Ok(report) if report.deferred => {
                    state.outcome = report.message;
                    state.postpone(now);
                }
                Ok(report) => {
                    if op == Operation::Check {
                        state.plan = report.plan;
                        state.checked = report.message;
                        state.checked_at = Some(now);
                        state.needs_review = report.review_required;
                        state.pull_requests = report.pull_requests;
                        if state.primary().is_none() {
                            state.failures = 0;
                            state.retry_at = None;
                        }
                    } else {
                        state.outcome = report.message;
                        state.failures = 0;
                        state.retry_at = None;
                        if matches!(op, Operation::Apply | Operation::Propose) {
                            state.needs_review = report.review_required || op == Operation::Propose;
                            state.pull_requests = report.pull_requests;
                        }
                        if op == Operation::Sync || (op == Operation::Apply && !state.needs_review)
                        {
                            state.completed = Some(op);
                        }
                        if s.demo
                            && matches!(op, Operation::Sync | Operation::Apply)
                            && let Some(rev) = &mut state.revisions
                        {
                            if op == Operation::Apply
                                && let Some(p) = &mut state.plan
                            {
                                p.files.clear();
                                p.template_status = TemplateStatus::Current;
                                rev.main = "d".repeat(40);
                            }
                            rev.local.clone_from(&rev.main);
                        }
                    }
                }
                Err(error) if op == Operation::Check => {
                    state.plan = None;
                    state.checked = error;
                    state.pull_requests.clear();
                    state.postpone(now);
                }
                Err(error) => {
                    state.outcome = error;
                    state.plan = None;
                    state.checked.clear();
                    state.postpone(now);
                }
            }
            if op == Operation::Check && succeeded {
                automatic(s, cx);
            } else if op == Operation::Check {
                let message = state.checked.clone();
                s.trace(
                    chrono::Utc::now(),
                    format!("Worker update check deferred. {message}"),
                );
            } else {
                let message = state.outcome.clone();
                s.trace(chrono::Utc::now(), message);
                if !s.demo {
                    s.refresh(cx);
                }
                s.schedule(cx);
            }
        }
        _ => {}
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn revisions() -> Revisions {
        Revisions::new(
            r"C:\Signer",
            "team/private".into(),
            "a".repeat(40),
            "b".repeat(40),
        )
        .unwrap()
    }

    #[test]
    fn compare_and_pull_request_links_stay_in_the_verified_repository() {
        let rev = revisions();
        assert!(
            Revisions::new(
                r"C:\Signer",
                "team/private".into(),
                "a".repeat(40),
                format!("{}?", "a".repeat(39))
            )
            .is_none()
        );
        assert!(
            Revisions::new(
                r"C:\Signer",
                "other@github.com/team/private".into(),
                rev.local.clone(),
                rev.main.clone()
            )
            .is_none()
        );
        assert_eq!(
            rev.review_url(),
            format!(
                "https://github.com/team/private/compare/{}...{}",
                rev.local, rev.main
            )
        );
        for url in [
            "https://other.test/team/private/pull/1",
            "https://github.com/team/other/pull/1",
            "https://github.com/team/private/pull/0",
            "https://github.com/team/private/pull/12?x=1",
            "https://github.com/team/private/pull/1/../../settings",
        ] {
            let output = json!({"message":"Review", "pullRequest":url}).to_string();
            assert!(Report::parse(&output, &rev, Operation::Propose).is_err());
        }
        assert!(
            Report::parse(
                r#"{"message":"Review","pullRequest":"https://github.com/team/private/pull/321"}"#,
                &rev,
                Operation::Propose
            )
            .is_ok()
        );
        assert!(Report::parse(r#"{"message":"Missing status"}"#, &rev, Operation::Check).is_err());
    }

    #[test]
    fn checks_and_proposals_follow_the_saved_checkout_revision_pair() {
        let mut state = State::default();
        state.replace_revisions(Some(revisions()));
        state.plan = Some(demo_update());
        state.running = Some(Operation::Check);
        assert!(!state.mutating());
        state.running = None;
        assert!(state.can_run(Operation::Sync));
        assert!(state.can_run(Operation::Apply));
        assert!(!state.can_run(Operation::Propose));
        let mut current = revisions();
        current.local.clone_from(&current.main);
        state.replace_revisions(Some(current));
        assert!(state.plan.is_none());
        assert!(!state.can_run(Operation::Sync));
        state.plan = Some(demo_update());
        state.needs_review = true;
        assert!(state.can_run(Operation::Propose));
        state.queued = Some(Operation::Propose);
        assert!(state.mutating());
        assert!(!state.can_run(Operation::Propose));
    }

    #[test]
    fn conflicts_and_read_permissions_keep_an_independent_local_sync_available() {
        let mut state = State::default();
        state.replace_revisions(Some(revisions()));
        state.plan = Some(demo_update());
        assert!(matches!(state.primary(), Some(Operation::Apply)));
        state.needs_review = true;
        assert!(!state.can_run(Operation::Apply));
        assert!(state.can_run(Operation::Propose));
        assert!(matches!(state.primary(), Some(Operation::Sync)));
        state
            .pull_requests
            .push("https://github.com/team/private/pull/5".into());
        assert!(!state.can_run(Operation::Propose));
        state.needs_review = false;
        state.pull_requests.clear();
        state.plan.as_mut().unwrap().can_write = false;
        assert!(!state.can_run(Operation::Apply));
        assert!(!state.can_run(Operation::Propose));
        assert!(state.can_run(Operation::Sync));
        assert!(
            state
                .notice(true)
                .unwrap()
                .contains("required before signing")
        );
        assert!(state.notice(false).unwrap().contains("supports signing"));
    }

    #[test]
    fn automatic_updates_run_once_per_revision_with_periodic_rechecks() {
        let now = Instant::now();
        let mut state = State::default();
        state.replace_revisions(Some(revisions()));
        assert!(matches!(state.automatic(now), Some(Operation::Check)));
        state.plan = Some(demo_update());
        state.checked_at = Some(now);
        state
            .pull_requests
            .push("https://github.com/team/private/pull/5".into());
        assert!(matches!(state.automatic(now), Some(Operation::Apply)));
        assert!(!state.can_run(Operation::Propose));
        state.running = Some(Operation::Apply);
        assert!(state.automatic(now).is_none());
        state.running = None;
        state.completed = Some(Operation::Apply);
        assert!(state.automatic(now).is_none());
        assert!(matches!(
            state.automatic(now + RECHECK),
            Some(Operation::Check)
        ));
        state.replace_revisions(Some(revisions()));
        assert!(matches!(state.automatic(now), Some(Operation::Check)));
    }

    #[test]
    fn automatic_failures_back_off_but_allow_manual_retry_and_local_only_sync() {
        let now = Instant::now();
        let mut state = State::default();
        state.replace_revisions(Some(revisions()));
        state.plan = Some(demo_update());
        state.checked_at = Some(now);
        state.needs_review = true;
        assert!(matches!(state.automatic(now), Some(Operation::Sync)));
        for minutes in [1, 2, 4, 8, 15, 15] {
            state.postpone(now);
            assert_eq!(state.retry_minutes(now), Some(minutes));
            assert!(state.automatic(now).is_none());
            assert!(state.can_run(Operation::Sync));
        }
        state.needs_review = false;
        state.plan.as_mut().unwrap().can_write = false;
        state.retry_at = None;
        assert!(matches!(state.automatic(now), Some(Operation::Sync)));
    }

    #[test]
    fn checks_bind_visible_files_and_bundle_version_to_a_reviewed_update() {
        let rev = revisions();
        let mut response = json!({"message":"Checked", "files":["SigningTools.ps1"], "customized":[],
            "bundleVersion":"0.2.4", "reviewId":"a".repeat(64), "canWrite":true,
            "reviewRequired":true,"templateStatus":"available","pullRequest":"https://github.com/team/private/pull/5"});
        let report = Report::parse(&response.to_string(), &rev, Operation::Check).unwrap();
        assert!(report.review_required);
        assert_eq!(report.plan.unwrap().files, ["SigningTools.ps1"]);
        for (name, value) in [
            ("reviewId", json!("x".repeat(64))),
            ("bundleVersion", json!("999.0.0")),
            ("templateStatus", json!("current")),
            ("customized", json!(["SIGNINGTOOLS.PS1"])),
            (
                "pullRequests",
                json!([
                    "https://github.com/team/private/pull/5",
                    "https://github.com/other/private/pull/6"
                ]),
            ),
        ] {
            let mut invalid = response.clone();
            invalid[name] = value;
            assert!(Report::parse(&invalid.to_string(), &rev, Operation::Check).is_err());
        }
        response.as_object_mut().unwrap().remove("files");
        assert!(Report::parse(&response.to_string(), &rev, Operation::Check).is_err());
    }
}

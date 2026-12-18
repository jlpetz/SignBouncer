use super::{run, valid_repo};
use crate::{Console, Msg, Page, backend, backend::Mode};
use serde::Deserialize;
use serde_json::json;
use windows_reactor::ComponentContext;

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
    Update,
    Propose,
}

impl Operation {
    fn code(self) -> &'static str {
        match self {
            Self::Check => "check-template",
            Self::Update => "update-worker",
            Self::Propose => "propose-template",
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
pub(crate) struct Report {
    message: String,
    template_status: Option<TemplateStatus>,
    pull_request: Option<String>,
}

impl Report {
    fn parse(output: &str, rev: &Revisions, op: Operation) -> Result<Self, String> {
        let report: Self = serde_json::from_str(output)
            .map_err(|_| "The update tool returned an unreadable result.".to_owned())?;
        if report.message.trim().is_empty()
            || (op == Operation::Check && report.template_status.is_none())
            || report
                .pull_request
                .as_ref()
                .is_some_and(|url| !rev.valid_pr(url))
        {
            return Err(
                "The update tool returned an invalid result for the selected coordinator.".into(),
            );
        }
        Ok(report)
    }
}

#[derive(Clone)]
pub(crate) enum Message {
    Open,
    Review,
    PullRequest,
    Run(Operation),
    Done(u64, Operation, Result<Report, String>),
}

#[derive(Default)]
pub(crate) struct State {
    pub revisions: Option<Revisions>,
    pub template: Option<TemplateStatus>,
    pub template_message: String,
    pub outcome: String,
    pub pull_request: Option<String>,
    pub running: Option<Operation>,
    queued: Option<Operation>,
    generation: u64,
}

impl State {
    pub(super) fn replace_revisions(&mut self, revisions: Option<Revisions>) {
        let updated_locally =
            self.revisions
                .as_ref()
                .zip(revisions.as_ref())
                .is_some_and(|(old, new)| {
                    old.checkout == new.checkout
                        && old.repo == new.repo
                        && old.local != new.local
                        && old.main == new.local
                });
        self.revisions = revisions;
        self.generation += 1;
        self.queued = None;
        self.running = None;
        self.template = None;
        self.template_message.clear();
        if !updated_locally {
            self.outcome.clear();
        }
        self.pull_request = None;
    }

    pub(crate) fn mutating(&self) -> bool {
        self.queued.is_some()
            || matches!(self.running, Some(Operation::Update | Operation::Propose))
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
                Operation::Update => self.differs(),
                Operation::Propose => {
                    !self.differs() && self.template == Some(TemplateStatus::Available)
                }
            }
    }

    pub(crate) fn notice(&self) -> Option<&'static str> {
        if self.differs() {
            Some("A worker script update is available on private main.")
        } else if self.template == Some(TemplateStatus::Available) {
            Some("The public worker template has updates for the private coordinator.")
        } else {
            None
        }
    }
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
        if s.onboarding.updates.revisions.is_some() {
            begin(s, Operation::Check, cx);
        }
    }
}

fn begin(s: &mut Console, op: Operation, cx: &ComponentContext<Console>) {
    let state = &mut s.onboarding.updates;
    let Some(rev) = state.revisions.clone() else {
        return;
    };
    state.generation += 1;
    let generation = state.generation;
    state.running = Some(op);
    if op == Operation::Check {
        state.template_message = "Checking the public template bundled with this app…".into();
    } else {
        s.timer = None;
        if op == Operation::Update {
            s.history.stop();
        }
        state.outcome = match op {
            Operation::Update => "Updating the local worker checkout…",
            _ => "Preparing the private pull request…",
        }
        .into();
    }
    let demo = s.demo;
    cx.spawn_background(move |_| {
        let result = if demo {
            Ok(Report {
                message: match op {
                    Operation::Check => "A bundled worker script update is available.",
                    Operation::Update => "Demo worker scripts updated.",
                    Operation::Propose => "Demo private pull request prepared.",
                }.into(),
                template_status: (op == Operation::Check).then_some(TemplateStatus::Available),
                pull_request: (op == Operation::Propose).then(|| format!("https://github.com/{}/pull/42", rev.repo)),
            })
        } else {
            let payload = json!({"action":op.code(), "appVersion":env!("CARGO_PKG_VERSION"), "checkout":rev.checkout, "coordinator":rev.repo,
                "checkoutHead":rev.local, "coordinatorHead":rev.main});
            run(payload).and_then(|output| Report::parse(&output, &rev, op))
        };
        Msg::Onboarding(super::Message::Updates(Message::Done(generation, op, result)))
    });
}

pub(crate) fn after_poll(s: &mut Console, ok: bool, cx: &ComponentContext<Console>) -> bool {
    let Some(op) = s.onboarding.updates.queued.take() else {
        return false;
    };
    if ok && s.connected && s.compatibility_error.is_none() && s.onboarding.updates.can_run(op) {
        begin(s, op, cx);
        return true;
    }
    s.onboarding.updates.outcome = "Refresh the connection and review the latest coordinator revisions before trying the update again.".into();
    false
}

pub(crate) fn update(s: &mut Console, msg: Message, cx: &ComponentContext<Console>) {
    let state = &mut s.onboarding.updates;
    match msg {
        Message::Open if !s.onboarding.busy && s.review.is_none() => {
            s.page = Page::Setup;
            s.onboarding.task = super::Task::Updates;
            s.onboarding.pending = None;
            s.onboarding.reader_token.clear();
            s.onboarding.outcome.clear();
        }
        Message::Review | Message::PullRequest => {
            let Some(rev) = &state.revisions else { return };
            let url = if matches!(msg, Message::Review) && rev.local != rev.main {
                rev.review_url()
            } else if matches!(msg, Message::PullRequest)
                && let Some(url) = &state.pull_request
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
        Message::Run(op) => {
            if !s.connected
                || s.projects.locked()
                || (op != Operation::Check && s.compatibility_error.is_some())
                || s.onboarding.busy
                || s.review.is_some()
                || !state.can_run(op)
            {
                return;
            }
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
            state.running = None;
            let ok = result.is_ok();
            match result {
                Ok(report) => {
                    if let Some(status) = report.template_status {
                        state.template = Some(status);
                    }
                    if op == Operation::Check {
                        state.template_message = report.message;
                    } else {
                        state.outcome = report.message;
                    }
                    if let Some(url) = report.pull_request {
                        state.pull_request = Some(url);
                    }
                }
                Err(error) if op == Operation::Check => {
                    state.template = None;
                    state.template_message = error;
                }
                Err(error) => {
                    state.outcome = error;
                }
            }
            if op == Operation::Update {
                if !s.demo {
                    let result_message = state.outcome.clone();
                    s.trace(chrono::Utc::now(), result_message);
                    s.refresh(cx);
                } else if ok && let Some(rev) = &mut state.revisions {
                    rev.local.clone_from(&rev.main);
                }
            }
            if op != Operation::Check {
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
        state.template = Some(TemplateStatus::Available);
        state.running = Some(Operation::Check);
        assert!(!state.mutating());
        state.running = None;
        assert!(state.can_run(Operation::Update));
        assert!(!state.can_run(Operation::Propose));
        let mut current = revisions();
        current.local.clone_from(&current.main);
        state.replace_revisions(Some(current));
        assert!(state.template.is_none());
        assert!(!state.can_run(Operation::Update));
        state.template = Some(TemplateStatus::Available);
        assert!(state.can_run(Operation::Propose));
        state.queued = Some(Operation::Propose);
        assert!(state.mutating());
        assert!(!state.can_run(Operation::Propose));
    }
}

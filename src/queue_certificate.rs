use crate::card_probe::{self, CardCert, Snapshot};
use crate::{Console, Msg, Page, backend, onboarding};
use chrono::{DateTime, Duration as CalendarDuration, Utc};
use serde::Deserialize;
use serde::de::DeserializeOwned;
use serde_json::{Value, json};
use std::path::Path;
use std::time::{Duration, Instant};
use windows_reactor::{ComponentContext, ComponentTimer};

const CARD_POLL: Duration = Duration::from_secs(3);
const CARD_MAX_AGE: Duration = Duration::from_secs(12);

#[path = "queue_certificate_view.rs"]
mod controls;
pub(super) use controls::{dialog_host, setup, sidebar};

#[derive(Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Policy {
    coordinator: String,
    policy_sha: String,
    certificate_sha256: String,
    certificate_repository: String,
    holder: String,
    not_before: Option<DateTime<Utc>>,
    not_after: Option<DateTime<Utc>>,
    can_write: bool,
    published: bool,
    local_policy_current: bool,
    tools_ready: bool,
    worker_registered: bool,
    worker_issue: String,
}

fn hex(value: &str, length: usize) -> bool {
    value.len() == length && value.bytes().all(|b| b.is_ascii_hexdigit())
}

impl Policy {
    fn check(&self, repo: &str) -> Result<(), String> {
        if !onboarding::valid_repo(repo)
            || self.coordinator != repo
            || !hex(&self.policy_sha, 40)
            || !hex(&self.certificate_sha256, 64)
            || !(self.certificate_repository.is_empty()
                || onboarding::valid_repo(&self.certificate_repository))
        {
            return Err("Could not verify the certificate policy returned for this queue.".into());
        }
        Ok(())
    }
}

#[derive(Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct ActiveRun {
    repository: String,
    run_id: u64,
    attempt: u32,
    url: String,
    title: String,
    status: String,
}

#[derive(Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Review {
    #[serde(flatten)]
    policy: Policy,
    coordinator_head: String,
    projects_sha: String,
    publication_sha: String,
    active_runs: Vec<ActiveRun>,
    can_apply: bool,
    #[serde(default)]
    publishing_only: bool,
    message: String,
}

#[derive(Deserialize)]
struct Applied {
    #[serde(flatten)]
    policy: Policy,
    message: String,
}

impl Review {
    fn check(&self, repo: &str) -> Result<(), String> {
        self.policy.check(repo)?;
        if !hex(&self.projects_sha, 40)
            || !hex(&self.coordinator_head, 40)
            || !(self.publication_sha.is_empty() || hex(&self.publication_sha, 40))
            || self.active_runs.iter().any(|r| {
                !onboarding::valid_repo(&r.repository)
                    || r.run_id == 0
                    || r.attempt == 0
                    || r.url
                        != format!(
                            "https://github.com/{}/actions/runs/{}/attempts/{}",
                            r.repository, r.run_id, r.attempt
                        )
            })
        {
            return Err("The certificate review returned an invalid revision or run link.".into());
        }
        Ok(())
    }
}

#[derive(Clone, PartialEq, Eq)]
pub(super) struct Binding {
    repo: String,
    checkout: String,
    worker: String,
}

impl Binding {
    fn payload(&self, action: &str) -> Value {
        json!({"action":action,"coordinator":self.repo,"checkout":self.checkout,"workerName":self.worker,
            "appVersion":env!("CARGO_PKG_VERSION")})
    }
}

#[derive(Clone)]
pub(super) enum Message {
    Tick,
    Check,
    Scanned(Instant, Result<Snapshot, String>),
    Loaded(u64, Result<Policy, String>),
    Details,
    Ask(String),
    Answer(bool),
    Select(String),
    Pick,
    Picked(Result<Option<CardCert>, String>),
    Publication(String),
    Review,
    Reviewed(Result<Box<Review>, String>),
    Apply,
    Applied(Result<(Policy, String), String>),
    Cancel,
    Link(String),
}

#[derive(Clone, Copy, PartialEq)]
enum Work {
    Pick,
    Review,
    Apply,
}

pub(super) struct State {
    timer: Option<ComponentTimer>,
    snapshot: Option<Result<Snapshot, String>>,
    checked: Option<DateTime<Utc>>,
    // Demo observations do not expire. Live observations are dated from the start of the Windows call.
    observed: Option<Instant>,
    scanning: bool,
    binding: Option<Binding>,
    read_for: Option<u64>,
    generation: u64,
    policy: Option<Policy>,
    policy_error: String,
    loaded: Option<Instant>,
    prompt: Option<CardCert>,
    proposed: Option<CardCert>,
    publication: String,
    review: Option<Review>,
    feedback: String,
    work: Option<Work>,
}

impl State {
    pub(super) fn new(demo: bool) -> Self {
        let mut state = Self {
            timer: None,
            snapshot: None,
            checked: None,
            observed: None,
            scanning: false,
            binding: None,
            read_for: None,
            generation: 0,
            policy: None,
            policy_error: String::new(),
            loaded: None,
            prompt: None,
            proposed: None,
            publication: String::new(),
            review: None,
            feedback: String::new(),
            work: None,
        };
        if demo {
            let sample = demo_cert();
            state.binding = Some(Binding {
                repo: "northstar-labs/signing".into(),
                checkout: r"C:\Signing\worker".into(),
                worker: "WORKSTATION-01".into(),
            });
            state.policy = Some(Policy {
                coordinator: "northstar-labs/signing".into(),
                policy_sha: "a".repeat(40),
                certificate_sha256: sample.sha256.clone(),
                certificate_repository: "northstar-labs/signing-certificates".into(),
                holder: sample.holder.clone(),
                not_before: Some(sample.not_before),
                not_after: Some(sample.not_after),
                can_write: true,
                published: true,
                local_policy_current: true,
                tools_ready: true,
                worker_registered: true,
                worker_issue: String::new(),
            });
            state.snapshot = Some(Ok(Snapshot {
                cards_present: true,
                complete: true,
                certs: vec![sample],
            }));
            state.checked = Some(Utc::now());
        }
        state
    }

    pub(super) fn reset(&mut self) {
        self.work = None;
        self.generation += 1;
        self.binding = None;
        self.read_for = None;
        self.policy = None;
        self.loaded = None;
        self.policy_error.clear();
        self.clear_form();
    }
    fn clear_form(&mut self) {
        self.proposed = None;
        self.prompt = None;
        self.review = None;
        self.publication.clear();
        self.feedback.clear();
    }
    pub(super) fn saving(&self) -> bool {
        self.work == Some(Work::Apply)
    }
    pub(super) fn busy(&self) -> bool {
        self.work.is_some()
    }
    pub(super) fn published_repository(&self, coordinator: &str) -> Option<&str> {
        self.policy
            .as_ref()
            .filter(|p| p.coordinator == coordinator && p.published && self.policy_error.is_empty())
            .map(|p| p.certificate_repository.as_str())
    }
    pub(super) fn revision_changed(&mut self) {
        self.loaded = None;
        self.read_for = None;
        self.review = None;
        if !self.saving() {
            self.policy_error = "Checking the updated queue policy…".into();
        }
    }
    fn current_snapshot(&self) -> Option<&Result<Snapshot, String>> {
        self.snapshot.as_ref().filter(|_| {
            self.observed
                .is_none_or(|start| start.elapsed() < CARD_MAX_AGE)
        })
    }
    fn cards(&self) -> &[CardCert] {
        self.current_snapshot()
            .and_then(|s| s.as_ref().ok())
            .map_or(&[], |s| s.certs.as_slice())
    }
    fn card(&self, fingerprint: &str) -> Option<&CardCert> {
        self.cards()
            .iter()
            .find(|c| c.sha256.eq_ignore_ascii_case(fingerprint))
    }
    fn candidate_present(&self) -> bool {
        self.proposed
            .as_ref()
            .and_then(|c| self.card(&c.sha256).map(|found| (c, found)))
            .is_some_and(|(c, found)| {
                c.der_base64 == found.der_base64 && valid_now(found, Utc::now())
            })
    }
    fn publication(&self) -> &str {
        self.policy
            .as_ref()
            .filter(|p| !p.certificate_repository.is_empty())
            .map_or(self.publication.trim(), |p| {
                p.certificate_repository.as_str()
            })
    }
}

fn demo_cert() -> CardCert {
    CardCert {
        holder: "Northstar Labs".into(),
        sha256: "AB81CC7712CD548FA8B245901E19706A3C9292ADBC436E084B3D34106D2E716E".into(),
        not_before: Utc::now() - CalendarDuration::days(92),
        not_after: Utc::now() + CalendarDuration::days(273),
        der_base64: "demo".into(),
    }
}

fn valid_now(cert: &CardCert, now: DateTime<Utc>) -> bool {
    cert.not_before <= now && now < cert.not_after
}

fn signing(s: &Console) -> bool {
    matches!(
        s.active,
        Some((backend::Mode::Sign | backend::Mode::Setup, _))
    )
}
fn idle(s: &Console) -> bool {
    !s.onboarding.busy()
        && !s.projects.locked()
        && s.review.is_none()
        && s.batch.is_empty()
        && matches!(
            s.active,
            None | Some((backend::Mode::Status | backend::Mode::Queue, _))
        )
}
fn editable(s: &Console) -> bool {
    idle(s)
        && s.connected
        && s.compatibility_error.is_none()
        && s.certificate.work.is_none()
        && s.certificate.policy_error.is_empty()
        && s.certificate.policy.as_ref().is_some_and(|p| p.can_write)
}
fn can_review(s: &Console) -> bool {
    editable(s)
        && s.certificate.candidate_present()
        && onboarding::valid_repo(s.certificate.publication())
}

fn schedule(s: &mut Console, cx: &ComponentContext<Console>) {
    if !s.demo && s.certificate.timer.is_none() {
        s.certificate.timer = Some(cx.set_timeout(CARD_POLL, Msg::Certificate(Message::Tick)));
    }
}
fn request<T: DeserializeOwned>(input: Value) -> Result<T, String> {
    serde_json::from_str(&onboarding::run(input)?)
        .map_err(|_| "The certificate tool returned an unreadable response.".into())
}

fn apply_reviewed(input: Value, cert: &CardCert, queue: &str) -> Result<(Policy, String), String> {
    // The key or RDP session may have changed since the review opened.
    let started = Instant::now();
    let observation = card_probe::scan()?;
    if started.elapsed() >= CARD_MAX_AGE {
        return Err("The Windows reader took too long to confirm the certificate. Check the key and review again.".into());
    }
    if !observation.certs.iter().any(|found| {
        found.sha256 == cert.sha256
            && found.der_base64 == cert.der_base64
            && valid_now(found, Utc::now())
    }) {
        return Err("The reviewed certificate is no longer available on the key. Reconnect it and review the replacement again.".into());
    }
    let result: Applied = request(input)?;
    result.policy.check(queue)?;
    if !result
        .policy
        .certificate_sha256
        .eq_ignore_ascii_case(&cert.sha256)
        || !result.policy.published
    {
        return Err(
            "The publication has not been confirmed. Review the queue again to retry.".into(),
        );
    }
    Ok((result.policy, result.message))
}
fn load(s: &mut Console, cx: &ComponentContext<Console>, force: bool) {
    if s.demo
        || s.certificate.work.is_some()
        || signing(s)
        || (!force
            && s.certificate
                .loaded
                .is_some_and(|t| t.elapsed() < Duration::from_secs(60)))
    {
        return;
    }
    let Some(repo) = onboarding::configured_coordinator(&s.config.worker_checkout) else {
        if s.certificate.binding.is_some() {
            s.certificate.reset();
        }
        return;
    };
    let binding = Binding {
        repo,
        checkout: s.config.worker_checkout.clone(),
        worker: s.config.worker_name.clone(),
    };
    if s.certificate.binding.as_ref() != Some(&binding) {
        s.certificate.reset();
        s.certificate.binding = Some(binding.clone());
    }
    if s.certificate.read_for.is_some() {
        return;
    }
    s.certificate.generation += 1;
    let id = s.certificate.generation;
    s.certificate.read_for = Some(id);
    cx.spawn_background(move |_| {
        let result = request::<Policy>(binding.payload("certificate-status")).and_then(|p| {
            p.check(&binding.repo)?;
            Ok(p)
        });
        Msg::Certificate(Message::Loaded(id, result))
    });
}
fn scan(s: &mut Console, cx: &ComponentContext<Console>) {
    if s.demo {
        return;
    }
    // Keep ticking when a disconnected RDP provider blocks. Never spawn a second background poll.
    schedule(s, cx);
    if signing(s) || s.certificate.work == Some(Work::Apply) {
        s.certificate.snapshot = None;
        s.certificate.checked = None;
        return;
    }
    if !s.certificate.scanning {
        s.certificate.scanning = true;
        let started = Instant::now();
        cx.spawn_background(move |_| {
            Msg::Certificate(Message::Scanned(started, card_probe::scan()))
        });
    }
}

fn open_setup(s: &mut Console) {
    s.page = Page::Setup;
    s.onboarding.show_certificate();
}

pub(super) fn update(s: &mut Console, msg: Message, cx: &ComponentContext<Console>) {
    match msg {
        Message::Tick | Message::Check => {
            if matches!(msg, Message::Tick) {
                s.certificate.timer = None;
            }
            load(s, cx, matches!(msg, Message::Check));
            scan(s, cx);
        }
        Message::Scanned(started, result) => {
            s.certificate.scanning = false;
            if !signing(s) && !s.certificate.saving() {
                s.certificate.snapshot = Some(result);
                s.certificate.observed = Some(started);
                s.certificate.checked = Some(Utc::now());
            } else {
                s.certificate.snapshot = None;
                s.certificate.checked = None;
            }
        }
        Message::Loaded(id, result) => {
            if s.certificate.read_for != Some(id) {
                return;
            }
            s.certificate.read_for = None;
            s.certificate.loaded = Some(Instant::now());
            match result {
                Ok(p) => {
                    if s.certificate.policy.as_ref().is_some_and(|old| {
                        old.policy_sha != p.policy_sha
                            || old.certificate_repository != p.certificate_repository
                    }) {
                        s.certificate.review = None;
                        s.certificate.feedback="Queue policy changed. Review the current certificate before applying a change.".into();
                    }
                    s.certificate.policy = Some(p);
                    s.certificate.policy_error.clear();
                }
                Err(e) => {
                    s.certificate.policy_error = e;
                    s.certificate.review = None;
                }
            }
        }
        Message::Details if !s.onboarding.busy() && s.review.is_none() && !s.projects.locked() => {
            open_setup(s);
            load(s, cx, true);
        }
        Message::Ask(sha) if idle(s) && !s.certificate.busy() => {
            if s.certificate
                .policy
                .as_ref()
                .is_some_and(|p| !p.certificate_sha256.eq_ignore_ascii_case(&sha))
            {
                s.certificate.prompt = s.certificate.card(&sha).cloned();
            }
        }
        Message::Answer(accepted) => {
            if let Some(cert) = s.certificate.prompt.take()
                && accepted
                && editable(s)
                && s.certificate
                    .card(&cert.sha256)
                    .is_some_and(|c| c.der_base64 == cert.der_base64)
            {
                open_setup(s);
                s.certificate.clear_form();
                s.certificate.proposed = Some(cert);
                load(s, cx, true);
            }
        }
        Message::Select(sha) if editable(s) => {
            s.certificate.proposed = s.certificate.card(&sha).cloned();
            s.certificate.review = None;
            s.certificate.feedback.clear();
        }
        Message::Pick if editable(s) => {
            if s.demo {
                s.certificate.feedback =
                    "Choose the sample card certificate to try the demo.".into();
                return;
            }
            s.certificate.work = Some(Work::Pick);
            cx.spawn_background(|_| {
                let picked = onboarding::pick(onboarding::Field::Certificate).and_then(|path| {
                    path.map(|p| card_probe::read_public_file(Path::new(&p)))
                        .transpose()
                });
                Msg::Certificate(Message::Picked(picked))
            });
        }
        Message::Picked(result) if s.certificate.work == Some(Work::Pick) => {
            s.certificate.work = None;
            match result {
                Ok(Some(cert)) => {
                    s.certificate.review = None;
                    s.certificate.proposed = Some(cert);
                    s.certificate.feedback.clear();
                }
                Ok(None) => {}
                Err(e) => s.certificate.feedback = e,
            }
            s.schedule(cx);
        }
        Message::Publication(repo) if s.certificate.work.is_none() => {
            if s.certificate.publication != repo {
                s.certificate.publication = repo;
                s.certificate.review = None;
            }
        }
        Message::Review | Message::Apply => {
            if !can_review(s) {
                return;
            }
            let Some(binding) = s.certificate.binding.clone() else {
                return;
            };
            let Some(cert) = s.certificate.proposed.clone() else {
                return;
            };
            let change = matches!(msg, Message::Apply);
            if change && s.certificate.scanning {
                return;
            }
            let mut args = binding.payload(if change {
                "replace-certificate"
            } else {
                "review-certificate"
            });
            args["derBase64"] = cert.der_base64.clone().into();
            args["sha256"] = cert.sha256.clone().into();
            args["certificateRepository"] = s.certificate.publication().into();
            if change {
                let Some(review) = s.certificate.review.as_ref() else {
                    return;
                };
                if !review.can_apply
                    || (!review.active_runs.is_empty() && !review.publishing_only)
                    || !review.policy.can_write
                    || s.certificate
                        .policy
                        .as_ref()
                        .is_none_or(|p| p.policy_sha != review.policy.policy_sha)
                {
                    return;
                }
                args["policySha"] = review.policy.policy_sha.clone().into();
                args["projectsSha"] = review.projects_sha.clone().into();
                args["publicationSha"] = review.publication_sha.clone().into();
                args["coordinatorHead"] = review.coordinator_head.clone().into();
            }
            let demo = s.demo;
            let demo_policy = s.certificate.policy.clone();
            s.certificate.work = Some(if change { Work::Apply } else { Work::Review });
            s.certificate.feedback.clear();
            s.certificate.review = None;
            // Discard a status lookup started before this review or mutation.
            s.certificate.read_for = None;
            cx.spawn_background(move |_| {
                if change {
                    let result = if demo {
                        Ok((
                            demo_policy.expect("connected demo queue"),
                            "Demo certificate review completed.".into(),
                        ))
                    } else {
                        apply_reviewed(args, &cert, &binding.repo)
                    };
                    Msg::Certificate(Message::Applied(result))
                } else {
                    let result = if demo {
                        Ok(Review {
                            policy: demo_policy.expect("connected demo queue"),
                            coordinator_head: "a".repeat(40),
                            projects_sha: "b".repeat(40),
                            publication_sha: "c".repeat(40),
                            active_runs: Vec::new(),
                            can_apply: true,
                            publishing_only: false,
                            message: "No active releases in this example.".into(),
                        })
                    } else {
                        request::<Review>(args).and_then(|review| {
                            review.check(&binding.repo)?;
                            Ok(review)
                        })
                    };
                    Msg::Certificate(Message::Reviewed(result.map(Box::new)))
                }
            });
        }
        Message::Reviewed(result) if s.certificate.work == Some(Work::Review) => {
            s.certificate.work = None;
            match result {
                Ok(review) => {
                    s.certificate.policy = Some(review.policy.clone());
                    s.certificate.review = Some(*review);
                }
                Err(e) => s.certificate.feedback = e,
            }
            s.schedule(cx);
        }
        Message::Applied(result) if s.certificate.saving() => {
            s.certificate.work = None;
            match result {
                Ok((policy, message)) => {
                    s.certificate.clear_form();
                    s.certificate.policy = Some(policy);
                    s.trace(Utc::now(), &message);
                    s.certificate.feedback = message;
                }
                Err(e) => {
                    s.trace(Utc::now(), &e);
                    s.certificate.feedback = e;
                }
            }
            load(s, cx, true);
            scan(s, cx);
            s.schedule(cx);
        }
        Message::Cancel if s.certificate.work.is_none() => s.certificate.clear_form(),
        Message::Link(url) => {
            if s.certificate
                .review
                .as_ref()
                .is_some_and(|r| r.active_runs.iter().any(|run| run.url == url))
                && !s.demo
                && let Err(e) = backend::open_url(&url)
            {
                s.certificate.feedback = e;
            }
        }
        _ => {}
    }
}

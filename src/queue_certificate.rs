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
#[path = "certificate_renewal.rs"]
mod renewal;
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
    fn from_profile(p: &crate::queues::Profile) -> Self {
        Self {
            repo: p.coordinator.clone(),
            checkout: p.config.worker_checkout.clone(),
            worker: p.config.worker_name.clone(),
        }
    }
    fn verify(&self) -> Result<(), String> {
        if !onboarding::valid_repo(&self.repo)
            || self.checkout.is_empty()
            || self.worker.trim().is_empty()
            || onboarding::configured_coordinator(&self.checkout).as_deref() != Some(&self.repo)
        {
            return Err(
                "The saved queue and checkout no longer match. Check the profile in Queues.".into(),
            );
        }
        Ok(())
    }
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
    ReadFile(String),
    Picked(Result<Option<CardCert>, String>),
    Renewal(renewal::Message),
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
    last_reader_issue: Option<String>,
    binding: Option<Binding>,
    read_for: Option<u64>,
    generation: u64,
    policy: Option<Policy>,
    policy_error: String,
    loaded: Option<Instant>,
    prompt: Option<CardCert>,
    proposed: Option<CardCert>,
    renewal: renewal::Batch,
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
            last_reader_issue: None,
            binding: None,
            read_for: None,
            generation: 0,
            policy: None,
            policy_error: String::new(),
            loaded: None,
            prompt: None,
            proposed: None,
            renewal: renewal::Batch::default(),
            feedback: String::new(),
            work: None,
        };
        if demo {
            let sample = demo_cert();
            if let Some(profile) = crate::queues::State::demo().active() {
                let binding = Binding::from_profile(profile);
                state.policy = Some(renewal::demo_policy(&binding));
                state.binding = Some(binding);
            }
            state.snapshot = Some(Ok(Snapshot {
                cards_present: true,
                issue: None,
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
        self.renewal = renewal::Batch::default();
        self.feedback.clear();
    }
    pub(super) fn saving(&self) -> bool {
        self.work == Some(Work::Apply)
    }
    pub(super) fn busy(&self) -> bool {
        self.work.is_some()
    }
    pub(super) fn reviewing(&self) -> bool {
        self.prompt.is_some() || self.proposed.is_some()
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
        self.renewal.invalidate();
        if !self.saving() {
            self.policy_error = "Checking the updated queue policy…".into();
        }
    }
    fn current_snapshot(&self) -> Option<&Result<Snapshot, String>> {
        self.snapshot.as_ref().filter(|s| {
            s.is_err()
                || self
                    .observed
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
/// Signing needs a recent reader observation. Other queue actions remain available while the reader is unavailable.
pub(super) fn approval_issue(s: &Console) -> Option<&'static str> {
    if s.certificate.scanning {
        return Some("Checking the signing key. Wait for the current reader check to finish.");
    }
    controls::approval_issue(s)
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
        && s.certificate.work.is_none()
        && s.queues
            .profiles()
            .iter()
            .any(|p| !p.coordinator.is_empty())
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

fn confirm_card(cert: &CardCert) -> Result<(), String> {
    // The key or RDP session may have changed since the review opened.
    let started = Instant::now();
    let observation = card_probe::bounded_scan()?;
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
    Ok(())
}

fn apply_reviewed(input: Value, cert: &CardCert, queue: &str) -> Result<(Policy, String), String> {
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
    if s.certificate.work.is_some() || signing(s) {
        return;
    }
    let Some(profile) = s.queues.active() else {
        if s.certificate.binding.is_some() {
            s.certificate.reset();
        }
        return;
    };
    let binding = Binding::from_profile(profile);
    if !onboarding::valid_repo(&binding.repo) {
        if s.certificate.binding.is_some() {
            s.certificate.reset();
        }
        return;
    }
    if s.certificate.binding.as_ref() != Some(&binding) {
        s.certificate.reset();
        s.certificate.binding = Some(binding.clone());
    }
    if s.demo {
        if s.certificate.policy.is_none() {
            s.certificate.policy = Some(renewal::demo_policy(&binding));
        }
        return;
    }
    if !force
        && s.certificate
            .loaded
            .is_some_and(|t| t.elapsed() < Duration::from_secs(60))
    {
        return;
    }
    if s.certificate.read_for.is_some() {
        return;
    }
    s.certificate.generation += 1;
    let id = s.certificate.generation;
    s.certificate.read_for = Some(id);
    let verified = s.queues.verified(profile, false);
    cx.spawn_background(move |_| {
        let result = verified.and_then(|_| renewal::status(&binding, false));
        Msg::Certificate(Message::Loaded(id, result))
    });
}
fn scan(s: &mut Console, cx: &ComponentContext<Console>) {
    if s.demo {
        return;
    }
    // Only one bounded reader helper may run at a time.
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
            Msg::Certificate(Message::Scanned(started, card_probe::bounded_scan()))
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
                let issue = match &result {
                    Err(error) => Some(error.as_str()),
                    Ok(snapshot) => snapshot.issue.as_deref(),
                };
                if issue != s.certificate.last_reader_issue.as_deref() {
                    let message = issue.map_or_else(
                        || "The Windows smart-card reader check completed again.".to_owned(),
                        |error| format!("Signing key check in this Windows session: {error}"),
                    );
                    s.certificate.last_reader_issue = issue.map(str::to_owned);
                    s.trace(Utc::now(), message);
                }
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
                        s.certificate.renewal.invalidate_queue(&p.coordinator);
                    }
                    s.certificate.policy = Some(p);
                    s.certificate.policy_error.clear();
                }
                Err(e) => {
                    s.certificate.policy_error = e;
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
                renewal::select(s, cert);
                load(s, cx, true);
            }
        }
        Message::Select(sha) if editable(s) => {
            if let Some(cert) = s.certificate.card(&sha).cloned() {
                renewal::select(s, cert);
            }
        }
        Message::Pick if editable(s) => {
            if s.demo {
                s.certificate.feedback =
                    "Choose the sample card certificate to try the demo.".into();
                return;
            }
            s.certificate.work = Some(Work::Pick);
            onboarding::pick(onboarding::Field::Certificate, cx, |result| {
                Msg::Certificate(match result {
                    Ok(Some(path)) => Message::ReadFile(path),
                    Ok(None) => Message::Picked(Ok(None)),
                    Err(error) => Message::Picked(Err(error)),
                })
            });
        }
        Message::ReadFile(path) if s.certificate.work == Some(Work::Pick) => {
            cx.spawn_background(move |_| {
                Msg::Certificate(Message::Picked(
                    card_probe::read_public_file(Path::new(&path)).map(Some),
                ))
            });
        }
        Message::Picked(result) if s.certificate.work == Some(Work::Pick) => {
            s.certificate.work = None;
            match result {
                Ok(Some(cert)) => {
                    renewal::select(s, cert);
                }
                Ok(None) => {}
                Err(e) => s.certificate.feedback = e,
            }
            s.schedule(cx);
        }
        Message::Renewal(msg) => renewal::update(s, msg, cx),
        Message::Cancel if s.certificate.work.is_none() => s.certificate.clear_form(),
        Message::Link(url) => {
            if s.certificate.renewal.allows_link(&url)
                && !s.demo
                && let Err(e) = backend::open_url(&url)
            {
                s.certificate.feedback = e;
            }
        }
        _ => {}
    }
}

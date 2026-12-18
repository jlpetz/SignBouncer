use crate::{Console, Msg, backend, backend::Mode, onboarding, progress::Batches};
use chrono::Utc;
use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::HashSet;
use windows_reactor::ComponentContext;

#[path = "projects_view.rs"]
mod controls;
pub(super) use controls::view;

#[derive(Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Project {
    repository: String,
    display_name: String,
    workflow: String,
    environment: String,
    batches: Batches,
}

#[derive(Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Policy {
    coordinator: String,
    policy_sha: String,
    can_revoke: bool,
    projects: Vec<Project>,
    revoked: Option<String>,
    commit_sha: Option<String>,
    local_synced: Option<bool>,
    message: Option<String>,
}

fn valid_sha(s: &str) -> bool {
    s.len() == 40
        && s.bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}

impl Policy {
    fn project(&self, repo: &str) -> Option<&Project> {
        self.projects.iter().find(|p| p.repository == repo)
    }

    fn parse(output: &str, coordinator: &str, removed: Option<&str>) -> Result<Self, String> {
        let policy: Self = serde_json::from_str(output)
            .map_err(|_| "The project tool returned an unreadable policy.")?;
        let mut repositories = HashSet::new();
        if policy.coordinator != coordinator
            || !valid_sha(&policy.policy_sha)
            || !policy.projects.iter().all(|p| {
                onboarding::valid_repo(&p.repository)
                    && repositories.insert(p.repository.to_ascii_lowercase())
                    && (p.workflow.ends_with(".yml") || p.workflow.ends_with(".yaml"))
                    && p.workflow
                        .as_bytes()
                        .first()
                        .is_some_and(u8::is_ascii_alphanumeric)
                    && p.workflow
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b"_-.".contains(&b))
                    && p.batches.rounds().next().is_some()
            })
            || policy.revoked.as_deref() != removed
            || removed.is_some_and(|repo| {
                policy.project(repo).is_some()
                    || policy.local_synced.is_none()
                    || !policy.commit_sha.as_deref().is_some_and(valid_sha)
            })
        {
            return Err("Could not verify the policy response for the reviewed coordinator and project. Refresh Projects.".into());
        }
        Ok(policy)
    }

    fn demo() -> Self {
        Self::parse(&json!({
            "coordinator":"northstar-labs/signing", "policySha":"a".repeat(40), "canRevoke":true,
            "projects":[
                {"repository":"northstar-labs/orbit","displayName":"Orbit Desktop","environment":"signing","workflow":"release.yml",
                 "batches":{"app":["orbit.exe","orbit-cli.exe"],"setup":["orbit-setup.exe"]}},
                {"repository":"northstar-labs/relay","displayName":"Relay Agent","environment":"signing","workflow":"release.yml",
                 "batches":{"app":["relay-agent.exe","relay-cli.exe"]}}
            ]
        }).to_string(),"northstar-labs/signing",None).expect("valid demo policy")
    }
}

#[derive(Clone, Deserialize)]
struct Run {
    id: u64,
    number: u64,
    status: String,
}

#[derive(Clone, Copy, Deserialize)]
#[serde(rename_all = "lowercase")]
enum Coverage {
    Complete,
    Recent,
    Unavailable,
}

#[derive(Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Review {
    coordinator: String,
    project: String,
    policy_sha: String,
    source_check: Coverage,
    source_runs: Vec<Run>,
    coordinator_check: Coverage,
    coordinator_runs: Vec<Run>,
    unidentified_coordinator_runs: u64,
}

impl Review {
    fn parse(output: &str, coordinator: &str, project: &str, sha: &str) -> Result<Self, String> {
        let report: Self = serde_json::from_str(output)
            .map_err(|_| "Could not read the review of outstanding workflow runs.")?;
        if report.coordinator != coordinator
            || report.project != project
            || report.policy_sha != sha
        {
            return Err(
                "The review no longer matches the selected project and policy. Refresh Projects."
                    .into(),
            );
        }
        Ok(report)
    }
}

#[derive(Clone)]
pub(super) enum Message {
    Refresh,
    Loaded(u64, Result<Policy, String>),
    Review(String, String),
    Reviewed(u64, Result<Review, String>),
    Cancel,
    Confirm(u64),
    Revoked(u64, Result<Policy, String>),
    Link(String),
}

enum Stage {
    Idle,
    Loading,
    Checking(String),
    Confirming(Review),
    Saving(String),
}

pub(super) struct State {
    generation: u64,
    policy: Option<Policy>,
    // Set only if a read of private main completes during a queue poll that started earlier.
    queue_policy: Option<HashSet<String>>,
    stage: Stage,
    feedback: String,
    pub(super) needs_worker_update: bool,
}

impl State {
    pub(super) fn new(demo: bool) -> Self {
        Self {
            generation: 0,
            policy: demo.then(Policy::demo),
            queue_policy: None,
            stage: Stage::Idle,
            feedback: String::new(),
            needs_worker_update: false,
        }
    }
    pub(super) fn locked(&self) -> bool {
        matches!(
            self.stage,
            Stage::Checking(_) | Stage::Confirming(_) | Stage::Saving(_)
        )
    }
    pub(super) fn switch(&mut self, demo: bool, coordinator: &str) {
        let generation = self.generation + 1;
        *self = Self::new(false);
        self.generation = generation;
        if demo && !coordinator.is_empty() {
            let mut policy = Policy::demo();
            if coordinator != policy.coordinator {
                policy.coordinator = coordinator.to_owned();
                policy.projects = crate::waiting_queues::demo_releases(coordinator, Utc::now())
                    .into_iter()
                    .map(|r| Project {
                        repository: r.repository,
                        display_name: r.title,
                        workflow: "release.yml".into(),
                        environment: "signing".into(),
                        batches: r.batches,
                    })
                    .collect();
            }
            self.policy = Some(policy);
        }
    }
    pub(super) fn begin_queue(&mut self) {
        self.queue_policy = None;
    }
    pub(super) fn queue_allows(&self, repo: &str) -> bool {
        self.queue_policy
            .as_ref()
            .is_none_or(|projects| projects.contains(repo))
    }
}

fn coordinator(s: &Console) -> Option<String> {
    s.queues
        .active()
        .filter(|p| !p.coordinator.is_empty())
        .map(|p| p.coordinator.clone())
}

fn changes_allowed(s: &Console) -> bool {
    s.review.is_none()
        && !s.certificate.busy()
        && s.batch.is_empty()
        && !s.onboarding.busy()
        && matches!(s.active, None | Some((Mode::Status | Mode::Queue, _)))
}

fn retain_authorized(s: &mut Console, policy: &Policy) {
    if matches!(s.active, Some((Mode::Queue, _))) {
        s.projects.queue_policy = Some(
            policy
                .projects
                .iter()
                .map(|p| p.repository.clone())
                .collect(),
        );
    }
    s.releases
        .retain(|r| policy.project(&r.repository).is_some());
    s.selected.retain(|id| policy.project(&id.0).is_some());
    s.incoming
        .retain(|r| policy.project(&r.repository).is_some());
    s.batch.retain(|r| policy.project(&r.repository).is_some());
    // A changed batch needs a fresh confirmation with the actual releases displayed.
    if s.review.as_ref().is_some_and(|(_, batch)| {
        batch
            .iter()
            .any(|r| policy.project(&r.repository).is_none())
    }) {
        s.review = None;
    }
}

fn parse_result<T>(
    input: Value,
    parse: impl FnOnce(&str) -> Result<T, String>,
) -> Result<T, String> {
    parse(&onboarding::run(input)?)
}

pub(super) fn leave(s: &mut Console, cx: &ComponentContext<Console>) {
    if matches!(s.projects.stage, Stage::Checking(_) | Stage::Confirming(_)) {
        s.projects.generation += 1;
        s.projects.stage = Stage::Idle;
        s.schedule(cx);
    }
}

pub(super) fn update(s: &mut Console, msg: Message, cx: &ComponentContext<Console>) {
    match msg {
        Message::Refresh => {
            if s.projects.locked() || matches!(s.projects.stage, Stage::Loading) {
                return;
            }
            let Some(repo) = coordinator(s) else {
                s.projects.policy = None;
                s.projects.feedback =
                    "Connect a private coordinator in Setup to view its projects.".into();
                return;
            };
            if s.demo {
                return;
            }
            s.projects.generation += 1;
            let id = s.projects.generation;
            s.projects.stage = Stage::Loading;
            s.projects.feedback.clear();
            cx.spawn_background(move |_| {
                Msg::Projects(Message::Loaded(
                    id,
                    parse_result(json!({"action":"list-projects","coordinator":repo}), |s| {
                        Policy::parse(s, &repo, None)
                    }),
                ))
            });
        }
        Message::Loaded(id, result)
            if id == s.projects.generation && matches!(s.projects.stage, Stage::Loading) =>
        {
            s.projects.stage = Stage::Idle;
            match result {
                Ok(policy) => {
                    retain_authorized(s, &policy);
                    s.projects.policy = Some(policy);
                }
                Err(e) => {
                    s.projects.policy = None;
                    s.projects.feedback = e;
                }
            }
        }
        Message::Review(queue, project)
            if s.queues.active_for(&queue).is_some()
                && changes_allowed(s)
                && matches!(s.projects.stage, Stage::Idle) =>
        {
            let Some(policy) = &s.projects.policy else {
                return;
            };
            if !policy.can_revoke || policy.project(&project).is_none() {
                return;
            }
            let repo = policy.coordinator.clone();
            let sha = policy.policy_sha.clone();
            s.projects.generation += 1;
            let id = s.projects.generation;
            s.projects.stage = Stage::Checking(project.clone());
            s.projects.feedback.clear();
            s.timer = None;
            let demo = s.demo;
            cx.spawn_background(move |_| {
                let result = if demo {
                    Ok(Review {
                        coordinator: repo, project, policy_sha: sha,
                        source_check: Coverage::Complete, source_runs: Vec::new(),
                        coordinator_check: Coverage::Complete, coordinator_runs: Vec::new(),
                        unidentified_coordinator_runs: 0,
                    })
                } else {
                    let input = json!({"action":"review-revocation","coordinator":repo,"project":project,"policySha":sha});
                    parse_result(input, |output| Review::parse(output,&repo,&project,&sha))
                };
                Msg::Projects(Message::Reviewed(id, result))
            });
        }
        Message::Reviewed(id, result)
            if id == s.projects.generation && matches!(s.projects.stage, Stage::Checking(_)) =>
        {
            match result {
                Ok(review) => s.projects.stage = Stage::Confirming(review),
                Err(e) => {
                    s.projects.stage = Stage::Idle;
                    s.projects.policy = None;
                    s.projects.feedback = e;
                    s.schedule(cx);
                }
            }
        }
        Message::Cancel => leave(s, cx),
        Message::Confirm(generation)
            if generation == s.projects.generation && s.active.is_none() && changes_allowed(s) =>
        {
            let Stage::Confirming(review) = &s.projects.stage else {
                return;
            };
            let Some(policy) = &s.projects.policy else {
                return;
            };
            let project = review.project.clone();
            let repo = policy.coordinator.clone();
            let sha = policy.policy_sha.clone();
            if !policy.can_revoke
                || review.coordinator != repo
                || review.policy_sha != sha
                || policy.project(&project).is_none()
            {
                return;
            }
            let id = s.projects.generation;
            let checkout = s.config.worker_checkout.clone();
            let sample = s.demo.then(|| policy.clone());
            s.projects.stage = Stage::Saving(project.clone());
            cx.spawn_background(move |_| {
                let result = if let Some(mut sample) = sample {
                    sample.projects.retain(|p| p.repository != project);
                    sample.message = Some(format!("Demo revoked signing for {project}."));
                    sample.revoked = Some(project);
                    sample.local_synced = Some(true);
                    Ok(sample)
                } else {
                    let input = json!({
                        "action":"revoke-project","coordinator":repo,"project":project,"policySha":sha,
                        "checkout":checkout,"appVersion":env!("CARGO_PKG_VERSION")
                    });
                    parse_result(input, |output| Policy::parse(output,&repo,Some(&project)))
                };
                Msg::Projects(Message::Revoked(id, result))
            });
        }
        Message::Revoked(id, result)
            if id == s.projects.generation && matches!(s.projects.stage, Stage::Saving(_)) =>
        {
            s.projects.stage = Stage::Idle;
            match result {
                Ok(policy) => {
                    retain_authorized(s, &policy);
                    s.projects.needs_worker_update = policy.local_synced == Some(false);
                    let summary = policy.message.clone().unwrap_or_else(|| {
                        format!(
                            "Revoked signing for {}.",
                            policy.revoked.as_deref().unwrap_or("the project")
                        )
                    });
                    s.trace(Utc::now(), &summary);
                    s.projects.feedback = summary;
                    s.projects.policy = Some(policy);
                    s.history.invalidate();
                    if !s.demo {
                        s.refresh(cx);
                    }
                }
                Err(e) => {
                    s.projects.policy = None;
                    s.projects.feedback =
                        format!("{e} Refresh Projects to check the current policy.");
                    if !s.demo {
                        s.refresh(cx);
                    }
                }
            }
            s.schedule(cx);
        }
        Message::Link(url) => {
            // This message is constructed only from validated repository names, workflow filenames,
            // and numeric GitHub run IDs. Demo links never launch an external browser.
            if s.demo {
                s.projects.feedback = format!("Demo link · {url}");
            } else if let Err(e) = backend::open_url(&url) {
                s.projects.feedback = e;
            }
        }
        _ => {}
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn list() -> Value {
        json!({
            "coordinator":"team/signer","policySha":"a".repeat(40),"canRevoke":true,
            "projects":[{"repository":"org/app","displayName":"Application","workflow":"release.yml",
                "environment":"signing","batches":{"app":["Product.EXE"],"setup":["setup.exe"]}}]
        })
    }

    #[test]
    fn policy_snapshot_and_revoke_receipt_bind_the_coordinator_project_and_paths() {
        let mut data = list();
        let policy = Policy::parse(&data.to_string(), "team/signer", None).unwrap();
        assert_eq!(policy.projects[0].batches.app, ["Product.EXE"]);
        assert!(Policy::parse(&data.to_string(), "other/signer", None).is_err());
        data["projects"][0]["workflow"] = "../settings/foo.yml".into();
        assert!(Policy::parse(&data.to_string(), "team/signer", None).is_err());
        data = list();
        data["revoked"] = "org/app".into();
        data["localSynced"] = false.into();
        data["commitSha"] = "b".repeat(40).into();
        assert!(Policy::parse(&data.to_string(), "team/signer", Some("org/app")).is_err());
        data["projects"] = json!([]);
        assert!(Policy::parse(&data.to_string(), "team/signer", Some("org/app")).is_ok());
        assert!(Policy::parse(&data.to_string(), "team/signer", Some("org/other")).is_err());
    }

    #[test]
    fn confirmation_accepts_only_the_requested_repo_and_policy_revision() {
        let revision = "c".repeat(40);
        let report = json!({
            "coordinator":"team/signer","project":"org/app","policySha":revision,
            "sourceCheck":"unavailable","sourceRuns":[],"coordinatorCheck":"recent",
            "coordinatorRuns":[{"id":27,"number":19,"status":"waiting"}],"unidentifiedCoordinatorRuns":1
        }).to_string();
        let review = Review::parse(&report, "team/signer", "org/app", &revision).unwrap();
        assert!(matches!(review.source_check, Coverage::Unavailable));
        assert_eq!(review.coordinator_runs[0].id, 27);
        assert!(Review::parse(&report, "team/signer", "org/other", &revision).is_err());
        assert!(Review::parse(&report, "team/signer", "org/app", &"d".repeat(40)).is_err());
    }
}

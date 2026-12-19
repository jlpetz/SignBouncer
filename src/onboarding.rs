use super::{Console, Msg, Page, backend, setup_bundle};
use serde_json::{Value, json};
use std::io::Write;
use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use windows_reactor::*;
use windows_sys::Win32::System::Threading::CREATE_NO_WINDOW;

#[path = "onboarding_view.rs"]
mod controls;
pub(super) use controls::view;
#[path = "onboarding_updates.rs"]
pub(super) mod updates;

#[derive(Clone, Copy, PartialEq)]
enum Task {
    QueueCertificate,
    Worker,
    Updates,
    Project,
    Coordinator,
    Policy,
    Reader,
    Source,
    Workflow,
    Archive,
}

const TASKS: [(Task, &str); 10] = [
    (Task::Worker, "Register this worker"),
    (Task::QueueCertificate, "Queue certificate"),
    (Task::Project, "Check a project or set its App key"),
    (Task::Coordinator, "Create or reuse a private coordinator"),
    (Task::Policy, "Allow a release project"),
    (Task::Reader, "Set the artifact reader"),
    (Task::Source, "Configure the source environment"),
    (Task::Workflow, "Connect a release workflow and rehearse"),
    (Task::Archive, "Archive retention"),
    (Task::Updates, "Worker script updates"),
];

#[derive(Clone, Copy, PartialEq)]
pub(super) enum Field {
    Project,
    Coordinator,
    Certificate,
    CertificateRepository,
    KeyPath,
    Checkout,
    AppFiles,
    Installer,
    ClientId,
    Reviewer,
    ReaderName,
    ReaderToken,
}

#[derive(Clone, Copy, PartialEq)]
pub(super) enum Action {
    Check,
    Key,
    Coordinator,
    Allowlist,
    Reader,
    Source,
    Rehearse,
}

impl Action {
    fn code(self) -> &'static str {
        match self {
            Self::Check => "check",
            Self::Key => "key",
            Self::Coordinator => "coordinator",
            Self::Allowlist => "allowlist",
            Self::Reader => "reader",
            Self::Source => "source",
            Self::Rehearse => "rehearse",
        }
    }
    fn label(self) -> &'static str {
        match self {
            Self::Check => "Check project",
            Self::Key => "Save verified App key",
            Self::Coordinator => "Create or connect coordinator",
            Self::Allowlist => "Add project to policy",
            Self::Reader => "Save artifact reader",
            Self::Source => "Configure signing environment",
            Self::Rehearse => "Start rehearsal on main",
        }
    }
}

pub(super) struct State {
    pub(super) updates: updates::State,
    task: Task,
    project: String,
    coordinator: String,
    checkout: String,
    certificate: String,
    certificate_repository: String,
    key_path: String,
    app_files: String,
    installer: String,
    client_id: String,
    reviewer: String,
    reader_name: String,
    reader_token: String,
    pending: Option<Action>,
    busy: bool,
    outcome: String,
}

impl State {
    pub(super) fn show_certificate(&mut self) {
        self.task = Task::QueueCertificate;
        self.pending = None;
        self.outcome.clear();
        self.reader_token.clear();
    }
    pub(super) fn switch_queue(&mut self, checkout: &str, coordinator: &str) {
        let mut updates = std::mem::take(&mut self.updates);
        updates.replace_revisions(None);
        *self = Self::from_checkout(checkout);
        self.coordinator = coordinator.into();
        self.updates = updates;
    }

    pub(super) fn from_checkout(checkout: &str) -> Self {
        Self {
            updates: updates::State::default(),
            task: Task::Worker,
            project: String::new(),
            coordinator: configured_coordinator(checkout).unwrap_or_default(),
            checkout: checkout.to_owned(),
            certificate: String::new(),
            certificate_repository: String::new(),
            key_path: String::new(),
            app_files: String::new(),
            installer: String::new(),
            client_id: String::new(),
            reviewer: String::new(),
            reader_name: "SIGNING_SOURCE_READ_TOKEN".into(),
            reader_token: String::new(),
            pending: None,
            busy: false,
            outcome: String::new(),
        }
    }

    pub(super) fn busy(&self) -> bool {
        self.busy || self.updates.mutating()
    }

    fn value(&mut self, field: Field) -> &mut String {
        match field {
            Field::Project => &mut self.project,
            Field::Coordinator => &mut self.coordinator,
            Field::Checkout => &mut self.checkout,
            Field::Certificate => &mut self.certificate,
            Field::CertificateRepository => &mut self.certificate_repository,
            Field::KeyPath => &mut self.key_path,
            Field::AppFiles => &mut self.app_files,
            Field::Installer => &mut self.installer,
            Field::ClientId => &mut self.client_id,
            Field::Reviewer => &mut self.reviewer,
            Field::ReaderName => &mut self.reader_name,
            Field::ReaderToken => &mut self.reader_token,
        }
    }

    fn validate(&self, op: Action) -> Result<(), &'static str> {
        let source_optional = op == Action::Coordinator && self.project.trim().is_empty();
        if op != Action::Reader && !source_optional && !valid_repo(self.project.trim()) {
            return Err("Enter the public source as owner/repository.");
        }
        let coordinator_optional =
            op == Action::Rehearse || (op == Action::Check && self.key_path.trim().is_empty());
        if (!coordinator_optional || !self.coordinator.trim().is_empty())
            && !valid_repo(self.coordinator.trim())
        {
            return Err("Enter the private coordinator as owner/repository.");
        }
        if matches!(op, Action::Coordinator | Action::Allowlist)
            && !Path::new(self.checkout.trim()).is_absolute()
        {
            return Err("Choose an absolute path for the private checkout.");
        }
        if op == Action::Source {
            let published = self.certificate_repository.trim();
            if !published.is_empty() && !valid_repo(published) {
                return Err("Enter the public certificate repository as owner/repository.");
            }
            if self.client_id.trim().is_empty()
                || (published.is_empty() && self.certificate.trim().is_empty())
            {
                return Err(
                    "Enter the GitHub App client ID and choose the queue’s public certificate repository or a certificate file.",
                );
            }
        }
        if op == Action::Key && self.key_path.trim().is_empty() {
            return Err("Choose the GitHub App PEM on this computer.");
        }
        if op == Action::Allowlist && self.files().is_empty() {
            return Err("Enter the executable names built by this project.");
        }
        if op == Action::Reader && self.reader_token.trim().is_empty() {
            return Err("Enter the fine-grained Actions reader token.");
        }
        Ok(())
    }

    fn files(&self) -> Vec<&str> {
        self.app_files
            .split(',')
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .collect()
    }

    fn request(&mut self, op: Action) -> Value {
        let mut p = json!({
              "action":op.code(), "appVersion":env!("CARGO_PKG_VERSION"), "coordinator":self.coordinator.trim(), "project":self.project.trim(),
            "checkout":self.checkout.trim(), "certificatePath":self.certificate.trim(),
            "appFiles":self.files(), "installerFile":self.installer.trim(), "sourceTokenSecret":self.reader_name.trim()
        });
        if op == Action::Source {
            if !self.certificate_repository.trim().is_empty() {
                p["certificateRepository"] = self.certificate_repository.trim().into();
                p["certificatePath"] = Value::Null;
            }
            p["clientId"] = self.client_id.trim().into();
            p["reviewer"] = self.reviewer.trim().into();
        }
        if matches!(op, Action::Key | Action::Source | Action::Check)
            && !self.key_path.trim().is_empty()
        {
            p["appKeyPath"] = self.key_path.trim().into();
            if op == Action::Check && self.task == Task::Source {
                p["clientId"] = self.client_id.trim().into();
            }
        }
        if op == Action::Reader {
            p["readerToken"] = std::mem::take(&mut self.reader_token).into();
        }
        p
    }

    fn proposal(&self, op: Action) -> String {
        let source = self.project.trim();
        let coordinator = self.coordinator.trim();
        match op {
            Action::Key => format!(
                "Verify the selected PEM against {coordinator} and save it in the signing environment for {source}."
            ),
            Action::Source if !self.certificate_repository.trim().is_empty() => format!(
                "Use {} as the certificate repository for {source} and configure its reviewer and dispatch settings.",
                self.certificate_repository.trim()
            ),
            Action::Source => format!(
                "Set the public certificate, reviewer, permitted release refs and dispatch settings for {source}."
            ),
            Action::Coordinator if source.is_empty() => format!(
                "Connect the local checkout to the existing {coordinator} private coordinator."
            ),
            Action::Coordinator => format!(
                "Connect the checkout to {coordinator}. A new coordinator will be private and its first policy will allow {source}."
            ),
            Action::Allowlist => {
                let mut files = self.files();
                let installer = self.installer.trim();
                if !installer.is_empty() {
                    files.push(installer);
                }
                format!(
                    "Allow {} for {source} using {}. Commit this policy to main in {coordinator}.",
                    files.join(", "),
                    self.reader_name.trim()
                )
            }
            Action::Reader => format!(
                "Save or replace {} in {coordinator}. All projects assigned to this secret will use the supplied token.",
                self.reader_name.trim()
            ),
            Action::Rehearse => format!(
                "Start the release workflow on main in {source}. It will wait for signing approval."
            ),
            Action::Check => String::new(),
        }
    }
}

pub(super) fn valid_repo(input: &str) -> bool {
    input.split_once('/').is_some_and(|(owner, name)| {
        owner
            .as_bytes()
            .first()
            .is_some_and(u8::is_ascii_alphanumeric)
            && owner
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'-')
            && name
                .as_bytes()
                .first()
                .is_some_and(u8::is_ascii_alphanumeric)
            && name
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
    })
}

pub(super) fn configured_coordinator(checkout: &str) -> Option<String> {
    if checkout.is_empty() {
        return None;
    }
    let bytes = std::fs::read(Path::new(checkout).join("signing-host.json")).ok()?;
    let host: Value = serde_json::from_slice(&bytes).ok()?;
    host["coordinator"]
        .as_str()
        .filter(|s| valid_repo(s))
        .map(str::to_owned)
}

#[derive(Clone)]
pub(super) enum ProjectTask {
    Add,
    Check,
    Environment,
    Rehearse,
}

#[derive(Clone)]
pub(super) enum Message {
    Updates(updates::Message),
    ProjectTask(ProjectTask, String, String),
    CoordinatorSetup,
    Task(usize),
    Edit(Field, String),
    Pick(Field),
    Picked(Field, Result<Option<String>, String>),
    Run(Action),
    Apply,
    Back,
    Done(Action, Result<String, String>),
    Link(&'static str),
    WorkflowLink,
    EnvironmentLink,
    OrganizationApps,
}

pub(super) fn update(s: &mut Console, msg: Message, cx: &ComponentContext<Console>) {
    match msg {
        Message::Updates(msg) => {
            updates::update(s, msg, cx);
            return;
        }
        Message::Done(action, result) => {
            if result.is_ok() {
                match action {
                    Action::Coordinator => {
                        s.draft.worker_checkout = s.onboarding.checkout.trim().to_owned();
                        s.onboarding.task = Task::Worker;
                    }
                    Action::Allowlist => {
                        let form = &mut s.onboarding;
                        form.task = Task::Source;
                        form.key_path.clear();
                        form.client_id.clear();
                        form.reviewer.clear();
                        form.certificate.clear();
                        form.certificate_repository = s
                            .certificate
                            .published_repository(form.coordinator.trim())
                            .unwrap_or_default()
                            .to_owned();
                    }
                    _ => {}
                }
            }
            s.onboarding.outcome = result.unwrap_or_else(|e| e);
            s.onboarding.busy = false;
            s.schedule(cx);
            return;
        }
        Message::Picked(field, result) => {
            s.onboarding.busy = false;
            match result {
                Ok(Some(path)) => *s.onboarding.value(field) = path,
                Err(e) => s.onboarding.outcome = e,
                Ok(None) => {}
            }
            s.schedule(cx);
            return;
        }
        _ => {}
    }
    if s.onboarding.busy() || s.review.is_some() || s.projects.locked() || s.certificate.busy() {
        return;
    }
    let form = &mut s.onboarding;
    let op = match msg {
        Message::ProjectTask(task, queue, project) => {
            let Some(profile) = s.queues.active_for(&queue) else {
                return;
            };
            s.page = Page::Setup;
            form.task = match task {
                ProjectTask::Add => Task::Policy,
                ProjectTask::Check => Task::Project,
                ProjectTask::Environment => Task::Source,
                ProjectTask::Rehearse => Task::Workflow,
            };
            form.checkout = s.config.worker_checkout.clone();
            // Use the canonical profile spelling for the GitHub request.
            form.coordinator = profile.coordinator.clone();
            if form.project != project {
                form.client_id.clear();
                form.reviewer.clear();
                form.certificate.clear();
                form.certificate_repository.clear();
            }
            if matches!(task, ProjectTask::Environment)
                && let Some(repo) = s.certificate.published_repository(&form.coordinator)
            {
                form.certificate_repository = repo.to_owned();
            }
            form.project = project;
            form.pending = None;
            form.outcome.clear();
            form.reader_token.clear();
            form.key_path.clear();
            if matches!(task, ProjectTask::Add) {
                form.app_files.clear();
                form.installer.clear();
                form.reader_name = "SIGNING_SOURCE_READ_TOKEN".into();
            }
            return;
        }
        Message::CoordinatorSetup => {
            s.page = Page::Setup;
            form.task = Task::Coordinator;
            form.pending = None;
            form.outcome.clear();
            return;
        }
        Message::Task(index) => {
            if let Some((task, _)) = TASKS.get(index)
                && *task != form.task
            {
                form.task = *task;
                form.pending = None;
                form.outcome.clear();
                form.reader_token.clear();
            }
            return;
        }
        Message::Edit(field, text) => {
            if form.pending.is_none() {
                *form.value(field) = text;
            }
            return;
        }
        Message::Link(url) => {
            if let Err(e) = backend::open_url(url) {
                form.outcome = e;
            }
            return;
        }
        Message::OrganizationApps => {
            if valid_repo(form.coordinator.trim())
                && let Some((org, _)) = form.coordinator.trim().split_once('/')
                && let Err(e) = backend::open_url(&format!(
                    "https://github.com/organizations/{org}/settings/apps"
                ))
            {
                form.outcome = e;
            }
            return;
        }
        Message::WorkflowLink | Message::EnvironmentLink => {
            let repo = form.project.trim();
            if valid_repo(repo) {
                let path = if matches!(msg, Message::WorkflowLink) {
                    "actions/workflows/release.yml"
                } else {
                    "settings/environments"
                };
                if let Err(e) = backend::open_url(&format!("https://github.com/{repo}/{path}")) {
                    form.outcome = e;
                }
            }
            return;
        }
        Message::Pick(field) => {
            form.busy = true;
            pick(field, cx, move |result| {
                Msg::Onboarding(Message::Picked(field, result))
            });
            return;
        }
        Message::Run(op) => {
            if s.active.is_some() {
                return;
            }
            if let Err(e) = form.validate(op) {
                form.outcome = e.to_owned();
                return;
            }
            form.outcome.clear();
            if op != Action::Check {
                form.pending = Some(op);
                return;
            }
            op
        }
        Message::Apply => {
            if s.active.is_some() {
                return;
            }
            let Some(op) = form.pending.take() else {
                return;
            };
            op
        }
        Message::Back => {
            form.pending = None;
            return;
        }
        Message::Updates(_) | Message::Done(_, _) | Message::Picked(_, _) => return,
    };
    form.busy = true;
    s.timer = None;
    let payload = form.request(op);
    let demo = s.demo;
    cx.spawn_background(move |_| {
        let result = if demo {
            Ok(format!("Demo: {}. No repository was changed.", op.label()))
        } else {
            run(payload)
        };
        Msg::Onboarding(Message::Done(op, result))
    });
}

fn powershell() -> Command {
    let mut p = Command::new("pwsh.exe");
    p.args(["-NoLogo", "-NoProfile", "-NonInteractive"])
        .creation_flags(CREATE_NO_WINDOW);
    p
}

pub(super) fn run(payload: Value) -> Result<String, String> {
    let bundle = setup_bundle::prepare()
        .map_err(|e| format!("Could not prepare the bundled setup tools. {e}"))?;
    let mut process = powershell()
        .args(["-File"])
        .arg(&bundle.script)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("Could not start PowerShell 7.6+. {e}"))?;
    let written = (|| {
        let mut pipe = process
            .stdin
            .take()
            .ok_or_else(|| std::io::Error::other("Missing setup input"))?;
        serde_json::to_writer(&mut pipe, &payload)?;
        pipe.write_all(b"\n")
    })();
    drop(payload);
    if let Err(e) = written {
        let _ = process.kill();
        let _ = process.wait();
        return Err(format!(
            "Could not pass the setup request to PowerShell. {e}"
        ));
    }
    let output = process.wait_with_output().map_err(|e| e.to_string())?;
    // ProjectSetup prints credential-safe results to stdout. Raw PowerShell diagnostics can contain source lines.
    let message = String::from_utf8_lossy(&output.stdout).trim().to_string();
    if output.status.success() {
        return Ok(message);
    }
    Err(if message.is_empty() {
        "Setup could not complete. Check that PowerShell 7.6+ and GitHub CLI are installed.".into()
    } else {
        message
    })
}

fn picked_path(result: windows_pickers::Result<Option<PathBuf>>) -> Result<Option<String>, String> {
    let path = result.map_err(|e| format!("Could not open the Windows picker. {e}"))?;
    path.map(|p| {
        p.into_os_string()
            .into_string()
            .map_err(|_| "The selected path contains invalid Unicode.".to_string())
    })
    .transpose()
}

pub(super) fn pick(
    field: Field,
    cx: &ComponentContext<Console>,
    reply: impl Fn(Result<Option<String>, String>) -> Msg + Copy + 'static,
) {
    use windows_pickers::{FolderPicker, OpenFilePicker};
    let selected = move |result| reply(picked_path(result));
    let staged = match field {
        Field::Checkout => FolderPicker::new()
            .title("Select the private coordinator checkout")
            .request(cx, selected),
        Field::KeyPath => OpenFilePicker::new()
            .title("Select the GitHub App private key")
            .filter_extensions("GitHub App private key (*.pem)", ["pem"])
            .request(cx, selected),
        Field::Certificate => OpenFilePicker::new()
            .title("Select the public code-signing certificate")
            .filter_extensions(
                "Public certificate (*.cer;*.crt;*.pem)",
                ["cer", "crt", "pem"],
            )
            .request(cx, selected),
        _ => false,
    };
    if !staged {
        let _ = cx.sender().send(reply(Err(
            "Could not open the Windows picker. Close any open dialog and try again.".into(),
        )));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn native_picker_preserves_unicode_paths_and_cancellation() {
        let path = r"C:\作業\équipe 🔑\app.pem";
        assert_eq!(
            picked_path(Ok(Some(path.into()))).unwrap().as_deref(),
            Some(path)
        );
        assert_eq!(picked_path(Ok(None)).unwrap(), None);
    }

    #[test]
    fn repair_needs_no_worker_checkout_or_hardware_certificate() {
        let mut state = State::from_checkout("");
        state.project = "example/release".into();
        assert!(state.validate(Action::Check).is_ok());
        state.coordinator = "example/private-signing".into();
        state.key_path = r"C:\Keys\dispatch.pem".into();
        state.reader_token = "temporary-reader-value".into();
        state.client_id = "previous-project-client".into();
        state.reviewer = "previous-project-reviewer".into();
        assert!(state.validate(Action::Key).is_ok());
        let payload = state.request(Action::Key);
        assert_eq!(payload["action"], "key");
        assert_eq!(payload["appKeyPath"], state.key_path);
        assert!(payload.get("readerToken").is_none());
        assert!(payload.get("clientId").is_none());
        assert!(payload.get("reviewer").is_none());
        assert!(state.validate(Action::Source).is_err());
        assert!(state.validate(Action::Reader).is_ok());
        let payload = state.request(Action::Reader);
        assert_eq!(payload["readerToken"], "temporary-reader-value");
        assert!(payload.get("appKeyPath").is_none());
        assert!(state.reader_token.is_empty());
    }

    #[test]
    fn reject_paths_and_url_fragments_as_repository_names() {
        for bad in [
            "",
            "../test",
            "user/..",
            "org//repo",
            "org/name#token",
            "org/name\\other",
            "org/name?param",
            "org/repo/sub",
        ] {
            assert!(!valid_repo(bad), "{bad}");
        }
        assert!(valid_repo("example-owner/Win32.Test_1"));
    }

    #[test]
    fn connecting_a_replacement_host_needs_only_its_existing_coordinator_and_checkout() {
        let mut setup = State::from_checkout("");
        setup.checkout = r"C:\Signing\worker".into();
        setup.coordinator = "example/private-signing".into();
        assert!(setup.validate(Action::Coordinator).is_ok());
        assert!(setup.validate(Action::Allowlist).is_err());
    }

    #[test]
    fn bundled_helper_reports_failure_without_printing_credentials() {
        // An unknown action fails locally and cannot dispatch a workflow or change repository settings.
        let response =
            run(json!({"action":"fixture", "readerToken":"private-fixture-marker"})).unwrap_err();
        assert!(
            response.contains("Setup failed. Unknown project setup action."),
            "{response}"
        );
        assert!(!response.contains("private-fixture-marker"));
    }
}

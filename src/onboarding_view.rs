use super::*;
use crate::views::{bold, card, horizontal, muted, txt};
use std::rc::Rc;

const SETUP_GUIDE: &str = "https://github.com/jlpetz/SignBouncer/blob/main/docs/setup.md";
const WORKFLOW_GUIDE: &str =
    "https://github.com/jlpetz/SignBouncer/blob/main/template/source/README.md";
const REGISTER_APP: &str = "https://github.com/settings/apps/new?webhook_active=false&public=false&actions=write&contents=read";
const MANAGE_APPS: &str = "https://github.com/settings/apps";
const CREATE_READER: &str = "https://github.com/settings/personal-access-tokens/new";

fn command(label: &str, message: Message, cx: &ViewContext<Console>) -> Button {
    Button::new()
        .content(label)
        .on_click(cx.message(Msg::Onboarding(message)))
}

fn link(label: &str, message: Message, cx: &ViewContext<Console>) -> View {
    command(label, message, cx)
        .style(ButtonStyle::TextLink)
        .into()
}

fn input(
    label: &str,
    value: &str,
    placeholder: &str,
    field: Field,
    cx: &ViewContext<Console>,
) -> View {
    TextBox::new()
        .header(label)
        .text(value)
        .placeholder_text(placeholder)
        .on_text_changed(
            cx.callback(move |text: Rc<str>| {
                Msg::Onboarding(Message::Edit(field, text.to_string()))
            }),
        )
        .into()
}

fn path(label: &str, value: &str, field: Field, cx: &ViewContext<Console>) -> View {
    let entry = input(label, value, "Choose a file or enter its path", field, cx);
    Grid::new()
        .columns([GridLength::STAR, GridLength::Auto])
        .column_spacing(8.)
        .children((
            entry,
            command("Browse…", Message::Pick(field), cx)
                .automation_name(format!("Browse for {label}"))
                .vertical_alignment(VerticalAlignment::Bottom)
                .grid_column(1),
        ))
        .into()
}

fn instructions(text: &str) -> View {
    txt(text, 14.).is_text_selection_enabled(true).into()
}

fn code(text: &str) -> View {
    txt(text, 13.)
        .font_family("Consolas")
        .is_text_selection_enabled(true)
        .into()
}

fn run(action: Action, cx: &ViewContext<Console>) -> View {
    command(action.label(), Message::Run(action), cx)
        .style(ButtonStyle::Accent)
        .into()
}

pub(crate) fn view(s: &Console, cx: &ViewContext<Console>, worker: View) -> View {
    let f = &s.onboarding;
    let chooser = ComboBox::new()
        .header("Setup task")
        .automation_id("setup-task")
        .items_source(TASKS.iter().map(|(_, label)| *label))
        .selected_index(TASKS.iter().position(|(task, _)| *task == f.task))
        .is_enabled(!f.busy() && !s.certificate.busy())
        .horizontal_alignment(HorizontalAlignment::Stretch)
        .on_selection_changed(
            cx.callback(|i: Option<usize>| Msg::Onboarding(Message::Task(i.unwrap_or(usize::MAX)))),
        );
    let mut panels = vec![chooser.into()];
    if !f.busy && !f.outcome.is_empty() {
        panels.push(
            card(
                StackPanel::new()
                    .spacing(6.)
                    .children((bold("Setup result", 16.), instructions(&f.outcome))),
            )
            .into(),
        );
    }
    if f.busy {
        panels.push(card(muted("Waiting for setup to finish…")).into());
    } else if let Some(action) = f.pending {
        panels.push(
            card(
                StackPanel::new().spacing(12.).children((
                    bold(action.label(), 20.),
                    instructions(&f.proposal(action)),
                    horizontal().children((
                        command("Confirm", Message::Apply, cx)
                            .style(ButtonStyle::Accent)
                            .is_enabled(!f.busy && s.active.is_none()),
                        command("Back", Message::Back, cx),
                    )),
                )),
            )
            .into(),
        );
    } else if f.task == Task::QueueCertificate {
        panels.push(crate::queue_certificate::setup(s, cx));
    } else if f.task == Task::Archive {
        panels.push(crate::archive_page::settings(s, cx));
    } else if f.task == Task::Updates {
        panels.push(worker_updates(s, cx));
    } else if f.task == Task::Worker {
        if s.draft.worker_checkout.trim().is_empty() {
            panels.push(card(StackPanel::new().spacing(8.).children((
                bold("Connect your signing system", 18.),
                instructions("On your first host, create a private coordinator. On a replacement PC, choose the existing coordinator and a local folder to clone it into, then register this worker."),
                command("Create or reuse a private coordinator", Message::CoordinatorSetup, cx)
                    .style(ButtonStyle::Accent),
            ))).into());
        }
        panels.push(worker);
        if !s.config.worker_checkout.is_empty() {
            panels.push(
                command(
                    "Worker script updates",
                    Message::Updates(updates::Message::Open),
                    cx,
                )
                .into(),
            );
        }
        panels.push(card(StackPanel::new().spacing(8.).children((
            bold("Before connecting", 17.),
            instructions("Use PowerShell 7.6+, Git and GitHub CLI on Windows 11. The signing worker also needs the Windows SDK SignTool, smart-card minidriver and your hardware key. Sign in to GitHub once on this PC."),
            code("gh auth login --hostname github.com --git-protocol https --web"),
            link("Workstation installation commands", Message::Link(SETUP_GUIDE), cx),
        ))).into());
    } else {
        panels.push(project_task(s, cx));
    }
    StackPanel::new().spacing(12.).children(panels).into()
}

fn worker_updates(s: &Console, cx: &ViewContext<Console>) -> View {
    use updates::{Message as Update, Operation};
    let state = &s.onboarding.updates;
    let mut fields: Vec<View> = vec![bold("Worker script updates", 20.).into()];
    fields.push(instructions("SignBouncer automatically updates the active queue’s worker files and this PC while the worker is idle."));
    let Some(rev) = &state.revisions else {
        fields.push(instructions(if s.config.worker_checkout.is_empty() {
            "Register this worker to check its files."
        } else {
            "Refresh the GitHub connection to check this PC and its coordinator."
        }));
        return card(StackPanel::new().spacing(8.).children(fields)).into();
    };
    fields.push(instructions(&rev.repo));
    if let Some(reason) = &s.compatibility_error {
        fields.push(bold("Signing paused", 16.).into());
        fields.push(instructions(reason));
        if s.required_app_version.is_some() {
            fields.push(
                crate::views::button(
                    "Get a compatible SignBouncer release",
                    Msg::OpenCompatibleReleases,
                    cx,
                )
                .into(),
            );
        }
    } else if s.projects.needs_worker_update {
        fields.push(bold("Update required before signing", 16.).into());
        fields.push(instructions("The coordinator's signing policy has changed. Signing resumes after the automatic update on this PC."));
    } else if s.connected {
        fields.push(instructions("The current worker version supports signing."));
    }
    if !s.connected {
        fields.push(instructions(
            "GitHub is disconnected. Reconnect to update this worker.",
        ));
    }
    if !s.listening {
        fields.push(instructions(
            "Automatic updates are paused while listening is paused.",
        ));
    }
    if state.differs() {
        fields.push(instructions(&format!(
            "This PC is on {}. The coordinator has newer changes at {}.",
            &rev.local[..7],
            &rev.main[..7]
        )));
        fields.push(link(
            "See changes already on the coordinator",
            Message::Updates(Update::Review),
            cx,
        ));
    } else {
        fields.push(instructions(&format!(
            "This PC matches the coordinator at {}.",
            &rev.main[..7]
        )));
    }
    if let Some(plan) = &state.plan {
        fields.push(
            bold(
                format!(
                    "Worker files included with this app · v{}",
                    plan.bundle_version
                ),
                16.,
            )
            .into(),
        );
        if !plan.files.is_empty() {
            fields.push(instructions("Files included in this update"));
            fields.push(code(&plan.files.join("\n")));
        } else if plan.customized.is_empty() {
            fields.push(instructions(
                "The coordinator already has these worker files.",
            ));
        }
        if !plan.customized.is_empty() {
            fields.push(instructions("These files differ from the supplied versions or depend on a customized file. Your team maintains them."));
            fields.push(code(&plan.customized.join("\n")));
            fields.push(link(
                "View the coordinator’s files on GitHub",
                Message::Updates(Update::ViewProjectFiles),
                cx,
            ));
        }
        if !plan.can_write && !plan.files.is_empty() {
            fields.push(instructions("A coordinator maintainer can publish these changes. Your GitHub account can download updates that have reached the coordinator."));
        }
    }
    if !state.checked.is_empty() {
        fields.push(instructions(&state.checked));
    }
    if let Some(minutes) = state.retry_minutes(std::time::Instant::now()) {
        fields.push(instructions(&format!(
            "SignBouncer will retry in about {minutes} {} when the worker is idle.",
            if minutes == 1 { "minute" } else { "minutes" }
        )));
    }
    let blocked = updates::activity_block(s);
    if let Some(reason) = blocked {
        fields.push(instructions(reason));
    }
    let available = s.connected && blocked.is_none() && s.compatibility_error.is_none();
    let control = |label: &str, op| {
        command(
            label,
            Message::Updates(Update::Run(op, state.generation)),
            cx,
        )
        .is_enabled(available && state.can_run(op))
    };
    if let Some(op) = state.primary() {
        fields.push(
            control(
                if op == Operation::Sync {
                    "Update this PC now"
                } else {
                    "Update worker now"
                },
                op,
            )
            .style(ButtonStyle::Accent)
            .into(),
        );
    }
    for url in &state.pull_requests {
        let number = url.rsplit('/').next().unwrap_or_default();
        fields.push(link(
            &format!(
                "{} #{number}",
                if state.needs_review {
                    "Open GitHub review"
                } else {
                    "View related pull request"
                }
            ),
            Message::Updates(Update::PullRequest(url.clone())),
            cx,
        ));
    }
    if state.needs_review
        && state.pull_requests.is_empty()
        && state
            .plan
            .as_ref()
            .is_some_and(|p| !p.files.is_empty() && p.can_write)
    {
        fields.push(
            control("Create a pull request for review", Operation::Propose)
                .style(ButtonStyle::TextLink)
                .into(),
        );
    }
    fields.push(control("Check for worker updates", Operation::Check).into());
    if !state.outcome.is_empty() {
        fields.push(instructions(&state.outcome));
    }
    card(StackPanel::new().spacing(8.).children(fields)).into()
}

fn project_task(s: &Console, cx: &ViewContext<Console>) -> View {
    let f = &s.onboarding;
    let intro = match f.task {
        Task::Project => {
            "On the PC holding your dispatch App PEM, check the source settings or supply its missing key. Use a GitHub CLI account with source administration access."
        }
        Task::Coordinator => {
            "Use one private coordinator for the projects your signing team trusts. Choose an empty checkout path on this PC, or reconnect an existing coordinator clone."
        }
        Task::Policy => {
            "As the signing administrator, choose which public release repository and executable names this coordinator accepts. Update the worker checkout after the policy is committed."
        }
        Task::Reader => {
            "Use a fine-grained token with Actions read access to the selected source repositories. For sources under a different owner, assign a separate token and secret name."
        }
        Task::Source => {
            "As the source administrator, configure a required reviewer for the signing environment, the main branch and release tags. Install the dispatch App on the private coordinator first."
        }
        Task::Workflow => {
            "Add the signing stages to the source repository’s release workflow, including its build and installer packaging commands. Merge the reviewed workflow before starting a rehearsal."
        }
        Task::Worker | Task::Updates | Task::Archive | Task::QueueCertificate => unreachable!(),
    };
    let mut rows = vec![instructions(intro)];
    if f.task != Task::Reader {
        rows.push(input(
            if f.task == Task::Coordinator {
                "First public source repository (new coordinator only)"
            } else {
                "Public source repository"
            },
            &f.project,
            "owner/application",
            Field::Project,
            cx,
        ));
    }
    if f.task != Task::Workflow {
        rows.push(input(
            "Private coordinator repository",
            &f.coordinator,
            "signing-team/private-signing",
            Field::Coordinator,
            cx,
        ));
    }
    let cert = || {
        path(
            "Public code-signing certificate",
            &f.certificate,
            Field::Certificate,
            cx,
        )
    };
    let key = || {
        path(
            "GitHub App private key (.pem)",
            &f.key_path,
            Field::KeyPath,
            cx,
        )
    };
    let reader_name = || {
        input(
            "Artifact reader secret name",
            &f.reader_name,
            "SIGNING_SOURCE_READ_TOKEN",
            Field::ReaderName,
            cx,
        )
    };
    match f.task {
        Task::Project => {
            rows.push(
                horizontal()
                    .children((
                        run(Action::Check, cx),
                        command("Open GitHub environments", Message::EnvironmentLink, cx)
                            .style(ButtonStyle::TextLink)
                            .is_enabled(valid_repo(f.project.trim())),
                    ))
                    .into(),
            );
            rows.push(key());
            rows.push(instructions("With a PEM selected, Check project verifies its App installation and shows excess permissions before you save the key. Keep an encrypted backup of the original PEM."));
            rows.push(command(Action::Key.label(), Message::Run(Action::Key), cx).into());
        }
        Task::Coordinator | Task::Policy => {
            rows.push(input(
                "Local private checkout",
                &f.checkout,
                r"C:\Signing\private-signing",
                Field::Checkout,
                cx,
            ));
            if f.task == Task::Coordinator {
                rows.push(instructions("For a new coordinator, select the public certificate and enter the first project’s filenames. A replacement host can reuse the existing coordinator."));
                rows.push(cert());
            }
            rows.push(input(
                "Application executables (comma-separated)",
                &f.app_files,
                "desktop.exe, uninstaller.exe",
                Field::AppFiles,
                cx,
            ));
            rows.push(input(
                "Installer executable (optional)",
                &f.installer,
                "setup.exe",
                Field::Installer,
                cx,
            ));
            rows.push(reader_name());
            rows.push(run(
                if f.task == Task::Coordinator {
                    Action::Coordinator
                } else {
                    Action::Allowlist
                },
                cx,
            ));
        }
        Task::Reader => {
            rows.push(link(
                "Create fine-grained token on GitHub",
                Message::Link(CREATE_READER),
                cx,
            ));
            rows.push(reader_name());
            rows.push(
                PasswordBox::new()
                    .header("Artifact reader token")
                    .password_reveal_mode(PasswordRevealMode::Hidden)
                    .password(&f.reader_token)
                    .on_password_changed(cx.callback(|value: Rc<str>| {
                        Msg::Onboarding(Message::Edit(Field::ReaderToken, value.to_string()))
                    }))
                    .into(),
            );
            rows.push(run(Action::Reader, cx));
        }
        Task::Source => {
            rows.push(
                horizontal()
                    .children((
                        link("Register personal App", Message::Link(REGISTER_APP), cx),
                        link("Manage personal Apps", Message::Link(MANAGE_APPS), cx),
                    ))
                    .into(),
            );
            rows.push(
                command(
                    "Manage coordinator organization’s Apps",
                    Message::OrganizationApps,
                    cx,
                )
                .style(ButtonStyle::TextLink)
                .is_enabled(valid_repo(f.coordinator.trim()))
                .into(),
            );
            rows.push(instructions("For an organization-owned coordinator, an organization administrator registers the App under Developer settings → GitHub Apps. Install it only on the private coordinator, with Actions read/write and Contents read access."));
            rows.push(input(
                "GitHub App client ID",
                &f.client_id,
                "Iv…",
                Field::ClientId,
                cx,
            ));
            rows.push(input(
                "Required reviewer (defaults to signed-in account)",
                &f.reviewer,
                "GitHub username",
                Field::Reviewer,
                cx,
            ));
            rows.push(input(
                "Queue’s public certificate repository (optional)",
                &f.certificate_repository,
                "owner/repository",
                Field::CertificateRepository,
                cx,
            ));
            if f.certificate_repository.trim().is_empty() {
                rows.push(cert());
            }
            rows.push(key());
            rows.push(
                command(
                    "Check project and App permissions",
                    Message::Run(Action::Check),
                    cx,
                )
                .is_enabled(
                    valid_repo(f.project.trim())
                        && valid_repo(f.coordinator.trim())
                        && !f.client_id.trim().is_empty()
                        && !f.key_path.trim().is_empty(),
                )
                .into(),
            );
            rows.push(instructions("When GitHub downloads the PEM, move it out of Downloads into restricted, encrypted storage and keep a secure backup. You’ll need it again for another project. Keep it out of repositories, logs and chat."));
            rows.push(instructions("The signer owner authorizes the App installation. A source administrator configures this environment. You can save the PEM later on the computer holding it. Use a dedicated coordinator and dispatch App for independently administered projects that must be isolated."));
            rows.push(run(Action::Source, cx));
        }
        Task::Workflow => {
            rows.push(link(
                "Workflow templates and integration commands",
                Message::Link(WORKFLOW_GUIDE),
                cx,
            ));
            rows.push(instructions("Test the release on main. When the build finishes, the signing worker can review it in Waiting."));
            rows.push(
                horizontal()
                    .children((
                        run(Action::Rehearse, cx),
                        command("Open release workflow", Message::WorkflowLink, cx)
                            .style(ButtonStyle::TextLink)
                            .is_enabled(valid_repo(f.project.trim())),
                    ))
                    .into(),
            );
        }
        Task::Worker | Task::Updates | Task::Archive | Task::QueueCertificate => unreachable!(),
    }
    rows.push(link(
        "Setup guide and owner permissions",
        Message::Link(SETUP_GUIDE),
        cx,
    ));
    card(StackPanel::new().spacing(12.).children(rows)).into()
}

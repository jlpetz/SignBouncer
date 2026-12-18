use super::*;
use crate::onboarding::{Message as Setup, ProjectTask};
use crate::views::{bold, button, card, horizontal, muted, txt};
use windows_reactor::*;

fn command(text: &str, msg: Message, cx: &ViewContext<Console>) -> Button {
    button(text, Msg::Projects(msg), cx)
}

fn link(label: &str, url: String, cx: &ViewContext<Console>) -> Button {
    command(label, Message::Link(url), cx).style(ButtonStyle::TextLink)
}

fn setup(task: ProjectTask, coordinator: &str, project: &str) -> Msg {
    Msg::Onboarding(Setup::ProjectTask(task, coordinator.into(), project.into()))
}

fn files(project: &Project) -> Vec<View> {
    project
        .batches
        .rounds()
        .map(|(batch, names)| {
            Grid::new()
                .columns([GridLength::Pixel(92.), GridLength::STAR])
                .children((
                    muted(if batch == "app" {
                        "Application"
                    } else {
                        "Installer"
                    }),
                    txt(names.join("   ·   "), 14.)
                        .is_text_selection_enabled(true)
                        .grid_column(1),
                ))
                .into()
        })
        .collect()
}

fn project_card(s: &Console, policy: &Policy, p: &Project, cx: &ViewContext<Console>) -> View {
    let repo = &p.repository;
    let enabled = changes_allowed(s) && matches!(s.projects.stage, Stage::Idle);
    let mut items: Vec<View> = vec![
        Grid::new()
            .columns([GridLength::STAR, GridLength::Auto])
            .children((
                StackPanel::new().spacing(2.).children((
                    bold(&p.display_name, 18.).is_text_selection_enabled(true),
                    muted(format!("{}  ·  {}", p.workflow, p.environment))
                        .is_text_selection_enabled(true),
                )),
                link(repo, format!("https://github.com/{repo}"), cx)
                    .grid_column(1)
                    .automation_name(format!("Open {repo} on GitHub")),
            ))
            .into(),
    ];
    items.extend(files(p));
    let mut actions = if p.workflow == "release.yml" && p.environment == "signing" {
        vec![
            button(
                "Project setup",
                setup(ProjectTask::Check, &policy.coordinator, repo),
                cx,
            )
            .is_enabled(enabled),
            button(
                "Signing environment",
                setup(ProjectTask::Environment, &policy.coordinator, repo),
                cx,
            )
            .automation_name(format!("Configure signing environment for {repo}"))
            .is_enabled(enabled),
            button(
                "Rehearse…",
                setup(ProjectTask::Rehearse, &policy.coordinator, repo),
                cx,
            )
            .is_enabled(enabled),
        ]
    } else {
        // The stock setup form configures release.yml and signing. Preserve custom policy names.
        vec![
            link(
                "Release workflow",
                format!("https://github.com/{repo}/actions/workflows/{}", p.workflow),
                cx,
            ),
            link(
                "GitHub environments",
                format!("https://github.com/{repo}/settings/environments"),
                cx,
            )
            .automation_name(format!(
                "Manage the {} environment for {repo}",
                p.environment
            )),
        ]
    };
    actions.push(
        command(
            "Revoke…",
            Message::Review(policy.coordinator.clone(), repo.clone()),
            cx,
        )
        .automation_name(format!("Revoke signing for {repo}"))
        .is_enabled(enabled && policy.can_revoke),
    );
    let buttons: Vec<View> = actions
        .into_iter()
        .map(|b| {
            Border::new()
                .padding(Thickness::new(0., 0., 6., 4.))
                .horizontal_alignment(HorizontalAlignment::Left)
                .content(b)
                .into()
        })
        .collect();
    items.push(
        VariableSizedWrapGrid::new()
            .orientation(Orientation::Horizontal)
            .item_width(174.)
            .children(buttons)
            .into(),
    );
    card(StackPanel::new().spacing(8.).children(items)).into()
}

fn run_links(
    kind: &str,
    repo: &str,
    workflow: &str,
    coverage: Coverage,
    runs: &[Run],
    cx: &ViewContext<Console>,
) -> View {
    let info = match coverage {
        Coverage::Unavailable => "GitHub could not check these runs.".into(),
        Coverage::Recent => format!(
            "{} identified in the recent results. Review the workflow for other active runs.",
            runs.len()
        ),
        Coverage::Complete if runs.is_empty() => "No active runs found.".into(),
        Coverage::Complete => format!("{} active.", runs.len()),
    };
    let mut rows: Vec<View> = vec![
        Grid::new()
            .columns([GridLength::STAR, GridLength::Auto])
            .children((
                bold(kind, 15.).vertical_alignment(VerticalAlignment::Center),
                link(
                    "Open workflow",
                    format!("https://github.com/{repo}/actions/workflows/{workflow}"),
                    cx,
                )
                .automation_name(format!("Open {kind} workflow"))
                .grid_column(1),
            ))
            .into(),
        muted(info).into(),
    ];
    rows.extend(runs.iter().map(|r| {
        link(
            &format!("#{} · {}", r.number, r.status.replace('_', " ")),
            format!("https://github.com/{repo}/actions/runs/{}", r.id),
            cx,
        )
        .into()
    }));
    StackPanel::new().spacing(3.).children(rows).into()
}

fn confirmation(s: &Console, policy: &Policy, review: &Review, cx: &ViewContext<Console>) -> View {
    let project = policy
        .project(&review.project)
        .expect("review bound to this policy");
    let mut rows: Vec<View> = vec![
        bold("Revoke signing access?", 21.).into(),
        txt(
            format!(
                "Remove {} from {} on main.",
                project.repository, policy.coordinator
            ),
            15.,
        )
        .is_text_selection_enabled(true)
        .into(),
    ];
    rows.extend(files(project));
    rows.push(txt("Earlier signing jobs can still complete if they use an older coordinator workflow or have already reached SignTool. Open any active runs you want to cancel in GitHub.",14.).into());
    rows.push(run_links(
        "Source releases",
        &project.repository,
        &project.workflow,
        review.source_check,
        &review.source_runs,
        cx,
    ));
    rows.push(run_links(
        "Coordinator signing",
        &policy.coordinator,
        "sign.yml",
        review.coordinator_check,
        &review.coordinator_runs,
        cx,
    ));
    if review.unidentified_coordinator_runs > 0 {
        rows.push(
            muted(format!(
                "{} active coordinator runs could not be matched to a project.",
                review.unidentified_coordinator_runs
            ))
            .into(),
        );
    }
    if s.active.is_some() {
        rows.push(muted("Waiting for the worker refresh to finish…").into());
    }
    rows.push(
        horizontal()
            .children((
                command(
                    "Revoke signing access",
                    Message::Confirm(s.projects.generation),
                    cx,
                )
                .is_enabled(s.active.is_none() && changes_allowed(s)),
                command("Back", Message::Cancel, cx),
            ))
            .into(),
    );
    card(StackPanel::new().spacing(10.).children(rows)).into()
}

pub(crate) fn view(s: &Console, cx: &ViewContext<Console>) -> View {
    let state = &s.projects;
    let mut rows = Vec::<View>::new();
    let repo = state
        .policy
        .as_ref()
        .map(|p| p.coordinator.clone())
        .or_else(|| coordinator(s));
    if let Some(repo) = &repo {
        rows.push(
            card(
                Grid::new()
                    .columns([GridLength::STAR, GridLength::Auto])
                    .column_spacing(10.)
                    .children((
                        StackPanel::new().spacing(2.).children((
                            muted("Private coordinator"),
                            bold(repo, 17.).is_text_selection_enabled(true),
                            link(
                                "View policy",
                                format!(
                                    "https://github.com/{repo}/blob/main/signing-projects.json"
                                ),
                                cx,
                            ),
                        )),
                        horizontal()
                            .vertical_alignment(VerticalAlignment::Center)
                            .grid_column(1)
                            .children((
                                command("Refresh", Message::Refresh, cx)
                                    .is_enabled(matches!(state.stage, Stage::Idle)),
                                button("Add project", setup(ProjectTask::Add, repo, ""), cx)
                                    .style(ButtonStyle::Accent)
                                    .is_enabled(
                                        changes_allowed(s)
                                            && matches!(state.stage, Stage::Idle)
                                            && state.policy.as_ref().is_some_and(|p| p.can_revoke),
                                    ),
                            )),
                    )),
            )
            .into(),
        );
    } else {
        rows.push(button("Open Setup", Msg::Onboarding(Setup::CoordinatorSetup), cx).into());
    }
    if !state.feedback.is_empty() {
        rows.push(card(txt(&state.feedback, 14.).is_text_selection_enabled(true)).into());
    }
    match &state.stage {
        Stage::Idle => {
            if let Some(policy) = &state.policy {
                rows.push(
                    bold(
                        format!(
                            "{} authorized {}",
                            policy.projects.len(),
                            if policy.projects.len() == 1 {
                                "project"
                            } else {
                                "projects"
                            }
                        ),
                        20.,
                    )
                    .into(),
                );
                if !policy.can_revoke {
                    rows.push(muted("Your GitHub account has read access. A coordinator maintainer can add or revoke a project.").into());
                }
                if policy.projects.is_empty() {
                    rows.push(
                        card(txt("This coordinator has no authorized projects.", 15.)).into(),
                    );
                } else {
                    rows.extend(
                        policy
                            .projects
                            .iter()
                            .map(|p| project_card(s, policy, p, cx)),
                    );
                }
            }
        }
        Stage::Loading => {
            rows.push(card(muted("Reading the project policy from private main…")).into())
        }
        Stage::Checking(project) => rows.push(
            card(StackPanel::new().spacing(8.).children((
                bold(format!("Checking active runs for {project}…"), 17.),
                command("Back", Message::Cancel, cx),
            )))
            .into(),
        ),
        Stage::Confirming(report) => {
            if let Some(policy) = &state.policy {
                rows.push(confirmation(s, policy, report, cx));
            }
        }
        Stage::Saving(repo) => rows.push(
            card(muted(format!(
                "Revoking signing for {repo} on private main…"
            )))
            .into(),
        ),
    }
    StackPanel::new().spacing(12.).children(rows).into()
}

use super::*;
use crate::queue_certificate::controls::{action, cert_details, label};
use crate::views::{bold, muted};
use std::rc::Rc;
use windows_reactor::{ButtonStyle, CheckBox, TextBox, View, ViewContext};

fn command(text: &str, msg: Message, cx: &ViewContext<Console>) -> windows_reactor::Button {
    action(text, super::super::Message::Renewal(msg), cx)
}

pub(in crate::queue_certificate) fn view(
    s: &Console,
    cx: &ViewContext<Console>,
    rows: &mut Vec<View>,
) {
    let st = &s.certificate;
    let batch = &st.renewal;
    let editing = editable(s);
    rows.push(bold("Queues to update", 16.).into());
    if !st.candidate_present() && !st.saving() {
        rows.push(label(
            "Reconnect the key holding this certificate to review and confirm.",
        ));
    }
    for row in &batch.rows {
        let id = row.binding.repo.clone();
        let toggle = id.clone();
        rows.push(
            CheckBox::new()
                .content(id.as_str())
                .is_checked(row.selected)
                .is_enabled(editing && !row.published)
                .automation_name(format!("Renew certificate for {id}"))
                .on_is_checked_changed(cx.callback(move |checked: Option<bool>| {
                    Msg::Certificate(super::super::Message::Renewal(Message::Target(
                        toggle.clone(),
                        checked.unwrap_or(false),
                    )))
                }))
                .into(),
        );
        if !row.outcome.is_empty() {
            rows.push(label(&row.outcome));
        }
        if !row.selected {
            continue;
        }
        if let Some(p) = &row.policy {
            rows.push(label("Current certificate"));
            rows.push(cert_details(
                &p.holder,
                &p.certificate_sha256,
                p.not_before,
                p.not_after,
            ));
            if !p.worker_registered {
                rows.push(muted("This PC is not registered as a runner for this queue.").into());
            }
        }
        if policy_destination(row).is_empty() {
            let target = id.clone();
            rows.push(
                TextBox::new()
                    .header(format!("Public certificate repository for {id}"))
                    .text(&row.destination)
                    .placeholder_text("owner/certificate-repository")
                    .is_enabled(editing)
                    .on_text_changed(cx.callback(move |v: Rc<str>| {
                        Msg::Certificate(super::super::Message::Renewal(Message::Destination(
                            target.clone(),
                            v.to_string(),
                        )))
                    }))
                    .into(),
            );
        } else {
            rows.push(label(format!(
                "Public certificate repository   {}",
                row.destination
            )));
        }
        if let Some(r) = &row.review {
            rows.push(label(&r.message));
            for run in &r.active_runs {
                rows.push(
                    action(
                        &format!(
                            "{} · {} · {} · attempt {}",
                            run.repository, run.title, run.status, run.attempt
                        ),
                        super::super::Message::Link(run.url.clone()),
                        cx,
                    )
                    .style(ButtonStyle::TextLink)
                    .into(),
                );
            }
        }
        if !row.issue.is_empty() {
            rows.push(label(&row.issue));
        }
        if batch.in_progress.as_ref() == Some(&id) {
            rows.push(bold("Checking the card and publishing this queue…", 14.).into());
        }
    }
    if batch.checked {
        let eligible = batch.confirmed();
        if !eligible.is_empty() {
            rows.push(label(format!("Confirm certificate publication for {}. Each named queue is updated independently.",eligible.join(", "))));
            rows.push(
                command(
                    &format!(
                        "Confirm {} {}",
                        eligible.len(),
                        if eligible.len() == 1 {
                            "queue"
                        } else {
                            "queues"
                        }
                    ),
                    Message::Confirm(batch.generation, eligible.clone()),
                    cx,
                )
                .automation_name(format!("Confirm certificate for {}", eligible.join(", ")))
                .style(ButtonStyle::Accent)
                .is_enabled(editing && !st.scanning && st.candidate_present())
                .into(),
            );
        }
    }
    if batch.rows.iter().any(|r| r.selected && !r.published) {
        rows.push(
            command(
                if batch.checked {
                    "Recheck selected queues"
                } else {
                    "Review selected queues"
                },
                Message::Review,
                cx,
            )
            .is_enabled(editing && st.candidate_present())
            .into(),
        );
    }
    rows.push(
        action(
            if batch.rows.iter().any(|r| !r.outcome.is_empty()) {
                "Close results"
            } else {
                "Cancel"
            },
            super::super::Message::Cancel,
            cx,
        )
        .is_enabled(st.work.is_none())
        .into(),
    );
}

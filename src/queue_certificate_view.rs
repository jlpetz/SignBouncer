use super::*;
use crate::views::{bold, button, card, horizontal, muted, txt};
use chrono::DateTime;
use std::rc::Rc;
use windows_reactor::*;

#[derive(Debug, PartialEq)]
enum Readiness<'a> {
    Checking,
    NoKey,
    Empty,
    Unknown,
    Unreadable,
    Unconfigured,
    Offline,
    Setup,
    Sync,
    Unpublished,
    InUse,
    Expired,
    NotYetValid,
    Ready(&'a str),
}

fn classify<'a>(
    snapshot: Option<&Result<Snapshot, String>>,
    policy: Option<&'a Policy>,
    online: bool,
    signing: bool,
    now: DateTime<Utc>,
) -> Readiness<'a> {
    if signing {
        return Readiness::InUse;
    }
    let Some(observation) = snapshot else {
        return Readiness::Checking;
    };
    let Ok(cards) = observation else {
        return Readiness::Unreadable;
    };
    if cards.certs.is_empty() {
        return if !cards.complete {
            Readiness::Unreadable
        } else if cards.cards_present {
            Readiness::Empty
        } else {
            Readiness::NoKey
        };
    }
    let Some(queue) = policy else {
        return Readiness::Unconfigured;
    };
    let Some(cert) = cards
        .certs
        .iter()
        .find(|c| c.sha256.eq_ignore_ascii_case(&queue.certificate_sha256))
    else {
        return Readiness::Unknown;
    };
    if now < cert.not_before {
        return Readiness::NotYetValid;
    }
    if now >= cert.not_after {
        return Readiness::Expired;
    }
    if !online {
        return Readiness::Offline;
    }
    if !queue.local_policy_current {
        return Readiness::Sync;
    }
    if !queue.certificate_repository.is_empty() && !queue.published {
        return Readiness::Unpublished;
    }
    if !queue.tools_ready || !queue.worker_registered {
        return Readiness::Setup;
    }
    Readiness::Ready(&queue.coordinator)
}

impl Readiness<'_> {
    fn text(&self) -> &str {
        match self {
            Self::Checking => "Checking key…",
            Self::NoKey => "No key detected",
            Self::Empty => "No cert on key",
            Self::Unknown | Self::Unreadable => "Cert unknown",
            Self::Unconfigured => "Queue certificate unavailable",
            Self::Offline => "Certificate matched · queue offline",
            Self::Sync => "Certificate matched · update worker",
            Self::Unpublished => "Certificate publication pending",
            Self::Setup => "Certificate matched · check worker",
            Self::InUse => "Worker using signing key",
            Self::Expired => "Certificate expired",
            Self::NotYetValid => "Certificate not yet valid",
            Self::Ready(_) => "Ready to sign for queue",
        }
    }
}

fn key_status(s: &Console) -> Readiness<'_> {
    let status = classify(
        s.certificate.current_snapshot(),
        s.certificate.policy.as_ref(),
        s.connected
            && s.certificate.policy_error.is_empty()
            && s.certificate
                .loaded
                .is_none_or(|t| t.elapsed() < Duration::from_secs(120)),
        signing(s) || s.certificate.saving(),
        Utc::now(),
    );
    if let Readiness::Ready(_) = status {
        if s.compatibility_error.is_some() {
            return Readiness::Setup;
        }
        if s.projects.needs_worker_update {
            return Readiness::Sync;
        }
    }
    status
}
fn short(value: &str) -> String {
    if hex(value, 64) {
        format!("{}…{}", &value[..8], &value[56..])
    } else {
        "Unavailable".into()
    }
}
fn action(label: &str, msg: Message, cx: &ViewContext<Console>) -> Button {
    button(label, Msg::Certificate(msg), cx)
}
fn side_text(text: impl AsRef<str>) -> TextBlock {
    txt(text, 12.).foreground(Color::rgb(184, 205, 206))
}
fn side_link(label: &str, msg: Message, cx: &ViewContext<Console>) -> Button {
    action(label, msg, cx)
        .style(ButtonStyle::TextLink)
        .padding(Thickness::xy(0., 0.))
        .min_height(18.)
        .horizontal_alignment(HorizontalAlignment::Left)
}

pub(crate) fn sidebar(s: &Console, cx: &ViewContext<Console>) -> View {
    let state = &s.certificate;
    let status = key_status(s);
    let mut rows: Vec<View> = vec![
        side_link("Signing Key/Cert", Message::Details, cx)
            .automation_name("Open queue certificate details")
            .automation_id("queue-certificate-details")
            .into(),
        bold(status.text(), 13.)
            .foreground(Color::rgb(245, 249, 248))
            .automation_id("signing-key-status")
            .into(),
    ];
    if let Readiness::Ready(name) = status {
        rows.push(side_text(name).into());
    }
    if status == Readiness::Unreadable {
        rows.push(side_text("Couldn’t read certificate").into());
    }
    if status == Readiness::Unknown {
        for c in state.cards() {
            rows.push(
                side_link(&short(&c.sha256), Message::Ask(c.sha256.clone()), cx)
                    .is_enabled(!s.onboarding.busy() && s.review.is_none() && !s.certificate.busy())
                    .automation_name(format!("Review unknown certificate for {}", c.holder))
                    .into(),
            );
        }
    } else if !matches!(status, Readiness::InUse | Readiness::Checking)
        && let Some(cert) = state
            .policy
            .as_ref()
            .and_then(|p| state.card(&p.certificate_sha256))
    {
        rows.extend([
            side_text(&cert.holder).into(),
            side_text(short(&cert.sha256)).into(),
            side_text(format!("Expires {}", cert.not_after.format("%d %b %Y"))).into(),
        ]);
    }
    StackPanel::new().spacing(2.).children(rows).into()
}

pub(crate) fn dialog_host(s: &Console, cx: &ViewContext<Console>) -> View {
    let detection = s.certificate.prompt.as_ref();
    let mut content = Vec::<View>::new();
    if let Some(c) = detection {
        content.push(txt(&c.holder, 15.).is_text_selection_enabled(true).into());
        content.push(
            txt(&c.sha256, 13.)
                .font_family("Consolas")
                .is_text_selection_enabled(true)
                .into(),
        );
        content.push(muted(format!("Expires {}", c.not_after.format("%d %b %Y"))).into());
    }
    let dialog = ContentDialog::new()
        .title("Is this a reissued certificate for a signing queue?")
        .primary_button_text("Review replacement")
        .close_button_text("Cancel")
        .is_primary_button_enabled(
            editable(s) && detection.is_some_and(|c| s.certificate.card(&c.sha256).is_some()),
        )
        .is_open(detection.is_some())
        .on_closed(cx.callback(|result: ContentDialogResult| {
            Msg::Certificate(Message::Answer(result == ContentDialogResult::Primary))
        }))
        .content(StackPanel::new().spacing(8.).children(content));
    Grid::new().width(0.).height(0.).content_dialog(dialog)
}

fn label(text: impl AsRef<str>) -> View {
    txt(text, 14.).is_text_selection_enabled(true).into()
}
fn cert_details(
    holder: &str,
    sha: &str,
    start: Option<DateTime<Utc>>,
    end: Option<DateTime<Utc>>,
) -> View {
    let mut detail = Vec::<View>::new();
    if !holder.is_empty() {
        detail.push(label(holder));
    }
    detail.push(
        txt(sha, 14.)
            .font_family("Consolas")
            .is_text_selection_enabled(true)
            .into(),
    );
    if let (Some(start), Some(end)) = (start, end) {
        detail.push(label(format!(
            "Valid from {} to {} UTC",
            start.format("%d %b %Y %H:%M"),
            end.format("%d %b %Y %H:%M")
        )));
    }
    StackPanel::new().spacing(3.).children(detail).into()
}

pub(crate) fn setup(s: &Console, cx: &ViewContext<Console>) -> View {
    let st = &s.certificate;
    let mut rows: Vec<View> = vec![bold("Queue certificate", 20.).into()];
    if let Some(binding) = &st.binding {
        rows.push(label(&binding.repo));
    }
    if let Some(p) = &st.policy {
        let matching = st.card(&p.certificate_sha256);
        let holder = if p.holder.is_empty() {
            matching.map_or("", |c| &c.holder)
        } else {
            &p.holder
        };
        rows.push(bold("Current certificate", 16.).into());
        rows.push(cert_details(
            holder,
            &p.certificate_sha256,
            p.not_before.or(matching.map(|c| c.not_before)),
            p.not_after.or(matching.map(|c| c.not_after)),
        ));
        if !p.local_policy_current {
            rows.push(label(
                "Update this checkout in Setup → Worker script updates.",
            ));
        }
        if !p.worker_issue.is_empty() {
            rows.push(label(&p.worker_issue));
        }
        if !p.certificate_repository.is_empty() {
            rows.push(label(format!(
                "Public certificate repository   {}",
                p.certificate_repository
            )));
            if !p.published {
                rows.push(label("Publication needs attention. Review the current certificate to complete publication."));
            }
        }
        if !p.can_write {
            rows.push(label(
                "A coordinator administrator can replace this certificate.",
            ));
        }
    } else if st.binding.is_none() {
        rows.push(label(
            "Connect a private coordinator in Setup → Register this worker.",
        ));
    }
    if !st.policy_error.is_empty() {
        rows.push(label(&st.policy_error));
    }
    rows.push(label(key_status(s).text()));
    if let Some(Err(e)) = st.current_snapshot() {
        rows.push(label(e));
    }
    if let Some(at) = st.checked {
        rows.push(
            muted(format!(
                "Last local check   {}",
                at.with_timezone(&chrono::Local).format("%H:%M:%S")
            ))
            .into(),
        );
    }
    rows.push(
        action("Check again", Message::Check, cx)
            .is_enabled(st.work.is_none() && !signing(s))
            .into(),
    );
    if !st.feedback.is_empty() {
        rows.push(label(&st.feedback));
    }
    if st.work.is_some() {
        rows.push(label(match st.work {
            Some(Work::Pick) => "Choosing a public certificate…",
            Some(Work::Review) => "Checking the queue and active releases…",
            _ => "Verifying the card and updating the queue certificate…",
        }));
    }

    if let Some(review) = &st.review {
        if let Some(c) = &st.proposed {
            rows.push(bold("Proposed certificate", 16.).into());
            rows.push(cert_details(
                &c.holder,
                &c.sha256,
                Some(c.not_before),
                Some(c.not_after),
            ));
        }
        rows.push(label(format!(
            "Publish the public certificate in {}",
            st.publication()
        )));
        rows.push(label(&review.message));
        for run in &review.active_runs {
            rows.push(
                action(
                    &format!("{} · {} · {}", run.repository, run.title, run.status),
                    Message::Link(run.url.clone()),
                    cx,
                )
                .style(ButtonStyle::TextLink)
                .automation_name(format!("Open {} run {}", run.repository, run.run_id))
                .into(),
            );
        }
        if !st.candidate_present() {
            rows.push(label(
                "Reconnect the key holding the reviewed certificate before confirming.",
            ));
        }
        if !review.can_apply || (!review.active_runs.is_empty() && !review.publishing_only) {
            rows.push(
                action("Recheck active releases", Message::Review, cx)
                    .is_enabled(can_review(s))
                    .into(),
            );
        } else {
            rows.push(
                action("Confirm queue certificate", Message::Apply, cx)
                    .style(ButtonStyle::Accent)
                    .is_enabled(can_review(s) && !st.scanning)
                    .into(),
            );
        }
        rows.push(
            action("Cancel", Message::Cancel, cx)
                .is_enabled(st.work.is_none())
                .into(),
        );
    } else if st.policy.as_ref().is_some_and(|p| p.can_write) {
        rows.push(bold("Replace certificate", 17.).into());
        for c in st.cards() {
            rows.push(
                action(
                    &format!("{} · {}", c.holder, short(&c.sha256)),
                    Message::Select(c.sha256.clone()),
                    cx,
                )
                .automation_name(format!("Select certificate {}", c.sha256))
                .is_enabled(editable(s))
                .into(),
            );
        }
        rows.push(
            action("Choose public certificate file…", Message::Pick, cx)
                .is_enabled(editable(s))
                .into(),
        );
        if let Some(c) = &st.proposed {
            rows.push(bold("Selected certificate", 15.).into());
            rows.push(cert_details(
                &c.holder,
                &c.sha256,
                Some(c.not_before),
                Some(c.not_after),
            ));
            if !st.candidate_present() {
                rows.push(label(
                    "Insert the key with this valid certificate to review its use for this queue.",
                ));
            }
            if st
                .policy
                .as_ref()
                .is_some_and(|p| p.certificate_repository.is_empty())
            {
                rows.push(
                    TextBox::new()
                        .header("Public certificate repository")
                        .text(&st.publication)
                        .placeholder_text("owner/public-repository")
                        .is_enabled(st.work.is_none())
                        .on_text_changed(cx.callback(|v: Rc<str>| {
                            Msg::Certificate(Message::Publication(v.to_string()))
                        }))
                        .into(),
                );
            }
            rows.push(
                horizontal()
                    .children((
                        action(
                            if st.feedback.is_empty() {
                                "Review replacement"
                            } else {
                                "Retry review"
                            },
                            Message::Review,
                            cx,
                        )
                        .style(ButtonStyle::Accent)
                        .is_enabled(can_review(s)),
                        action("Cancel", Message::Cancel, cx).is_enabled(st.work.is_none()),
                    ))
                    .into(),
            );
        }
    }
    card(StackPanel::new().spacing(8.).children(rows)).into()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_stalled_reader_expires_both_sidebar_readiness_and_the_replacement_candidate() {
        let mut state = State::new(true);
        state.proposed = state.cards().first().cloned();
        state.scanning = true;
        state.observed = Some(Instant::now());
        let status = |state: &State| {
            matches!(
                classify(
                    state.current_snapshot(),
                    state.policy.as_ref(),
                    true,
                    false,
                    Utc::now()
                ),
                Readiness::Ready(_)
            )
        };
        assert!(status(&state) && state.candidate_present());
        state.observed = Some(Instant::now() - CARD_MAX_AGE);
        assert!(!status(&state));
        assert!(!state.candidate_present());
    }

    #[test]
    fn presence_and_read_errors_are_distinct_from_an_empty_card() {
        let now = Utc::now();
        for (present, complete, expected) in [
            (false, true, Readiness::NoKey),
            (true, true, Readiness::Empty),
            (true, false, Readiness::Unreadable),
            (false, false, Readiness::Unreadable),
        ] {
            let snap = Ok(Snapshot {
                cards_present: present,
                complete,
                certs: vec![],
            });
            assert_eq!(classify(Some(&snap), None, false, false, now), expected);
        }
        assert_eq!(
            classify(
                Some(&Err("service offline".into())),
                None,
                false,
                false,
                now
            ),
            Readiness::Unreadable
        );
    }

    #[test]
    fn ready_requires_live_matching_valid_certificate_and_working_queue() {
        let now = Utc::now();
        let state = State::new(true);
        let snapshot = state.snapshot.as_ref();
        let mut p = state.policy.unwrap();
        assert_eq!(
            classify(snapshot, Some(&p), true, false, now),
            Readiness::Ready(&p.coordinator)
        );
        assert_eq!(
            classify(snapshot, Some(&p), false, false, now),
            Readiness::Offline
        );
        assert_eq!(
            classify(snapshot, Some(&p), true, true, now),
            Readiness::InUse
        );
        assert_eq!(
            classify(snapshot, Some(&p), true, false, p.not_after.unwrap()),
            Readiness::Expired
        );
        p.worker_registered = false;
        p.published = false;
        assert_eq!(
            classify(snapshot, Some(&p), true, false, now),
            Readiness::Unpublished
        );
        p.published = true;
        assert_eq!(
            classify(snapshot, Some(&p), true, false, now),
            Readiness::Setup
        );
        p.certificate_sha256 = "AB".repeat(32);
        assert_eq!(
            classify(snapshot, Some(&p), true, false, now),
            Readiness::Unknown
        );
    }
}

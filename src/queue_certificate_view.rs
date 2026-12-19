use super::*;
use crate::progress::Phase;
use crate::views::{bold, button, card, muted, txt};
use chrono::DateTime;
use windows_reactor::*;

#[derive(Debug, PartialEq)]
enum Readiness<'a> {
    Checking,
    NoKey,
    Empty,
    Mismatch,
    Partial,
    UnreadableCertificate,
    ReaderError,
    Unconfigured,
    Offline,
    Setup,
    Sync,
    Unpublished,
    Paused(&'static str),
    Delayed,
    Expired,
    NotYetValid,
    Ready(&'a str),
}

fn classify<'a>(
    snapshot: Option<&Result<Snapshot, String>>,
    policy: Option<&'a Policy>,
    online: bool,
    checks_paused: bool,
    now: DateTime<Utc>,
) -> Readiness<'a> {
    if checks_paused {
        return Readiness::Paused("Reader checks paused");
    }
    let Some(observation) = snapshot else {
        return Readiness::Checking;
    };
    let Ok(cards) = observation else {
        return Readiness::ReaderError;
    };
    if cards.certs.is_empty() {
        return if cards.issue.is_some() && cards.cards_present {
            Readiness::UnreadableCertificate
        } else if cards.issue.is_some() {
            Readiness::ReaderError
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
        return if cards.issue.is_some() {
            Readiness::Partial
        } else {
            Readiness::Mismatch
        };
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
    fn checks_paused(&self) -> bool {
        matches!(self, Self::Paused(_) | Self::Delayed)
    }

    fn text(&self) -> &str {
        match self {
            Self::Checking => "Checking key…",
            Self::NoKey => "No key detected",
            Self::Empty => "No signing certificate found",
            Self::Mismatch => "Queue certificate mismatch",
            Self::Partial => "Certificate check incomplete",
            Self::UnreadableCertificate => "Key detected · certificate unreadable",
            Self::ReaderError => "Smart-card reader unavailable",
            Self::Unconfigured => "Queue certificate unavailable",
            Self::Offline => "Certificate matched · queue offline",
            Self::Sync => "Certificate matched · update worker",
            Self::Unpublished => "Certificate publication pending",
            Self::Setup => "Certificate matched · check worker",
            Self::Paused(status) => status,
            Self::Delayed => "Still waiting for SignTool",
            Self::Expired => "Certificate expired",
            Self::NotYetValid => "Certificate not yet valid",
            Self::Ready(_) => "Ready to sign for queue",
        }
    }
}

// Several releases can be in flight. An attended local operation takes precedence over hosted work.
fn signing_status(phases: impl Iterator<Item = Phase>) -> Readiness<'static> {
    let phase = phases.max_by_key(|p| match p {
        Phase::Delayed => 8,
        Phase::Sign => 7,
        Phase::Ready | Phase::Recheck => 6,
        Phase::Prepare => 5,
        Phase::Stopping => 4,
        Phase::Queued => 3,
        Phase::Package | Phase::Verify | Phase::Publish | Phase::Return => 2,
        _ => 1,
    });
    match phase {
        Some(Phase::Delayed) => Readiness::Delayed,
        Some(Phase::Sign) => Readiness::Paused("SignTool is signing"),
        Some(Phase::Ready) => Readiness::Paused("Waiting for your file confirmation"),
        Some(Phase::Recheck) => Readiness::Paused("Worker is rechecking the release"),
        Some(Phase::Prepare) => Readiness::Paused("Worker is preparing the files"),
        Some(Phase::Queued) => Readiness::Paused("Awaiting signing worker"),
        Some(Phase::Stopping) => Readiness::Paused("Signing round is stopping"),
        Some(Phase::Package) => Readiness::Paused("GitHub is packaging the installer"),
        Some(Phase::Verify) => Readiness::Paused("GitHub is verifying the release"),
        Some(Phase::Publish) => Readiness::Paused("GitHub is publishing the release"),
        Some(Phase::Return) => Readiness::Paused("Returning signatures to GitHub"),
        Some(Phase::Dispatch | Phase::Validate) => {
            Readiness::Paused("GitHub is preparing the release")
        }
        _ => Readiness::Paused("Checking signing requests"),
    }
}

fn key_status(s: &Console) -> Readiness<'_> {
    if matches!(s.active, Some((backend::Mode::Sign, _))) {
        return signing_status(s.progress.values().filter_map(|p| p.active_phase()));
    }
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
pub(super) fn approval_issue(s: &Console) -> Option<&'static str> {
    Some(match key_status(s) {
        Readiness::Ready(_) => return None,
        Readiness::Checking => "Waiting for a fresh signing key check.",
        Readiness::NoKey => {
            "Insert the signing key, or reconnect with smart-card redirection enabled."
        }
        Readiness::Empty => "The card has no supported code-signing certificate.",
        Readiness::Mismatch => {
            "The certificate fingerprints read from the key differ from this queue’s fingerprint. Open Signing Key/Cert to compare them."
        }
        Readiness::Partial => {
            "The reader check was incomplete. Open Signing Key/Cert for the available certificates and Windows diagnostic."
        }
        Readiness::UnreadableCertificate => {
            "Windows detected a smart card but could not read its signing certificate. Open Signing Key/Cert for the reader diagnostic."
        }
        Readiness::ReaderError => {
            "Windows could not check for a signing key. Open Signing Key/Cert for the reader diagnostic."
        }
        Readiness::Expired | Readiness::NotYetValid => {
            "The detected signing certificate is outside its validity dates."
        }
        Readiness::Sync => "Update the worker to the current queue policy before approving.",
        Readiness::Unpublished => "Complete the queue's certificate publication before approving.",
        Readiness::Setup | Readiness::Unconfigured | Readiness::Offline => {
            "Open Signing Key/Cert to check the queue and worker before approving."
        }
        Readiness::Paused(_) | Readiness::Delayed => {
            "Wait for the active operation and the next reader check before approving."
        }
    })
}

fn short(value: &str) -> String {
    if hex(value, 64) {
        format!("{}…{}", &value[..8], &value[56..])
    } else {
        "Unavailable".into()
    }
}
pub(super) fn action(label: &str, msg: Message, cx: &ViewContext<Console>) -> Button {
    button(label, Msg::Certificate(msg), cx)
}
fn side_text(text: impl AsRef<str>) -> TextBlock {
    txt(text, 12.).foreground(Color::rgb(184, 205, 206))
}
fn side_link(label: &str, msg: Message, cx: &ViewContext<Console>) -> Button {
    action(label, msg, cx)
        .content(txt(label, 13.).foreground(Color::rgb(143, 229, 197)))
        .style(ButtonStyle::TextLink)
        .padding(Thickness::xy(0., 0.))
        .min_height(18.)
        .horizontal_alignment(HorizontalAlignment::Left)
}

// A current reader observation chooses the sidebar leaf. The queue can supply a separate
// expectation even when Windows could not read a certificate from any key.
fn sidebar_certificates(state: &State, in_use: bool) -> (Option<&CardCert>, Option<&Policy>) {
    let expected = state.policy.as_ref();
    let detected = if in_use {
        None
    } else {
        expected
            .and_then(|p| state.card(&p.certificate_sha256))
            .or_else(|| state.cards().first())
    };
    let other_expected = expected.filter(|p| {
        !detected.is_some_and(|c| c.sha256.eq_ignore_ascii_case(&p.certificate_sha256))
    });
    (detected, other_expected)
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
    if status == Readiness::Delayed {
        rows.push(side_text("Check the signing request in Waiting").into());
    } else if matches!(status, Readiness::Paused(text) if text != "Reader checks paused") {
        rows.push(side_text("Reader checks paused").into());
    } else if matches!(
        status,
        Readiness::UnreadableCertificate | Readiness::ReaderError | Readiness::Partial
    ) {
        rows.push(side_link("View reader diagnostic", Message::Details, cx).into());
    }
    let (detected, expected) = sidebar_certificates(state, status.checks_paused());
    if let Some(c) = detected {
        if !matches!(status, Readiness::Ready(_)) {
            rows.push(side_text("Detected on key").into());
        }
        rows.push(side_text(&c.holder).into());
        if matches!(status, Readiness::Mismatch | Readiness::Partial) {
            rows.push(
                side_link(&short(&c.sha256), Message::Ask(c.sha256.clone()), cx)
                    .is_enabled(editable(s))
                    .automation_name(format!("Review unknown certificate for {}", c.holder))
                    .into(),
            );
        } else {
            rows.push(side_text(short(&c.sha256)).into());
        }
        rows.push(side_text(format!("Expires {}", c.not_after.format("%d %b %Y"))).into());
        if state.cards().len() > 1 {
            rows.push(
                side_link(
                    &format!("View all {} certificates", state.cards().len()),
                    Message::Details,
                    cx,
                )
                .into(),
            );
        }
    }
    if let Some(p) = expected {
        rows.push(
            side_text(if state.policy_error.is_empty() {
                "Expected by queue"
            } else {
                "Last known queue expectation"
            })
            .into(),
        );
        if detected.is_none() && !p.holder.is_empty() {
            rows.push(side_text(&p.holder).into());
        }
        rows.push(side_text(short(&p.certificate_sha256)).into());
        if detected.is_none()
            && let Some(end) = p.not_after
        {
            rows.push(side_text(format!("Expires {}", end.format("%d %b %Y"))).into());
        }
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

pub(super) fn label(text: impl AsRef<str>) -> View {
    txt(text, 14.).is_text_selection_enabled(true).into()
}
pub(super) fn cert_details(
    holder: &str,
    sha: &str,
    start: Option<DateTime<Utc>>,
    end: Option<DateTime<Utc>>,
) -> View {
    let mut detail = Vec::<View>::new();
    if !holder.is_empty() {
        detail.push(label(holder));
    }
    detail.push(muted("SHA-256 fingerprint").into());
    detail.push(
        txt(sha, 14.)
            .font_family("Consolas")
            .is_text_selection_enabled(true)
            .into(),
    );
    if let Some(start) = start {
        detail.push(label(format!(
            "Valid from {}",
            start.format("%d %b %Y %H:%M UTC")
        )));
    }
    if let Some(end) = end {
        detail.push(label(format!(
            "Expires {}",
            end.format("%d %b %Y %H:%M UTC")
        )));
    }
    StackPanel::new().spacing(3.).children(detail).into()
}

fn queue_metadata_source(p: &Policy, matching: Option<&CardCert>) -> &'static str {
    if !p.certificate_repository.is_empty() {
        "Certificate details from the queue’s public certificate."
    } else if !p.holder.is_empty() || p.not_before.is_some() || p.not_after.is_some() {
        "Certificate details from the matching public certificate in the Windows certificate store."
    } else if matching.is_some() {
        "Certificate details from the matching certificate on the key."
    } else {
        "The queue specifies a fingerprint. The certificate holder and validity dates are unavailable."
    }
}

fn detected_certificates(st: &State, status: &Readiness, rows: &mut Vec<View>) {
    rows.push(bold("Detected on key", 16.).into());
    if status.checks_paused() {
        rows.push(label(
            "Reader checks are paused until this operation finishes.",
        ));
        return;
    }
    let cards = match st.current_snapshot() {
        Some(Ok(cards)) => cards,
        Some(Err(e)) => {
            rows.push(label(
                "Windows could not check for a signing key in this session.",
            ));
            rows.push(label(e));
            return;
        }
        None => {
            rows.push(label("Waiting for a current card check."));
            return;
        }
    };
    if let Some(issue) = &cards.issue {
        if *status == Readiness::UnreadableCertificate {
            rows.push(label(
                "Windows detected a smart card. Its signing certificate could not be read.",
            ));
        } else if *status == Readiness::ReaderError {
            rows.push(label(
                "Windows could not confirm whether a smart card is present.",
            ));
        }
        rows.push(label(issue));
    } else if cards.certs.is_empty() {
        rows.push(label(if cards.cards_present {
            "The card has no supported RSA code-signing certificate."
        } else {
            "Windows detected no card in this session."
        }));
    }
    for c in &cards.certs {
        rows.push(cert_details(
            &c.holder,
            &c.sha256,
            Some(c.not_before),
            Some(c.not_after),
        ));
        if let Some(p) = &st.policy {
            let matched = p.certificate_sha256.eq_ignore_ascii_case(&c.sha256);
            rows.push(label(match (st.policy_error.is_empty(), matched) {
                (true, true) => "Fingerprint matches the queue.",
                (true, false) => "Fingerprint differs from the queue.",
                (false, true) => "Fingerprint matches the last known queue expectation.",
                (false, false) => "Fingerprint differs from the last known queue expectation.",
            }));
        }
    }
}

pub(crate) fn setup(s: &Console, cx: &ViewContext<Console>) -> View {
    let st = &s.certificate;
    let status = key_status(s);
    let mut rows: Vec<View> = vec![bold("Queue certificate", 20.).into()];
    if let Some(binding) = &st.binding {
        rows.push(label(&binding.repo));
    }
    rows.push(label(status.text()));
    rows.push(
        bold(
            if st.policy.is_some() && !st.policy_error.is_empty() {
                "Last known queue expectation"
            } else {
                "Expected by queue"
            },
            16.,
        )
        .into(),
    );
    if let Some(p) = &st.policy {
        let matching = if status.checks_paused() {
            None
        } else {
            st.card(&p.certificate_sha256)
        };
        let holder = if p.holder.is_empty() {
            matching.map_or("", |c| &c.holder)
        } else {
            &p.holder
        };
        rows.push(cert_details(
            holder,
            &p.certificate_sha256,
            p.not_before.or(matching.map(|c| c.not_before)),
            p.not_after.or(matching.map(|c| c.not_after)),
        ));
        rows.push(muted(queue_metadata_source(p, matching)).into());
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
    } else if st.policy_error.is_empty() {
        rows.push(label("Reading the expected fingerprint from the queue…"));
    }
    if !st.policy_error.is_empty() {
        rows.push(label(&st.policy_error));
    }
    detected_certificates(st, &status, &mut rows);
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
            Some(Work::Review) => "Checking selected queues and their active releases…",
            _ => "Verifying the card and publishing the reviewed queue certificates…",
        }));
    }

    if !s.queues.profiles().is_empty() {
        rows.push(bold("Renew queue certificates", 17.).into());
        if st.proposed.is_none() {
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
        }
        if let Some(c) = &st.proposed {
            rows.push(bold("Proposed certificate", 16.).into());
            rows.push(cert_details(
                &c.holder,
                &c.sha256,
                Some(c.not_before),
                Some(c.not_after),
            ));
            renewal::view(s, cx, &mut rows);
        }
    }
    card(StackPanel::new().spacing(8.).children(rows)).into()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn queued_and_hosted_rounds_keep_the_key_unchecked_until_a_local_signing_phase() {
        let mut release = crate::model::sample(Utc::now()).0.remove(0);
        release.is_tag = true;
        let mut progress = crate::progress::State::new(&release, Utc::now());
        let mut update = progress.demo_next(&release);
        update.phase = Phase::Queued;
        assert!(progress.apply(&release, &update));
        assert!(progress.current("local").starts_with("4/"));
        let status = signing_status(progress.active_phase().into_iter());
        assert!(status.checks_paused());
        assert_eq!(status.text(), "Awaiting signing worker");
        assert_eq!(
            signing_status([Phase::Package].into_iter()).text(),
            "GitHub is packaging the installer"
        );
        assert_eq!(
            signing_status([Phase::Sign, Phase::Package, Phase::Queued].into_iter()).text(),
            "SignTool is signing"
        );
        assert_eq!(
            signing_status([Phase::Delayed, Phase::Queued].into_iter()),
            Readiness::Delayed
        );
    }

    #[test]
    fn switching_demo_queues_rechecks_the_same_card_against_the_chosen_queue() {
        let queues = crate::queues::State::demo();
        let second = Binding::from_profile(&queues.profiles()[1]);
        let mut state = State::new(true);
        state.reset();
        state.policy = Some(renewal::demo_policy(&second));
        assert_eq!(state.policy.as_ref().unwrap().coordinator, second.repo);
        assert_eq!(
            classify(
                state.current_snapshot(),
                state.policy.as_ref(),
                true,
                false,
                Utc::now()
            ),
            Readiness::Mismatch
        );
        state.policy = Some(renewal::demo_policy(&Binding::from_profile(
            &queues.profiles()[0],
        )));
        assert_eq!(
            classify(
                state.current_snapshot(),
                state.policy.as_ref(),
                true,
                false,
                Utc::now()
            ),
            Readiness::Ready(&queues.profiles()[0].coordinator)
        );
    }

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
            (true, false, Readiness::UnreadableCertificate),
            (false, false, Readiness::ReaderError),
        ] {
            let snap = Ok(Snapshot {
                cards_present: present,
                issue: (!complete).then(|| "The reader could not finish the scan.".into()),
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
            Readiness::ReaderError
        );
    }

    #[test]
    fn a_present_card_with_provider_error_keeps_its_windows_diagnostic_and_queue_expectation() {
        let mut state = State::new(true);
        let detail = "Forwarded smart card · provider returned 0x80090009";
        state.snapshot = Some(Ok(Snapshot {
            cards_present: true,
            certs: vec![],
            issue: Some(detail.into()),
        }));
        let state_now = classify(
            state.current_snapshot(),
            state.policy.as_ref(),
            true,
            false,
            Utc::now(),
        );
        assert_eq!(state_now.text(), "Key detected · certificate unreadable");
        let (detected, expected) = sidebar_certificates(&state, false);
        assert!(detected.is_none());
        assert!(expected.is_some());
        assert_eq!(
            state
                .current_snapshot()
                .unwrap()
                .as_ref()
                .unwrap()
                .issue
                .as_deref(),
            Some(detail)
        );
        assert_ne!(Readiness::Mismatch.text(), state_now.text());
        assert_ne!(Readiness::ReaderError.text(), state_now.text());
    }

    #[test]
    fn mismatched_key_and_expected_queue_keep_independent_identities_and_dates() {
        let mut st = State::new(true);
        let mut other = demo_cert();
        other.sha256 = "CD".repeat(32);
        other.holder = "Replacement fixture".into();
        other.not_after += CalendarDuration::days(100);
        let expected = st.policy.as_ref().unwrap().clone();
        let snap = st.snapshot.as_mut().unwrap().as_mut().unwrap();
        let matched = snap.certs[0].clone();
        snap.certs = vec![other.clone()];
        snap.issue = Some("Other reader unavailable".into());
        assert_eq!(
            classify(
                st.current_snapshot(),
                st.policy.as_ref(),
                true,
                false,
                Utc::now()
            ),
            Readiness::Partial
        );
        let (detected, queue) = sidebar_certificates(&st, false);
        assert_eq!(detected.unwrap().holder, other.holder);
        assert_eq!(detected.unwrap().not_after, other.not_after);
        assert_eq!(
            queue.unwrap().certificate_sha256,
            expected.certificate_sha256
        );
        assert_eq!(queue.unwrap().not_after, expected.not_after);

        // Prefer the matching cert for the sidebar even if another card is listed first.
        st.snapshot
            .as_mut()
            .unwrap()
            .as_mut()
            .unwrap()
            .certs
            .push(matched.clone());
        let (detected, queue) = sidebar_certificates(&st, false);
        assert_eq!(detected.unwrap().sha256, matched.sha256);
        assert!(queue.is_none());
        assert_eq!(st.cards().len(), 2);
    }

    #[test]
    fn unreadable_or_stale_scan_only_offers_labelled_queue_metadata() {
        let mut st = State::new(true);
        st.policy.as_mut().unwrap().certificate_repository.clear();
        let (detected, queue) = sidebar_certificates(&st, true);
        assert!(detected.is_none());
        assert!(queue.is_some());
        st.observed = Some(Instant::now() - CARD_MAX_AGE);
        assert!(sidebar_certificates(&st, false).0.is_none());
        st.snapshot = Some(Err("Reader unavailable".into()));
        st.observed = Some(Instant::now());
        let (detected, queue) = sidebar_certificates(&st, false);
        assert!(detected.is_none());
        let policy = queue.unwrap();
        assert!(!policy.holder.is_empty() && policy.not_after.is_some());
        assert!(queue_metadata_source(policy, None).contains("Windows certificate store"));
        let mut fingerprint_only = policy.clone();
        fingerprint_only.holder.clear();
        fingerprint_only.not_before = None;
        fingerprint_only.not_after = None;
        assert!(queue_metadata_source(&fingerprint_only, None).contains("unavailable"));
        assert!(
            queue_metadata_source(&fingerprint_only, Some(&demo_cert())).contains("on the key")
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
            Readiness::Paused("Reader checks paused")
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
            Readiness::Mismatch
        );
    }
}

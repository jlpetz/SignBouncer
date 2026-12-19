use super::*;
use std::collections::HashSet;

#[derive(Clone)]
pub(crate) enum Message {
    Target(String, bool),
    Destination(String, String),
    Review,
    Reviewed(u64, Vec<Row>),
    Confirm(u64, Vec<String>),
    Finished(u64, String, Result<(Policy, String), Failure>),
}

#[derive(Clone)]
pub(crate) enum Failure {
    Key(String),
    Queue(String),
}

#[derive(Clone)]
pub(crate) struct Row {
    binding: Binding,
    selected: bool,
    destination: String,
    policy: Option<Policy>,
    review: Option<Review>,
    issue: String,
    outcome: String,
    published: bool,
}

impl Row {
    fn new(binding: Binding, selected: bool, policy: Option<Policy>) -> Self {
        let destination = policy
            .as_ref()
            .map(|p| p.certificate_repository.clone())
            .unwrap_or_default();
        Self {
            binding,
            selected,
            destination,
            policy,
            review: None,
            issue: String::new(),
            outcome: String::new(),
            published: false,
        }
    }

    fn eligible(&self) -> bool {
        self.selected
            && !self.published
            && self.issue.is_empty()
            && self.review.as_ref().is_some_and(|r| {
                r.can_apply && r.policy.can_write && (r.active_runs.is_empty() || r.publishing_only)
            })
    }

    fn review(&mut self, cert: &CardCert, demo: bool) -> Result<(), String> {
        let policy = status(&self.binding, demo)?;
        let expected_destination = policy.certificate_repository.clone();
        self.policy = Some(policy.clone());
        if !policy.certificate_repository.is_empty() {
            self.destination.clone_from(&policy.certificate_repository);
        }
        if !policy.can_write {
            return Err("This GitHub login has read-only access to the private queue.".into());
        }
        if !onboarding::valid_repo(&self.destination) {
            return Err(
                "Enter the public certificate repository for this queue and review again.".into(),
            );
        }
        let review: Review = if demo {
            let unchanged = policy.published && policy.certificate_sha256 == cert.sha256;
            Review {
                policy,
                coordinator_head: "a".repeat(40),
                projects_sha: "b".repeat(40),
                publication_sha: "c".repeat(40),
                active_runs: Vec::new(),
                can_apply: !unchanged,
                publishing_only: false,
                message: if unchanged {
                    "Already active and published."
                } else {
                    "Ready for replacement."
                }
                .into(),
            }
        } else {
            let args = self.payload("review-certificate", cert);
            request(args)?
        };
        review.check(&self.binding.repo)?;
        if review.policy.certificate_repository != expected_destination
            || (!review.policy.certificate_repository.is_empty()
                && review.policy.certificate_repository != self.destination)
        {
            return Err("The public destination changed. Review this queue again.".into());
        }
        self.policy = Some(review.policy.clone());
        self.review = Some(review);
        Ok(())
    }

    fn apply_payload(&self, cert: &CardCert) -> Option<Value> {
        let review = self.review.as_ref().filter(|_| self.eligible())?;
        let mut args = self.payload("replace-certificate", cert);
        args["policySha"] = review.policy.policy_sha.clone().into();
        args["projectsSha"] = review.projects_sha.clone().into();
        args["publicationSha"] = review.publication_sha.clone().into();
        args["coordinatorHead"] = review.coordinator_head.clone().into();
        Some(args)
    }

    fn payload(&self, action: &str, cert: &CardCert) -> Value {
        let mut args = self.binding.payload(action);
        args["derBase64"] = cert.der_base64.clone().into();
        args["sha256"] = cert.sha256.clone().into();
        args["certificateRepository"] = self.destination.clone().into();
        args
    }

    fn apply(&self, cert: &CardCert, demo: bool) -> Result<(Policy, String), Failure> {
        let Some(args) = self.apply_payload(cert) else {
            return Err(Failure::Queue(
                "Review this queue again before confirming.".into(),
            ));
        };
        if demo {
            let mut policy = self
                .policy
                .clone()
                .ok_or_else(|| Failure::Queue("Demo queue unavailable.".into()))?;
            policy.certificate_sha256.clone_from(&cert.sha256);
            policy.holder.clone_from(&cert.holder);
            policy.not_before = Some(cert.not_before);
            policy.not_after = Some(cert.not_after);
            policy.certificate_repository.clone_from(&self.destination);
            policy.published = true;
            return Ok((policy, "Demo queue certificate updated.".into()));
        }
        self.binding.verify().map_err(Failure::Queue)?;
        confirm_card(cert).map_err(Failure::Key)?;
        apply_reviewed(args, cert, &self.binding.repo).map_err(Failure::Queue)
    }
}

fn policy_destination(row: &Row) -> &str {
    row.policy
        .as_ref()
        .map(|p| p.certificate_repository.as_str())
        .unwrap_or_default()
}

#[derive(Default)]
pub(super) struct Batch {
    rows: Vec<Row>,
    checked: bool,
    // Only these explicit, reviewed bindings can be dispatched. One PC uses the card for one queue at a time.
    remaining: std::collections::VecDeque<String>,
    in_progress: Option<String>,
    generation: u64,
}

impl Batch {
    pub(super) fn invalidate_queue(&mut self, id: &str) {
        if let Some(row) = self
            .rows
            .iter_mut()
            .find(|r| r.binding.repo == id && r.selected && r.review.is_some())
        {
            row.review = None;
            row.issue = "The queue policy changed. Review this queue again.".into();
        }
    }
    pub(super) fn invalidate(&mut self) {
        if self.in_progress.is_some() {
            return;
        }
        self.checked = false;
        for row in &mut self.rows {
            row.review = None;
            row.issue.clear();
        }
    }

    pub(super) fn allows_link(&self, url: &str) -> bool {
        self.rows
            .iter()
            .filter_map(|r| r.review.as_ref())
            .any(|r| r.active_runs.iter().any(|run| run.url == url))
    }

    fn skip_remaining(&mut self) -> Vec<String> {
        let skipped: Vec<_> = self.remaining.drain(..).collect();
        for id in &skipped {
            if let Some(row) = self.rows.iter_mut().find(|r| &r.binding.repo == id) {
                row.outcome =
                    "Skipped. Reconnect the reviewed certificate and review again.".into();
                row.review = None;
            }
        }
        skipped
    }
    fn confirmed(&self) -> Vec<String> {
        if !self.checked {
            return Vec::new();
        }
        self.rows
            .iter()
            .filter(|row| row.eligible())
            .map(|row| row.binding.repo.clone())
            .collect()
    }
}

pub(super) fn demo_policy(binding: &Binding) -> Policy {
    let cert = demo_cert();
    let example = binding.repo.ends_with("/signing");
    let repository = format!("{}-certificates", binding.repo);
    Policy {
        coordinator: binding.repo.clone(),
        policy_sha: "a".repeat(40),
        certificate_sha256: if example {
            cert.sha256
        } else {
            "E7".repeat(32)
        },
        certificate_repository: repository,
        holder: if example {
            cert.holder
        } else {
            "Northstar Release Engineering".into()
        },
        not_before: Some(cert.not_before),
        not_after: Some(cert.not_after),
        can_write: true,
        published: true,
        local_policy_current: true,
        tools_ready: true,
        worker_registered: true,
        worker_issue: String::new(),
    }
}

pub(super) fn status(binding: &Binding, demo: bool) -> Result<Policy, String> {
    if demo {
        return Ok(demo_policy(binding));
    }
    binding.verify()?;
    let policy: Policy = request(binding.payload("certificate-status"))?;
    policy.check(&binding.repo)?;
    Ok(policy)
}

pub(super) fn select(s: &mut Console, cert: CardCert) {
    s.certificate.clear_form();
    s.certificate.proposed = Some(cert);
    let active = s.queues.active().map(|p| p.coordinator.as_str());
    s.certificate.renewal.rows = s
        .queues
        .profiles()
        .iter()
        .filter(|p| !p.coordinator.is_empty())
        .map(|p| {
            let binding = Binding::from_profile(p);
            let current = active == Some(p.coordinator.as_str());
            let policy = s
                .certificate
                .policy
                .as_ref()
                .filter(|x| x.coordinator == p.coordinator)
                .cloned();
            Row::new(binding, current, policy)
        })
        .collect();
}

fn verified_profile(s: &Console, binding: &Binding) -> Result<(), String> {
    let p = s
        .queues
        .profiles()
        .iter()
        .find(|p| Binding::from_profile(p) == *binding)
        .ok_or("This saved queue changed. Select the certificate and review again.")?;
    s.queues.verified(p, s.demo)
}

fn check_rows(rows: &mut [Row], cert: &CardCert, demo: bool) {
    for row in rows.iter_mut().filter(|r| r.selected && !r.published) {
        if !row.issue.is_empty() {
            continue;
        }
        if let Err(e) = row.review(cert, demo) {
            row.issue = e;
        }
    }
    check_destinations(rows);
}

fn check_destinations(rows: &mut [Row]) {
    let mut seen = HashSet::new();
    let mut conflicts = HashSet::new();
    for row in rows
        .iter()
        .filter(|r| r.selected && onboarding::valid_repo(&r.destination))
    {
        let id = row.destination.to_ascii_lowercase();
        if !seen.insert(id.clone()) {
            conflicts.insert(id);
        }
    }
    for row in rows
        .iter_mut()
        .filter(|r| r.selected && conflicts.contains(&r.destination.to_ascii_lowercase()))
    {
        row.issue = "Two selected queues use this public location. Choose a separate repository for each queue.".into();
    }
}

fn next(s: &mut Console, cx: &ComponentContext<Console>) {
    let Some(id) = s.certificate.renewal.remaining.pop_front() else {
        s.certificate.work = None;
        s.certificate.renewal.in_progress = None;
        s.certificate.renewal.checked = false;
        load(s, cx, true);
        scan(s, cx);
        s.schedule(cx);
        return;
    };
    let row = s
        .certificate
        .renewal
        .rows
        .iter()
        .find(|r| r.binding.repo == id)
        .cloned();
    let cert = s.certificate.proposed.clone();
    let generation = s.certificate.renewal.generation;
    let demo = s.demo;
    s.certificate.renewal.in_progress = Some(id.clone());
    let verified = row.as_ref().map_or_else(
        || Err("The selected queue changed.".into()),
        |r| verified_profile(s, &r.binding),
    );
    cx.spawn_background(move |_| {
        let result = match (row, cert, verified) {
            (_, _, Err(e)) => Err(Failure::Queue(e)),
            (Some(row), Some(cert), Ok(())) => row.apply(&cert, demo),
            _ => Err(Failure::Queue(
                "Select the certificate and review again.".into(),
            )),
        };
        Msg::Certificate(super::Message::Renewal(Message::Finished(
            generation, id, result,
        )))
    });
}

pub(super) fn update(s: &mut Console, msg: Message, cx: &ComponentContext<Console>) {
    match msg {
        Message::Target(id, selected) if editable(s) => {
            let batch = &mut s.certificate.renewal;
            if let Some(r) = batch
                .rows
                .iter_mut()
                .find(|r| r.binding.repo == id && !r.published)
                && r.selected != selected
            {
                r.selected = selected;
                batch.invalidate();
            }
        }
        Message::Destination(id, text) if editable(s) => {
            let batch = &mut s.certificate.renewal;
            if let Some(r) = batch.rows.iter_mut().find(|r| {
                r.binding.repo == id
                    && !r.published
                    && r.selected
                    && policy_destination(r).is_empty()
            }) && r.destination != text
            {
                r.destination = text;
                batch.invalidate();
            }
        }
        Message::Review if editable(s) && s.certificate.candidate_present() => {
            let mut rows = s.certificate.renewal.rows.clone();
            if !rows.iter().any(|r| r.selected && !r.published) {
                return;
            }
            let Some(cert) = s.certificate.proposed.clone() else {
                return;
            };
            for row in rows.iter_mut().filter(|r| r.selected && !r.published) {
                row.review = None;
                row.issue = verified_profile(s, &row.binding).err().unwrap_or_default();
                row.outcome.clear();
            }
            s.certificate.generation += 1;
            let token = s.certificate.generation;
            s.certificate.renewal.generation = token;
            s.certificate.work = Some(Work::Review);
            s.certificate.read_for = None;
            let demo = s.demo;
            cx.spawn_background(move |_| {
                check_rows(&mut rows, &cert, demo);
                Msg::Certificate(super::Message::Renewal(Message::Reviewed(token, rows)))
            });
        }
        Message::Reviewed(token, rows)
            if s.certificate.work == Some(Work::Review)
                && token == s.certificate.renewal.generation =>
        {
            s.certificate.work = None;
            s.certificate.renewal.rows = rows;
            s.certificate.renewal.checked = true;
            s.schedule(cx);
        }
        Message::Confirm(generation, displayed)
            if editable(s) && !s.certificate.scanning && s.certificate.candidate_present() =>
        {
            let eligible = s.certificate.renewal.confirmed();
            if generation != s.certificate.renewal.generation
                || eligible != displayed
                || eligible.is_empty()
            {
                return;
            }
            s.certificate.work = Some(Work::Apply);
            s.certificate.read_for = None;
            s.certificate.renewal.remaining = eligible.into();
            next(s, cx);
        }
        Message::Finished(token, id, result)
            if s.certificate.saving()
                && token == s.certificate.renewal.generation
                && s.certificate.renewal.in_progress.as_ref() == Some(&id) =>
        {
            let key_removed = matches!(result, Err(Failure::Key(_)));
            let Some(row) = s
                .certificate
                .renewal
                .rows
                .iter_mut()
                .find(|r| r.binding.repo == id)
            else {
                return;
            };
            row.outcome = match result {
                Ok((p, msg)) => {
                    row.published = true;
                    row.selected = false;
                    row.policy = Some(p.clone());
                    if s.certificate.binding.as_ref() == Some(&row.binding) {
                        s.certificate.policy = Some(p);
                    }
                    msg
                }
                Err(Failure::Queue(e) | Failure::Key(e)) => format!("Review required. {e}"),
            };
            row.review = None;
            let message = format!("Queue certificate · {id} · {}", row.outcome);
            s.trace_queue(&id, None, Utc::now(), None, message);
            if key_removed {
                for pending in s.certificate.renewal.skip_remaining() {
                    s.trace_queue(
                        &pending,
                        None,
                        Utc::now(),
                        None,
                        format!("Queue certificate · {pending} · Skipped after card check."),
                    );
                }
            }
            next(s, cx);
        }
        _ => {}
    }
}

#[path = "certificate_renewal_view.rs"]
mod controls;
pub(super) use controls::view;

#[cfg(test)]
mod tests {
    use super::*;

    fn row(name: &str) -> Row {
        let binding = Binding {
            repo: format!("fixture/{name}"),
            checkout: format!(r"C:\Workers\{name}"),
            worker: "TEST-PC".into(),
        };
        Row::new(binding, true, None)
    }

    #[test]
    fn confirmed_queues_have_independent_checkout_destination_and_revision_bindings() {
        let cert = demo_cert();
        let mut batch = Batch {
            rows: vec![row("signing"), row("alternate"), row("isolated")],
            ..Default::default()
        };
        check_rows(&mut batch.rows, &cert, true);
        assert!(batch.confirmed().is_empty());
        batch.checked = true;
        assert_eq!(batch.confirmed(), ["fixture/alternate", "fixture/isolated"]);
        batch.rows[1].review.as_mut().unwrap().projects_sha = "7".repeat(40);
        let first = batch.rows[1].apply_payload(&cert).unwrap();
        let second = batch.rows[2].apply_payload(&cert).unwrap();
        assert_eq!(first["coordinator"], "fixture/alternate");
        assert_eq!(first["checkout"], r"C:\Workers\alternate");
        assert_eq!(
            first["certificateRepository"],
            "fixture/alternate-certificates"
        );
        assert_eq!(first["projectsSha"], "7".repeat(40));
        assert_eq!(second["projectsSha"], "b".repeat(40));
        batch.rows[1].review.as_mut().unwrap().policy.can_write = false;
        assert_eq!(batch.confirmed(), ["fixture/isolated"]);
        batch.rows[2].published = true;
        assert!(batch.confirmed().is_empty());
        assert!(batch.rows[2].apply_payload(&cert).is_none());
    }

    #[test]
    fn duplicate_public_destinations_block_only_colliding_selected_queues() {
        let cert = demo_cert();
        let mut batch = Batch {
            rows: vec![row("one"), row("two"), row("three"), row("four")],
            checked: true,
            ..Default::default()
        };
        check_rows(&mut batch.rows, &cert, true);
        batch.rows[0].destination = "Team/Certs".into();
        batch.rows[1].destination = "team/certs".into();
        batch.rows[2].selected = false;
        batch.rows[2].destination = "Team/Certs".into();
        check_destinations(&mut batch.rows);
        assert_eq!(batch.confirmed(), ["fixture/four"]);
        assert!(batch.rows[..2].iter().all(|r| r.issue.contains("separate")));
        batch.invalidate_queue("fixture/four");
        assert!(batch.confirmed().is_empty());
        assert!(batch.rows[3].review.is_none());
    }

    #[test]
    fn removing_the_key_skips_only_outstanding_queues_and_requires_fresh_review() {
        let mut batch = Batch {
            rows: vec![row("one"), row("two"), row("three")],
            checked: true,
            ..Default::default()
        };
        check_rows(&mut batch.rows, &demo_cert(), true);
        batch.rows[0].outcome = "Published".into();
        batch.rows[0].published = true;
        batch.rows[1].outcome = "Key absent".into();
        batch.remaining.push_back("fixture/three".into());
        assert_eq!(batch.skip_remaining(), ["fixture/three"]);
        assert_eq!(batch.rows[0].outcome, "Published");
        assert_eq!(batch.rows[1].outcome, "Key absent");
        assert!(batch.rows[2].outcome.starts_with("Skipped"));
        assert!(batch.rows[2].apply_payload(&demo_cert()).is_none());
    }
}

use crate::backend::{self, Job, Mode};
use crate::model::{Event, Identity, Release};
use crate::queues::Profile;
use crate::review_link::Target;
use crate::{Console, Msg, Page};
use chrono::{DateTime, Utc};
use std::collections::BTreeMap;
use std::sync::Arc;
use std::time::{Duration, Instant};
use windows_reactor::{ComponentContext, ComponentTimer};

#[derive(Clone)]
pub(super) enum Message {
    Tick,
    Loaded(String, u64, Result<Vec<Release>, String>),
    Project(String, Identity),
    ChangesResolved(Arc<ChangesLookup>, String),
}

pub(super) struct ChangesLookup {
    queue: String,
    id: Identity,
    target: Target,
}

struct Reader {
    job: Arc<Job>,
    generation: u64,
    started: Instant,
}

impl Drop for Reader {
    fn drop(&mut self) {
        self.job.stop();
    }
}

#[derive(Default)]
pub(super) struct Snapshot {
    pub releases: Vec<Release>,
    pub error: Option<String>,
    pub checked: bool,
}

struct Group {
    profile: Profile,
    snapshot: Snapshot,
    requested: bool,
    reader: Option<Reader>,
}

#[derive(Default)]
pub(super) struct State {
    groups: BTreeMap<String, Group>,
    generation: u64,
    timer: Option<ComponentTimer>,
    opening_changes: Option<Arc<ChangesLookup>>,
}

pub(super) fn active(s: &Console) -> &str {
    s.queues.active().map_or("", |p| &p.coordinator)
}

pub(super) fn is_active(s: &Console, name: &str) -> bool {
    s.queues.active_for(name).is_some()
}

// A queue-name match includes every release in that section; otherwise filter the release fields.
pub(super) fn queue_query<'a>(query: &'a str, name: &str) -> &'a str {
    if name
        .to_ascii_lowercase()
        .contains(&query.trim().to_ascii_lowercase())
    {
        ""
    } else {
        query
    }
}

impl State {
    pub(super) fn opening_changes(&self, queue: &str, id: &Identity) -> bool {
        self.opening_changes
            .as_ref()
            .is_some_and(|r| r.queue == queue && r.id == *id)
    }

    pub(super) fn cancel_link(&mut self) {
        self.opening_changes = None;
    }

    fn finish_link(&mut self, request: &Arc<ChangesLookup>) -> bool {
        self.opening_changes
            .take_if(|pending| Arc::ptr_eq(pending, request))
            .is_some()
    }

    // Keep a request paired with its coordinator even when two queues contain the same source attempt.
    pub(super) fn inactive_releases(&self, query: &str) -> Vec<(&str, &Release)> {
        let mut rows = Vec::new();
        for g in self.groups.values() {
            let queue = g.profile.coordinator.as_str();
            let filter = crate::release_filter::Filter::new(queue_query(query, queue));
            rows.extend(
                g.snapshot
                    .releases
                    .iter()
                    .filter(|r| filter.matches_release(r))
                    .map(|r| (queue, r)),
            );
        }
        rows.sort_by(|(qa, a), (qb, b)| release_order(a, b).then_with(|| qa.cmp(qb)));
        rows
    }

    pub(super) fn snapshot(&self, name: &str) -> Option<&Snapshot> {
        self.groups
            .get(&name.to_ascii_lowercase())
            .map(|g| &g.snapshot)
    }

    fn reconcile(&mut self, profiles: &[Profile], active: &str) {
        self.groups.retain(|_, g| {
            profiles.iter().any(|p| {
                !p.coordinator.eq_ignore_ascii_case(active)
                    && p.coordinator.eq_ignore_ascii_case(&g.profile.coordinator)
                    && p.config == g.profile.config
            })
        });
        for p in profiles {
            if p.coordinator.is_empty() || p.coordinator.eq_ignore_ascii_case(active) {
                continue;
            }
            self.groups
                .entry(p.coordinator.to_ascii_lowercase())
                .or_insert_with(|| Group {
                    profile: p.clone(),
                    snapshot: Snapshot::default(),
                    requested: true,
                    reader: None,
                });
        }
    }

    fn accept(&mut self, name: &str, generation: u64, result: Result<Vec<Release>, String>) {
        let Some(g) = self.groups.get_mut(name) else {
            return;
        };
        if g.reader.as_ref().map(|r| r.generation) != Some(generation) {
            return;
        }
        g.reader = None;
        g.snapshot.checked = true;
        match result {
            Ok(releases) => {
                g.snapshot.releases = releases;
                g.snapshot.error = None;
            }
            Err(e) => {
                g.snapshot.releases.clear();
                g.snapshot.error = Some(e);
            }
        }
    }
}

pub(super) fn profiles_changed(s: &mut Console, cx: &ComponentContext<Console>) {
    let active = active(s).to_owned();
    s.waiting_queues.reconcile(s.queues.profiles(), &active);
    if s.demo {
        for group in s
            .waiting_queues
            .groups
            .values_mut()
            .filter(|g| !g.snapshot.checked)
        {
            group.snapshot.releases = demo_releases(&group.profile.coordinator, Utc::now());
            group.snapshot.checked = true;
        }
        return;
    }
    if s.listening {
        dispatch(s, cx);
    }
    schedule(s, cx);
}

pub(super) fn refresh(s: &mut Console, cx: &ComponentContext<Console>) {
    if s.demo {
        return;
    }
    for group in s.waiting_queues.groups.values_mut() {
        if group.reader.is_none() {
            group.requested = true;
        }
    }
    dispatch(s, cx);
    schedule(s, cx);
}

pub(super) fn pause(s: &mut Console) {
    for group in s.waiting_queues.groups.values_mut() {
        group.requested = false;
        group.reader = None;
    }
    s.waiting_queues.timer = None;
}

fn schedule(s: &mut Console, cx: &ComponentContext<Console>) {
    let state = &mut s.waiting_queues;
    // A manual refresh while paused still gets timeout protection.
    if !s.demo
        && !state.groups.is_empty()
        && state.timer.is_none()
        && (s.listening || state.groups.values().any(|g| g.reader.is_some()))
    {
        state.timer =
            Some(cx.set_timeout(Duration::from_secs(30), Msg::WaitingQueues(Message::Tick)));
    }
}

fn dispatch(s: &mut Console, cx: &ComponentContext<Console>) {
    let state = &mut s.waiting_queues;
    let busy = state.groups.values().filter(|g| g.reader.is_some()).count();
    // Bound PowerShell and GitHub concurrency even when a host has many saved queues.
    for (key, group) in state
        .groups
        .iter_mut()
        .filter(|(_, g)| g.requested && g.reader.is_none())
        .take(2usize.saturating_sub(busy))
    {
        group.requested = false;
        let job = match Job::new() {
            Ok(job) => job,
            Err(e) => {
                group.snapshot = Snapshot {
                    checked: true,
                    error: Some(e),
                    ..Default::default()
                };
                continue;
            }
        };
        state.generation += 1;
        let generation = state.generation;
        group.reader = Some(Reader {
            job: Arc::clone(&job),
            generation,
            started: Instant::now(),
        });
        let profile = group.profile.clone();
        let key = key.clone();
        cx.spawn_background(move |_| {
            let mut releases = Vec::new();
            let result = backend::run(
                Mode::Queue,
                &profile.config,
                &profile.coordinator,
                &[],
                &job,
                |e| {
                    if let Event::Item(item) = e {
                        releases.push(*item);
                    }
                },
            );
            sort_releases(&mut releases);
            let mut seen = std::collections::HashSet::new();
            releases.retain(|r| seen.insert(r.identity()));
            Msg::WaitingQueues(Message::Loaded(key, generation, result.map(|_| releases)))
        });
    }
}

pub(super) fn update(s: &mut Console, message: Message, cx: &ComponentContext<Console>) {
    match message {
        Message::Project(name, id) => {
            if is_active(s, &name)
                && s.active.is_none()
                && s.review.is_none()
                && let Some(r) = s
                    .releases
                    .iter()
                    .find(|r| r.identity() == id && r.failed_step.is_some())
            {
                crate::onboarding::update(
                    s,
                    crate::onboarding::Message::ProjectTask(
                        crate::onboarding::ProjectTask::Check,
                        name,
                        r.repository.clone(),
                    ),
                    cx,
                );
            }
        }
        Message::Tick => {
            s.waiting_queues.timer = None;
            for g in s.waiting_queues.groups.values_mut() {
                if g.reader
                    .as_ref()
                    .is_some_and(|r| r.started.elapsed() >= Duration::from_secs(120))
                {
                    g.reader = None;
                    g.snapshot = Snapshot {
                        checked: true,
                        error: Some("Queue refresh timed out.".into()),
                        ..Default::default()
                    };
                }
            }
            // Finish this sweep first; repeatedly polling its first two fast queues could starve the rest.
            if s.listening && !s.waiting_queues.groups.values().any(|g| g.requested) {
                refresh(s, cx);
            } else {
                dispatch(s, cx);
                schedule(s, cx);
            }
        }
        Message::Loaded(name, generation, result) => {
            s.waiting_queues.accept(&name, generation, result);
            dispatch(s, cx);
            schedule(s, cx);
        }
        Message::ChangesResolved(request, url) => {
            if s.waiting_queues.finish_link(&request)
                && s.page == Page::Waiting
                && link(s, &request.queue, &request.id)
                    .and_then(Release::changes_target)
                    .as_ref()
                    == Some(&request.target)
                && let Err(error) = backend::open_url(&url)
            {
                s.issue(error);
            }
        }
    }
}

pub(super) fn sort_releases(releases: &mut [Release]) {
    releases.sort_by(release_order)
}

fn release_order(a: &Release, b: &Release) -> std::cmp::Ordering {
    let a_since = a.waiting_since.or(a.submitted_at);
    let b_since = b.waiting_since.or(b.submitted_at);
    a_since
        .is_none()
        .cmp(&b_since.is_none())
        .then_with(|| a_since.cmp(&b_since))
        .then_with(|| a.repository.cmp(&b.repository))
        .then_with(|| a.run_id.cmp(&b.run_id))
        .then_with(|| a.attempt.cmp(&b.attempt))
}

fn link<'a>(s: &'a Console, name: &str, id: &Identity) -> Option<&'a Release> {
    let releases = if is_active(s, name) {
        &s.releases
    } else {
        &s.waiting_queues.snapshot(name)?.releases
    };
    releases.iter().find(|r| r.identity() == *id && r.valid())
}

pub(super) fn open_link(
    s: &mut Console,
    queue: String,
    id: Identity,
    changes: bool,
    cx: &ComponentContext<Console>,
) {
    if s.page != Page::Waiting || (changes && s.waiting_queues.opening_changes(&queue, &id)) {
        return;
    }
    let Some(r) = link(s, &queue, &id) else {
        return;
    };
    let url = if changes {
        r.changes_link()
    } else {
        Some(r.url.as_str())
    };
    if changes
        && !s.demo
        && (r.reference.is_some() || url.is_none())
        && let Some(target) = r.changes_target()
    {
        let request = Arc::new(ChangesLookup { queue, id, target });
        s.waiting_queues.opening_changes = Some(Arc::clone(&request));
        cx.spawn_background(move |_| {
            let url = request.target.resolve();
            Msg::WaitingQueues(Message::ChangesResolved(request, url))
        });
    } else if let Some(url) = url {
        if s.demo {
            s.issue(format!("Demo link: {url}"));
        } else if let Err(error) = backend::open_url(url) {
            s.issue(error);
        }
        s.waiting_queues.cancel_link();
    }
}

pub(super) fn demo_releases(queue: &str, now: DateTime<Utc>) -> Vec<Release> {
    let mut releases = if queue.eq_ignore_ascii_case("northstar-labs/signing") {
        crate::model::sample(now).0
    } else if queue.eq_ignore_ascii_case("northstar-labs/relay-signing") {
        let repository = "northstar-labs/signal-monitor";
        vec![Release {
            repository: repository.into(),
            title: "Signal Monitor 1.2.0".into(),
            run_id: 8204,
            attempt: 1,
            waiting_since: Some(now - chrono::Duration::minutes(8)),
            submitted_at: Some(now - chrono::Duration::minutes(14)),
            url: format!("https://github.com/{repository}/actions/runs/8204"),
            files: vec!["signal-monitor.exe".into()],
            batch: "app".into(),
            batches: crate::progress::Batches {
                app: vec!["signal-monitor.exe".into()],
                ..Default::default()
            },
            ..Default::default()
        }]
    } else {
        Vec::new()
    };
    sort_releases(&mut releases);
    releases
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::Config;

    fn profile(name: &str, path: &str) -> Profile {
        Profile::new(
            name,
            Config {
                worker_checkout: path.into(),
                worker_name: "TEST".into(),
            },
        )
    }

    #[test]
    fn only_the_current_changes_click_can_complete_after_a_queue_switch_or_second_click() {
        let mut state = State::default();
        let release = crate::model::sample(Utc::now()).0.remove(0);
        let request = |queue: &str| {
            Arc::new(ChangesLookup {
                queue: queue.into(),
                id: release.identity(),
                target: release.changes_target().unwrap(),
            })
        };
        let first = request("org/one");
        state.opening_changes = Some(Arc::clone(&first));
        assert!(state.opening_changes("org/one", &release.identity()));
        assert!(!state.opening_changes("org/two", &release.identity()));
        state.cancel_link();
        assert!(!state.finish_link(&first));

        // The same row can be opened again after returning to its queue.
        let next = request("org/one");
        state.opening_changes = Some(Arc::clone(&next));
        assert!(!state.finish_link(&first));
        assert!(state.finish_link(&next));
        assert!(!state.finish_link(&next));
    }

    #[test]
    fn alternate_snapshots_are_isolated_by_queue_and_ignore_old_refreshes() {
        let primary = profile("Owner/Primary", r"C:\Queues\primary");
        let other = profile("Other/Secondary", r"C:\Queues\secondary");
        let profiles = [primary.clone(), other.clone()];
        let mut state = State::default();
        state.reconcile(&profiles, "OWNER/PRIMARY");
        assert!(state.snapshot("owner/primary").is_none());
        let group = state.groups.get_mut("other/secondary").unwrap();
        group.reader = Some(Reader {
            job: Job::new().unwrap(),
            generation: 9,
            started: Instant::now(),
        });
        state.accept("other/secondary", 8, Err("Outdated result".into()));
        assert!(!state.snapshot("Other/Secondary").unwrap().checked);
        let rows = demo_releases("northstar-labs/signing", Utc::now());
        state.accept("other/secondary", 9, Ok(rows.clone()));
        assert_eq!(
            state.snapshot("OTHER/SECONDARY").unwrap().releases.len(),
            rows.len()
        );

        // The same source attempt may appear in two coordinators. Changing the active queue removes the old passive snapshot.
        state.reconcile(&profiles, &other.coordinator);
        state.accept("other/secondary", 9, Ok(rows));
        assert!(state.snapshot("other/secondary").is_none());
        assert!(!state.snapshot("owner/primary").unwrap().checked);
        let changed = profile("OWNER/PRIMARY", r"C:\ReplacementCheckout");
        state.reconcile(&[changed, other.clone()], &other.coordinator);
        assert!(state.snapshot("owner/primary").unwrap().releases.is_empty());
        state.reconcile(std::slice::from_ref(&other), &other.coordinator);
        assert!(state.groups.is_empty());
    }

    #[test]
    fn queue_filter_and_waiting_time_order_apply_within_each_section() {
        assert!(queue_query("  SECONDARY ", "Other/Secondary").is_empty());
        assert_eq!(queue_query("signal.exe", "Other/Secondary"), "signal.exe");
        let now = Utc::now();
        let mut releases = demo_releases("northstar-labs/signing", now);
        let mut no_date = releases[0].clone();
        no_date.run_id = 11;
        no_date.waiting_since = None;
        no_date.submitted_at = None;
        let mut fallback = no_date.clone();
        fallback.run_id = 10;
        fallback.submitted_at = Some(now - chrono::Duration::days(7));
        releases.extend([no_date, fallback]);
        releases.reverse();
        sort_releases(&mut releases);
        assert_eq!(releases[0].run_id, 10);
        assert_eq!(releases.last().unwrap().run_id, 11);
        assert!(releases[1].retryable());
    }

    #[test]
    fn other_queues_interleave_by_request_time_and_preserve_each_requests_coordinator() {
        let profiles = [
            profile("org/active", "a"),
            profile("org/second", "b"),
            profile("org/third", "c"),
        ];
        let mut state = State::default();
        state.reconcile(&profiles, "org/active");
        let now = Utc::now();
        for (name, ages) in [("org/second", [5, 25]), ("org/third", [10, 30])] {
            let rows = ages.map(|age| Release {
                repository: "org/source".into(),
                run_id: age as u64,
                attempt: 1,
                waiting_since: Some(now - chrono::Duration::minutes(age)),
                ..Default::default()
            });
            state.groups.get_mut(name).unwrap().snapshot.releases = rows.into();
        }
        let combined = state
            .inactive_releases("")
            .into_iter()
            .map(|(name, r)| (name, r.run_id))
            .collect::<Vec<_>>();
        assert_eq!(
            combined,
            [
                ("org/third", 30),
                ("org/second", 25),
                ("org/third", 10),
                ("org/second", 5)
            ]
        );
        let shared = state.groups["org/second"].snapshot.releases[0].clone();
        state
            .groups
            .get_mut("org/third")
            .unwrap()
            .snapshot
            .releases
            .push(shared);
        assert_eq!(
            state
                .inactive_releases("run 5")
                .into_iter()
                .map(|(name, _)| name)
                .collect::<Vec<_>>(),
            ["org/second", "org/third"]
        );
        assert_eq!(state.inactive_releases("org/second").len(), 2);
    }
}

use crate::model::Release;
use chrono::{DateTime, Utc};
use serde::Deserialize;

#[derive(Clone, Debug, Default, Deserialize)]
pub struct Batches {
    #[serde(default)]
    pub app: Vec<String>,
    #[serde(default)]
    pub setup: Vec<String>,
}

impl Batches {
    pub fn rounds(&self) -> impl Iterator<Item = (&'static str, &[String])> {
        [
            ("app", self.app.as_slice()),
            ("setup", self.setup.as_slice()),
        ]
        .into_iter()
        .filter(|(_, files)| !files.is_empty())
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Phase {
    Check,
    Dispatch,
    Validate,
    Queued,
    Prepare,
    Ready,
    Recheck,
    Sign,
    Return,
    Package,
    Verify,
    Publish,
    Complete,
    Stopping,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Update {
    pub repository: String,
    pub run_id: u64,
    pub attempt: u32,
    pub batch: String,
    pub phase: Phase,
    pub at: DateTime<Utc>,
    pub approved_at: Option<DateTime<Utc>>,
    pub finished_at: Option<DateTime<Utc>>,
    pub conclusion: Option<String>,
    pub diagnostic: Option<String>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct Step {
    batch: &'static str,
    phase: Phase,
}

impl Step {
    fn label(self, worker: &str, current: bool) -> String {
        match self.phase {
            Phase::Check => "Checking the release and starting the signing worker.".into(),
            Phase::Dispatch => {
                "GitHub dispatches the signing request to the private coordinator.".into()
            }
            Phase::Validate => {
                "GitHub validates the request and prepares the signing inputs.".into()
            }
            Phase::Queued => format!("GitHub is waiting for {worker} to pick up the signing job."),
            Phase::Prepare => format!("{worker} is preparing the signing inputs."),
            Phase::Ready => {
                format!("Review the files on {worker}. Windows may then ask for your PIN.")
            }
            Phase::Recheck => if current {
                "Confirmation received. Rechecking the release before signing."
            } else {
                "Recheck the release after local confirmation."
            }
            .into(),
            Phase::Sign => if current {
                "SignTool is signing with the hardware key."
            } else {
                "Sign the confirmed files with the hardware key."
            }
            .into(),
            Phase::Return => "The worker returns the signatures to the source workflow.".into(),
            Phase::Package => "GitHub packages the installer from the signed files.".into(),
            Phase::Verify => "GitHub verifies the signed release.".into(),
            Phase::Publish => if current {
                "GitHub is publishing the release."
            } else {
                "Publish if enabled for this tag."
            }
            .into(),
            Phase::Complete => "Release finished.".into(),
            Phase::Stopping => "Signing stopped. Waiting for GitHub's final result.".into(),
        }
    }
}

pub fn elapsed(start: DateTime<Utc>, end: DateTime<Utc>) -> String {
    let s = (end - start).num_seconds().max(0);
    match s {
        0..60 => format!("{s}s"),
        60..3600 => format!("{}m {}s", s / 60, s % 60),
        _ => format!("{}h {}m {}s", s / 3600, s / 60 % 60, s % 60),
    }
}

pub struct State {
    plan: Vec<Step>,
    cursor: usize,
    phase: Phase,
    batch: String,
    pub started: DateTime<Utc>,
    pub approved: Option<DateTime<Utc>>,
    pub finished: Option<DateTime<Utc>>,
    pub last_trace: Option<String>,
    pub diagnostic: Option<String>,
    last_event: Option<DateTime<Utc>>,
    pub outcome: Option<String>,
}

impl State {
    pub fn new(r: &Release, now: DateTime<Utc>) -> Self {
        let mut plan = vec![Step {
            batch: "",
            phase: Phase::Check,
        }];
        for (i, (batch, _)) in r.batches.rounds().enumerate() {
            if i > 0 {
                plan.push(Step {
                    batch: "",
                    phase: Phase::Package,
                });
            }
            for phase in [
                Phase::Dispatch,
                Phase::Validate,
                Phase::Queued,
                Phase::Prepare,
                Phase::Ready,
                Phase::Recheck,
                Phase::Sign,
                Phase::Return,
            ] {
                plan.push(Step { batch, phase });
            }
        }
        plan.push(Step {
            batch: "",
            phase: Phase::Verify,
        });
        if r.is_tag {
            plan.push(Step {
                batch: "",
                phase: Phase::Publish,
            });
        }
        Self {
            plan,
            cursor: 0,
            phase: Phase::Check,
            batch: r.batch.clone(),
            started: now,
            approved: None,
            finished: None,
            last_trace: None,
            diagnostic: None,
            last_event: None,
            outcome: None,
        }
    }

    pub fn apply(&mut self, r: &Release, update: &Update) -> bool {
        if r.repository != update.repository
            || r.run_id != update.run_id
            || r.attempt != update.attempt
            || !r.batches.rounds().any(|(name, _)| name == update.batch)
        {
            return false;
        }
        if self.approved.is_none() {
            self.approved = update.approved_at;
        }
        if update.phase == Phase::Complete {
            if self.outcome.is_some() || update.finished_at.is_none() || update.conclusion.is_none()
            {
                return false;
            }
            self.outcome = update.conclusion.clone();
            self.finished = update.finished_at;
            return true;
        }
        let expected = match update.phase {
            Phase::Stopping => Phase::Ready,
            other => other,
        };
        let Some(index) = self
            .plan
            .iter()
            .position(|s| s.phase == expected && (s.batch.is_empty() || s.batch == update.batch))
        else {
            return false;
        };
        // The worker can ask for local consent again if the certificate crosses a renewal threshold during review.
        let renewed_prompt = self.phase == Phase::Recheck
            && update.phase == Phase::Ready
            && self.batch == update.batch
            && self.last_event.is_none_or(|at| update.at > at);
        // A reported failure can precede a local prompt altogether. Keep its actual milestone number.
        let index = if update.phase == Phase::Stopping {
            self.cursor
        } else {
            index
        };
        if self.outcome.is_some()
            || (index < self.cursor && !renewed_prompt)
            || (self.phase == Phase::Stopping && update.phase != Phase::Stopping)
        {
            return false;
        }
        if update.phase == Phase::Stopping && update.batch != self.batch {
            return false;
        }
        let mut changed = self.cursor != index || self.phase != update.phase;
        if update.phase == Phase::Stopping
            && self.diagnostic.is_none()
            && let Some(detail) = &update.diagnostic
            && !detail.trim().is_empty()
            && detail.len() <= 1024
            && !detail.chars().any(char::is_control)
        {
            self.diagnostic = Some(detail.clone());
            changed = true;
        }
        self.cursor = index;
        self.phase = update.phase;
        self.last_event = Some(update.at);
        self.batch.clone_from(&update.batch);
        changed
    }

    pub fn round(&self, r: &Release) -> Option<(usize, usize)> {
        let count = r.batches.rounds().count();
        r.batches
            .rounds()
            .position(|(name, _)| name == self.batch)
            .map(|i| (i + 1, count))
    }

    pub fn heading(&self, r: &Release) -> String {
        if let Some(outcome) = &self.outcome {
            return format!("Finished · {outcome}");
        }
        let state = if self.phase == Phase::Ready {
            "Your action needed"
        } else if self.phase == Phase::Stopping {
            "Stopping"
        } else {
            "In progress"
        };
        match self.round(r) {
            Some((_, total)) if matches!(self.phase, Phase::Verify | Phase::Publish) => format!(
                "{state} · {total} signing {} complete",
                if total == 1 { "round" } else { "rounds" }
            ),
            Some((_, total)) if self.phase == Phase::Package => {
                format!("{state} · 1 of {total} signing rounds complete")
            }
            Some((n, total)) => format!("{state} · Signing round {n} of {total}"),
            None => state.into(),
        }
    }

    pub fn current(&self, worker: &str) -> String {
        let mut step = self.plan[self.cursor];
        step.phase = self.phase;
        format!(
            "{}/{}  {}",
            self.cursor + 1,
            self.plan.len(),
            step.label(worker, true)
        )
    }

    pub fn next(&self, worker: &str) -> Option<String> {
        if self.outcome.is_some() || self.phase == Phase::Stopping {
            return None;
        }
        let next = if self.phase == Phase::Check {
            self.plan
                .iter()
                .position(|s| s.batch == self.batch && s.phase == Phase::Dispatch)?
        } else {
            self.cursor + 1
        };
        self.plan.get(next).map(|step| {
            format!(
                "{}/{}  {}",
                next + 1,
                self.plan.len(),
                step.label(worker, false)
            )
        })
    }

    pub fn round_files<'a>(&self, r: &'a Release) -> Option<&'a [String]> {
        r.batches
            .rounds()
            .find(|(batch, _)| *batch == self.batch)
            .map(|(_, files)| files)
    }

    pub fn demo_next(&self, r: &Release) -> Update {
        let now = Utc::now();
        let step = self.plan.get(self.cursor + 1);
        let phase = step.map_or(Phase::Complete, |step| step.phase);
        let batch = step
            .filter(|s| !s.batch.is_empty())
            .map_or(self.batch.as_str(), |s| s.batch);
        Update {
            repository: r.repository.clone(),
            run_id: r.run_id,
            attempt: r.attempt,
            batch: batch.into(),
            phase,
            at: now,
            approved_at: self.approved.or(Some(now)),
            finished_at: (phase == Phase::Complete).then_some(now),
            conclusion: (phase == Phase::Complete).then(|| "success".into()),
            diagnostic: None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn release() -> Release {
        Release {
            repository: "example/app".into(),
            run_id: 10,
            attempt: 2,
            batch: "app".into(),
            batches: Batches {
                app: vec!["app.exe".into(), "uninstaller.exe".into()],
                setup: vec!["setup.exe".into()],
            },
            is_tag: true,
            ..Default::default()
        }
    }

    #[test]
    fn numbered_progress_tracks_both_batches_and_ignores_stale_polling() {
        let r = release();
        let t = Utc::now();
        let mut s = State::new(&r, t);
        let mut e = s.demo_next(&r);
        e.phase = Phase::Ready;
        assert!(s.apply(&r, &e));
        assert!(s.heading(&r).starts_with("Your action needed"));
        assert!(s.current("host").starts_with("6/20"));
        assert!(s.next("host").unwrap().starts_with("7/20"));
        e.phase = Phase::Prepare;
        assert!(!s.apply(&r, &e));
        e.phase = Phase::Package;
        assert!(s.apply(&r, &e));
        assert!(s.heading(&r).contains("1 of 2 signing rounds complete"));
        e.phase = Phase::Ready;
        e.batch = "setup".into();
        e.attempt = 1;
        assert!(!s.apply(&r, &e));
        e.attempt = 2;
        assert!(s.apply(&r, &e));
        assert_eq!(s.round_files(&r).unwrap(), &["setup.exe"]);
        assert!(s.heading(&r).ends_with("round 2 of 2"));
        e.phase = Phase::Verify;
        assert!(s.apply(&r, &e));
        assert!(s.next("host").unwrap().starts_with("20/20"));
        e.phase = Phase::Complete;
        e.finished_at = Some(t + chrono::Duration::seconds(95));
        e.conclusion = Some("success".into());
        assert!(s.apply(&r, &e));
        assert_eq!(elapsed(t, s.finished.unwrap()), "1m 35s");
        assert!(s.next("host").is_none());
    }

    #[test]
    fn one_binary_rehearsal_finishes_at_verify_and_installer_retry_starts_at_its_own_round() {
        let mut r = release();
        r.batches.setup.clear();
        r.is_tag = false;
        let mut state = State::new(&r, Utc::now());
        let mut update = state.demo_next(&r);
        update.phase = Phase::Verify;
        assert!(state.apply(&r, &update));
        assert_eq!(state.plan.len(), 10);
        assert!(state.next("host").is_none());
        let mut r = release();
        r.batch = "setup".into();
        let state = State::new(&r, Utc::now());
        assert_eq!(state.round(&r), Some((2, 2)));
        assert!(state.next("host").unwrap().starts_with("11/20"));
    }

    #[test]
    fn stopping_detail_belongs_to_one_attempt_and_round_and_survives_completion() {
        let r = release();
        let mut state = State::new(&r, Utc::now());
        let mut e = state.demo_next(&r);
        e.phase = Phase::Sign;
        assert!(state.apply(&r, &e));
        e.phase = Phase::Stopping;
        e.diagnostic = Some("Windows reported 0x80100004.".into());
        e.attempt -= 1;
        assert!(!state.apply(&r, &e));
        e.attempt = r.attempt;
        e.batch = "setup".into();
        assert!(!state.apply(&r, &e));
        assert!(state.diagnostic.is_none());
        e.batch = "app".into();
        e.diagnostic = None;
        assert!(state.apply(&r, &e));
        assert!(state.diagnostic.is_none());
        e.diagnostic = Some("Windows reported 0x80100004.".into());
        assert!(state.apply(&r, &e));
        assert!(!state.apply(&r, &e));
        e.phase = Phase::Complete;
        e.finished_at = Some(e.at);
        e.conclusion = Some("failure".into());
        e.diagnostic = None;
        assert!(state.apply(&r, &e));
        assert_eq!(
            state.diagnostic.as_deref(),
            Some("Windows reported 0x80100004.")
        );
    }

    #[test]
    fn only_a_new_local_confirmation_can_reopen_the_ready_step() {
        let r = release();
        let t = Utc::now();
        let mut state = State::new(&r, t);
        let mut e = state.demo_next(&r);
        e.phase = Phase::Recheck;
        assert!(state.apply(&r, &e));
        e.phase = Phase::Ready;
        assert!(!state.apply(&r, &e));
        e.at += chrono::Duration::seconds(1);
        assert!(state.apply(&r, &e));
        e.phase = Phase::Stopping;
        assert!(state.apply(&r, &e));
        e.phase = Phase::Ready;
        assert!(!state.apply(&r, &e));
        assert!(state.next("host").is_none());
    }
}

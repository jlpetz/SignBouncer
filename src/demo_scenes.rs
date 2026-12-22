use crate::{
    Console, Page,
    appearance::{SidebarStyle, Theme},
    backend::Mode,
    progress, projects, queues,
};
use chrono::{Duration, Utc};
use windows_reactor::ComponentContext;

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Scene {
    Waiting,
    Projects,
    QueueCertificate,
    SigningProgress,
}

impl Scene {
    pub(super) fn from_args(args: &[String]) -> Result<Option<Self>, &'static str> {
        let mut indices = args.iter().enumerate().filter(|(_, arg)| *arg == "--scene");
        let Some((i, _)) = indices.next() else {
            return Ok(None);
        };
        if !args.iter().any(|arg| arg == "--demo") || indices.next().is_some() {
            return Err("Use --demo with a single --scene.");
        }
        match args.get(i + 1).map(String::as_str) {
            Some("waiting") => Ok(Some(Self::Waiting)),
            Some("projects") => Ok(Some(Self::Projects)),
            Some("signing-progress") => Ok(Some(Self::SigningProgress)),
            Some("queue-certificate") => Ok(Some(Self::QueueCertificate)),
            _ => Err(
                "Expected waiting, projects, signing-progress or queue-certificate after --scene.",
            ),
        }
    }

    pub(super) fn show(self, s: &mut Console, cx: &ComponentContext<Console>) {
        assert!(s.demo, "scenes require the in-memory demo");
        s.queues
            .set_theme(Theme::Dark)
            .expect("in-memory demo theme");
        s.queues
            .set_sidebar_style(SidebarStyle::Navy)
            .expect("in-memory demo sidebar");
        match self {
            Self::Waiting => {
                s.page = Page::Waiting;
                s.waiting_filter = "run 79".into();
                let filter = crate::release_filter::Filter::new(&s.waiting_filter);
                s.selected = s
                    .releases
                    .iter()
                    .filter(|r| filter.matches_release(r))
                    .map(|r| r.identity())
                    .collect();
            }
            Self::Projects => {
                s.page = Page::Projects;
                projects::update(s, projects::Message::Refresh, cx);
            }
            Self::QueueCertificate => {
                queues::update(
                    s,
                    queues::Message::Activate("northstar-labs/relay-signing".into()),
                    cx,
                );
                s.page = Page::Setup;
                s.onboarding.show_certificate();
            }
            Self::SigningProgress => {
                s.page = Page::Waiting;
                let release = s
                    .releases
                    .iter()
                    .find(|r| !r.batches.setup.is_empty())
                    .expect("demo includes an installer release");
                let now = Utc::now();
                let approved = now - Duration::seconds(14);
                let mut state = progress::State::new(release, approved);
                let applied = state.apply(
                    release,
                    &progress::Update {
                        repository: release.repository.clone(),
                        run_id: release.run_id,
                        attempt: release.attempt,
                        batch: "setup".into(),
                        phase: progress::Phase::Recheck,
                        at: now,
                        approved_at: Some(approved),
                        finished_at: None,
                        conclusion: None,
                        diagnostic: None,
                        private_run_id: Some(1206),
                    },
                );
                assert!(applied, "demo installer round must exist");
                s.progress.insert(release.identity(), state);
                s.waiting_filter = release.title.clone();
                s.status = "Signing in progress".into();
                // Hold this simulated round in place for capture. No worker or timer is started.
                s.active = Some((Mode::Sign, None));
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn capture_scenes_require_explicit_demo_mode() {
        let args = |s: &str| s.split_whitespace().map(str::to_owned).collect::<Vec<_>>();
        assert!(Scene::from_args(&args("--scene projects")).is_err());
        assert!(matches!(
            Scene::from_args(&args("--demo --scene projects")),
            Ok(Some(Scene::Projects))
        ));
        assert!(Scene::from_args(&args("--demo --scene unknown")).is_err());
        assert!(Scene::from_args(&args("--demo --scene")).is_err());
        assert!(
            Scene::from_args(&args("--demo --page trace"))
                .unwrap()
                .is_none()
        );
    }
}

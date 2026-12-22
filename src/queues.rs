use crate::appearance::{SidebarStyle, Theme};
use crate::{Console, Msg, Page, model::Config, onboarding};
use serde::{Deserialize, Serialize};
use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use windows_reactor::{ComponentContext, View, ViewContext};

#[path = "queues_view.rs"]
mod controls;
pub(super) use controls::view;

#[derive(Clone, Debug, Deserialize, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Profile {
    pub coordinator: String,
    pub config: Config,
    #[serde(default)]
    storage_directory: String,
}

impl Profile {
    pub(crate) fn new(coordinator: impl Into<String>, config: Config) -> Self {
        Self {
            coordinator: coordinator.into(),
            config,
            storage_directory: String::new(),
        }
    }

    fn from_checkout(config: Config) -> Result<Self, String> {
        config.validate()?;
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Host {
            coordinator: String,
            storage_directory: String,
        }
        let path = Path::new(&config.worker_checkout).join("signing-host.json");
        let bytes = fs::read(&path).map_err(|e| format!("Cannot read {}. {e}", path.display()))?;
        let host: Host = serde_json::from_slice(&bytes)
            .map_err(|e| format!("Invalid signing-host.json. {e}"))?;
        let storage = &host.storage_directory;
        let stem = storage.split('.').next().unwrap_or("").to_ascii_uppercase();
        let reserved = matches!(stem.as_str(), "CON" | "PRN" | "AUX" | "NUL")
            || ((stem.starts_with("LPT") || stem.starts_with("COM"))
                && stem.len() == 4
                && matches!(stem.as_bytes()[3], b'1'..=b'9'));
        if !onboarding::valid_repo(&host.coordinator)
            || !(1..=101).contains(&storage.len())
            || !storage.as_bytes()[0].is_ascii_alphanumeric()
            || !storage
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b" ._-".contains(&c))
            || storage.ends_with(['.', ' '])
            || reserved
        {
            return Err(
                "The checkout needs a valid coordinator and storageDirectory in signing-host.json."
                    .into(),
            );
        }
        Ok(Self {
            coordinator: host.coordinator,
            storage_directory: host.storage_directory,
            config,
        })
    }

    fn id_is(&self, id: &str) -> bool {
        self.coordinator.eq_ignore_ascii_case(id)
    }
}

fn same_checkout(left: &str, right: &str) -> bool {
    let normal = |path: &str| {
        fs::canonicalize(path)
            .unwrap_or_else(|_| PathBuf::from(path))
            .to_string_lossy()
            .replace('/', "\\")
            .trim_end_matches('\\')
            .to_ascii_lowercase()
    };
    normal(left) == normal(right)
}

#[derive(Clone, Debug, Deserialize, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
struct Saved {
    schema: u32,
    profiles: Vec<Profile>,
    last_active: Option<String>,
    // None opens the queue used most recently. A fixed startup queue never changes the current session.
    startup_queue: Option<String>,
    #[serde(default)]
    theme: Theme,
    #[serde(default)]
    sidebar_style: SidebarStyle,
}

impl Default for Saved {
    fn default() -> Self {
        Self {
            schema: 1,
            profiles: Vec::new(),
            last_active: None,
            startup_queue: None,
            theme: Theme::System,
            sidebar_style: SidebarStyle::Navy,
        }
    }
}

impl Saved {
    fn find(&self, id: &str) -> Option<&Profile> {
        self.profiles.iter().find(|p| p.id_is(id))
    }

    fn check(&self) -> io::Result<()> {
        if self.schema != 1
            || self.profiles.iter().enumerate().any(|(index, p)| {
                (!p.coordinator.is_empty() && !onboarding::valid_repo(&p.coordinator))
                    || self.profiles[..index]
                        .iter()
                        .any(|other| other.id_is(&p.coordinator))
            })
            || [&self.last_active, &self.startup_queue]
                .into_iter()
                .flatten()
                .any(|id| self.find(id).is_none())
        {
            return Err(io::Error::other(
                "Unsupported or inconsistent saved queue settings.",
            ));
        }
        Ok(())
    }

    fn check_location(&self, candidate: &Profile, demo: bool) -> Result<(), String> {
        for p in self
            .profiles
            .iter()
            .filter(|p| !p.id_is(&candidate.coordinator))
        {
            if same_checkout(&p.config.worker_checkout, &candidate.config.worker_checkout) {
                if p.coordinator.is_empty() {
                    continue;
                } // Explicit repair of the same migrated checkout.
                return Err(format!(
                    "This checkout is already saved for {}. Check its coordinator before connecting.",
                    p.coordinator
                ));
            }
            let live = if demo {
                None
            } else {
                Profile::from_checkout(p.config.clone()).ok()
            };
            let storage = live
                .as_ref()
                .map_or(p.storage_directory.as_str(), |v| &v.storage_directory);
            if !storage.is_empty() && storage.eq_ignore_ascii_case(&candidate.storage_directory) {
                return Err(format!(
                    "{} already uses the worker storage folder ‘{}’. Give the coordinators different storageDirectory values before connecting.",
                    p.coordinator, storage
                ));
            }
        }
        Ok(())
    }

    fn remember(&mut self, candidate: Profile, from_setup: bool, demo: bool) -> Result<(), String> {
        self.check_location(&candidate, demo)?;
        let migrated = self.profiles.iter().position(|p| {
            p.coordinator.is_empty()
                && same_checkout(&p.config.worker_checkout, &candidate.config.worker_checkout)
        });
        if let Some(i) = migrated {
            self.profiles.remove(i);
            if self.last_active.as_deref() == Some("") {
                self.last_active = Some(candidate.coordinator.clone());
            }
            if self.startup_queue.as_deref() == Some("") {
                self.startup_queue = Some(candidate.coordinator.clone());
            }
        }
        if let Some(p) = self
            .profiles
            .iter_mut()
            .find(|p| p.id_is(&candidate.coordinator))
        {
            if !from_setup {
                return Err(format!(
                    "{} is already saved. Select it to make it active.",
                    p.coordinator
                ));
            }
            *p = candidate;
        } else {
            self.profiles.push(candidate);
        }
        Ok(())
    }

    fn startup(&self) -> Option<String> {
        self.startup_queue
            .clone()
            .or_else(|| self.last_active.clone())
            .or_else(|| self.profiles.first().map(|p| p.coordinator.clone()))
    }
}

fn disk(folder: &Path, expected: Option<&Saved>, changes: Option<&Saved>) -> io::Result<Saved> {
    fs::create_dir_all(folder)?;
    let lock = OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .open(folder.join("queues.lock"))?;
    lock.lock()?;
    let path = folder.join("queues.json");
    let mut initialize = false;
    let current: Saved = match fs::read(&path) {
        Ok(bytes) => serde_json::from_slice(&bytes)?,
        Err(e) if e.kind() == io::ErrorKind::NotFound && expected.is_none() => {
            initialize = true;
            let previous = Config::load_from(folder)?;
            let mut first = Saved::default();
            if !previous.worker_checkout.is_empty() {
                // Keep a disconnected/unavailable old checkout visible for recovery in Setup.
                let p = Profile::from_checkout(previous.clone())
                    .unwrap_or_else(|_| Profile::new("", previous));
                first.last_active = Some(p.coordinator.clone());
                first.profiles.push(p);
            }
            first
        }
        Err(e) => return Err(e),
    };
    current.check()?;
    if expected.is_some_and(|v| *v != current) {
        return Err(io::Error::other(
            "Another SignBouncer window changed these settings. Choose Reload saved queues, then retry.",
        ));
    }
    let selected = changes.unwrap_or(&current);
    selected.check()?;
    if initialize || selected != &current {
        let temp = folder.join(format!("queues-{}.tmp", std::process::id()));
        let mut file = fs::File::create(&temp)?;
        file.write_all(&serde_json::to_vec_pretty(selected)?)?;
        file.sync_all()?;
        drop(file);
        fs::rename(temp, path)?;
    }
    Ok(selected.clone())
}

pub(crate) struct State {
    data: Saved,
    active_id: Option<String>,
    folder: Option<PathBuf>,
    unavailable: bool,
    add: Option<Config>,
    picking: bool,
    pending_remove: Option<String>,
    pub(super) feedback: String,
}

impl State {
    fn new(data: Saved, folder: Option<PathBuf>) -> Self {
        Self {
            active_id: data.startup(),
            data,
            folder,
            unavailable: false,
            add: None,
            picking: false,
            pending_remove: None,
            feedback: String::new(),
        }
    }
    pub(crate) fn load() -> Self {
        let folder = Config::folder();
        match folder.and_then(|f| Ok((disk(&f, None, None)?, f))) {
            Ok((data, f)) => Self::new(data, Some(f)),
            Err(e) => {
                let mut s = Self::new(Saved::default(), Config::folder().ok());
                s.unavailable = true;
                s.feedback = format!("Cannot read saved queues. {e}");
                s
            }
        }
    }
    pub(crate) fn demo() -> Self {
        let make = |repo: &str, folder: &str, storage: &str| Profile {
            coordinator: repo.into(),
            config: Config {
                worker_checkout: folder.into(),
                worker_name: "WORKSTATION-01".into(),
            },
            storage_directory: storage.into(),
        };
        let first = make(
            "northstar-labs/signing",
            r"C:\Signing\worker",
            "Northstar Signing",
        );
        let second = make(
            "northstar-labs/relay-signing",
            r"C:\Signing\relay",
            "Northstar Relay Signing",
        );
        Self::new(
            Saved {
                last_active: Some(first.coordinator.clone()),
                profiles: vec![first, second],
                ..Saved::default()
            },
            None,
        )
    }

    pub(crate) fn profiles(&self) -> &[Profile] {
        &self.data.profiles
    }

    pub(crate) fn theme(&self) -> Theme {
        self.data.theme
    }

    pub(crate) fn set_theme(&mut self, theme: Theme) -> Result<(), String> {
        let mut next = self.data.clone();
        next.theme = theme;
        self.persist(next)
    }

    pub(crate) fn sidebar_style(&self) -> SidebarStyle {
        self.data.sidebar_style
    }

    pub(crate) fn set_sidebar_style(&mut self, style: SidebarStyle) -> Result<(), String> {
        let mut next = self.data.clone();
        next.sidebar_style = style;
        self.persist(next)
    }

    pub(crate) fn active(&self) -> Option<&Profile> {
        self.active_id.as_ref().and_then(|id| self.data.find(id))
    }
    pub(crate) fn active_for(&self, coordinator: &str) -> Option<&Profile> {
        self.active()
            .filter(|p| !coordinator.is_empty() && p.id_is(coordinator))
    }

    fn resolve(&self, config: &Config, demo: bool) -> Result<Profile, String> {
        if demo {
            if let Some(p) = self
                .profiles()
                .iter()
                .find(|p| same_checkout(&p.config.worker_checkout, &config.worker_checkout))
            {
                return Ok(Profile {
                    config: config.clone(),
                    ..p.clone()
                });
            }
            if same_checkout(&config.worker_checkout, r"C:\Signing\nightly") {
                return Ok(Profile {
                    coordinator: "northstar-labs/nightly-signing".into(),
                    storage_directory: "Northstar Nightly Signing".into(),
                    config: config.clone(),
                });
            }
            return Err(r"Use C:\Signing\nightly to try adding the example queue.".into());
        }
        Profile::from_checkout(config.clone())
    }

    pub(crate) fn verified(&self, p: &Profile, demo: bool) -> Result<(), String> {
        let actual = self.resolve(&p.config, demo)?;
        if p.coordinator.is_empty() || !actual.id_is(&p.coordinator) {
            return Err("The checkout's coordinator no longer matches this saved queue. Open worker setup to repair its location.".into());
        }
        self.data.check_location(&actual, demo)
    }

    pub(crate) fn startup_config(&mut self, demo: bool) -> Config {
        if let Some(p) = self.active() {
            match self.verified(p, demo) {
                Ok(()) => return p.config.clone(),
                Err(e) => {
                    self.feedback = format!("Queue needs setup. {e}");
                }
            }
        }
        Config::initial()
    }

    fn persist(&mut self, next: Saved) -> Result<(), String> {
        if self.unavailable {
            return Err("Reload saved queues before editing settings.".into());
        }
        if let Some(folder) = &self.folder {
            disk(folder, Some(&self.data), Some(&next)).map_err(|e| e.to_string())?;
        }
        self.data = next;
        Ok(())
    }

    pub(crate) fn save_worker(&mut self, config: Config, demo: bool) -> Result<(), String> {
        let p = self.resolve(&config, demo)?;
        let id = p.coordinator.clone();
        let mut next = self.data.clone();
        if self
            .active()
            .is_some_and(|active| active.coordinator.is_empty())
        {
            next.profiles
                .retain(|active| !active.coordinator.is_empty());
            if next.startup_queue.as_deref() == Some("") {
                next.startup_queue = Some(id.clone());
            }
        }
        next.remember(p, true, demo)?;
        next.last_active = Some(id.clone());
        self.persist(next)?;
        self.active_id = Some(id);
        self.feedback.clear();
        Ok(())
    }
}

#[derive(Clone)]
pub(super) enum Message {
    Add,
    Checkout(String),
    Worker(String),
    Pick,
    Picked(Result<Option<String>, String>),
    Save,
    Cancel,
    Activate(String),
    Remove(String),
    ConfirmRemove(String),
    Startup(Option<String>),
    Theme(Theme),
    SidebarStyle(SidebarStyle),
    Reload,
    WorkerSetup,
    Create,
}

pub(super) fn update(s: &mut Console, msg: Message, cx: &ComponentContext<Console>) {
    if let Message::Theme(theme) = msg {
        if let Err(e) = s.queues.set_theme(theme) {
            s.issue(format!("Could not save the app theme. {e}"));
        }
        return;
    }
    if let Message::SidebarStyle(style) = msg {
        if let Err(e) = s.queues.set_sidebar_style(style) {
            s.issue(format!("Could not save the sidebar style. {e}"));
        }
        return;
    }
    if let Message::Picked(result) = msg {
        if s.queues.picking {
            s.queues.picking = false;
            match result {
                Ok(Some(path)) => {
                    if let Some(form) = &mut s.queues.add {
                        form.worker_checkout = path;
                    }
                }
                Ok(None) => {}
                Err(e) => s.queues.feedback = e,
            }
        }
        return;
    }
    if s.queues.picking {
        return;
    }
    if !s.can_switch_queue() {
        s.queues.feedback = "Finish the current operation before changing queues.".into();
        return;
    }
    let demo = s.demo;
    let outcome = (|| -> Result<(), String> {
        match msg {
            Message::Add => {
                s.queues.pending_remove = None;
                s.queues.feedback.clear();
                s.queues.add = Some(Config {
                    worker_name: if s.config.worker_name.is_empty() {
                        Config::initial().worker_name
                    } else {
                        s.config.worker_name.clone()
                    },
                    worker_checkout: if demo {
                        r"C:\Signing\nightly".into()
                    } else {
                        String::new()
                    },
                });
            }
            Message::Checkout(v) => {
                if let Some(f) = &mut s.queues.add {
                    f.worker_checkout = v;
                }
            }
            Message::Worker(v) => {
                if let Some(f) = &mut s.queues.add {
                    f.worker_name = v;
                }
            }
            Message::Pick if s.queues.add.is_some() && !demo => {
                s.queues.picking = true;
                onboarding::pick(onboarding::Field::Checkout, cx, |result| {
                    Msg::Queues(Message::Picked(result))
                });
            }
            Message::Pick | Message::Picked(_) | Message::Theme(_) | Message::SidebarStyle(_) => {}
            Message::Save => {
                let config = s
                    .queues
                    .add
                    .as_ref()
                    .ok_or("Choose Add queue first.")?
                    .clone();
                config.validate()?;
                let p = s.queues.resolve(&config, demo)?;
                let id = p.coordinator.clone();
                let mut next = s.queues.data.clone();
                let activate = s.queues.active().is_none_or(|a| {
                    a.coordinator.is_empty()
                        && same_checkout(&a.config.worker_checkout, &config.worker_checkout)
                });
                next.remember(p, false, demo)?;
                if activate {
                    next.last_active = Some(id.clone());
                }
                s.queues.persist(next)?;
                if activate {
                    s.queues.active_id = Some(id.clone());
                    s.switch_queue(config, cx);
                }
                s.queues.add = None;
                s.queues.feedback = format!("Saved {id} on this PC.");
                crate::waiting_queues::profiles_changed(s, cx);
            }
            Message::Cancel => {
                s.queues.add = None;
                s.queues.pending_remove = None;
                s.queues.feedback.clear();
            }
            Message::Activate(id) => {
                let p = s
                    .queues
                    .data
                    .find(&id)
                    .ok_or("This queue is no longer saved.")?
                    .clone();
                s.queues.verified(&p, demo)?;
                let mut next = s.queues.data.clone();
                next.last_active = Some(p.coordinator.clone());
                s.queues.persist(next)?;
                s.queues.active_id = Some(p.coordinator.clone());
                s.switch_queue(p.config, cx);
                s.queues.feedback = format!("{} is active.", p.coordinator);
                crate::waiting_queues::profiles_changed(s, cx);
            }
            Message::Remove(id) => {
                s.queues.pending_remove = Some(id);
                s.queues.add = None;
                s.queues.feedback.clear();
            }
            Message::ConfirmRemove(id) => {
                if s.queues.pending_remove.as_deref() != Some(&id) {
                    return Err("Review the queue removal again.".into());
                }
                let mut next = s.queues.data.clone();
                next.profiles.retain(|p| !p.id_is(&id));
                let match_id = |i: &Option<String>| {
                    i.as_ref()
                        .is_some_and(|other| other.eq_ignore_ascii_case(&id))
                };
                if match_id(&next.startup_queue) {
                    next.startup_queue = None;
                }
                if match_id(&next.last_active) {
                    next.last_active = next.profiles.first().map(|p| p.coordinator.clone());
                }
                let removed_active = match_id(&s.queues.active_id);
                s.queues.persist(next)?;
                s.queues.pending_remove = None;
                s.queues.feedback = "Removed the saved queue from this PC.".into();
                if removed_active {
                    s.queues.active_id = s.queues.data.startup();
                    let config = s.queues.startup_config(demo);
                    s.switch_queue(config, cx);
                }
                crate::waiting_queues::profiles_changed(s, cx);
            }
            Message::Startup(id) => {
                if let Some(i) = &id
                    && s.queues
                        .data
                        .find(i)
                        .is_none_or(|p| p.coordinator.is_empty())
                {
                    return Err("Choose a configured queue.".into());
                }
                if id == s.queues.data.startup_queue {
                    return Ok(());
                }
                let mut next = s.queues.data.clone();
                next.startup_queue = id;
                if next.startup_queue.is_none() {
                    next.last_active = s.queues.active_id.clone();
                }
                s.queues.persist(next)?;
                s.queues.feedback = "Saved the startup queue preference.".into();
            }
            Message::Reload => {
                if !demo {
                    let mut state = State::load();
                    if state.unavailable {
                        return Err(state.feedback);
                    }
                    if let Some(p) = s
                        .queues
                        .active()
                        .and_then(|p| state.data.find(&p.coordinator))
                    {
                        state.active_id = Some(p.coordinator.clone());
                    }
                    let cfg = state.startup_config(false);
                    s.queues = state;
                    s.switch_queue(cfg, cx);
                }
                crate::waiting_queues::profiles_changed(s, cx);
            }
            Message::WorkerSetup => {
                if let Some(p) = s.queues.active() {
                    s.draft = p.config.clone();
                }
                let id = s.queues.active().map_or("", |p| p.coordinator.as_str());
                s.onboarding.switch_queue(&s.draft.worker_checkout, id);
                s.page = Page::Setup;
            }
            Message::Create => {
                s.queues.add = None;
                s.onboarding.switch_queue("", "");
                onboarding::update(s, onboarding::Message::CoordinatorSetup, cx);
            }
        }
        Ok(())
    })();
    if let Err(e) = outcome {
        s.queues.feedback = e;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{Arc, Barrier};

    struct Temp(PathBuf);
    impl Temp {
        fn new(name: &str) -> Self {
            let path = std::env::temp_dir().join(format!(
                "sb-queues-{name}-{}-{}",
                std::process::id(),
                chrono::Utc::now().timestamp_nanos_opt().unwrap()
            ));
            fs::create_dir(&path).unwrap();
            Self(path)
        }
        fn checkout(&self, directory: &str, repo: &str, storage: &str) -> Config {
            let path = self.0.join(directory);
            fs::create_dir_all(&path).unwrap();
            fs::write(
                path.join("signing-host.json"),
                serde_json::to_vec(
                    &serde_json::json!({"coordinator":repo,"storageDirectory":storage}),
                )
                .unwrap(),
            )
            .unwrap();
            Config {
                worker_checkout: path.to_string_lossy().into(),
                worker_name: "WORKSTATION".into(),
            }
        }
    }
    impl Drop for Temp {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn appearance_defaults_for_old_settings_and_survives_queue_changes_and_restart() {
        let tmp = Temp::new("theme");
        fs::write(
            tmp.0.join("queues.json"),
            r#"{"schema":1,"profiles":[],"lastActive":null,"startupQueue":null}"#,
        )
        .unwrap();
        let load = || State::new(disk(&tmp.0, None, None).unwrap(), Some(tmp.0.clone()));
        let mut state = load();
        let mut stale = load();
        assert_eq!(state.theme(), Theme::System);
        assert_eq!(state.sidebar_style(), SidebarStyle::Navy);
        state.set_theme(Theme::Dark).unwrap();
        state.set_sidebar_style(SidebarStyle::Windows).unwrap();
        state
            .save_worker(tmp.checkout("one", "example/one", "Worker One"), false)
            .unwrap();
        state
            .save_worker(tmp.checkout("two", "example/two", "Worker Two"), false)
            .unwrap();
        assert!(stale.set_theme(Theme::Light).is_err());
        assert!(stale.set_sidebar_style(SidebarStyle::Windows).is_err());
        let mut relaunched = load();
        assert_eq!(relaunched.active().unwrap().coordinator, "example/two");
        assert_eq!(relaunched.theme(), Theme::Dark);
        assert_eq!(relaunched.sidebar_style(), SidebarStyle::Windows);
        relaunched.set_theme(Theme::Light).unwrap();
        assert_eq!(load().sidebar_style(), SidebarStyle::Windows);
        relaunched.set_sidebar_style(SidebarStyle::Navy).unwrap();
        let restored = load();
        assert_eq!(restored.theme(), Theme::Light);
        assert_eq!(restored.sidebar_style(), SidebarStyle::Navy);
        assert_eq!(restored.active().unwrap().coordinator, "example/two");
        relaunched.set_theme(Theme::System).unwrap();
        assert_eq!(load().theme(), Theme::System);
    }

    #[test]
    fn migrate_existing_checkout_once_and_honor_startup_preference() {
        let tmp = Temp::new("migrate");
        let folder = tmp.0.join("SignBouncer");
        fs::create_dir(&folder).unwrap();
        let first = tmp.checkout("first", "Example/MixedCaseQueue", "Sign Worker");
        let second = tmp.checkout("second", "Example/Second", "Other Sign Worker");
        fs::write(
            folder.join("settings.json"),
            serde_json::to_vec(&first).unwrap(),
        )
        .unwrap();
        let original = disk(&folder, None, None).unwrap();
        assert_eq!(original.profiles.len(), 1);
        assert_eq!(
            original.startup().as_deref(),
            Some("Example/MixedCaseQueue")
        );
        let mut running = State::new(original, Some(folder.clone()));
        running.save_worker(second.clone(), false).unwrap();
        assert_eq!(running.active().unwrap().config, second);
        let mut updated = running.data.clone();
        updated.startup_queue = Some("Example/MixedCaseQueue".into());
        running.persist(updated).unwrap();
        assert_eq!(running.active().unwrap().config, second);
        let mut relaunched = State::new(disk(&folder, None, None).unwrap(), Some(folder.clone()));
        assert_eq!(relaunched.startup_config(false), first);
        let mut cleared = relaunched.data.clone();
        cleared.profiles.clear();
        cleared.last_active = None;
        cleared.startup_queue = None;
        relaunched.persist(cleared).unwrap();
        assert!(disk(&folder, None, None).unwrap().profiles.is_empty());
        assert!(folder.join("settings.json").is_file());
    }

    #[test]
    fn disconnected_legacy_profile_can_be_repaired_but_never_retargets_automatically() {
        let tmp = Temp::new("repair");
        let config = tmp.checkout("legacy", "Example/Initial", "Existing");
        let folder = tmp.0.join("SignBouncer");
        fs::create_dir(&folder).unwrap();
        fs::write(
            folder.join("settings.json"),
            serde_json::to_vec(&config).unwrap(),
        )
        .unwrap();
        fs::remove_file(Path::new(&config.worker_checkout).join("signing-host.json")).unwrap();
        let mut state = State::new(disk(&folder, None, None).unwrap(), Some(folder.clone()));
        assert!(state.startup_config(false).worker_checkout.is_empty());
        assert_eq!(state.active().unwrap().config, config);
        let moved = tmp.checkout("moved", "Example/Initial", "Existing");
        state.save_worker(moved.clone(), false).unwrap();
        assert_eq!(state.profiles().len(), 1);
        let rewritten = tmp.checkout("moved", "Example/Different", "Existing");
        assert!(state.startup_config(false).worker_checkout.is_empty());
        assert!(state.save_worker(rewritten, false).is_err());
        assert_eq!(state.active().unwrap().coordinator, "Example/Initial");
    }

    #[test]
    fn contextual_shortcuts_require_the_same_active_coordinator() {
        let mut state = State::demo();
        let previous = state.active().unwrap().coordinator.clone();
        assert!(state.active_for(&previous.to_uppercase()).is_some());
        state
            .save_worker(state.profiles()[1].config.clone(), true)
            .unwrap();
        assert!(state.active_for(&previous).is_none());
        assert!(state.active_for("").is_none());
        assert_eq!(
            state
                .active_for("NORTHSTAR-LABS/RELAY-SIGNING")
                .unwrap()
                .coordinator,
            "northstar-labs/relay-signing"
        );
    }

    #[test]
    fn saved_root_and_identity_are_case_insensitive_and_checked_before_use() {
        let tmp = Temp::new("roots");
        let first = tmp.checkout("first", "Example/First", "Worker");
        let second = tmp.checkout("second", "Example/Second", "worker");
        let mut state = State::new(Saved::default(), None);
        state.save_worker(first.clone(), false).unwrap();
        assert!(
            state
                .save_worker(second.clone(), false)
                .unwrap_err()
                .contains("storage")
        );
        fs::remove_file(Path::new(&first.worker_checkout).join("signing-host.json")).unwrap();
        assert!(state.save_worker(second, false).is_err());
        let dup = tmp.checkout("other", "example/first", "Other");
        assert!(
            state
                .data
                .remember(Profile::from_checkout(dup).unwrap(), false, false)
                .is_err()
        );
        assert_eq!(state.profiles().len(), 1);
    }

    #[test]
    fn racing_edits_do_not_overwrite_another_windows_settings() {
        let tmp = Temp::new("race");
        let folder = tmp.0.join("settings");
        let before = disk(&folder, None, None).unwrap();
        let gate = Arc::new(Barrier::new(2));
        let edits: Vec<_> = ["one", "two"]
            .into_iter()
            .map(|name| {
                let config = tmp.checkout(name, &format!("example/{name}"), name);
                let mut after = before.clone();
                after
                    .remember(Profile::from_checkout(config).unwrap(), true, false)
                    .unwrap();
                let (folder, expected, gate) = (folder.clone(), before.clone(), gate.clone());
                std::thread::spawn(move || {
                    gate.wait();
                    disk(&folder, Some(&expected), Some(&after))
                })
            })
            .collect();
        let results: Vec<_> = edits.into_iter().map(|t| t.join().unwrap()).collect();
        assert_eq!(results.iter().filter(|r| r.is_ok()).count(), 1);
        assert!(results.iter().any(|r| {
            r.as_ref()
                .is_err_and(|e| e.to_string().contains("Another SignBouncer window"))
        }));
        assert_eq!(disk(&folder, None, None).unwrap().profiles.len(), 1);
        fs::write(folder.join("queues.json"), b"damaged").unwrap();
        assert!(disk(&folder, None, None).is_err());
        assert_eq!(fs::read(folder.join("queues.json")).unwrap(), b"damaged");
    }
}

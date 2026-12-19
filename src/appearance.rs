use crate::{Console, Msg, queues};
use serde::{Deserialize, Serialize};
use std::rc::Rc;
use windows_reactor::*;

#[derive(Clone, Copy, Debug, Default, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum Theme {
    Light,
    Dark,
    #[default]
    #[serde(other)]
    System,
}

impl Theme {
    pub(crate) fn window_theme(self) -> WindowTheme {
        match self {
            Self::System => WindowTheme::System,
            Self::Light => WindowTheme::Light,
            Self::Dark => WindowTheme::Dark,
        }
    }
}

pub(crate) fn selector(s: &Console, cx: &ViewContext<Console>) -> View {
    const CHOICES: [(Theme, &str); 3] = [
        (Theme::System, "System"),
        (Theme::Light, "Light"),
        (Theme::Dark, "Dark"),
    ];
    let active = s.queues.theme();
    let items: Vec<View> = CHOICES
        .iter()
        .map(|&(theme, label)| {
            SelectorBarItem::new()
                .text(label)
                .automation_name(format!("{label} theme"))
                .automation_id(format!("theme-{}", label.to_ascii_lowercase()))
                .is_selected(theme == active)
                .into()
        })
        .collect();
    let sender = cx.sender();
    SelectorBar::new()
        .automation_name("App theme")
        .automation_id("theme-selector")
        .items(items)
        .on_selected_text_changed(move |label: Option<Rc<str>>| {
            if let Some((theme, _)) = CHOICES
                .into_iter()
                .find(|(_, name)| Some(*name) == label.as_deref())
                && theme != active
            {
                let _ = sender.send(Msg::Queues(queues::Message::Theme(theme)));
            }
        })
        .into()
}

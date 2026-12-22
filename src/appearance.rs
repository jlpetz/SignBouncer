use crate::{Console, Msg, queues};
use serde::{Deserialize, Serialize};
use std::rc::Rc;
use windows_reactor::*;
use windows_sys::Win32::UI::{
    Accessibility::{HCF_HIGHCONTRASTON, HIGHCONTRASTW},
    WindowsAndMessaging::{SPI_GETHIGHCONTRAST, SystemParametersInfoW},
};

#[derive(Clone, Copy, Debug, Default, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum SidebarStyle {
    Windows,
    #[default]
    #[serde(other)]
    Navy,
}

const NAVY_SURFACE: Color = Color::rgb(38, 53, 63);
const NAVY_SELECTED: Color = Color::rgb(46, 68, 75);

pub(crate) struct SidebarPalette {
    pub background: Brush,
    pub selector_background: Brush,
    pub text: Brush,
    pub detail: Brush,
    pub accent: Brush,
    pub selected: Option<Color>,
}

impl SidebarPalette {
    pub fn current(style: SidebarStyle) -> Self {
        if style == SidebarStyle::Windows || use_contrast_theme() {
            return Self {
                background: ThemeBrush::SolidBackground.into(),
                selector_background: ThemeBrush::SolidBackground.into(),
                text: ThemeBrush::PrimaryText.into(),
                detail: ThemeBrush::PrimaryText.into(),
                accent: ThemeBrush::AccentText.into(),
                selected: None,
            };
        }
        Self {
            background: Color::rgb(23, 37, 47).into(),
            selector_background: NAVY_SURFACE.into(),
            text: Color::rgb(245, 249, 248).into(),
            detail: Color::rgb(184, 205, 206).into(),
            accent: Color::rgb(143, 229, 197).into(),
            selected: Some(NAVY_SELECTED),
        }
    }

    pub fn release_button(&self, button: Button, label: &str) -> Button {
        if self.selected.is_none() {
            return button;
        }
        button
            .background(NAVY_SURFACE)
            .content(crate::views::txt(label, 14.).foreground(self.text))
            .resource_overrides(
                ResourceOverrides::new()
                    .set("ButtonBackgroundPointerOver", NAVY_SELECTED)
                    .set("ButtonBackgroundPressed", NAVY_SURFACE)
                    .set("ButtonBorderBrush", NAVY_SELECTED)
                    .set("ButtonBorderBrushPointerOver", NAVY_SELECTED)
                    .set("ButtonBorderBrushPressed", NAVY_SELECTED),
            )
    }
}

fn use_contrast_theme() -> bool {
    let mut contrast = HIGHCONTRASTW {
        cbSize: size_of::<HIGHCONTRASTW>() as u32,
        ..Default::default()
    };
    // SPI_GETHIGHCONTRAST writes the current user's settings into this sized structure.
    let read = unsafe {
        SystemParametersInfoW(
            SPI_GETHIGHCONTRAST,
            contrast.cbSize,
            (&raw mut contrast).cast(),
            0,
        )
    };
    read == 0 || contrast.dwFlags & HCF_HIGHCONTRASTON != 0
}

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

const THEMES: [(Theme, &str); 3] = [
    (Theme::System, "System"),
    (Theme::Light, "Light"),
    (Theme::Dark, "Dark"),
];

fn windows_selector(active: Theme, cx: &ViewContext<Console>) -> View {
    let items: Vec<View> = THEMES
        .into_iter()
        .map(|(theme, label)| {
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
            if let Some((theme, _)) = THEMES
                .into_iter()
                .find(|(_, name)| Some(*name) == label.as_deref())
                && theme != active
            {
                let _ = sender.send(Msg::Queues(queues::Message::Theme(theme)));
            }
        })
        .into()
}

pub(crate) fn selector(s: &Console, cx: &ViewContext<Console>, palette: &SidebarPalette) -> View {
    let active = s.queues.theme();
    let Some(selected_fill) = palette.selected else {
        return windows_selector(active, cx);
    };
    let mut items = Vec::<View>::new();
    for (column, (theme, label)) in THEMES.into_iter().enumerate() {
        let selected = theme == active;
        let sender = cx.sender();
        let radio = RadioButton::new()
            .group_name("app-theme")
            .automation_name(format!("{label} theme"))
            .automation_id(format!("theme-{}", label.to_ascii_lowercase()))
            .min_width(0.)
            .horizontal_alignment(HorizontalAlignment::Stretch)
            .content(
                TextBlock::new()
                    .text(label)
                    .font_size(12.)
                    .margin(Thickness::new(-5., 0., 0., 0.))
                    .foreground(palette.text),
            )
            .is_checked(selected)
            .on_checked(move |checked: Option<bool>| {
                if checked == Some(true) && !selected {
                    let _ = sender.send(Msg::Queues(queues::Message::Theme(theme)));
                }
            });
        let fill = if selected {
            selected_fill.into()
        } else {
            palette.selector_background
        };
        // Paint only the native radio glyph. The radio keeps its label, keyboard focus,
        // selection semantics and full hit area. Windows paints contrast themes itself.
        let mut dot = Ellipse::new().width(10.).height(10.);
        dot = if selected {
            dot.fill(palette.accent)
        } else {
            dot.stroke(palette.detail).stroke_thickness(1.)
        };
        let indicator = Border::new()
            .width(20.)
            .height(22.)
            .horizontal_alignment(HorizontalAlignment::Left)
            .vertical_alignment(VerticalAlignment::Center)
            .background(fill)
            .is_hit_test_visible(false)
            .content(dot);
        items.push(
            Border::new()
                .grid_column(column as i32)
                .corner_radius(4.)
                .background(fill)
                .content(Grid::new().children((radio, indicator)))
                .into(),
        );
    }
    Border::new()
        .background(palette.selector_background)
        .corner_radius(4.)
        .automation_name("App theme")
        .automation_id("theme-selector")
        .padding(2.)
        .content(
            Grid::new()
                .columns([GridLength::Star(1.2), GridLength::STAR, GridLength::STAR])
                .children(items),
        )
        .into()
}

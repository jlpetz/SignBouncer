use crate::{Console, Msg, queues};
use serde::{Deserialize, Serialize};
use windows_reactor::*;
use windows_sys::Win32::UI::{
    Accessibility::{HCF_HIGHCONTRASTON, HIGHCONTRASTW},
    WindowsAndMessaging::{SPI_GETHIGHCONTRAST, SystemParametersInfoW},
};

pub(crate) struct SidebarPalette {
    pub background: Brush,
    pub selector_background: Brush,
    pub text: Brush,
    pub detail: Brush,
    pub accent: Brush,
    pub selected: Option<Color>,
}

impl SidebarPalette {
    pub fn current() -> Self {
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
        if read == 0 || contrast.dwFlags & HCF_HIGHCONTRASTON != 0 {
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
            selector_background: Color::rgb(38, 53, 63).into(),
            text: Color::rgb(245, 249, 248).into(),
            detail: Color::rgb(184, 205, 206).into(),
            accent: Color::rgb(143, 229, 197).into(),
            selected: Some(Color::rgb(46, 68, 75)),
        }
    }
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

pub(crate) fn selector(s: &Console, cx: &ViewContext<Console>, palette: &SidebarPalette) -> View {
    const CHOICES: [(Theme, &str); 3] = [
        (Theme::System, "System"),
        (Theme::Light, "Light"),
        (Theme::Dark, "Dark"),
    ];
    let active = s.queues.theme();
    let mut items = Vec::<View>::new();
    for (column, (theme, label)) in CHOICES.into_iter().enumerate() {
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
        let Some(selected_fill) = palette.selected else {
            items.push(radio.grid_column(column as i32).into());
            continue;
        };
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

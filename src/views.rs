use super::*;

const NAVY: Color = Color::rgb(23, 37, 47);
const MINT: Color = Color::rgb(143, 229, 197);
const WHITE: Color = Color::rgb(245, 249, 248);
const MUTED: Color = Color::rgb(184, 205, 206);
const NAV_ACTIVE: Color = Color::rgb(46, 68, 75);

fn txt(label: impl AsRef<str>, size: f64) -> TextBlock {
    TextBlock::new()
        .text(label)
        .font_size(size)
        .text_wrapping(TextWrapping::Wrap)
}
fn bold(label: impl AsRef<str>, size: f64) -> TextBlock {
    txt(label, size).font_weight(FontWeight::SEMI_BOLD)
}
fn muted(label: impl AsRef<str>) -> TextBlock {
    txt(label, 13.).opacity(0.78)
}
fn horizontal() -> StackPanel {
    StackPanel::new()
        .orientation(Orientation::Horizontal)
        .spacing(8.)
}
fn card(body: impl Into<View>) -> Border {
    Border::new()
        .corner_radius(8.)
        .border_thickness(1.)
        .border_brush(ThemeBrush::CardStroke)
        .background(ThemeBrush::CardBackground)
        .padding(16.)
        .content(body)
}
fn button(label: impl AsRef<str>, msg: Msg, cx: &ViewContext<Console>) -> Button {
    Button::new()
        .content(label.as_ref())
        .on_click(cx.message(msg))
}
fn glyph(code: &str, size: f64, color: Color) -> TextBlock {
    TextBlock::new()
        .font_family("Segoe Fluent Icons")
        .text(code)
        .font_size(size)
        .foreground(color)
}
fn nav(s: &Console, cx: &ViewContext<Console>) -> Border {
    let mut items: Vec<View> = Vec::new();
    for (page, label, icon) in [
        (Page::Waiting, "Waiting", "\u{e8b5}"),
        (Page::Trace, "Trace", "\u{e9d5}"),
        (Page::Setup, "Setup", "\u{e713}"),
    ] {
        let active = s.page == page;
        let row = horizontal().spacing(12.).children((
            glyph(icon, 16., if active { MINT } else { MUTED })
                .vertical_alignment(VerticalAlignment::Center),
            txt(label, 15.).foreground(WHITE),
        ));
        let mut b = Button::new()
            .content(row)
            .automation_name(label)
            .automation_id(format!("nav-{}", label.to_lowercase()))
            .horizontal_alignment(HorizontalAlignment::Stretch)
            .horizontal_content_alignment(HorizontalAlignment::Left)
            .padding(Thickness::xy(12., 10.))
            .style(ButtonStyle::Subtle)
            .on_click(cx.message(Msg::Page(page)));
        if active {
            b = b.background(NAV_ACTIVE);
        }
        items.push(b.into());
    }
    let worker = if s.config.worker_name.is_empty() {
        "Unconfigured worker"
    } else {
        &s.config.worker_name
    };
    let brand = horizontal().spacing(9.).children((
        Image::new()
            .source_data(EncodedImage::from_static(include_bytes!(
                "../assets/signbouncer-64.png"
            )))
            .width(34.)
            .height(34.),
        bold("SignBouncer", 20.)
            .foreground(WHITE)
            .vertical_alignment(VerticalAlignment::Center),
    ));
    let platform = StackPanel::new().spacing(4.).children((
        txt("WORKER", 11.)
            .foreground(MINT)
            .font_weight(FontWeight::BOLD),
        bold(worker, 14.).foreground(WHITE),
        txt(
            if s.demo {
                "Demo session"
            } else if s.connected {
                "GitHub connected"
            } else {
                "GitHub disconnected"
            },
            12.,
        )
        .foreground(MUTED),
    ));
    Border::new()
        .background(NAVY)
        .padding(Thickness::xy(16., 24.))
        .content(
            Grid::new()
                .rows([GridLength::Auto, GridLength::STAR, GridLength::Auto])
                .row_spacing(38.)
                .children((
                    brand,
                    StackPanel::new().grid_row(1).spacing(4.).children(items),
                    Border::new().grid_row(2).content(platform),
                )),
        )
}
fn queue_card(s: &Console, r: &Release, cx: &ViewContext<Console>) -> Border {
    let id = r.identity();
    let choose = id.clone();
    let checkbox = CheckBox::new()
        .is_checked(s.selected.contains(&id))
        .automation_name(format!("Select {} · {}", r.title, r.repository))
        .is_enabled(s.active.is_none() && s.review.is_none())
        .on_is_checked_changed(
            cx.callback(move |v: Option<bool>| Msg::Choose(choose.clone(), v.unwrap_or(false))),
        );
    let links = horizontal().children((
        button("Build", Msg::Link(id.clone(), false), cx)
            .style(ButtonStyle::TextLink)
            .automation_name(format!("Open build for {}", r.title)),
        button("Changes", Msg::Link(id, true), cx)
            .is_enabled(r.changes_link().is_some())
            .style(ButtonStyle::TextLink)
            .automation_name(format!("Open changes for {}", r.title)),
    ));
    let now = Utc::now();
    let times = StackPanel::new().spacing(3.).children((
        bold(format!("Waiting {}", model::age(r.waiting_since, now)), 15.),
        muted(if r.submitted_at.is_none() {
            "Submission time unknown".into()
        } else {
            format!("Submitted {} ago", model::age(r.submitted_at, now))
        }),
    ));
    let text = StackPanel::new().grid_column(1).spacing(2.).children((
        muted(format!("{}  /  Attempt {}", r.repository, r.attempt)),
        bold(&r.title, 18.),
        txt(r.files.join("   ·   "), 13.),
    ));
    card(
        Grid::new()
            .columns([GridLength::Auto, GridLength::STAR, GridLength::Pixel(150.)])
            .column_spacing(8.)
            .children((
                checkbox.vertical_alignment(VerticalAlignment::Top),
                text,
                StackPanel::new().grid_column(2).children((times, links)),
            )),
    )
}

fn waiting(s: &Console, cx: &ViewContext<Console>) -> View {
    if let Some((mode, items)) = &s.review {
        let sign = *mode == Mode::Sign;
        let mut rows:Vec<View>=vec![bold(if sign{"Review signing approval"}else{"Review rejection"},24.).into(),
            txt(if sign{"Confirm each release below. The worker handles one release at a time. Windows may ask for your PIN during signing."}
                else{"Confirm each release below. GitHub will reject its signing request."},15.).into()];
        for r in items {
            rows.push(
                card(StackPanel::new().spacing(4.).children((
                    bold(&r.title, 17.),
                    muted(format!(
                        "{} · Run {} · Attempt {}",
                        r.repository, r.run_id, r.attempt
                    )),
                    txt(r.files.join("  ·  "), 14.),
                )))
                .into(),
            );
        }
        rows.push(
            horizontal()
                .children((
                    button(
                        if sign {
                            "Confirm signing"
                        } else {
                            "Confirm rejection"
                        },
                        Msg::Confirm,
                        cx,
                    )
                    .style(ButtonStyle::Accent),
                    button("Back", Msg::Back, cx),
                ))
                .into(),
        );
        return StackPanel::new().spacing(12.).children(rows).into();
    }
    let mut rows: Vec<View> = vec![];
    let count = s.releases.len();
    let desc = if count == 1 { "request" } else { "requests" };
    let selected = s.selected.len();
    let allowed = selected > 0 && s.connected && s.active.is_none();
    let subhead = Grid::new()
        .columns([GridLength::STAR, GridLength::Auto])
        .children((
            StackPanel::new().spacing(3.).children((
                bold(format!("{count} {desc}"), 19.),
                muted(if selected == 0 {
                    "Select releases to review.".into()
                } else {
                    format!("{selected} selected")
                }),
            )),
            horizontal()
                .grid_column(1)
                .vertical_alignment(VerticalAlignment::Center)
                .children((
                    button("Reject…", Msg::Review(Mode::Reject), cx).is_enabled(allowed),
                    button("Approve…", Msg::Review(Mode::Sign), cx)
                        .style(ButtonStyle::Accent)
                        .is_enabled(allowed),
                )),
        ));
    rows.push(subhead.into());
    if count == 0 {
        rows.push(
            card(StackPanel::new().spacing(5.).children((
                bold("No releases waiting", 18.),
                muted(if s.listening {
                    "New requests appear here while listening."
                } else {
                    "Refresh or resume listening to check GitHub."
                }),
            )))
            .into(),
        );
    }
    for r in &s.releases {
        rows.push(queue_card(s, r, cx).into());
    }
    StackPanel::new().spacing(10.).children(rows).into()
}

fn setup(s: &Console, cx: &ViewContext<Console>) -> View {
    let edit = s.active.is_none() && s.review.is_none();
    let fields = StackPanel::new().spacing(14.).children((
        bold("Worker registration", 20.),
        muted("Use the checkout that contains your signing policy and worker scripts."),
        TextBox::new()
            .header("Private worker checkout")
            .text(&s.draft.worker_checkout)
            .placeholder_text(r"C:\Signing\worker")
            .automation_id("checkout")
            .is_enabled(edit)
            .on_text_changed(cx.callback(|v: std::rc::Rc<str>| Msg::Checkout(v.to_string()))),
        TextBox::new()
            .header("Worker name")
            .text(&s.draft.worker_name)
            .automation_id("worker-name")
            .is_enabled(edit)
            .on_text_changed(cx.callback(|v: std::rc::Rc<str>| Msg::Name(v.to_string()))),
        muted("The Windows computer name is filled in on first use."),
        button("Save and check worker", Msg::Setup, cx)
            .style(ButtonStyle::Accent)
            .is_enabled(edit),
    ));
    StackPanel::new().spacing(12.).children((
        card(fields),
        card(StackPanel::new().spacing(5.).children((bold("Before connecting",17.),
            txt("Install PowerShell 7.6 or later, GitHub CLI, Windows SDK SignTool and your smart-card minidriver. Sign in to GitHub CLI and insert the signing key.",14.))))
    )).into()
}

fn trace(s: &Console) -> View {
    let mut children: Vec<View> = vec![
        bold("Session events", 19.).into(),
        muted(if s.demo {
            "Example events · local time"
        } else {
            "Local time · the newest event appears first"
        })
        .into(),
    ];
    if s.lines.is_empty() {
        children.push(card(muted("No events in this session.")).into());
    }
    for line in s.lines.iter().rev().take(500) {
        children.push(
            Border::new()
                .border_brush(ThemeBrush::CardStroke)
                .border_thickness(Thickness::new(0., 0., 0., 1.))
                .padding(Thickness::xy(0., 9.))
                .content(
                    Grid::new()
                        .columns([GridLength::Pixel(112.), GridLength::STAR])
                        .column_spacing(12.)
                        .children((
                            txt(model::stamp(line.at), 14.).font_family("Consolas"),
                            txt(&line.text, 14.).grid_column(1),
                        )),
                )
                .into(),
        );
    }
    if !s.demo {
        children.push(
            muted(if crate::journal::writing() {
                r"Session logs are saved in %LOCALAPPDATA%\SignBouncer\logs."
            } else {
                "A local trace file has not been opened."
            })
            .into(),
        );
    }
    StackPanel::new().spacing(6.).children(children).into()
}

pub(super) fn console(s: &Console, cx: &mut ViewContext<Console>) -> View {
    cx.window_title(if s.demo {
        "SignBouncer — Demo"
    } else {
        "SignBouncer"
    });
    let mut visuals = WindowVisuals::new()
        .client_size(1040., 740.)
        .constraints(WindowConstraints {
            min_width: Some(830.),
            min_height: Some(530.),
            ..Default::default()
        })
        .backdrop(SystemBackdrop::Mica);
    static ICON: std::sync::OnceLock<Option<String>> = std::sync::OnceLock::new();
    let icon = ICON.get_or_init(|| {
        let path = std::env::current_exe()
            .ok()?
            .with_file_name("signbouncer.ico");
        path.is_file().then(|| path.to_string_lossy().into_owned())
    });
    if let Some(path) = icon {
        visuals = visuals.icon(path.as_str());
    }
    cx.window_visuals(visuals);
    let (title, subtitle) = match s.page {
        Page::Waiting => ("Waiting", "Review releases ready for a signing decision."),
        Page::Trace => ("Trace", "Follow the timing of worker and GitHub events."),
        Page::Setup => (
            "Worker setup",
            "Connect this machine to your private signing worker.",
        ),
    };
    let header = StackPanel::new()
        .spacing(4.)
        .children((bold(title, 34.), txt(subtitle, 15.).opacity(0.78)));
    let account = if s.connected && !s.account.is_empty() {
        format!("GitHub  ·  {}", s.account)
    } else if s.connected {
        "GitHub connected".into()
    } else {
        "GitHub disconnected".into()
    };
    let mut controls = vec![
        button(
            if s.listening {
                "Pause listening"
            } else {
                "Resume listening"
            },
            Msg::Listening,
            cx,
        )
        .is_enabled(s.review.is_none() && s.active.is_none())
        .into(),
        button("Refresh", Msg::Refresh, cx)
            .is_enabled(s.review.is_none() && s.active.is_none())
            .into(),
    ];
    if s.active.is_some() {
        controls = vec![button("Stop local work", Msg::Stop, cx).into()];
    }
    let state = card(
        Grid::new()
            .columns([GridLength::STAR, GridLength::Auto])
            .children((
                StackPanel::new()
                    .spacing(2.)
                    .children((bold(&s.status, 16.), muted(account))),
                horizontal()
                    .grid_column(1)
                    .vertical_alignment(VerticalAlignment::Center)
                    .children(controls),
            )),
    );
    let body = match s.page {
        Page::Waiting => waiting(s, cx),
        Page::Trace => trace(s),
        Page::Setup => setup(s, cx),
    };
    let mut parts: Vec<View> = vec![header.into()];
    if s.page != Page::Setup || s.active.is_some() {
        parts.push(state.into());
    }
    if !s.notice.is_empty() {
        parts.push(card(txt(&s.notice, 14.)).into());
    }
    parts.push(body);
    let work = ScrollViewer::new().grid_column(1).content(
        Border::new()
            .padding(Thickness::xy(32., 24.))
            .content(StackPanel::new().spacing(20.).children(parts)),
    );
    Grid::new()
        .columns([GridLength::Pixel(194.), GridLength::STAR])
        .children((nav(s, cx), work))
        .into()
}

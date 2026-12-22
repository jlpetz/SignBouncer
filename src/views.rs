use super::*;

pub(crate) fn txt(label: impl AsRef<str>, size: f64) -> TextBlock {
    TextBlock::new()
        .text(label)
        .font_size(size)
        .text_wrapping(TextWrapping::Wrap)
}
pub(crate) fn bold(label: impl AsRef<str>, size: f64) -> TextBlock {
    txt(label, size).font_weight(FontWeight::SEMI_BOLD)
}
pub(crate) fn muted(label: impl AsRef<str>) -> TextBlock {
    txt(label, 13.).opacity(0.78)
}
pub(crate) fn horizontal() -> StackPanel {
    StackPanel::new()
        .orientation(Orientation::Horizontal)
        .spacing(8.)
}
pub(crate) fn card(body: impl Into<View>) -> Border {
    Border::new()
        .corner_radius(8.)
        .border_thickness(1.)
        .border_brush(ThemeBrush::CardStroke)
        .background(ThemeBrush::CardBackground)
        .padding(16.)
        .content(body)
}
pub(crate) fn button(label: impl AsRef<str>, msg: Msg, cx: &ViewContext<Console>) -> Button {
    Button::new()
        .content(label.as_ref())
        .on_click(cx.message(msg))
}
pub(super) fn release_filter_box(
    value: &str,
    tab: &str,
    on_change: impl Fn(String) -> Msg + Copy + 'static,
    cx: &ViewContext<Console>,
) -> View {
    Grid::new()
        .columns([GridLength::STAR, GridLength::Auto])
        .column_spacing(8.)
        .children((
            TextBox::new()
                .automation_id(format!("{tab}-filter"))
                .automation_name("Filter releases")
                .placeholder_text("Filter by release, run ID or commit SHA")
                .text(value)
                .on_text_changed(cx.callback(move |v: std::rc::Rc<str>| on_change(v.to_string()))),
            button("Clear filter", on_change(String::new()), cx)
                .automation_id(format!("{tab}-clear-filter"))
                .is_enabled(!value.is_empty())
                .grid_column(1),
        ))
        .into()
}

fn glyph(code: &str, brush: Brush) -> TextBlock {
    TextBlock::new()
        .font_family("Segoe Fluent Icons")
        .text(code)
        .font_size(16.)
        .foreground(brush)
}
fn nav(s: &Console, cx: &ViewContext<Console>) -> Border {
    let palette = appearance::SidebarPalette::current(s.queues.sidebar_style());
    // Two columns leave room for both certificate fingerprints and the worker controls on
    // short laptop and remote desktops. Tab order follows the same row-major reading order.
    let columns = if s.sidebar_height < 620. { 2 } else { 1 };
    let pages = [
        (Page::Waiting, "Waiting", "\u{e8b5}"),
        (Page::Archive, "Archive", "\u{e81c}"),
        (Page::Projects, "Projects", "\u{e8b7}"),
        (Page::Queues, "Queues", "\u{e8fd}"),
        (Page::Trace, "Trace", "\u{e9d5}"),
        (Page::Setup, "Setup", "\u{e713}"),
    ];
    let mut items: Vec<View> = Vec::with_capacity(pages.len());
    for (index, (page, label, icon)) in pages.into_iter().enumerate() {
        let active = s.page == page;
        let row = horizontal().spacing(7.).children((
            glyph(
                icon,
                if active {
                    palette.accent
                } else {
                    palette.detail
                },
            )
            .vertical_alignment(VerticalAlignment::Center),
            txt(label, 14.).foreground(palette.text),
        ));
        let mut b = Button::new()
            .content(row)
            .automation_name(label)
            .automation_id(format!("nav-{}", label.to_lowercase()))
            .horizontal_alignment(HorizontalAlignment::Stretch)
            .horizontal_content_alignment(HorizontalAlignment::Left)
            .padding(Thickness::xy(7., 4.))
            .grid_row((index / columns) as i32)
            .grid_column((index % columns) as i32)
            .style(if active && palette.selected.is_none() {
                ButtonStyle::Default
            } else {
                ButtonStyle::Subtle
            })
            .on_click(cx.message(Msg::Page(page)));
        if active && let Some(fill) = palette.selected {
            b = b.background(fill);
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
            .foreground(palette.text)
            .vertical_alignment(VerticalAlignment::Center),
    ));
    let mut footer = Vec::<View>::new();
    let release_button = |label: &str, msg, id: &str| {
        palette.release_button(button(label, msg, cx).automation_id(id), label)
    };
    if let app_update::Status::Available(version) = &s.app_update
        && (s.compatibility_error.is_none()
            || s.required_app_version
                .as_deref()
                .is_some_and(|minimum| app_update::meets_minimum(version, minimum)))
    {
        footer.push(
            release_button(
                &format!("Open v{version} release"),
                Msg::OpenAppRelease,
                "open-app-release",
            )
            .horizontal_alignment(HorizontalAlignment::Stretch)
            .into(),
        );
    } else if s.compatibility_error.is_some() {
        footer.push(
            release_button(
                "View app releases",
                Msg::OpenCompatibleReleases,
                "open-compatible-releases",
            )
            .into(),
        );
    }
    footer.push(queue_certificate::sidebar(s, cx, &palette));
    footer.push(
        StackPanel::new()
            .spacing(2.)
            .children((
                txt("WORKER", 11.)
                    .foreground(palette.accent)
                    .font_weight(FontWeight::BOLD),
                bold(worker, 14.)
                    .foreground(palette.text)
                    .automation_id("sidebar-worker-name"),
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
                .foreground(palette.detail),
                txt(concat!("SignBouncer v", env!("CARGO_PKG_VERSION")), 12.)
                    .foreground(palette.detail)
                    .automation_id("app-version")
                    .is_text_selection_enabled(true),
            ))
            .into(),
    );
    footer.push(appearance::selector(s, cx, &palette));
    let platform = StackPanel::new().spacing(8.).children(footer);
    let navigation = Grid::new()
        .min_height((s.sidebar_height - 20.).max(0.))
        .rows([GridLength::Auto, GridLength::STAR, GridLength::Auto])
        .row_spacing(8.)
        .children((
            brand,
            Grid::new()
                .grid_row(1)
                .vertical_alignment(VerticalAlignment::Top)
                .columns(vec![GridLength::STAR; columns])
                .rows(vec![GridLength::Auto; pages.len().div_ceil(columns)])
                .column_spacing(2.)
                .row_spacing(2.)
                .children(items),
            Border::new().grid_row(2).content(platform),
        ));
    // Stretch the footer to the bottom at ordinary sizes. Allow the entire navigation pane
    // to scroll when text scaling, the update button or long certificate names need more room.
    let mut pane = Border::new().background(palette.background);
    if s.queues.sidebar_style() == appearance::SidebarStyle::Windows {
        pane = pane
            .border_brush(ThemeBrush::CardStroke)
            .border_thickness(Thickness::new(0., 0., 1., 0.));
    }
    pane.content(
        ScrollViewer::new()
            .automation_id("sidebar-scroll")
            .vertical_scroll_bar_visibility(ScrollBarVisibility::Auto)
            .content(
                Border::new()
                    .padding(Thickness::xy(10., 10.))
                    .content(navigation),
            ),
    )
}
fn queue_card(s: &Console, queue: &str, r: &Release, cx: &ViewContext<Console>) -> Border {
    let active_queue = crate::waiting_queues::is_active(s, queue);
    let choose_queue = queue.to_owned();
    let id = r.identity();
    let choose = id.clone();
    let checkbox = CheckBox::new()
        .is_checked(active_queue && s.selected.contains(&id))
        .automation_name(format!("Select {} · {}", r.title, r.repository))
        .is_enabled(
            s.signing_enabled() && !r.retryable() && s.active.is_none() && s.review.is_none(),
        )
        .on_is_checked_changed(cx.callback(move |v: Option<bool>| {
            Msg::Choose(choose_queue.clone(), choose.clone(), v.unwrap_or(false))
        }));
    let opening_changes = s.waiting_queues.opening_changes(queue, &id);
    let links = horizontal().children((
        button("Build", Msg::Link(queue.to_owned(), id.clone(), false), cx)
            .style(ButtonStyle::TextLink)
            .automation_name(format!("Open build for {}", r.title)),
        button(
            if opening_changes {
                "Opening…"
            } else {
                "Changes"
            },
            Msg::Link(queue.to_owned(), id.clone(), true),
            cx,
        )
        .is_enabled(
            !opening_changes && (r.changes_link().is_some() || r.changes_target().is_some()),
        )
        .style(ButtonStyle::TextLink)
        .automation_name(format!("Open changes for {}", r.title)),
    ));
    let now = Utc::now();
    let idle = s.active.is_none() && s.review.is_none() && !s.onboarding.busy();
    let running = s.progress.get(&id).filter(|_| active_queue);
    let up_next = active_queue && s.batch.iter().any(|item| item.identity() == id);
    let mut times: Vec<View> = Vec::new();
    if running.is_none() {
        let age = model::age(r.waiting_since, now);
        let summary = if up_next {
            "Up next".into()
        } else if r.kind == "Interrupted" {
            format!("Cancelled {age} ago")
        } else if r.retryable() {
            format!("Failed {age} ago")
        } else {
            format!("Waiting {age}")
        };
        times.push(bold(summary, 15.).into());
    }
    if let Some(at) = r.submitted_at {
        times.push(muted(format!("Submitted {} ago", model::age(Some(at), now))).into());
    }
    let heading = running.map_or_else(
        || r.title.clone(),
        |p| format!("{} · {}", r.title, p.heading(r)),
    );
    let mut details: Vec<View> = vec![
        muted(format!("{}  /  Attempt {}", r.repository, r.attempt)).into(),
        bold(heading, 18.).is_text_selection_enabled(true).into(),
    ];
    if !active_queue {
        details.insert(
            0,
            muted(format!("Queue · {queue}"))
                .is_text_selection_enabled(true)
                .into(),
        );
    }
    if let Some(p) = running {
        if r.has_progress {
            if p.outcome.is_none() {
                details.push(
                    txt(
                        format!("Current   {}", p.current(&s.config.worker_name)),
                        14.,
                    )
                    .is_text_selection_enabled(true)
                    .into(),
                );
                if let Some(next) = p.next(&s.config.worker_name) {
                    details.push(
                        txt(format!("Next   {next}"), 14.)
                            .is_text_selection_enabled(true)
                            .into(),
                    );
                }
            }
            if let Some(files) = p.round_files(r) {
                details.push(
                    muted(files.join("   ·   "))
                        .is_text_selection_enabled(true)
                        .into(),
                );
            }
            if let Some(detail) = &p.diagnostic {
                details.push(txt(detail, 14.).is_text_selection_enabled(true).into());
            }
        } else {
            details.push(
                txt(
                    p.last_trace.as_deref().unwrap_or("Checking the release."),
                    14.,
                )
                .is_text_selection_enabled(true)
                .into(),
            );
            details.push(
                muted("Update the private coordinator checkout for numbered progress.").into(),
            );
        }
        let (label, start) = p
            .approved
            .map_or(("Elapsed since selection", p.started), |at| {
                ("Elapsed since approval", at)
            });
        details.push(
            muted(format!(
                "{label}   {}",
                progress::elapsed(start, p.finished.unwrap_or(now))
            ))
            .into(),
        );
    } else if !r.batches.app.is_empty() || !r.batches.setup.is_empty() {
        let total = r.batches.rounds().count();
        for (i, (_, files)) in r.batches.rounds().enumerate() {
            details.push(
                txt(
                    format!("Round {} of {total}   {}", i + 1, files.join("   ·   ")),
                    13.,
                )
                .into(),
            );
        }
    } else {
        details.push(txt(r.files.join("   ·   "), 13.).into());
    }
    let mut actions: Vec<View> = Vec::new();
    if let Some(target) = running.and_then(|p| p.cancel_target(queue, r)) {
        let confirming = s.cancel_review.as_ref() == Some(&target);
        let cancelling = s.cancel_job.as_ref().is_some_and(|(key, _)| key == &target);
        if confirming {
            let files = running
                .and_then(|p| p.round_files(r))
                .map(|files| files.join(", "))
                .unwrap_or_default();
            details.push(txt(format!(
                "Cancel the {} signing job for {} · attempt {} ({files})? Once the release finishes, you can restart signing from Archive.",
                target.batch, r.title, r.attempt
            ), 14.).is_text_selection_enabled(true).into());
            actions.push(button("Confirm cancellation", Msg::CancelAttempt(target), cx).into());
            actions.push(button("Keep signing", Msg::KeepSigning, cx).into());
        } else {
            actions.push(
                button(
                    if cancelling {
                        "Cancelling…"
                    } else {
                        "Cancel signing job…"
                    },
                    Msg::ReviewCancellation(target),
                    cx,
                )
                .is_enabled(s.cancel_job.is_none())
                .into(),
            );
        }
    }
    if !active_queue {
        actions.push(use_queue_button(s, queue, cx).into());
    }
    if r.retryable() {
        details.push(
            txt(
                if r.kind == "Interrupted" {
                    "Signing was cancelled. The retained build can be retried.".into()
                } else {
                    r.failed_step.as_ref().map_or_else(
                        || "A signing job failed. Its retained build can be retried.".into(),
                        |step| format!("Failed before signing · {step}"),
                    )
                },
                14.,
            )
            .into(),
        );
        if active_queue && let Some(detail) = s.signing_failures.get(&id) {
            details.push(txt(detail, 14.).is_text_selection_enabled(true).into());
        }
        if active_queue && r.kind != "Interrupted" && r.failed_step.is_some() {
            actions.push(
                button(
                    "Project setup",
                    Msg::WaitingQueues(crate::waiting_queues::Message::Project(
                        queue.to_owned(),
                        id.clone(),
                    )),
                    cx,
                )
                .into(),
            );
        }
        if active_queue {
            actions.push(
                button(
                    if r.kind == "Interrupted" {
                        "Retry signing"
                    } else {
                        "Retry failed job"
                    },
                    Msg::Retry(queue.to_owned(), id.clone()),
                    cx,
                )
                .is_enabled(s.signing_enabled() && idle)
                .into(),
            );
            actions.push(
                button(
                    "Dismiss from Waiting",
                    Msg::Dismiss(queue.to_owned(), id),
                    cx,
                )
                .is_enabled(s.signing_enabled() && idle && r.can_dismiss)
                .into(),
            );
            if !r.can_dismiss {
                details.push(muted("Shared dismissal needs the updated coordinator and private repository write access.").into());
            }
        }
    }
    // Keep the two source links together when the full-width action row wraps.
    actions.push(links.horizontal_alignment(HorizontalAlignment::Left).into());
    let action_row = VariableSizedWrapGrid::new()
        .orientation(Orientation::Horizontal)
        .item_width(164.)
        .grid_row(1)
        .grid_column_span(3)
        .children(
            actions
                .into_iter()
                .map(|action| {
                    Border::new()
                        .padding(Thickness::new(0., 0., 6., 4.))
                        .horizontal_alignment(HorizontalAlignment::Left)
                        .content(action)
                        .into()
                })
                .collect::<Vec<View>>(),
        );
    let text = StackPanel::new()
        .grid_column(1)
        .spacing(4.)
        .children(details);
    let mut cells: Vec<View> = vec![
        text.into(),
        StackPanel::new()
            .spacing(3.)
            .grid_column(2)
            .children(times)
            .into(),
        action_row.into(),
    ];
    if active_queue && running.is_none() && !r.retryable() && !up_next {
        cells.push(checkbox.vertical_alignment(VerticalAlignment::Top).into());
    }
    card(
        Grid::new()
            .columns([GridLength::Auto, GridLength::STAR, GridLength::Pixel(150.)])
            .rows([GridLength::Auto, GridLength::Auto])
            .row_spacing(8.)
            .column_spacing(8.)
            .children(cells),
    )
}

fn use_queue_button(s: &Console, name: &str, cx: &ViewContext<Console>) -> Button {
    button(
        "Use queue",
        Msg::Queues(crate::queues::Message::Activate(name.to_owned())),
        cx,
    )
    .is_enabled(s.can_switch_queue())
    .automation_name(format!("Use queue {name}"))
}

fn waiting_cards<'a>(
    s: &Console,
    items: Vec<(&'a str, &'a Release)>,
    cx: &ViewContext<Console>,
) -> View {
    StackPanel::new()
        .spacing(10.)
        .keyed_children(items.into_iter().map(|(queue, release)| {
            keyed(
                format!("{}:{}", queue.to_ascii_lowercase(), release.identity()),
                queue_card(s, queue, release, cx),
            )
        }))
        .into()
}

fn waiting(s: &Console, cx: &ViewContext<Console>) -> View {
    let active_queue = crate::waiting_queues::active(s);
    if let Some((mode, items)) = &s.review {
        let sign = *mode == Mode::Sign;
        let mut rows:Vec<View>=vec![bold(if sign{"Review signing approval"}else{"Review rejection"},24.).into(),
            muted(format!("Queue · {active_queue}")).into(),
            txt(if sign{"Approve the releases below. GitHub can prepare several releases while this PC confirms and signs one round at a time. Windows may ask for your PIN."}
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
                        Msg::Confirm(active_queue.to_owned()),
                        cx,
                    )
                    .style(ButtonStyle::Accent),
                    button("Back", Msg::Back, cx),
                ))
                .into(),
        );
        return StackPanel::new().spacing(12.).children(rows).into();
    }
    let mut rows = vec![release_filter_box(
        &s.waiting_filter,
        "waiting",
        Msg::WaitingFilter,
        cx,
    )];
    let query = &s.waiting_filter;
    let active_query = crate::waiting_queues::queue_query(query, active_queue);
    let filter = crate::release_filter::Filter::new(active_query);
    let active_rows: Vec<_> = s
        .releases
        .iter()
        .filter(|r| filter.matches_release(r))
        .map(|r| (active_queue, r))
        .collect();
    let other_rows = s.waiting_queues.inactive_releases(query);
    let shown = active_rows.len() + other_rows.len();
    let mut total = s.releases.len();
    let mut sections: Vec<View> = Vec::new();
    if !active_queue.is_empty() && (!active_rows.is_empty() || active_query.trim().is_empty()) {
        sections.push(
            bold(format!("Active queue · {active_queue}"), 17.)
                .is_text_selection_enabled(true)
                .into(),
        );
        if active_rows.is_empty() {
            let label = if matches!(s.active, Some((Mode::Status | Mode::Queue, _))) {
                "Checking waiting requests…"
            } else {
                "No releases waiting"
            };
            sections.push(card(muted(label)).into());
        } else {
            sections.push(waiting_cards(s, active_rows, cx));
        }
    }
    let mut other_statuses: Vec<View> = Vec::new();
    for p in
        s.queues.profiles().iter().filter(|p| {
            !p.coordinator.is_empty() && !p.coordinator.eq_ignore_ascii_case(active_queue)
        })
    {
        let name = p.coordinator.as_str();
        let snapshot = s.waiting_queues.snapshot(name);
        let count = snapshot.map_or(0, |g| g.releases.len());
        total += count;
        if count > 0 {
            continue;
        }
        let error = snapshot.and_then(|g| g.error.as_ref());
        if error.is_none()
            && !crate::waiting_queues::queue_query(query, name)
                .trim()
                .is_empty()
        {
            continue;
        }
        let label = if let Some(error) = error {
            format!("Queue unavailable · {error}")
        } else if snapshot.is_none_or(|g| !g.checked) {
            "Checking waiting requests…".into()
        } else {
            "No releases waiting".into()
        };
        let summary = StackPanel::new()
            .spacing(4.)
            .children((muted(name), txt(label, 14.).is_text_selection_enabled(true)));
        other_statuses.push(
            card(
                Grid::new()
                    .columns([GridLength::STAR, GridLength::Auto])
                    .column_spacing(8.)
                    .children((summary, use_queue_button(s, name, cx).grid_column(1))),
            )
            .into(),
        );
    }
    if !other_rows.is_empty() || !other_statuses.is_empty() {
        sections.push(bold("Other queues", 17.).into());
        if !other_rows.is_empty() {
            sections.push(waiting_cards(s, other_rows, cx));
        }
        sections.extend(other_statuses);
    }
    let noun = if total == 1 { "request" } else { "requests" };
    let heading = if s.waiting_filter.trim().is_empty() {
        format!("{total} {noun}")
    } else {
        format!("{shown} of {total} {noun}")
    };
    let selected = s.selected.len();
    let allowed = selected > 0 && s.signing_enabled() && s.active.is_none() && !s.onboarding.busy();
    let subhead = Grid::new()
        .columns([GridLength::STAR, GridLength::Auto])
        .children((
            StackPanel::new().spacing(3.).children((
                bold(heading, 19.),
                muted(if matches!(s.active, Some((Mode::Sign, _))) {
                    let count = s.progress.values().filter(|p| p.outcome.is_none()).count();
                    match count {
                        0 => "Finishing signing review".to_owned(),
                        1 => "Tracking one release".to_owned(),
                        n => format!("Tracking {n} releases · one signing key"),
                    }
                } else if selected == 0 {
                    "Select releases to review.".into()
                } else {
                    format!("{selected} selected")
                }),
            )),
            horizontal()
                .grid_column(1)
                .vertical_alignment(VerticalAlignment::Center)
                .children((
                    button(
                        "Reject…",
                        Msg::Review(active_queue.to_owned(), Mode::Reject),
                        cx,
                    )
                    .is_enabled(allowed),
                    button(
                        "Approve…",
                        Msg::Review(active_queue.to_owned(), Mode::Sign),
                        cx,
                    )
                    .style(ButtonStyle::Accent)
                    .is_enabled(allowed),
                )),
        ));
    rows.push(subhead.into());
    if sections.is_empty() && !s.waiting_filter.trim().is_empty() {
        rows.push(card(txt("No waiting requests match this filter.", 14.)).into());
    } else if sections.is_empty() {
        rows.push(card(muted("Add or connect a queue in Queues.")).into());
    } else {
        rows.extend(sections);
    }
    StackPanel::new().spacing(10.).children(rows).into()
}

fn setup(s: &Console, cx: &ViewContext<Console>) -> View {
    let edit = s.active.is_none() && s.review.is_none() && !s.onboarding.busy();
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
    let desktop = card(
        horizontal().children((
            button("Check for app updates", Msg::CheckAppUpdate, cx)
                .automation_id("check-app-update")
                .is_enabled(s.app_update != app_update::Status::Checking),
            muted(s.app_update.title(s.demo)).vertical_alignment(VerticalAlignment::Center),
        )),
    );
    onboarding::view(
        s,
        cx,
        StackPanel::new()
            .spacing(12.)
            .children((card(fields), desktop))
            .into(),
    )
}

fn trace_controls(s: &Console, cx: &ViewContext<Console>) -> View {
    let mut requests: Vec<_> = s
        .lines
        .iter()
        .filter_map(|line| line.request.clone().map(|id| (line.queue.clone(), id)))
        .chain(s.trace_filter.clone())
        .collect();
    requests.sort_unstable();
    requests.dedup();
    let selected = s
        .trace_filter
        .as_ref()
        .and_then(|id| requests.binary_search(id).ok())
        .map_or(0, |index| index + 1);
    let labels = std::iter::once("All session events".to_string()).chain(requests.iter().map(
        |(queue, id)| {
            if s.queues.profiles().len() > 1 {
                format!("{queue} · {id}")
            } else {
                id.to_string()
            }
        },
    ));
    let change = cx.callback(Msg::TraceFilter);
    let filter = ComboBox::new()
        .header("Trace filter")
        .automation_id("trace-filter")
        .horizontal_alignment(HorizontalAlignment::Stretch)
        .items_source(labels)
        .selected_index(selected)
        .on_selection_changed(move |index: Option<usize>| {
            if let Some(index) = index
                && index != selected
            {
                change.call(index.checked_sub(1).and_then(|i| requests.get(i)).cloned());
            }
        });
    let mut children = vec![View::from(filter)];
    if !s.demo {
        let folder = journal::folder().ok();
        let current = journal::current_file();
        let location = match (current.as_ref(), folder.as_ref()) {
            (Some(file), _) => format!("Session log: {}", file.display()),
            (None, Some(path)) => format!(
                "Log folder: {}. This session has not written a log file yet.",
                path.display()
            ),
            _ => "The log folder is unavailable.".into(),
        };
        children.push(
            muted(location)
                .is_text_selection_enabled(true)
                .automation_id("trace-path")
                .into(),
        );
        children.push(
            horizontal()
                .children((
                    button("Open log folder", Msg::OpenLogFolder, cx)
                        .is_enabled(folder.is_some_and(|path| path.is_dir())),
                    button("Open log file", Msg::OpenLogFile, cx)
                        .is_enabled(current.is_some_and(|path| path.is_file())),
                ))
                .into(),
        );
    }
    StackPanel::new().spacing(10.).children(children).into()
}

#[derive(Default)]
struct FollowTrace {
    last: Option<ScrollViewMetrics>,
    following: bool,
}

impl FollowTrace {
    fn observe(&mut self, view: ScrollViewMetrics) -> Option<f64> {
        if view.viewport_height <= 0. || view.extent_height <= 0. {
            return None;
        }
        let previous = self.last.replace(view);
        let at_end = (view.extent_height - view.viewport_height).max(0.);
        if view.vertical_offset >= at_end - 1. {
            self.following = true;
        } else if previous.is_none() {
            self.following = true;
            return Some(at_end);
        } else if let Some(previous) = previous {
            if self.following
                && (previous.extent_height != view.extent_height
                    || previous.viewport_height != view.viewport_height)
            {
                // Layout can report several extents while the repeater measures wrapped rows.
                // Keep following across those revisions unless a scroll moved away from the end.
                return Some(at_end);
            }
            if view.vertical_offset < previous.vertical_offset {
                self.following = false;
            }
        }
        None
    }
}

fn trace_events(s: &Console, cx: &mut ViewContext<Console>) -> View {
    let clock = display_time::Clock::user_preference();
    let mut rows = Vec::new();
    for (index, line) in s.lines.iter().enumerate() {
        if s.trace_filter
            .as_ref()
            .is_some_and(|(queue, id)| queue != &line.queue || line.request.as_ref() != Some(id))
        {
            continue;
        }
        let stamp = txt(clock.format(line.at), 13.)
            .font_family("Consolas")
            .is_text_selection_enabled(true);
        let mut details: Vec<View> = vec![
            txt(line.message(|at| clock.format(at)), 14.)
                .is_text_selection_enabled(true)
                .into(),
        ];
        if s.trace_filter.is_none()
            && let Some(id) = &line.request
        {
            details.push(
                muted(if s.queues.profiles().len() > 1 {
                    format!("{} · {id}", line.queue)
                } else {
                    id.to_string()
                })
                .is_text_selection_enabled(true)
                .into(),
            );
        }
        let row = Border::new()
            .border_brush(ThemeBrush::CardStroke)
            .border_thickness(Thickness::new(0., 0., 0., 1.))
            .padding(Thickness::xy(0., 9.))
            .content(
                Grid::new()
                    .columns([GridLength::Auto, GridLength::STAR])
                    .column_spacing(10.)
                    .children((
                        stamp,
                        StackPanel::new()
                            .spacing(4.)
                            .grid_column(1)
                            .children(details),
                    )),
            );
        // Keep native text selection on the same event when newer rows arrive.
        rows.push(keyed(s.first_line + index as u64, row));
    }
    let content: View = if rows.is_empty() {
        card(muted("No events in this view.")).into()
    } else {
        ItemsRepeater::new().items(rows).into()
    };
    let reference = s.trace_scroll.clone();
    cx.use_effect_guard("trace-viewport", s.trace_filter.clone(), move || {
        let follow = std::cell::RefCell::new(FollowTrace::default());
        let scroll = reference.clone();
        reference.observe_view(move |view| {
            if let Some(bottom) = follow.borrow_mut().observe(view) {
                let _ = scroll.request_scroll_to(view.horizontal_offset, bottom, false, |_| {});
            }
        })
    });
    ScrollView::new()
        .element_ref(&s.trace_scroll)
        .automation_id("trace-events")
        .content_orientation(ScrollingContentOrientation::Vertical)
        .vertical_scroll_bar_visibility(ScrollingScrollBarVisibility::Auto)
        .vertical_anchor_ratio(1.)
        .grid_row(1)
        .content(content)
        .into()
}

pub(super) fn console(s: &Console, cx: &mut ViewContext<Console>) -> View {
    cx.on_window_size(cx.callback(Msg::WindowSize));
    cx.window_title(s.app_update.title(s.demo));
    let mut visuals = WindowVisuals::new()
        .theme(s.queues.theme().window_theme())
        .client_size(1040., 740.)
        .constraints(WindowConstraints {
            min_width: Some(830.),
            min_height: Some(520.),
            ..Default::default()
        })
        .backdrop(SystemBackdrop::Mica);
    static ICON: std::sync::OnceLock<Option<String>> = std::sync::OnceLock::new();
    let icon = ICON.get_or_init(|| {
        let path = std::env::current_exe()
            .ok()?
            .with_file_name("SignBouncer.ico");
        path.is_file().then(|| path.to_string_lossy().into_owned())
    });
    if let Some(path) = icon {
        visuals = visuals.icon(path.as_str());
    }
    cx.window_visuals(visuals);
    let (title, subtitle) = match s.page {
        Page::Waiting => ("Waiting", "Review releases ready for a signing decision."),
        Page::Archive => (
            "Archive",
            "Review completed signing requests and their outcomes.",
        ),
        Page::Trace => ("Trace", "Follow the timing of worker and GitHub events."),
        Page::Queues => (
            "Queues",
            "Choose the active signing queue and manage the coordinators saved on this PC.",
        ),
        Page::Projects => (
            "Projects",
            "Manage the repositories and files authorized to use this signing coordinator.",
        ),
        Page::Setup => (
            "Setup",
            "Connect a worker or configure a release project on GitHub.",
        ),
    };
    let heading = bold(title, 34.);
    let title_row: View = if s.page == Page::Setup {
        use appearance::SidebarStyle;
        let matches_theme = s.queues.sidebar_style() == SidebarStyle::Windows;
        let sender = cx.sender();
        let switch = ToggleSwitch::new()
            .automation_id("sidebar-match-theme")
            .automation_name("Match sidebar to app theme")
            .automation_help_text("Turn off to use the navy sidebar.")
            .off_content("Match sidebar to app theme")
            .on_content("Match sidebar to app theme")
            .is_on(matches_theme)
            .on_toggled(move |enabled| {
                if enabled != matches_theme {
                    let style = if enabled {
                        SidebarStyle::Windows
                    } else {
                        SidebarStyle::Navy
                    };
                    let _ = sender.send(Msg::Queues(queues::Message::SidebarStyle(style)));
                }
            });
        Grid::new()
            .columns([GridLength::STAR, GridLength::Auto])
            .column_spacing(12.)
            .children((
                heading
                    .automation_id("setup-heading")
                    .horizontal_alignment(HorizontalAlignment::Left),
                switch
                    .grid_column(1)
                    .vertical_alignment(VerticalAlignment::Center),
            ))
            .into()
    } else {
        heading.into()
    };
    let header = StackPanel::new()
        .spacing(4.)
        .children((title_row, txt(subtitle, 15.).opacity(0.78)));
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
                StackPanel::new().spacing(2.).children((
                    bold(&s.status, 16.).is_text_selection_enabled(true),
                    muted(account).is_text_selection_enabled(true),
                )),
                horizontal()
                    .grid_column(1)
                    .vertical_alignment(VerticalAlignment::Center)
                    .children(controls),
            )),
    );
    let body = match s.page {
        Page::Waiting => waiting(s, cx),
        Page::Archive => archive_page::view(s, cx),
        Page::Projects => projects::view(s, cx),
        Page::Queues => queues::view(s, cx),
        Page::Trace => trace_controls(s, cx),
        Page::Setup => setup(s, cx),
    };
    let mut parts: Vec<View> = vec![header.into()];
    if !matches!(s.page, Page::Setup | Page::Projects | Page::Queues)
        || s.active
            .as_ref()
            .is_some_and(|(mode, _)| !matches!(mode, Mode::Status | Mode::Queue))
    {
        parts.push(state.into());
    }
    if !s.notice.is_empty() {
        parts.push(card(txt(&s.notice, 14.).is_text_selection_enabled(true)).into());
    }
    if s.page == Page::Waiting
        && let Some(reason) = &s.compatibility_error
    {
        parts.push(
            card(StackPanel::new().spacing(5.).children((
                bold("Signing paused for a compatibility update", 16.),
                txt(reason, 14.).is_text_selection_enabled(true),
            )))
            .into(),
        );
    }
    if s.page == Page::Waiting
        && s.connected
        && s.compatibility_error.is_none()
        && let Some(notice) = s.onboarding.updates.notice(s.projects.needs_worker_update)
    {
        parts.push(
            card(
                horizontal().children((
                    txt(notice, 14.).vertical_alignment(VerticalAlignment::Center),
                    button(
                        "Worker updates",
                        Msg::Onboarding(onboarding::Message::Updates(
                            onboarding::updates::Message::Open,
                        )),
                        cx,
                    )
                    .style(ButtonStyle::TextLink)
                    .is_enabled(s.review.is_none()),
                )),
            )
            .into(),
        );
    }
    parts.push(body);
    let work: View = if s.page == Page::Trace {
        Border::new()
            .grid_column(1)
            .padding(Thickness::xy(32., 24.))
            .content(
                Grid::new()
                    .rows([GridLength::Auto, GridLength::STAR])
                    .row_spacing(10.)
                    .children((
                        StackPanel::new().spacing(20.).children(parts),
                        trace_events(s, cx),
                    )),
            )
            .into()
    } else {
        ScrollViewer::new()
            .grid_column(1)
            .content(
                Border::new()
                    .padding(Thickness::xy(32., 24.))
                    .content(StackPanel::new().spacing(20.).children(parts)),
            )
            .into()
    };
    Grid::new()
        .columns([GridLength::Pixel(210.), GridLength::STAR])
        .children((nav(s, cx), work, queue_certificate::dialog_host(s, cx)))
        .into()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn trace_follows_layout_until_scrolled_up_and_resumes_at_the_bottom() {
        let mut trace = FollowTrace::default();
        let mut observe = |offset, extent| {
            trace.observe(ScrollViewMetrics {
                vertical_offset: offset,
                viewport_height: 100.,
                extent_height: extent,
                ..Default::default()
            })
        };
        assert_eq!(observe(0., 100.), None);
        assert_eq!(observe(0., 250.), Some(150.));
        assert_eq!(observe(0., 220.), Some(120.));
        assert_eq!(observe(120., 220.), None);
        assert_eq!(observe(120., 250.), Some(150.));
        assert_eq!(observe(150., 250.), None);
        assert_eq!(observe(75., 250.), None);
        assert_eq!(observe(75., 350.), None);
        assert_eq!(observe(150., 350.), None);
        assert_eq!(observe(250., 350.), None);
        assert_eq!(observe(250., 380.), Some(280.));
    }
}

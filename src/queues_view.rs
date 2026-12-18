use super::*;
use crate::views::{bold, button, card, horizontal, muted, txt};
use std::rc::Rc;
use windows_reactor::*;

fn action(label: &str, message: Message, cx: &ViewContext<Console>) -> Button {
    button(label, Msg::Queues(message), cx)
}

pub(crate) fn view(s: &Console, cx: &ViewContext<Console>) -> View {
    let state = &s.queues;
    let idle = s.can_switch_queue() && !state.picking;
    let available = idle && !state.unavailable;
    let mut parts = Vec::<View>::new();
    if !state.feedback.is_empty() {
        parts.push(card(txt(&state.feedback, 14.).is_text_selection_enabled(true)).into());
    }
    let mut options = vec![("Reopen the last active queue".to_owned(), None)];
    options.extend(
        state
            .profiles()
            .iter()
            .filter(|p| !p.coordinator.is_empty())
            .map(|p| {
                (
                    format!("Always open {}", p.coordinator),
                    Some(p.coordinator.clone()),
                )
            }),
    );
    let current = options
        .iter()
        .position(|(_, v)| v == &state.data.startup_queue);
    let callback = cx.sender();
    let choice = ComboBox::new()
        .header("When SignBouncer starts")
        .automation_id("queues-startup")
        .items_source(options.iter().map(|(label, _)| label.clone()))
        .selected_index(current)
        .is_enabled(available && !state.profiles().is_empty())
        .horizontal_alignment(HorizontalAlignment::Stretch)
        .on_selection_changed(move |index: Option<usize>| {
            if let Some((_, id)) = index.and_then(|i| options.get(i)) {
                let _ = callback.send(Msg::Queues(Message::Startup(id.clone())));
            }
        });
    parts.push(choice.into());
    if state.profiles().is_empty() && !state.unavailable {
        parts.push(card(muted("No signing queues are saved on this PC.")).into());
    }
    for profile in state.profiles() {
        let id = &profile.coordinator;
        let active = state.active().is_some_and(|p| p.id_is(id));
        let label = if id.is_empty() {
            "Previous worker checkout"
        } else {
            id
        };
        let mut content = vec![bold(label, 18.).is_text_selection_enabled(true).into()];
        if active {
            content.push(muted("Active queue").into());
        }
        if id.is_empty() {
            content.push(muted("Open worker setup to reconnect this checkout.").into());
        }
        content.push(
            txt(&profile.config.worker_checkout, 14.)
                .is_text_selection_enabled(true)
                .into(),
        );
        content.push(muted(format!("Worker · {}", profile.config.worker_name)).into());
        if state
            .pending_remove
            .as_ref()
            .is_some_and(|p| profile.id_is(p))
        {
            content.push(txt("Remove this queue from this PC? Its GitHub repository, runner registration and checkout are kept.",14.).into());
            content.push(
                horizontal()
                    .children((
                        action(
                            "Remove from this PC",
                            Message::ConfirmRemove(id.clone()),
                            cx,
                        )
                        .is_enabled(available)
                        .automation_name(format!("Confirm removal of {label}")),
                        action("Cancel", Message::Cancel, cx),
                    ))
                    .into(),
            );
        } else {
            let mut buttons = Vec::<View>::new();
            if active {
                buttons.push(
                    action("Worker setup", Message::WorkerSetup, cx)
                        .is_enabled(available)
                        .into(),
                );
                if !id.is_empty() && !s.config.worker_checkout.is_empty() {
                    buttons.push(
                        button(
                            "Queue certificate",
                            Msg::Certificate(crate::queue_certificate::Message::Details),
                            cx,
                        )
                        .is_enabled(available)
                        .into(),
                    );
                }
            } else if !id.is_empty() {
                buttons.push(
                    action("Make active", Message::Activate(id.clone()), cx)
                        .is_enabled(available)
                        .automation_name(format!("Make {id} active"))
                        .into(),
                );
            }
            buttons.push(
                action("Remove…", Message::Remove(id.clone()), cx)
                    .is_enabled(available)
                    .automation_name(format!("Remove {label} from this PC"))
                    .into(),
            );
            content.push(horizontal().children(buttons).into());
        }
        parts.push(card(StackPanel::new().spacing(6.).children(content)).into());
    }
    if let Some(draft) = &state.add {
        parts.push(card(StackPanel::new().spacing(8.).children((
            bold("Add a signing queue",18.),
            muted("Choose a trusted private coordinator. Its worker runs as your Windows user with your GitHub login. Give each queue its own checkout and runner storage folder."),
            Grid::new().columns([GridLength::STAR,GridLength::Auto]).column_spacing(8.).children((
                TextBox::new().header("Private coordinator checkout").automation_id("queue-checkout")
                    .placeholder_text(r"C:\Signing\team-coordinator").text(&draft.worker_checkout)
                    .on_text_changed(cx.callback(|v:Rc<str>|Msg::Queues(Message::Checkout(v.to_string())))),
                action("Browse…",Message::Pick,cx).is_enabled(available && !s.demo)
                    .vertical_alignment(VerticalAlignment::Bottom).grid_column(1),
            )),
            TextBox::new().header("Worker name").automation_id("queue-worker").text(&draft.worker_name)
                .on_text_changed(cx.callback(|v:Rc<str>|Msg::Queues(Message::Worker(v.to_string())))),
            horizontal().children((
                action("Save queue",Message::Save,cx).is_enabled(available).style(ButtonStyle::Accent),
                action("Cancel",Message::Cancel,cx),
            )),
            action("Create or clone a coordinator…",Message::Create,cx)
                .style(ButtonStyle::TextLink).horizontal_alignment(HorizontalAlignment::Left).is_enabled(available),
        ))).into());
    } else {
        parts.push(
            horizontal()
                .children((
                    action("Add queue", Message::Add, cx)
                        .automation_id("add-queue")
                        .is_enabled(available),
                    action("Reload saved queues", Message::Reload, cx).is_enabled(idle),
                ))
                .into(),
        );
    }
    StackPanel::new().spacing(12.).children(parts).into()
}

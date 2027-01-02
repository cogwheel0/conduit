//! The model picker the composer opens over itself.

use super::*;

/// The room that the search field and a model or two need beside the footer.
const FOOTER_LEAVES: f32 = 130.;

impl ChatComposer {
    pub(super) fn picker_menu(
        &self,
        height: f32,
        t: &ConduitTheme,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<AnyElement> {
        use crate::stores::composer::PickerRow;
        let picker = self.picker.as_ref().or(self.leaving_picker.as_ref())?;
        let l10n = cx.l10n().clone();
        let r = t.roles;
        let m = t.metrics;
        let rows = self.picker_rows(cx);
        let store = self.composer.read(cx);
        let selected = store.selected_model().map(|m| m.id.clone());
        let can_pin = store.models.as_ref().is_some_and(|l| l.can_pin);
        let searching = !picker.search.read(cx).value().trim().is_empty();
        let has_more = store.picker_list().is_some_and(has_more_models);
        let options = store.answered_model_options().cloned();
        // A model with an effort control of its own (a coding agent's)
        // takes it from that control, below; the app's would contradict it.
        // Unknown until the options for the chat and model on screen answer.
        let own_effort = !store.options_answered() || store.options.own_effort_control;
        let controls = store
            .answered_controls()
            .map(|c| c.controls.clone())
            .unwrap_or_default();
        let total = rows
            .iter()
            .filter(|r| matches!(r, PickerRow::Model(_)))
            .count();
        let weak = cx.entity().downgrade();
        let (mut index, mut lit) = (0usize, 0usize);
        let list_rows: Vec<AnyElement> = rows
            .into_iter()
            .enumerate()
            .map(|(at, row)| match row {
                PickerRow::Heading(label) => div()
                    .px(px(8.))
                    .pt(px(8.))
                    .pb(px(2.))
                    .text_size(px(11.))
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_color(conduit_components::views::overlays::overlay_caption(t))
                    .child(SharedString::from(label))
                    .into_any_element(),
                PickerRow::Model(model) => {
                    let i = index;
                    index += 1;
                    // The first one with its heading.
                    if i == picker.highlighted && i > 0 {
                        lit = at;
                    }
                    self.picker_row(
                        i,
                        total,
                        &model,
                        selected.as_deref(),
                        can_pin,
                        picker,
                        t,
                        &l10n,
                        cx,
                    )
                }
            })
            .collect();
        // A list not laid out yet doesn't scroll, and forgets that it was asked to.
        if picker.scroll.bounds().size.height <= px(0.) {
            if total > 0 {
                cx.on_next_frame(window, |_, _, cx| cx.notify());
            }
        } else if picker.in_view.replace(Some(picker.highlighted)) != Some(picker.highlighted) {
            picker.scroll.scroll_to_item(lit);
        }
        // The footer: More Models, then the selected model's extras.
        let mut footer: Vec<AnyElement> = vec![];
        if has_more && !searching {
            let more = picker.more;
            footer.push(self.picker_footer_row(
                "model-menu-more",
                if more {
                    l10n.desktop_fewer_models()
                } else {
                    l10n.desktop_more_models()
                },
                None,
                if more {
                    IconName::ChevronUp
                } else {
                    IconName::ChevronDown
                },
                t,
                cx.listener(|this, _, _, cx| this.toggle_more_models(cx)),
            ));
        }
        if let Some(options) = options.as_ref() {
            if options.reasoning.visible && !own_effort {
                let label = if options.reasoning.ollama {
                    l10n.desktop_thinking()
                } else {
                    l10n.desktop_reasoning_effort()
                };
                let value =
                    crate::views::chat_settings::effort_label(&options.reasoning.current, &l10n);
                footer.push(self.picker_footer_row(
                    "model-menu-effort",
                    label,
                    Some(value),
                    IconName::ChevronsUpDown,
                    t,
                    cx.listener(|this, _, window, cx| this.show_effort_menu(window, cx)),
                ));
                if let Some(custom) = &picker.custom {
                    footer.push(
                        div()
                            .id("model-menu-custom-effort")
                            .mx(px(2.))
                            .px(px(8.))
                            .h(px(m.control_height + 2.))
                            .flex()
                            .items_center()
                            .rounded(px(7.))
                            .bg(with_alpha(r.text, if t.dark { 0.08 } else { 0.05 }))
                            .child(
                                Input::new(custom)
                                    .appearance(false)
                                    .bordered(false)
                                    .px_0()
                                    .text_size(px(m.control))
                                    .aria_label(SharedString::from(
                                        l10n.desktop_custom_effort_hint(),
                                    )),
                            )
                            .into_any_element(),
                    );
                }
            }
            if let Some(on) = options.fast_tier {
                footer.push(
                    div()
                        .id("model-menu-fast-tier")
                        .min_h(px(m.row_height + 6.))
                        .px(px(8.))
                        .flex()
                        .items_center()
                        .justify_between()
                        .child(SharedString::from(l10n.hermes_fast_tier()))
                        .child(
                            conduit_components::views::kit::Switch::new(
                                "model-menu-fast-tier-switch",
                                l10n.hermes_fast_tier(),
                                on,
                            )
                            .on_click(Rc::new({
                                let weak = weak.clone();
                                move |_, _, cx| {
                                    let _ = weak.update(cx, |c, cx| {
                                        c.composer.update(cx, |s, cx| s.set_fast_tier(!on, cx))
                                    });
                                }
                            })),
                        )
                        .into_any_element(),
                );
            }
        }
        // When a Desktop Gateway's agent asks before acting.
        if let Some(mode) = self
            .composer
            .read(cx)
            .approval_mode
            .as_ref()
            .filter(|m| m.available)
        {
            footer.push(self.picker_footer_row(
                "model-menu-approval-mode",
                l10n.desktop_hermes_approval_mode(),
                if self.composer.read(cx).approval_mode_changing() {
                    Some(l10n.desktop_saving())
                } else {
                    (mode.mode.as_deref()).map(|mode| approval_mode_label(mode, &l10n))
                },
                IconName::ChevronsUpDown,
                t,
                cx.listener(|this, _, window, cx| this.show_approval_menu(window, cx)),
            ));
        }
        // The model's own controls, one row each, as mobile's sheet lists
        // them under its models.
        for control in controls {
            let key = control.key.clone();
            footer.push(self.picker_footer_row(
                SharedString::from(format!("model-menu-control-{}", control.key)),
                model_control_title(&control, &l10n),
                Some(model_control_option_label(
                    &control,
                    control.value.as_deref(),
                    &l10n,
                )),
                IconName::ChevronsUpDown,
                t,
                cx.listener(move |this, _, window, cx| this.show_control_menu(&key, window, cx)),
            ));
        }
        Some(
            div()
                .id("model-menu")
                .debug_selector(|| "model-menu".into())
                .role(Role::Dialog)
                .aria_modal()
                .aria_label(SharedString::from(l10n.desktop_model_menu()))
                .w(px(PICKER_WIDTH))
                .max_h(px(height))
                .p(px(6.))
                .flex()
                .flex_col()
                .gap(px(2.))
                // SPEC "Model Picker": the page, a hairline, radius 12.
                .rounded(px(12.))
                .border(px(conduit_components::theme::HAIRLINE))
                .border_color(r.border)
                .bg(r.content)
                .shadow(overlay_shadow(t))
                .child(popover_marker(px(12.)))
                .occlude()
                .on_action(cx.listener(|this, a: &PickerAction, window, cx| {
                    this.on_picker_action(a, window, cx)
                }))
                .on_mouse_down_out(move |_, window, cx| {
                    let _ = weak.update(cx, |c, cx| c.close_picker(window, cx));
                })
                .child(
                    div()
                        .h(px(m.control_height + 4.))
                        .mx(px(2.))
                        .mt(px(2.))
                        .mb(px(6.))
                        .px(px(8.))
                        .flex()
                        .flex_none()
                        .items_center()
                        .gap(px(6.))
                        .rounded(px(7.))
                        .bg(with_alpha(r.text, if t.dark { 0.08 } else { 0.05 }))
                        .child(icon(IconName::Search, 13., r.text_faint))
                        .child(
                            div().flex_1().child(
                                Input::new(&picker.search)
                                    .appearance(false)
                                    .bordered(false)
                                    .px_0()
                                    .text_size(px(m.control))
                                    .aria_label(SharedString::from(l10n.desktop_search_models())),
                            ),
                        ),
                )
                .when(total == 0, |d| {
                    d.child(
                        div()
                            .px(px(8.))
                            .py(px(6.))
                            .text_size(px(m.control))
                            .text_color(r.text_subtle)
                            .child(SharedString::from(l10n.desktop_no_models_available())),
                    )
                })
                .child(
                    div()
                        .id("model-menu-list")
                        .debug_selector(|| "model-menu-list".into())
                        .role(Role::ListBox)
                        .aria_label(SharedString::from(l10n.desktop_model_menu()))
                        .flex()
                        .flex_col()
                        .flex_shrink(1.)
                        .min_h_0()
                        .overflow_y_scroll()
                        .track_scroll(&picker.scroll)
                        .children(list_rows),
                )
                .when(!footer.is_empty(), |d| {
                    d.child(
                        div()
                            .my(px(4.))
                            .mx(px(6.))
                            .h(px(1.))
                            .flex_none()
                            .bg(r.divider),
                    )
                    .child(
                        div()
                            .id("model-menu-footer")
                            .debug_selector(|| "model-menu-footer".into())
                            .flex_none()
                            // Many controls leave the search and a model or two.
                            .max_h(px((height - FOOTER_LEAVES).max(0.)))
                            .overflow_y_scroll()
                            .children(footer),
                    )
                })
                .into_any_element(),
        )
    }
}

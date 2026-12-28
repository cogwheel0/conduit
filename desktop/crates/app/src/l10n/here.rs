//! The phone's words for "this device", as the desktop says them: "this
//! Mac", or "this computer" on Windows and Linux ([`super::mac_or_pc`]).
//! Each is the phone's string of the same name, with `_here`.

use super::{L10n, mac_or_pc};

impl L10n {
    pub fn voice_provider_models_hint_here(&self) -> String {
        mac_or_pc(
            self.desktop_voice_provider_models_hint(),
            self.desktop_voice_provider_models_hint_pc(),
        )
    }

    pub fn backend_chooser_direct_subtitle_here(&self) -> String {
        mac_or_pc(
            self.desktop_backend_chooser_direct_subtitle(),
            self.desktop_backend_chooser_direct_subtitle_pc(),
        )
    }

    pub fn apple_on_device_unavailable_here(&self) -> String {
        mac_or_pc(
            self.desktop_apple_on_device_unavailable(),
            self.desktop_apple_on_device_unavailable_pc(),
        )
    }

    pub fn hermes_memory_key_description_here(&self) -> String {
        mac_or_pc(
            self.desktop_hermes_memory_key_description(),
            self.desktop_hermes_memory_key_description_pc(),
        )
    }

    pub fn scheduled_task_timezone_note_here(&self) -> String {
        mac_or_pc(
            self.desktop_scheduled_task_timezone_note(),
            self.desktop_scheduled_task_timezone_note_pc(),
        )
    }

    pub fn calendar_timezone_note_here(&self) -> String {
        mac_or_pc(
            self.desktop_calendar_timezone_note(),
            self.desktop_calendar_timezone_note_pc(),
        )
    }

    pub fn calendar_recurrence_timezone_note_here(&self) -> String {
        mac_or_pc(
            self.desktop_calendar_recurrence_timezone_note(),
            self.desktop_calendar_recurrence_timezone_note_pc(),
        )
    }

    pub fn chat_data_controls_local_only_here(&self, count: i64) -> String {
        mac_or_pc(
            self.desktop_chat_data_controls_local_only(count),
            self.desktop_chat_data_controls_local_only_pc(count),
        )
    }

    pub fn chat_data_controls_export_confirm_message_here(
        &self,
        account: &str,
        server: &str,
    ) -> String {
        mac_or_pc(
            self.desktop_chat_data_controls_export_confirm_message(account, server),
            self.desktop_chat_data_controls_export_confirm_message_pc(account, server),
        )
    }

    pub fn chat_data_controls_delete_all_message_here(
        &self,
        account: &str,
        server: &str,
    ) -> String {
        mac_or_pc(
            self.desktop_chat_data_controls_delete_all_message(account, server),
            self.desktop_chat_data_controls_delete_all_message_pc(account, server),
        )
    }

    pub fn chat_data_controls_local_changed_here(&self) -> String {
        mac_or_pc(
            self.desktop_chat_data_controls_local_changed(),
            self.desktop_chat_data_controls_local_changed_pc(),
        )
    }

    pub fn chat_data_controls_work_changed_here(&self) -> String {
        mac_or_pc(
            self.desktop_chat_data_controls_work_changed(),
            self.desktop_chat_data_controls_work_changed_pc(),
        )
    }

    pub fn chat_data_controls_delete_footer_here(&self, account: &str, server: &str) -> String {
        mac_or_pc(
            self.desktop_chat_data_controls_delete_footer(account, server),
            self.desktop_chat_data_controls_delete_footer_pc(account, server),
        )
    }

    pub fn hermes_delete_connection_message_here(&self, name: &str) -> String {
        mac_or_pc(
            self.desktop_hermes_delete_connection_message(name),
            self.desktop_hermes_delete_connection_message_pc(name),
        )
    }

    pub fn sign_out_deletes_chats_from_here(&self) -> String {
        mac_or_pc(
            self.desktop_sign_out_deletes_chats_here(),
            self.desktop_sign_out_deletes_chats_here_pc(),
        )
    }

    pub fn sign_out_deletes_chats_and_notes_from_here(&self) -> String {
        mac_or_pc(
            self.desktop_sign_out_deletes_chats_and_notes_here(),
            self.desktop_sign_out_deletes_chats_and_notes_here_pc(),
        )
    }

    pub fn sign_out_deletes_notes_from_here(&self) -> String {
        mac_or_pc(
            self.desktop_sign_out_deletes_notes_here(),
            self.desktop_sign_out_deletes_notes_here_pc(),
        )
    }

    pub fn accounts_sign_out_confirm_message_here(&self) -> String {
        mac_or_pc(
            self.desktop_accounts_sign_out_confirm_message(),
            self.desktop_accounts_sign_out_confirm_message_pc(),
        )
    }

    pub fn hermes_continue_choice_explanation_here(&self) -> String {
        mac_or_pc(
            self.desktop_hermes_continue_choice_explanation(),
            self.desktop_hermes_continue_choice_explanation_pc(),
        )
    }

    pub fn tailscale_privacy_note_here(&self) -> String {
        mac_or_pc(
            self.desktop_tailscale_privacy_note(),
            self.desktop_tailscale_privacy_note_pc(),
        )
    }
}

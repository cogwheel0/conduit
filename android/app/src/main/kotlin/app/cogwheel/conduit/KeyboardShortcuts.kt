package app.cogwheel.conduit

import android.view.KeyEvent
import android.view.KeyboardShortcutGroup
import android.view.KeyboardShortcutInfo
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/** Holds the shortcuts Flutter handles, for the system's own list of them. */
internal class KeyboardShortcuts {
    private var shortcuts: List<KeyboardShortcutInfo> = emptyList()

    fun attach(messenger: BinaryMessenger) {
        MethodChannel(messenger, "conduit/keyboard_shortcuts").setMethodCallHandler { call, result ->
            if (call.method == "show") {
                show(call.arguments<List<Map<String, Any>>>().orEmpty())
                result.success(null)
            } else {
                result.notImplemented()
            }
        }
    }

    fun show(rows: List<Map<String, Any>>) {
        shortcuts = rows.map(::info)
    }

    fun addTo(groups: MutableList<KeyboardShortcutGroup>?, title: CharSequence) {
        if (groups == null || shortcuts.isEmpty()) return
        groups.add(KeyboardShortcutGroup(title, shortcuts))
    }

    private fun info(row: Map<String, Any>): KeyboardShortcutInfo {
        val title = row.getValue("title") as String
        val key = row.getValue("key") as String
        var modifiers = 0
        if (row["control"] == true) modifiers = modifiers or KeyEvent.META_CTRL_ON
        if (row["shift"] == true) modifiers = modifiers or KeyEvent.META_SHIFT_ON
        return if (key == "escape") {
            KeyboardShortcutInfo(title, KeyEvent.KEYCODE_ESCAPE, modifiers)
        } else {
            KeyboardShortcutInfo(title, key.first(), modifiers)
        }
    }
}

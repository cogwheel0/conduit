package app.cogwheel.conduit

import android.view.KeyEvent
import android.view.KeyboardShortcutGroup
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], manifest = Config.NONE)
class KeyboardShortcutsTest {
    @Test
    fun theSystemsListNamesCharactersAndEscape() {
        val shortcuts = KeyboardShortcuts()
        val groups = mutableListOf<KeyboardShortcutGroup>()
        shortcuts.addTo(groups, "Conduit")
        assertEquals(0, groups.size)

        shortcuts.show(
            listOf(
                mapOf("title" to "Dictation", "key" to "l", "control" to true, "shift" to true),
                mapOf("title" to "Message", "key" to "escape", "control" to false, "shift" to true),
            )
        )
        shortcuts.addTo(groups, "Conduit")

        val (dictation, message) = groups.single().items
        assertEquals('l', dictation.baseCharacter)
        assertEquals(KeyEvent.META_CTRL_ON or KeyEvent.META_SHIFT_ON, dictation.modifiers)
        assertEquals(KeyEvent.KEYCODE_ESCAPE, message.keycode)
        assertEquals(KeyEvent.META_SHIFT_ON, message.modifiers)
    }
}

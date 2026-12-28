package app.cogwheel.conduit

import android.content.Intent
import android.net.Uri
import android.os.Bundle
import org.junit.Assert.assertEquals
import org.junit.Assert.assertSame
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], manifest = Config.NONE)
class SharedTextsTest {
    private val texts = SharedTexts()

    private fun share(text: String) =
        Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, text)

    @Test
    fun aTextSharedBeforeDartListensIsKeptAndGivenOnce() {
        for (text in listOf("First, the tide list.", "Second, the lamp list.")) {
            val left = texts.keep(share(text))
            assertEquals(Intent.ACTION_MAIN, left.action)
            assertEquals(null, left.getStringExtra(Intent.EXTRA_TEXT))
        }
        assertEquals(
            listOf("First, the tide list.", "Second, the lamp list."),
            texts.startListening()
        )
        assertEquals(emptyList<String>(), texts.startListening())
    }

    @Test
    fun onceDartListensThePluginGetsTheText() {
        texts.startListening()
        val later = share("Third, the net list.")
        assertSame(later, texts.keep(later))
        assertEquals(emptyList<String>(), texts.startListening())

        // A new engine starts without a listener.
        texts.reset()
        texts.keep(later)
        assertEquals(listOf("Third, the net list."), texts.startListening())
    }

    @Test
    fun noMoreIsKeptThanSixTextsOrHalfAMillionCharacters() {
        val six = (1..6).map { "List $it" }
        for (text in six + "List 7") texts.keep(share(text))
        assertEquals(six, texts.startListening())

        texts.reset()
        val long = "a".repeat(400_000)
        for (text in listOf(long, long, "Tide list")) texts.keep(share(text))
        assertEquals(listOf(long, "Tide list"), texts.startListening())
    }

    @Test
    fun aShareThatNamesNoFileIsAText() {
        val none = share("Tide list").putExtra(Intent.EXTRA_STREAM, null as Uri?)
        val empty = share("Lamp list").setAction(Intent.ACTION_SEND_MULTIPLE)
            .putParcelableArrayListExtra(Intent.EXTRA_STREAM, ArrayList<Uri>())
        for (intent in listOf(none, empty)) texts.keep(intent)
        assertEquals(listOf("Tide list", "Lamp list"), texts.startListening())
    }

    @Test
    @Config(sdk = [30, 34])
    fun aShareWithSomethingElseWhereItsFilesGoIsAText() {
        val one = share("Tide list").putExtra(Intent.EXTRA_STREAM, Bundle())
        val several = share("Lamp list").setAction(Intent.ACTION_SEND_MULTIPLE)
            .putParcelableArrayListExtra(Intent.EXTRA_STREAM, arrayListOf(Bundle()))
        for (intent in listOf(one, several)) texts.keep(intent)
        assertEquals(listOf("Tide list", "Lamp list"), texts.startListening())
    }

    @Test
    fun whatIsNoTextAloneIsLeftAsItIs() {
        for (intent in listOf(
            Intent(Intent.ACTION_MAIN).putExtra(Intent.EXTRA_TEXT, "Tide list"),
            share(" "),
            share("Tide list").putExtra(Intent.EXTRA_STREAM, Uri.parse("content://files/1")),
            share("Tide list").setAction(Intent.ACTION_SEND_MULTIPLE)
                .putParcelableArrayListExtra(
                    Intent.EXTRA_STREAM,
                    arrayListOf(Uri.parse("content://files/1"))
                )
        )) {
            assertSame(intent, texts.keep(intent))
        }
        assertEquals(emptyList<String>(), texts.startListening())
    }
}

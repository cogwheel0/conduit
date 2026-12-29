package app.cogwheel.conduit

import android.graphics.Color
import java.io.File
import javax.xml.parsers.DocumentBuilderFactory
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.w3c.dom.Element

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE)
class DeviceColorsTest {
    private fun read() = deviceColors(RuntimeEnvironment.getApplication())

    /** `devicePalette` takes four families, each from white to black. */
    @Test
    @Config(sdk = [34])
    fun eachFamilyGoesFromWhiteToBlack() {
        val families = read()!!.toList().chunked(13)
        assertEquals(4, families.size)
        for (family in families) {
            assertEquals(family.sortedByDescending { Color.luminance(it) }, family)
            assertEquals(listOf(Color.WHITE, Color.BLACK), listOf(family.first(), family.last()))
        }
        assertEquals("the families differ", 4, families.map { it[6] }.toSet().size)
    }

    /** Else Android starts the app anew for them, and the open chat is gone. */
    @Test
    @Config(sdk = [34])
    fun theActivityStaysAsTheyChange() {
        val manifest = DocumentBuilderFactory.newInstance().newDocumentBuilder()
            .parse(File("src/main/AndroidManifest.xml"))
        val activities = manifest.getElementsByTagName("activity")
        val main = (0 until activities.length).map { activities.item(it) as Element }
            .single { it.getAttribute("android:name") == ".MainActivity" }
        assertTrue("assetsPaths" in main.getAttribute("android:configChanges").split("|"))
    }

    @Test
    @Config(sdk = [30])
    fun thereAreNoneBeforeAndroid12() = assertNull(read())
}

package app.cogwheel.conduit

import android.Manifest
import android.app.Activity
import android.content.pm.PackageManager
import androidx.core.app.ActivityCompat
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], manifest = Config.NONE)
class PermissionQuestionsTest {
    private val questions = PermissionQuestions()
    private val microphone = arrayOf(Manifest.permission.RECORD_AUDIO)
    private val denied = PackageManager.PERMISSION_DENIED
    private val granted = PackageManager.PERMISSION_GRANTED

    @Before
    fun listen() = ActivityCompat.setPermissionCompatDelegate(questions)

    @After
    fun stop() = ActivityCompat.setPermissionCompatDelegate(null)

    private fun ask(permissions: Array<String>, code: Int) = ActivityCompat.requestPermissions(
        Robolectric.buildActivity(Activity::class.java).get(), permissions, code
    )

    private fun assertAnswer(
        permissions: Array<String>,
        results: IntArray,
        answer: Pair<Array<out String>, IntArray>
    ) {
        assertArrayEquals(permissions, answer.first)
        assertArrayEquals(results, answer.second)
    }

    @Test
    fun aQuestionTakenAwayIsNotAllowedThisTime() {
        val several = arrayOf(Manifest.permission.CAMERA, Manifest.permission.READ_CALENDAR)
        ask(microphone, 24)
        ask(several, 7)
        val nothing = questions.answer(24, emptyArray(), intArrayOf())
        assertAnswer(microphone, intArrayOf(denied), nothing)
        assertAnswer(
            several, intArrayOf(denied, denied), questions.answer(7, emptyArray(), intArrayOf())
        )
        // Asked again, it is a question of its own.
        ask(microphone, 24)
        assertAnswer(
            microphone, intArrayOf(granted),
            questions.answer(24, microphone, intArrayOf(granted))
        )
    }

    @Test
    fun anAnswerAndWhatNobodyAskedStayAsTheyAre() {
        ask(microphone, 24)
        assertAnswer(
            microphone, intArrayOf(denied), questions.answer(24, microphone, intArrayOf(denied))
        )
        assertAnswer(emptyArray(), intArrayOf(), questions.answer(24, emptyArray(), intArrayOf()))
    }
}

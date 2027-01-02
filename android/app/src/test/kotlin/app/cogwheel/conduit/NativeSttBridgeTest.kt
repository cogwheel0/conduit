package app.cogwheel.conduit

import android.content.Intent
import android.content.pm.ResolveInfo
import android.content.pm.ServiceInfo
import android.media.AudioRecord
import android.media.audiofx.AcousticEchoCanceler
import android.media.audiofx.AudioEffect
import android.os.Bundle
import android.os.ParcelFileDescriptor
import android.os.PowerManager
import android.speech.RecognitionService
import android.speech.RecognitionSupport
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import android.system.ErrnoException
import android.system.OsConstants
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.time.Duration
import java.util.Locale
import java.util.concurrent.Semaphore
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotSame
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements
import org.robolectric.shadow.api.Shadow
import org.robolectric.shadows.ShadowAudioEffect
import org.robolectric.shadows.ShadowAudioRecord
import org.robolectric.shadows.ShadowLog
import org.robolectric.shadows.ShadowLooper
import org.robolectric.shadows.ShadowSpeechRecognizer

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30], manifest = Config.NONE)
class NativeSttBridgeTest {
    private lateinit var bridge: NativeSttBridge
    private lateinit var previousLocale: Locale
    private val events = mutableListOf<Map<*, *>>()
    private var pipeFactory: () -> NativePcmPipe = { NativePcmPipe.create() }
    private val pipes = mutableListOf<NativePcmPipe>()
    private var gate: ChunkGate? = null
    private var hasOnDeviceModel = false

    @Before
    fun setUp() {
        previousLocale = Locale.getDefault()
        Locale.setDefault(Locale.forLanguageTag("en-IN"))
        shadowOf(RuntimeEnvironment.getApplication().packageManager).addResolveInfoForIntent(
            Intent(RecognitionService.SERVICE_INTERFACE),
            ResolveInfo().apply {
                serviceInfo = ServiceInfo().apply {
                    packageName = "test.speech"
                    name = "RecognitionService"
                }
            }
        )
        bridge = NativeSttBridge(
            Robolectric.buildActivity(MainActivity::class.java).get(),
            createOnDevice = { _, _, _ -> HeldRecognizer(there = hasOnDeviceModel) },
        ) {
            pipeFactory().also(pipes::add)
        }
        bridge.onListen(null, object : EventChannel.EventSink {
            override fun success(event: Any?) { events.add(event as Map<*, *>) }
            override fun error(code: String, message: String?, details: Any?) {
                throw AssertionError("Unexpected channel failure: $code $message")
            }
            override fun endOfStream() {}
        })
    }

    @After
    fun tearDown() {
        // A held microphone read would keep the source from stopping.
        gate?.open()
        bridge.dispose()
        ShadowLooper.idleMainLooper()
        ShadowAudioRecord.clearSource()
        Locale.setDefault(previousLocale)
    }

    @Test
    fun unsupportedRegionalLanguageRecoversWithoutEnablingOnlineRecognition() {
        val recognizer = start("en-IN")
        val shadow = Shadow.extract<ShadowSpeechRecognizer>(recognizer)
        shadow.triggerOnError(SpeechRecognizer.ERROR_LANGUAGE_NOT_SUPPORTED)
        ShadowLooper.getShadowMainLooper().idleFor(Duration.ofMillis(350))

        assertSame(recognizer, ShadowSpeechRecognizer.getLatestSpeechRecognizer())
        assertEquals("en", shadow.lastRecognizerIntent.getStringExtra(RecognizerIntent.EXTRA_LANGUAGE))
        assertTrue(shadow.lastRecognizerIntent.getBooleanExtra(RecognizerIntent.EXTRA_PREFER_OFFLINE, false))
        assertFalse(events.any { it["type"] == "error" || it["type"] == "done" })

        shadow.triggerOnPartialResults(Bundle().apply {
            putStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION, arrayListOf("hello"))
        })
        assertEquals("hello", events.last { it["type"] == "result" }["text"])
    }

    private fun listenings() =
        events.count { it["type"] == "status" && it["message"] == "listening" }

    @Test
    fun saysThatItListensOnceTheMicrophoneIsOpen() {
        val shadow = Shadow.extract<ShadowSpeechRecognizer>(start(null))
        assertEquals(0, listenings())
        shadow.triggerOnReadyForSpeech(Bundle())
        assertEquals(1, listenings())

        // The next utterance begins no new listen.
        shadow.triggerOnResults(recognized("four tiles"))
        ShadowLooper.getShadowMainLooper().idleFor(Duration.ofMillis(250))
        shadow.triggerOnReadyForSpeech(Bundle())
        ShadowLooper.getShadowMainLooper().idleFor(Duration.ofMinutes(1))
        assertEquals(1, listenings())
        assertFalse(events.any { it["type"] == "error" })
    }

    /** Not every recognizer says when it is ready. */
    @Test
    fun aRecognizerThatHearsHasOpenedTheMicrophone() {
        val signs = listOf<(ShadowSpeechRecognizer) -> Unit>(
            { it.triggerOnPartialResults(recognized("four")) },
            { it.triggerOnResults(recognized("four tiles")) },
            { it.triggerOnError(SpeechRecognizer.ERROR_SPEECH_TIMEOUT) },
        )
        signs.forEachIndexed { sign, give ->
            events.clear()
            give(Shadow.extract(start(null)))
            ShadowLooper.getShadowMainLooper().idleFor(Duration.ofMinutes(1))
            assertEquals("sign $sign", 1, listenings())
            assertFalse("sign $sign", events.any { it["type"] == "error" })
        }
    }

    @Test
    fun aRecognizerThatNeverOpensTheMicrophoneHasFailed() {
        start(null)
        ShadowLooper.getShadowMainLooper().idleFor(Duration.ofSeconds(9))
        assertFalse(events.any { it["type"] == "error" })
        ShadowLooper.getShadowMainLooper().idleFor(Duration.ofSeconds(2))
        assertEquals("ANDROID_SPEECH_5", events.single { it["type"] == "error" }["code"])
        assertEquals("done", events.last()["type"])
        assertEquals(0, listenings())
    }

    @Test
    fun aStopWhileTheMicrophoneOpensIsNoFailure() {
        start(null)
        bridge.onMethodCall(MethodCall("stop", null), IgnoreResult())
        ShadowLooper.getShadowMainLooper().idleFor(Duration.ofMinutes(1))
        assertFalse(events.any { it["type"] == "error" })
    }

    /** The listen ends with what it heard; who listens on begins a new one. */
    @Test
    @Config(shadows = [RefusingRecognizer::class])
    fun aRecognizerThatRefusesToListenOnEndsTheListen() {
        RefusingRecognizer.refusal = null
        val shadow = Shadow.extract<ShadowSpeechRecognizer>(start(null))
        shadow.triggerOnReadyForSpeech(Bundle())
        shadow.triggerOnResults(recognized("four tiles"))
        RefusingRecognizer.refusal = IllegalStateException("gone")
        ShadowLooper.getShadowMainLooper().idleFor(Duration.ofMinutes(1))
        assertEquals(listOf("listening", "four tiles", "done"), told())
        assertEquals("ANDROID_SPEECH_NOT_AGAIN", events.last()["code"])
    }

    @Test
    fun aRecognizerThatNeverAnswersASecondStartEndsTheListen() {
        val shadow = Shadow.extract<ShadowSpeechRecognizer>(start(null))
        shadow.triggerOnReadyForSpeech(Bundle())
        shadow.triggerOnResults(recognized("four tiles"))
        ShadowLooper.getShadowMainLooper().idleFor(Duration.ofSeconds(9))
        assertEquals(listOf("listening", "four tiles"), told())
        ShadowLooper.getShadowMainLooper().idleFor(Duration.ofSeconds(2))
        assertEquals(listOf("listening", "four tiles", "done"), told())
        assertEquals("ANDROID_SPEECH_NOT_AGAIN", events.last()["code"])
    }

    @Test
    fun aRecognizerThatStaysBusyEndsTheListen() {
        val shadow = Shadow.extract<ShadowSpeechRecognizer>(start(null))
        shadow.triggerOnReadyForSpeech(Bundle())
        shadow.triggerOnResults(recognized("four tiles"))
        repeat(30) {
            ShadowLooper.getShadowMainLooper().idleFor(Duration.ofMillis(400))
            if (told().last() != "done") shadow.triggerOnError(SpeechRecognizer.ERROR_RECOGNIZER_BUSY)
        }
        assertEquals(listOf("listening", "four tiles", "done"), told())
        assertEquals("ANDROID_SPEECH_NOT_AGAIN", events.last()["code"])
    }

    @Test
    fun aRecognizerThatNeverSaysItIsReadyIsNotTakenForAFailedOne() {
        val shadow = Shadow.extract<ShadowSpeechRecognizer>(start(null))
        shadow.triggerOnResults(recognized("four tiles"))
        ShadowLooper.getShadowMainLooper().idleFor(Duration.ofMinutes(1))
        assertEquals(listOf("listening", "four tiles"), told())
    }

    @Test
    fun aStopAfterASecondStartSaysNothingLater() {
        val shadow = Shadow.extract<ShadowSpeechRecognizer>(start(null))
        shadow.triggerOnReadyForSpeech(Bundle())
        shadow.triggerOnResults(recognized("four tiles"))
        ShadowLooper.getShadowMainLooper().idleFor(Duration.ofSeconds(1))
        bridge.onMethodCall(MethodCall("stop", null), IgnoreResult())
        ShadowLooper.idleMainLooper()
        val stopped = told()
        ShadowLooper.getShadowMainLooper().idleFor(Duration.ofMinutes(1))
        assertEquals(stopped, told())
    }

    private fun told() = events.map { it["text"] ?: it["message"] ?: it["type"] }

    private fun startOnDevice() {
        assumeTrue(OnDeviceSpeechEngine.isIncluded)
        hasOnDeviceModel = true
        bridge.onMethodCall(
            MethodCall("start", mapOf("localeId" to "en-US", "preserveAudioSession" to true)),
            IgnoreResult(),
        )
    }

    @Test
    @Config(sdk = [34])
    fun theOnDeviceModelListensOnceItsMicrophoneRecords() {
        gate = ChunkGate().also { ShadowAudioRecord.setSourceProvider { _ -> it } }
        startOnDevice()
        idleUntil { listenings() == 1 }
        assertFalse(events.any { it["type"] == "error" })
    }

    @Test
    @Config(sdk = [34], shadows = [RefusingAudioRecord::class])
    fun theOnDeviceModelDoesNotListenWhereNoMicrophoneRecords() {
        startOnDevice()
        idleUntil { events.any { it["type"] == "error" } }
        assertEquals(0, listenings())
    }

    @Test
    fun automaticRecognitionDoesNotForceTheSystemRegionalLocale() {
        val recognizer = start(null)
        val shadow = Shadow.extract<ShadowSpeechRecognizer>(recognizer)
        assertFalse(shadow.lastRecognizerIntent.hasExtra(RecognizerIntent.EXTRA_LANGUAGE))
        assertFalse(shadow.lastRecognizerIntent.hasExtra(RecognizerIntent.EXTRA_LANGUAGE_PREFERENCE))
    }

    @Test
    @Config(sdk = [34])
    fun unsupportedLanguageRetriesAreBounded() {
        val support = RecognitionSupport.Builder()
            .setInstalledOnDeviceLanguages(listOf("en-IN", "en-GB", "en-US", "pl-PL"))
            .build()
        // Automatic language switching selects the platform recognizer. Its
        // support response leaves more candidates than the two-retry budget.
        val shadow = Shadow.extract<ShadowSpeechRecognizer>(start(null, support))
        assertTrue(shadow.lastRecognizerIntent.hasExtra(RecognizerIntent.EXTRA_ENABLE_LANGUAGE_SWITCH))

        val initialIntent = shadow.lastRecognizerIntent
        shadow.triggerOnError(SpeechRecognizer.ERROR_LANGUAGE_NOT_SUPPORTED)
        ShadowLooper.getShadowMainLooper().idleFor(Duration.ofMillis(200))
        assertSame(initialIntent, shadow.lastRecognizerIntent)
        assertFalse(events.any { it["type"] == "error" || it["type"] == "done" })
        shadow.triggerSupportResult(support)
        ShadowLooper.getShadowMainLooper().idleFor(Duration.ofMillis(350))
        assertFalse(shadow.lastRecognizerIntent.hasExtra(RecognizerIntent.EXTRA_LANGUAGE))
        assertFalse(shadow.lastRecognizerIntent.hasExtra(RecognizerIntent.EXTRA_ENABLE_LANGUAGE_SWITCH))

        shadow.triggerOnError(SpeechRecognizer.ERROR_LANGUAGE_NOT_SUPPORTED)
        ShadowLooper.getShadowMainLooper().idleFor(Duration.ofMillis(350))
        assertEquals("en-IN", shadow.lastRecognizerIntent.getStringExtra(RecognizerIntent.EXTRA_LANGUAGE))
        assertFalse(events.any { it["type"] == "error" || it["type"] == "done" })

        val finalAttempt = shadow.lastRecognizerIntent
        shadow.triggerOnError(SpeechRecognizer.ERROR_LANGUAGE_NOT_SUPPORTED)
        ShadowLooper.getShadowMainLooper().idleFor(Duration.ofMillis(350))

        assertSame(finalAttempt, shadow.lastRecognizerIntent)
        assertEquals(1, events.count { it["type"] == "error" })
        assertEquals("ANDROID_SPEECH_12", events.single { it["type"] == "error" }["code"])
        assertEquals(1, events.count { it["type"] == "done" })
    }

    @Test
    fun stoppingDuringLanguageRecoveryDoesNotRestartTheMicrophone() {
        val shadow = Shadow.extract<ShadowSpeechRecognizer>(start("en-IN"))
        val initialIntent = shadow.lastRecognizerIntent
        shadow.triggerOnError(SpeechRecognizer.ERROR_LANGUAGE_NOT_SUPPORTED)
        bridge.onMethodCall(MethodCall("stop", null), IgnoreResult())
        ShadowLooper.getShadowMainLooper().idleFor(Duration.ofSeconds(1))

        assertTrue(shadow.isDestroyed)
        assertSame(initialIntent, shadow.lastRecognizerIntent)
        assertFalse(events.any { it["type"] == "error" })
    }

    @Test
    @Config(sdk = [34])
    fun stoppingBeforeLanguageSupportReplyDoesNotRestartTheMicrophone() {
        val support = RecognitionSupport.Builder()
            .setInstalledOnDeviceLanguages(listOf("en-IN", "pl-PL"))
            .build()
        val shadow = Shadow.extract<ShadowSpeechRecognizer>(start(null, support))
        val initialIntent = shadow.lastRecognizerIntent
        shadow.triggerOnError(SpeechRecognizer.ERROR_LANGUAGE_NOT_SUPPORTED)
        ShadowLooper.getShadowMainLooper().idleFor(Duration.ofMillis(200))
        assertSame(initialIntent, shadow.lastRecognizerIntent)

        bridge.onMethodCall(MethodCall("stop", null), IgnoreResult())
        shadow.triggerSupportResult(support)
        ShadowLooper.getShadowMainLooper().idleFor(Duration.ofSeconds(1))

        assertTrue(shadow.isDestroyed)
        assertSame(initialIntent, shadow.lastRecognizerIntent)
        assertFalse(events.any { it["type"] == "error" })
    }

    @Test
    @Config(sdk = [33])
    fun aCallFeedsTheRecognizerItsOwnMicrophone() {
        val shadow = Shadow.extract<ShadowSpeechRecognizer>(start("en-US", inCall = true))

        // The platform recognizer's own microphone has no echo canceller, so
        // on the loudspeaker it hears the assistant and barges in on it (#900).
        assertTrue(shadow.lastRecognizerIntent.hasExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE))
        // Nothing asked to keep the audio, so none of it goes to Dart.
        ShadowLooper.idleMainLooper()
        assertFalse(events.any { it["type"] == "audio" })
    }

    @Test
    @Config(sdk = [33])
    fun aCallRecognizerThatLeavesItsAudioUnreadListensThroughItsOwnMicrophone() {
        // Android lets a recognition service ignore EXTRA_AUDIO_SOURCE and
        // open its own microphone, so nothing reads the call's pipe.
        val unread = UnreadPipe(capacity = 4 * CHUNK_BYTES)
        pipeFactory = { unread }
        val shadow = Shadow.extract<ShadowSpeechRecognizer>(start("en-US", inCall = true))
        assertTrue(shadow.lastRecognizerIntent.hasExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE))

        // The call stops feeding the pipe instead of failing recognition.
        idleUntil { unread.outputClosed }
        assertFalse(events.any { it["type"] == "error" || it["type"] == "done" })
        assertTrue(FELL_BACK in bridgeLogs())

        // The next request, after this utterance, opens the recognizer's own
        // microphone, and the call carries on.
        shadow.triggerOnResults(recognized("hello there"))
        ShadowLooper.getShadowMainLooper().idleFor(Duration.ofMillis(250))
        assertFalse(shadow.lastRecognizerIntent.hasExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE))
        assertEquals("hello there", events.last { it["type"] == "result" }["text"])
        assertFalse(events.any { it["type"] == "error" || it["type"] == "done" })

        // A later call goes straight to the recognizer's microphone.
        val next = Shadow.extract<ShadowSpeechRecognizer>(start("en-US", inCall = true))
        assertFalse(next.lastRecognizerIntent.hasExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE))
        assertEquals(1, pipes.size)
        assertTrue("Call microphone: the recognizer's own, since it left the call microphone unread" in bridgeLogs())
    }

    @Test
    @Config(sdk = [33])
    fun aCallFindsOutItselfWhetherTheRecognizerLeavesItsAudioUnread() {
        val unread = UnreadPipe(capacity = 4 * CHUNK_BYTES)
        pipeFactory = { unread }
        start("en-US", bluetoothRoute = true)
        idleUntil { unread.outputClosed }

        fun asksForConduitsMicrophone(recognizer: SpeechRecognizer) =
            Shadow.extract<ShadowSpeechRecognizer>(recognizer).lastRecognizerIntent
                .hasExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE)
        assertFalse(asksForConduitsMicrophone(start("en-US", bluetoothRoute = true)))
        assertTrue(asksForConduitsMicrophone(start("en-US", inCall = true)))
    }

    @Test
    @Config(sdk = [33])
    fun aCallRecognizerThatPausesBetweenUtterancesKeepsTheCallMicrophone() {
        val gate = ChunkGate().also { source -> gate = source; ShadowAudioRecord.setSourceProvider { source } }
        val unread = UnreadPipe(capacity = 4 * CHUNK_BYTES)
        pipeFactory = { unread }
        val shadow = Shadow.extract<ShadowSpeechRecognizer>(start("en-US", inCall = true))

        // The recognizer stops reading at its endpoint. The pipe fills, and
        // all but the last chunk of the unread allowance is dropped.
        val gap = 4 + NativeDictationAudioSource.UNREAD_LIMIT_BYTES / CHUNK_BYTES - 1
        gate.release(gap)
        idleUntil { unread.writes == gap }
        shadow.triggerOnResults(recognized("first answer"))
        ShadowLooper.getShadowMainLooper().idleFor(Duration.ofMillis(250))

        // Its next request reads the backlog, then pauses as long again.
        unread.read()
        gate.release(gap)
        idleUntil { unread.writes == 2 * gap }

        // The fallback logs on the main thread as soon as it is reported.
        assertFalse(FELL_BACK in bridgeLogs())
        assertTrue(shadow.lastRecognizerIntent.hasExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE))
        assertFalse(events.any { it["type"] == "error" || it["type"] == "done" })
    }

    @Test
    @Config(sdk = [33])
    fun dictationThatKeepsItsRecordingStillFailsWhenTheRecognizerStopsReading() {
        // Recovery needs every chunk, so a stalled recognizer is reported.
        val unread = UnreadPipe(capacity = 4 * CHUNK_BYTES)
        pipeFactory = { unread }
        start("en-US", emitAudio = true)

        idleUntil { events.any { it["type"] == "error" } }
        assertEquals("AUDIO_PRESERVATION_FAILED", events.single { it["type"] == "error" }["code"])
    }

    // A recognizer fed the call's microphone can show captions and never
    // report the end of the sentence (#1839).
    @Test
    @Config(sdk = [33])
    fun aCallCaptionThatStandsStillEndsTheTurnOnce() {
        val first = shadow(startCall())
        first.triggerOnPartialResults(recognized("two"))
        idleFor(2000)
        first.triggerOnPartialResults(recognized("two blue kites"))
        idleFor(2000)
        // Saying the same caption again is not more speech.
        first.triggerOnPartialResults(recognized("two blue kites"))
        assertEquals(emptyList<Any?>(), finals())
        idleFor(550)
        assertEquals(listOf("two blue kites"), finals())
        assertEquals(true, events.last { it["final"] == true }["stillCaption"])

        // What that recognizer still has to say, now or once the next one
        // listens, is not a second turn, nor the end of the call.
        val second = shadow(ShadowSpeechRecognizer.getLatestSpeechRecognizer())
        assertNotSame(first, second)
        repeat(3) {
            first.triggerOnError(SpeechRecognizer.ERROR_CLIENT)
            first.triggerOnPartialResults(recognized("Two blue kites"))
            first.triggerOnResults(recognized("Two blue kites."))
            idleFor(3000)
        }
        assertEquals(listOf("two blue kites"), finals())
        assertFalse(events.any { it["type"] == "error" || it["type"] == "done" })

        // The next one is heard, whether or not it says it is ready, on the
        // microphone the call already has open.
        assertTrue(second.lastRecognizerIntent.hasExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE))
        assertEquals(1, pipes.size)
        second.triggerOnPartialResults(recognized("and a red one"))
        idleFor(2550)
        assertEquals(listOf("two blue kites", "and a red one"), finals())
    }

    @Test
    @Config(sdk = [33])
    fun theRecognizerOfAnEndedCallTurnOutlivesTheStartOfTheNext() {
        // Destroying the only one connected drops the connection under one
        // that is starting (#762).
        // The host's own pipe blocks once full, and stopping waits for it.
        pipeFactory = { UnreadPipe(capacity = 4 * CHUNK_BYTES) }
        val first = shadow(startCall())
        first.triggerOnPartialResults(recognized("two blue kites"))
        idleFor(3000)
        val second = shadow(ShadowSpeechRecognizer.getLatestSpeechRecognizer())
        assertFalse(first.isDestroyed)
        second.triggerOnPartialResults(recognized("and a red one"))
        idleFor(3000)
        val third = shadow(ShadowSpeechRecognizer.getLatestSpeechRecognizer())
        assertTrue(first.isDestroyed)
        assertFalse(second.isDestroyed)

        bridge.onMethodCall(MethodCall("stop", null), IgnoreResult())
        idleUntil { second.isDestroyed && third.isDestroyed }
    }

    @Test
    @Config(sdk = [33])
    fun anErrorOfTheNextCallTurnStillEndsTheCall() {
        shadow(startCall()).triggerOnPartialResults(recognized("two blue kites"))
        idleFor(3000)
        shadow(ShadowSpeechRecognizer.getLatestSpeechRecognizer()).triggerOnError(SpeechRecognizer.ERROR_CLIENT)
        assertEquals("ANDROID_SPEECH_5", events.single { it["type"] == "error" }["code"])
    }

    @Test
    @Config(sdk = [33])
    fun aCallTurnTheRecognizerEndsItselfIsNotEndedAgain() {
        val shadow = Shadow.extract<ShadowSpeechRecognizer>(startCall())
        shadow.triggerOnPartialResults(recognized("two blue kites"))
        idleFor(2000)
        shadow.triggerOnResults(recognized("Two blue kites."))
        idleFor(5000)
        assertEquals(listOf("Two blue kites."), finals())
    }

    @Test
    @Config(sdk = [33])
    fun aCaptionStandingWhenTheCallStopsListeningIsNotSent() {
        // Mute, Pause and hanging up all stop the recognizer.
        val shadow = Shadow.extract<ShadowSpeechRecognizer>(startCall())
        shadow.triggerOnPartialResults(recognized("two blue kites"))
        idleFor(2000)
        bridge.onMethodCall(MethodCall("stop", null), IgnoreResult())
        idleFor(5000)
        assertEquals(emptyList<Any?>(), finals())
    }

    @Test
    @Config(sdk = [33])
    fun aDictationCaptionThatStandsStillWaitsForStop() {
        val shadow = Shadow.extract<ShadowSpeechRecognizer>(start("en-US"))
        shadow.triggerOnPartialResults(recognized("two blue kites"))
        idleFor(5000)
        assertEquals(emptyList<Any?>(), finals())
    }

    // Robolectric only tracks audio effects up to Android 10.
    @Test
    @Config(sdk = [29])
    fun aCallRecordsThroughTheEchoCanceller() = runBlocking {
        ShadowAudioEffect.addEffect(
            AudioEffect.Descriptor(
                AudioEffect.EFFECT_TYPE_AEC.toString(),
                "00000000-0000-0000-0000-00000000ec00",
                AudioEffect.EFFECT_INSERT,
                "Echo canceller",
                "Test",
            )
        )

        val call = NativeDictationAudioSource.create(callMicrophone = true, onAudio = null, onFailure = {})
        val effect = ShadowAudioEffect.getAudioEffects().single()
        assertTrue(effect is AcousticEchoCanceler && effect.enabled)
        call.stop()
        call.closeDescriptor()
        assertTrue(ShadowAudioEffect.getAudioEffects().isEmpty())

        val dictation = NativeDictationAudioSource.create(callMicrophone = false, onAudio = null, onFailure = {})
        assertTrue(ShadowAudioEffect.getAudioEffects().isEmpty())
        dictation.stop()
        dictation.closeDescriptor()

        // A device report says whether the call got the echo canceller.
        assertEquals(
            listOf("Call microphone: VOICE_COMMUNICATION, echo canceller enabled"),
            callMicrophoneLogs(),
        )
    }

    @Test
    @Config(sdk = [29])
    fun aCallOnAPhoneWithoutAnEchoCancellerLogsIt() = runBlocking {
        val call = NativeDictationAudioSource.create(callMicrophone = true, onAudio = null, onFailure = {})
        call.stop()
        call.closeDescriptor()

        assertEquals(
            listOf("Call microphone: VOICE_COMMUNICATION, no echo canceller on this device"),
            callMicrophoneLogs(),
        )
    }

    @Test
    @Config(sdk = [33])
    fun dictationOnTheBluetoothRouteRecordsAsACallDoes() {
        ChunkGate().also { source -> gate = source; ShadowAudioRecord.setSourceProvider { source } }
        start("en-US", emitAudio = true, bluetoothRoute = true)
        assertEquals(1, callMicrophoneLogs().count { it.startsWith("Call microphone: VOICE_COMMUNICATION,") })
    }

    @Test
    @Config(sdk = [33])
    fun dictationOnTheBluetoothRouteThatKeepsNoRecordingFeedsTheRecognizerTheCallMicrophone() {
        ChunkGate().also { source -> gate = source; ShadowAudioRecord.setSourceProvider { source } }
        val shadow = shadow(start("en-US", bluetoothRoute = true))
        assertTrue(shadow.lastRecognizerIntent.hasExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE))
        assertEquals(1, callMicrophoneLogs().count { it.startsWith("Call microphone: VOICE_COMMUNICATION,") })
        ShadowLooper.idleMainLooper()
        assertFalse(events.any { it["type"] == "audio" })
    }

    @Test
    @Config(sdk = [33])
    fun dictationOffTheBluetoothRouteDoesNotRecordAsACallDoes() {
        ChunkGate().also { source -> gate = source; ShadowAudioRecord.setSourceProvider { source } }
        start("en-US", emitAudio = true)
        assertEquals(emptyList<String>(), callMicrophoneLogs())
    }

    @Test
    @Config(sdk = [33], shadows = [RefusingRecognizer::class])
    fun onlyARecognizerThatFailsToStartIsNamedAsTheOneThatFailed() {
        RefusingRecognizer.refusal = IllegalStateException("The service is gone")
        assertEquals("ANDROID_SPEECH_START_FAILED", refusedStart()["code"])

        RefusingRecognizer.refusal = SecurityException("Not allowed")
        assertEquals(null, refusedStart()["code"])

        // The microphone fails before the recognizer is asked.
        RefusingRecognizer.refusal = IllegalStateException("The service is gone")
        pipeFactory = { throw IllegalStateException("No pipe") }
        assertEquals(null, refusedStart(emitAudio = true)["code"])
    }

    // The same check an error while listening gets.
    @Test
    @Config(sdk = [33], shadows = [RefusingRecognizer::class])
    fun anOnDeviceRecognizerThatFailsToStartUnderPowerSavingSaysSo() {
        val power = RuntimeEnvironment.getApplication().getSystemService(PowerManager::class.java)
        shadowOf(power).setIsPowerSaveMode(true)
        RefusingRecognizer.refusal = IllegalStateException("The service is gone")
        // Without the system's on-device recognizer, Power saving is not why.
        ShadowSpeechRecognizer.setIsOnDeviceRecognitionAvailable(false)
        assertEquals("ANDROID_SPEECH_START_FAILED", refusedStart()["code"])

        ShadowSpeechRecognizer.setIsOnDeviceRecognitionAvailable(true)
        assertEquals("ANDROID_SPEECH_POWER_SAVE", refusedStart()["code"])

        RefusingRecognizer.refusal = SecurityException("Not allowed")
        assertEquals(null, refusedStart()["code"])
    }

    private fun refusedStart(emitAudio: Boolean = false): Map<*, *> {
        val result = IgnoreResult()
        bridge.onMethodCall(
            MethodCall("start", mapOf("localeId" to "en-US", "allowOnlineFallback" to false, "emitAudio" to emitAudio)),
            result,
        )
        idleUntil { result.value != null }
        val answer = result.value as Map<*, *>
        assertEquals(false, answer["available"])
        return answer
    }

    private fun startCall() = start("en-US", inCall = true, accumulateResults = false)

    private fun shadow(recognizer: SpeechRecognizer) = Shadow.extract<ShadowSpeechRecognizer>(recognizer)

    private fun idleFor(millis: Long) = ShadowLooper.getShadowMainLooper().idleFor(Duration.ofMillis(millis))

    private fun finals() = events.filter { it["type"] == "result" && it["final"] == true }.map { it["text"] }

    private fun bridgeLogs() = ShadowLog.getLogsForTag("NativeSttBridge").map { it.msg }

    private fun callMicrophoneLogs() =
        ShadowLog.getLogsForTag("NativeDictationAudio").map { it.msg }.filter { it.startsWith("Call microphone") }

    private fun start(
        localeId: String?,
        support: RecognitionSupport? = null,
        inCall: Boolean = false,
        emitAudio: Boolean = false,
        accumulateResults: Boolean = true,
        bluetoothRoute: Boolean = false,
    ): SpeechRecognizer {
        val result = IgnoreResult()
        bridge.onMethodCall(MethodCall("start", mapOf(
            "localeId" to localeId,
            "allowOnlineFallback" to false,
            "preserveAudioSession" to inCall,
            "emitAudio" to emitAudio,
            "accumulateResults" to accumulateResults,
            "bluetoothRoute" to bluetoothRoute,
        )), result)
        // Startup briefly crosses Dispatchers.IO before binding the system
        // recognizer. Drain the main looper until that callback returns.
        val deadline = System.nanoTime() + Duration.ofSeconds(5).toNanos()
        while (result.value == null && System.nanoTime() < deadline) {
            ShadowLooper.idleMainLooper()
            if (support != null) {
                Shadow.extract<ShadowSpeechRecognizer>(ShadowSpeechRecognizer.getLatestSpeechRecognizer())
                    .triggerSupportResult(support)
            }
            Thread.sleep(1)
        }
        ShadowLooper.idleMainLooper()
        assertEquals(result.value.toString(), true, (result.value as? Map<*, *>)?.get("available"))
        return ShadowSpeechRecognizer.getLatestSpeechRecognizer()
    }

    @Test
    fun savedRecordingRejectsIncompletePcmBeforeOpeningRecognition() {
        val result = RecordingResult()
        bridge.onMethodCall(MethodCall("transcribeRecording", mapOf(
            "pcm" to byteArrayOf(1),
            "requestId" to "recording-a"
        )), result)
        assertEquals("INVALID_AUDIO", result.errorCode)
        assertTrue(events.isEmpty())
    }

    @Test
    fun savedRecordingCannotReplaceLiveDictation() {
        val shadow = Shadow.extract<ShadowSpeechRecognizer>(start(null))
        val result = RecordingResult()
        bridge.onMethodCall(MethodCall("transcribeRecording", mapOf(
            "pcm" to byteArrayOf(1, 0),
            "requestId" to "recording-a"
        )), result)
        assertEquals("BUSY", result.errorCode)
        assertFalse(shadow.isDestroyed)
    }

    @Test
    fun cancellingRetiredRecordingDoesNotStopLiveDictation() {
        val shadow = Shadow.extract<ShadowSpeechRecognizer>(start(null))
        bridge.onMethodCall(MethodCall("cancelRecordingTranscription", mapOf(
            "requestId" to "retired-recording"
        )), IgnoreResult())
        ShadowLooper.idleMainLooper()
        assertFalse(shadow.isDestroyed)
        shadow.triggerOnPartialResults(Bundle().apply {
            putStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION, arrayListOf("four tiles"))
        })
        assertEquals("four tiles", events.last { it["type"] == "result" }["text"])
    }

    /** Drains the main looper while background capture catches up. */
    private fun idleUntil(condition: () -> Boolean) {
        val deadline = System.nanoTime() + Duration.ofSeconds(5).toNanos()
        while (!condition() && System.nanoTime() < deadline) {
            ShadowLooper.idleMainLooper()
            Thread.sleep(1)
        }
        ShadowLooper.idleMainLooper()
        assertTrue("Timed out waiting for capture", condition())
    }

    private fun recognized(text: String) = Bundle().apply {
        putStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION, arrayListOf(text))
    }

    /** A model that hears nothing until it is stopped. */
    private class HeldRecognizer(private val there: Boolean) : OnDeviceRecognizer {
        override suspend fun checkStatus() =
            if (there) OnDeviceStatus.AVAILABLE else OnDeviceStatus.UNAVAILABLE
        override fun download(): Flow<OnDeviceDownload> = emptyFlow()
        override fun startRecognition(input: ParcelFileDescriptor?): Flow<OnDeviceSpeechEvent> =
            flow { awaitCancellation() }
        override suspend fun stopRecognition() {}
        override fun close() {}
    }

    /** Hands the recorder one chunk per permit. */
    private class ChunkGate : ShadowAudioRecord.AudioRecordSource {
        private val permits = Semaphore(0)
        private var opened = false

        fun release(chunks: Int) = permits.release(chunks)

        @Synchronized
        fun open() {
            if (!opened) permits.release(Int.MAX_VALUE / 2)
            opened = true
        }

        override fun readInByteArray(
            audioData: ByteArray,
            offsetInBytes: Int,
            sizeInBytes: Int,
            isBlocking: Boolean,
        ): Int {
            permits.acquireUninterruptibly()
            return sizeInBytes
        }
    }

    /** A recognizer's pipe that holds [capacity] bytes and is read only on [read]. */
    private class UnreadPipe(private val capacity: Int) : NativePcmPipe {
        private val pipe = ParcelFileDescriptor.createPipe()
        override val input: ParcelFileDescriptor = pipe[0]
        private var queued = 0
        @Volatile var writes = 0
            private set
        @Volatile var outputClosed = false
            private set

        @Synchronized
        override fun write(bytes: ByteArray, offset: Int, count: Int): Int {
            writes += 1
            if (queued + count > capacity) throw ErrnoException("write", OsConstants.EAGAIN)
            queued += count
            return count
        }

        @Synchronized
        fun read() { queued = 0 }

        override fun closeOutput() {
            outputClosed = true
            runCatching { pipe[1].close() }
        }
    }

    private companion object {
        const val CHUNK_BYTES = 640 // 20 ms of mono PCM16 at 16 kHz.
        const val FELL_BACK = "Call microphone: the recognizer left it unread, so it listens through its own"
    }

    private class RecordingResult : MethodChannel.Result {
        var errorCode: String? = null
        override fun success(result: Any?) { throw AssertionError("Unexpected success") }
        override fun error(code: String, message: String?, details: Any?) { errorCode = code }
        override fun notImplemented() { throw AssertionError("Method was not implemented") }
    }

    private class IgnoreResult : MethodChannel.Result {
        var value: Any? = null
        override fun success(result: Any?) { value = result }
        override fun error(code: String, message: String?, details: Any?) {
            throw AssertionError("Unexpected method failure: $code $message")
        }
        override fun notImplemented() { throw AssertionError("Method was not implemented") }
    }
}

/** A recognizer whose service refuses to listen. */
@Implements(SpeechRecognizer::class)
class RefusingRecognizer : ShadowSpeechRecognizer() {
    @Implementation
    override fun startListening(recognizerIntent: Intent) {
        refusal?.let { throw it }
        super.startListening(recognizerIntent)
    }

    companion object {
        var refusal: RuntimeException? = null
    }
}

/** A microphone another app keeps: it opens, and records nothing. */
@Implements(AudioRecord::class)
internal class RefusingAudioRecord {
    @Implementation
    fun native_start(syncEvent: Int, sessionId: Int): Int = AudioRecord.ERROR

    companion object {
        @JvmStatic
        @Implementation
        fun native_get_min_buff_size(sampleRate: Int, channels: Int, format: Int): Int = 640
    }
}

package app.cogwheel.conduit

import org.junit.Assert.assertFalse
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class NativeSttLanguagePolicyTest {
    @Test
    fun offlineModePrefersSystemOnDeviceRecognizer() {
        assertTrue(
            NativeSttLanguagePolicy.usesSystemOnDeviceRecognizer(
                allowOnlineFallback = false,
                sdkInt = 31,
                onDeviceRecognitionAvailable = true
            )
        )
        assertFalse(
            NativeSttLanguagePolicy.usesSystemOnDeviceRecognizer(
                allowOnlineFallback = true,
                sdkInt = 31,
                onDeviceRecognitionAvailable = true
            )
        )
        assertFalse(
            NativeSttLanguagePolicy.usesSystemOnDeviceRecognizer(
                allowOnlineFallback = false,
                sdkInt = 30,
                onDeviceRecognitionAvailable = true
            )
        )
    }

    @Test
    fun offlineModeFallsBackToAnyInstalledRecognizer() {
        // GrapheneOS: no Android System Intelligence, third-party service installed.
        assertTrue(
            NativeSttLanguagePolicy.platformRecognizerAvailable(
                allowOnlineFallback = false,
                sdkInt = 31,
                recognitionAvailable = true,
                onDeviceRecognitionAvailable = false
            )
        )
        assertTrue(
            NativeSttLanguagePolicy.platformRecognizerAvailable(
                allowOnlineFallback = false,
                sdkInt = 31,
                recognitionAvailable = false,
                onDeviceRecognitionAvailable = true
            )
        )
        assertFalse(
            NativeSttLanguagePolicy.platformRecognizerAvailable(
                allowOnlineFallback = false,
                sdkInt = 31,
                recognitionAvailable = false,
                onDeviceRecognitionAvailable = false
            )
        )
        assertFalse(
            NativeSttLanguagePolicy.platformRecognizerAvailable(
                allowOnlineFallback = false,
                sdkInt = 30,
                recognitionAvailable = false,
                onDeviceRecognitionAvailable = true
            )
        )
    }

    @Test
    fun onlinePlatformFallbackUsesGeneralRecognizerAvailability() {
        assertTrue(
            NativeSttLanguagePolicy.platformRecognizerAvailable(
                allowOnlineFallback = true,
                sdkInt = 31,
                recognitionAvailable = true,
                onDeviceRecognitionAvailable = false
            )
        )
        assertFalse(
            NativeSttLanguagePolicy.platformRecognizerAvailable(
                allowOnlineFallback = true,
                sdkInt = 31,
                recognitionAvailable = false,
                onDeviceRecognitionAvailable = true
            )
        )
    }

    @Test
    fun automaticSwitchRequiresAndroid14AndNoExplicitLocale() {
        assertTrue(NativeSttLanguagePolicy.usesPlatformLanguageSwitch(null, 34))
        assertFalse(NativeSttLanguagePolicy.usesPlatformLanguageSwitch("pl-PL", 34))
        assertFalse(NativeSttLanguagePolicy.usesPlatformLanguageSwitch(null, 33))
    }

    @Test
    fun automaticSwitchRequiresTwoDistinctLanguages() {
        assertTrue(NativeSttLanguagePolicy.hasMultipleLanguages(listOf("en-US", "pl-PL")))
        assertFalse(NativeSttLanguagePolicy.hasMultipleLanguages(listOf("en-US", "en-GB")))
    }

    @Test
    fun installedLocaleIdsAreNormalizedDeduplicatedAndSorted() {
        assertEquals(
            listOf("en-US", "pl-PL"),
            NativeSttLanguagePolicy.normalizeLocaleIds(
                listOf("pl_PL", " en-US ", "EN-us", "")
            )
        )
    }

    @Test
    fun regionalRecoveryUsesOnlySupportedVariantsOfTheRequestedLanguage() {
        assertEquals(
            listOf("en-IN", "en-GB", "en-US"),
            NativeSttLanguagePolicy.fallbackLocaleIds(
                "en_IN", "pl-PL", listOf("pl-PL", "en-US", "en-IN", "en-GB")
            )
        )
        assertEquals(
            emptyList<String>(),
            NativeSttLanguagePolicy.fallbackLocaleIds("pl-PL", "en-US", listOf("en-US"))
        )
    }

    @Test
    fun explicitScriptIsPreservedDuringLanguageRecovery() {
        assertEquals(
            listOf("zh-Hant-TW"),
            NativeSttLanguagePolicy.fallbackLocaleIds(
                "zh-Hant-HK", "en-US", listOf("zh-Hans-CN", "zh-Hant-TW")
            )
        )
        assertEquals(
            listOf("zh-Hant"),
            NativeSttLanguagePolicy.fallbackLocaleIds("zh-Hant-HK", "en-US", null)
        )
    }

    @Test
    fun automaticRecoveryCanUseTheEngineDefaultAndSystemLanguageVariants() {
        assertEquals(
            listOf(null, "en-US"),
            NativeSttLanguagePolicy.fallbackLocaleIds(null, "en-IN", listOf("en-US", "pl-PL"))
        )
        assertEquals(
            listOf(null, "en"),
            NativeSttLanguagePolicy.fallbackLocaleIds(null, "en-IN", null)
        )
    }

    @Test
    fun onlyFailuresOfTheOnDeviceRecognizerDuringPowerSaveCarryDedicatedCode() {
        fun code(error: Int, onDevice: Boolean = true, powerSave: Boolean = true) =
            NativeSttLanguagePolicy.platformErrorCode(
                error = error,
                usesOnDeviceRecognizer = onDevice,
                isPowerSaveMode = powerSave
            )
        // Every SpeechRecognizer.ERROR_* there is, and one nobody knows.
        for ((error, powerSaving) in listOf(
            1 to false, // NETWORK_TIMEOUT
            2 to false, // NETWORK
            3 to false, // AUDIO
            4 to true, // SERVER
            5 to true, // CLIENT
            6 to false, // SPEECH_TIMEOUT
            7 to false, // NO_MATCH
            8 to false, // RECOGNIZER_BUSY
            9 to false, // INSUFFICIENT_PERMISSIONS
            10 to false, // TOO_MANY_REQUESTS
            11 to true, // SERVER_DISCONNECTED
            12 to false, // LANGUAGE_NOT_SUPPORTED
            13 to false, // LANGUAGE_UNAVAILABLE
            14 to false, // CANNOT_CHECK_SUPPORT
            15 to false, // CANNOT_LISTEN_TO_DOWNLOAD_EVENTS
            99 to false
        )) {
            val own = "ANDROID_SPEECH_$error"
            assertEquals(
                "$error",
                if (powerSaving) NativeSttLanguagePolicy.POWER_SAVE_ERROR_CODE else own,
                code(error)
            )
            assertEquals("$error, Power saving off", own, code(error, powerSave = false))
            assertEquals("$error, not on the device", own, code(error, onDevice = false))
        }
    }
}

package app.cogwheel.conduit

import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Parcelable
import android.util.Log

/**
 * The one file a share brings, if any: the key alone can be there for nothing,
 * or with something else under it, as another app likes.
 */
@Suppress("DEPRECATION")
internal fun streamUriFromIntent(intent: Intent): Uri? {
    return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
        intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
    } else {
        intent.getParcelableExtra<Parcelable>(Intent.EXTRA_STREAM) as? Uri
    }
}

@Suppress("DEPRECATION")
internal fun streamUrisFromIntent(intent: Intent): List<Uri> {
    val files = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
        intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Parcelable::class.java)
    } else {
        intent.getParcelableArrayListExtra<Parcelable>(Intent.EXTRA_STREAM)
    }
    return files?.filterIsInstance<Uri>().orEmpty()
}

/** As many as files of one share. */
private const val MAX_KEPT_TEXTS = 6

/** Of all together: about what Android lets a single share bring (1 MB). */
private const val MAX_KEPT_CHARACTERS = 500_000

/**
 * Texts shared before Dart listens. The share plugin keeps the one that starts
 * the app, but hands any later one to a listener that is there only once Dart
 * has drawn. Shared files wait in the activity's own store.
 */
internal class SharedTexts {
    private var dartListens = false
    private val kept = mutableListOf<String>()

    /**
     * [intent], which came to the running activity, for the plugin: without its
     * text while that is kept here, so that it is given once.
     */
    fun keep(intent: Intent): Intent {
        val shares = intent.action == Intent.ACTION_SEND ||
            intent.action == Intent.ACTION_SEND_MULTIPLE
        val text = intent.getStringExtra(Intent.EXTRA_TEXT)?.trim()
        if (dartListens || !shares || text.isNullOrEmpty() ||
            streamUriFromIntent(intent) != null || streamUrisFromIntent(intent).isNotEmpty()
        ) return intent
        if (kept.size == MAX_KEPT_TEXTS ||
            kept.sumOf(String::length) + text.length > MAX_KEPT_CHARACTERS
        ) {
            Log.w("SharedTexts", "Did not keep a shared text: too many, or too long together")
            return intent
        }
        kept.add(text)
        return Intent(intent).apply {
            action = Intent.ACTION_MAIN
            type = null
            removeExtra(Intent.EXTRA_TEXT)
        }
    }

    /** Dart listens now: what was kept, in its order. */
    fun startListening(): List<String> {
        dartListens = true
        return kept.toList().also { kept.clear() }
    }

    /** A new Flutter engine has no Dart that listens yet. */
    fun reset() {
        dartListens = false
        kept.clear()
    }
}

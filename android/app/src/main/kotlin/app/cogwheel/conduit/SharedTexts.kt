package app.cogwheel.conduit

import android.content.Intent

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
            intent.hasExtra(Intent.EXTRA_STREAM)
        ) return intent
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

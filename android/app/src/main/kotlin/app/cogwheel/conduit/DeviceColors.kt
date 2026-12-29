package app.cogwheel.conduit

import android.R.color
import android.content.Context
import android.content.res.Resources
import android.os.Build

/**
 * The colours Android 12 and newer make from the wallpaper or the theme, in
 * the order `devicePalette` (`packages/conduit_theme`) takes them, or null.
 */
internal fun deviceColors(context: Context): IntArray? {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return null
    val resources = resourcesNow(context)
    return intArrayOf(
        color.system_accent1_0, color.system_accent1_10, color.system_accent1_50, color.system_accent1_100,
        color.system_accent1_200, color.system_accent1_300, color.system_accent1_400, color.system_accent1_500,
        color.system_accent1_600, color.system_accent1_700, color.system_accent1_800, color.system_accent1_900,
        color.system_accent1_1000,
        color.system_accent2_0, color.system_accent2_10, color.system_accent2_50, color.system_accent2_100,
        color.system_accent2_200, color.system_accent2_300, color.system_accent2_400, color.system_accent2_500,
        color.system_accent2_600, color.system_accent2_700, color.system_accent2_800, color.system_accent2_900,
        color.system_accent2_1000,
        color.system_neutral1_0, color.system_neutral1_10, color.system_neutral1_50, color.system_neutral1_100,
        color.system_neutral1_200, color.system_neutral1_300, color.system_neutral1_400, color.system_neutral1_500,
        color.system_neutral1_600, color.system_neutral1_700, color.system_neutral1_800, color.system_neutral1_900,
        color.system_neutral1_1000,
        color.system_neutral2_0, color.system_neutral2_10, color.system_neutral2_50, color.system_neutral2_100,
        color.system_neutral2_200, color.system_neutral2_300, color.system_neutral2_400, color.system_neutral2_500,
        color.system_neutral2_600, color.system_neutral2_700, color.system_neutral2_800, color.system_neutral2_900,
        color.system_neutral2_1000,
    ).map { resources.getColor(it, null) }.toIntArray()
}

/**
 * The app's resources with the overlays Android has for it now. The colours are
 * such an overlay, and an activity that stays as they change (`assetsPaths`)
 * can go on with the ones it was started with.
 */
private fun resourcesNow(context: Context): Resources = context.packageManager.run {
    getResourcesForApplication(getApplicationInfo(context.packageName, 0))
}

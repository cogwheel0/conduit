package com.dexterous.flutterlocalnotifications

import android.app.AlarmManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent

/**
 * Takes back a notification flutter_local_notifications scheduled, from code
 * running without a Flutter engine, as the plugin's own cancel does: its alarm,
 * and the entry the plugin keeps to set alarms again after a reboot. Only this
 * package can reach that entry.
 */
object ConduitScheduledNotifications {
    fun cancel(context: Context, id: Int) {
        val intent = Intent(context, ScheduledNotificationReceiver::class.java)
        val alarm = PendingIntent.getBroadcast(
            context,
            id,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        context.getSystemService(AlarmManager::class.java)?.cancel(alarm)
        FlutterLocalNotificationsPlugin.removeNotificationFromCache(context, id)
    }
}

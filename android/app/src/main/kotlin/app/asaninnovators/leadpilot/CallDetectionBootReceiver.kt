package app.asaninnovators.leadpilot

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build

/** Brings caller ID back after a restart, without the app having to be opened. */
class CallDetectionBootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Intent.ACTION_BOOT_COMPLETED || !CallerDirectory.isOn(context)) return
        val service = Intent(context, CallDetectionService::class.java)
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) context.startForegroundService(service)
            else context.startService(service)
        } catch (_: Exception) {
            // Not allowed to start now: it starts when the app is next opened.
        }
    }
}

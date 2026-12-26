package app.asaninnovators.leadpilot

import android.app.KeyguardManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import android.widget.LinearLayout
import android.widget.TextView
import org.json.JSONObject
import java.io.File

/**
 * The leads this phone can recognise, keyed by the last ten digits. Dart writes
 * it and deletes it when caller ID is off or the telecaller signs out, so the
 * file being there is also what says caller ID is on.
 *
 * Kept out of Android backups: these are customers' names and numbers.
 */
object CallerDirectory {
    private fun file(context: Context) = File(context.noBackupFilesDir, "caller_directory.json")

    fun save(context: Context, json: String?): Boolean = try {
        val target = file(context)
        if (json == null) {
            target.delete()
            !target.exists()
        } else {
            JSONObject(json) // never replace a good file with a broken one
            val next = File(target.path + ".new")
            next.writeText(json)
            next.renameTo(target)
        }
    } catch (_: Exception) {
        false
    }

    /** Caller ID is on and somebody is signed in. */
    fun isOn(context: Context): Boolean = file(context).exists()

    fun find(context: Context, number: String): JSONObject? = try {
        val digits = number.filter(Char::isDigit).takeLast(10)
        val source = file(context)
        if (digits.length < 10 || !source.exists()) null
        else JSONObject(source.readText()).optJSONObject(digits)
    } catch (_: Exception) {
        null
    }
}

/**
 * Who is ringing: name, where they stand, and one line to remember. Shown over
 * the incoming call, or as a notification where drawing over apps is not
 * allowed or the phone is locked. A number that isn't one of this telecaller's
 * leads shows nothing at all.
 *
 * Never takes focus and never covers the answer buttons.
 */
class CallerCard(private val context: Context) {
    private val handler = Handler(Looper.getMainLooper())
    private val windows = context.getSystemService(Context.WINDOW_SERVICE) as WindowManager
    private val notifications = context.getSystemService(NotificationManager::class.java)
    private var card: View? = null

    fun ringing(number: String) {
        val lead = CallerDirectory.find(context, number) ?: return
        hide()
        val locked = (context.getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager).isKeyguardLocked
        // On a locked phone anyone may be looking: who it is, as the phone
        // itself shows for a contact, and nothing about them.
        if (locked) lead.keys().asSequence().toList().filter { it != "name" }.forEach(lead::remove)
        val shown = Settings.canDrawOverlays(context) && attach(lead)
        if (!shown || locked) notify(lead)
        // Covers a phone that never reports the end of the ringing.
        handler.postDelayed(::hide, LONGEST_MS)
    }

    /** Long enough to finish reading, short enough not to be in the way. */
    fun answered() {
        if (card == null) return
        handler.removeCallbacksAndMessages(null)
        handler.postDelayed(::hide, AFTER_ANSWER_MS)
    }

    fun hide() {
        handler.removeCallbacksAndMessages(null)
        card?.let { try { windows.removeView(it) } catch (_: Exception) {} }
        card = null
        notifications.cancel(NOTIFICATION_ID)
    }

    private fun standing(lead: JSONObject): String = listOfNotNull(
        if (lead.optBoolean("is_client")) "Client" else null,
        lead.text("stage"),
        lead.text("verdict"),
        if (lead.optBoolean("dnd")) "Asked not to be called" else null,
    ).joinToString(" · ")

    private fun attach(lead: JSONObject): Boolean {
        fun line(value: String, size: Float, color: String, bold: Boolean = false, lines: Int = 1) =
            TextView(context).apply {
                text = value
                textSize = size
                setTextColor(Color.parseColor(color))
                if (bold) typeface = Typeface.DEFAULT_BOLD
                maxLines = lines
                ellipsize = android.text.TextUtils.TruncateAt.END
            }

        val view = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(16), dp(12), dp(16), dp(12))
            background = GradientDrawable().apply {
                setColor(Color.WHITE)
                cornerRadius = dp(16).toFloat()
                setStroke(dp(1), Color.parseColor("#DDDAD5"))
            }
            elevation = dp(6).toFloat()
            addView(line("Your lead is calling. Tap to hide.", 12f, "#6B6560"))
            addView(line(lead.optString("name"), 18f, "#1E1A17", bold = true))
            standing(lead).takeIf { it.isNotEmpty() }?.let { addView(line(it, 13f, "#4A4541")) }
            lead.text("line")?.let { addView(line(it, 14f, "#1E1A17", lines = 2)) }
            setOnClickListener { hide() }
        }
        val screen = context.resources.displayMetrics
        val params = WindowManager.LayoutParams(
            screen.widthPixels - dp(32),
            WindowManager.LayoutParams.WRAP_CONTENT,
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
            else @Suppress("DEPRECATION") WindowManager.LayoutParams.TYPE_PHONE,
            // The newer way to show over the lock screen is for activities
            // only; without this flag the card sits hidden behind the call.
            @Suppress("DEPRECATION")
            (WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED),
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.TOP or Gravity.CENTER_HORIZONTAL
            // Below the caller's name, above the answer buttons, on the
            // dialers that fill the screen; clear of the banner on the rest.
            y = screen.heightPixels * 3 / 10
        }
        return try {
            windows.addView(view, params)
            card = view
            true
        } catch (_: Exception) {
            false
        }
    }

    private fun notify(lead: JSONObject) {
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            notifications.createNotificationChannel(
                NotificationChannel(CHANNEL_ID, "Caller ID", NotificationManager.IMPORTANCE_HIGH).apply {
                    setSound(null, null) // the phone is already ringing
                    enableVibration(false)
                },
            )
            Notification.Builder(context, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION") Notification.Builder(context).setPriority(Notification.PRIORITY_HIGH)
        }
        val body = listOfNotNull(standing(lead).ifEmpty { null }, lead.text("line")).joinToString("\n")
        try {
            notifications.notify(
                NOTIFICATION_ID,
                builder.setContentTitle("${lead.optString("name")} is calling")
                    .setContentText(body.lineSequence().firstOrNull().orEmpty())
                    .setStyle(Notification.BigTextStyle().bigText(body))
                    .setSmallIcon(R.drawable.ic_stat_notification)
                    // The lock screen follows the owner's own privacy setting.
                    .setVisibility(Notification.VISIBILITY_PRIVATE)
                    .setAutoCancel(true)
                    .build(),
            )
        } catch (_: Exception) {
            // Notifications not allowed: the call itself still rings.
        }
    }

    private fun JSONObject.text(key: String): String? =
        if (isNull(key)) null else optString(key).trim().ifEmpty { null }

    private fun dp(v: Int) = (v * context.resources.displayMetrics.density).toInt()

    private companion object {
        const val CHANNEL_ID = "lead_pilot_caller_id"
        const val NOTIFICATION_ID = 4309 // 4307 and 4308 are the two services
        const val AFTER_ANSWER_MS = 8_000L
        const val LONGEST_MS = 90_000L
    }
}

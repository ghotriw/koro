package koro

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.util.Log

/**
 * Keeps the app alive while it makes audio, also with the screen off. It does nothing itself: `WorkModel` works, and the service is there for as
 * long as that has something to do, also while it waits for a listener, since Android lets no service begin in the background.
 */
class WorkService : Service() {
    private val app get() = application as KoroApp

    override fun onBind(intent: Intent?) = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == CANCEL) app.library.cancelWork()
        app.workNotice.begin(this)
        // A new process would have nothing to go on with.
        return START_NOT_STICKY
    }

    /** Android 15 and later give six hours in the background, and new ones once the app is opened. Who does not stop now is ended. */
    override fun onTimeout(startId: Int, fgsType: Int) {
        app.library.work.pause()
        stopSelf()
    }

    override fun onDestroy() {
        app.workNotice.ended(this)
        super.onDestroy()
    }

    companion object { const val CANCEL = "koro.CANCEL_WORK" }
}

/** The notification of the work, with its service. */
class WorkNotice(private val context: Context) : WorkSurface {
    private val notices = context.getSystemService(NotificationManager::class.java)
    private var shown: WorkShown? = null
    /** In the foreground. */
    private var service: Service? = null
    private var wasRefused = false

    init {
        notices.createNotificationChannel(NotificationChannel(CHANNEL, "Making audio", NotificationManager.IMPORTANCE_LOW))
    }

    override fun show(shown: WorkShown?) {
        if (shown == this.shown && (service != null || shown == null || shown == WorkShown.Paused)) return
        this.shown = shown
        when (shown) {
            null, WorkShown.Paused -> {
                // It ends later, and what comes until then needs another one.
                service = null
                context.stopService(Intent(context, WorkService::class.java))
                if (shown == null) notices.cancel(PAUSED) else notices.notify(PAUSED, notification(shown))
            }
            else -> {
                notices.cancel(PAUSED)
                if (service != null) notices.notify(WORKING, notification(shown)) else start()
            }
        }
    }

    private fun start() {
        try {
            context.startService(Intent(context, WorkService::class.java))
            wasRefused = false
        } catch (error: IllegalStateException) { refused(error) }
    }

    /** The service was started, and what there is to show can have changed since. */
    fun begin(service: Service) {
        val shown = shown.takeIf { it != WorkShown.Paused }
        if (shown == null) return service.stopSelf()
        // Android 13 and 14 do not know the first, and set no limit to the second.
        val type = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.VANILLA_ICE_CREAM) ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROCESSING
        else ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
        try {
            service.startForeground(WORKING, notification(shown), type)
            this.service = service
        } catch (error: IllegalStateException) {
            refused(error)
            service.stopSelf()
        }
    }

    fun ended(service: Service) { if (this.service == service) this.service = null }

    /** Not from the background. The work goes on while the system lets it, and every change tries again. */
    private fun refused(error: IllegalStateException) {
        if (!wasRefused) Log.w("Koro", "The service for the work cannot start", error)
        wasRefused = true
    }

    private fun notification(shown: WorkShown): Notification {
        val open = PendingIntent.getActivity(context, 0, Intent(context, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        val builder = Notification.Builder(context, CHANNEL).setSmallIcon(R.drawable.audio).setContentIntent(open).setOnlyAlertOnce(true)
        if (shown == WorkShown.Paused) {
            return builder.setContentTitle("Making audio is paused").setContentText("Open Koro to go on").setAutoCancel(true).build()
        }
        val cancel = PendingIntent.getService(
            context, 0, Intent(context, WorkService::class.java).setAction(WorkService.CANCEL), PendingIntent.FLAG_IMMUTABLE)
        builder.setContentTitle("Making audio").setOngoing(true).setCategory(Notification.CATEGORY_PROGRESS)
        if (shown is WorkShown.Making) {
            builder.setContentText(shown.title).setProgress(100, shown.percent ?: 0, shown.percent == null)
            if (shown.others > 0) builder.setSubText("${shown.others} more")
        } else builder.setContentText("Waits while you listen")
        val title = if (shown is WorkShown.Making && shown.others == 0) "Cancel" else "Cancel all"
        return builder.addAction(Notification.Action.Builder(null, title, cancel).build()).build()
    }

    private companion object {
        const val CHANNEL = "work"
        const val WORKING = 1
        const val PAUSED = 2
    }
}

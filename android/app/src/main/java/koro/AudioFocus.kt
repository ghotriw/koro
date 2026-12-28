package koro

import android.app.ActivityManager
import android.app.ActivityManager.RunningAppProcessInfo
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import uniffi.koro.PlayerEvent

/** The right to sound, which one app has at a time. */
interface SoundFocus {
    /** Tells of an interruption, and of an output that is gone. */
    var happened: (PlayerEvent) -> Unit
    /** Whether it listens for an output that goes. Only while something should sound: what the system had to tell while the app
     * slept it tells later, and that would stop the next Play. */
    var hearsOutput: Boolean
    /** Says, maybe later, whether it is there. A new one replaces one that still waits. */
    fun request(answer: (Boolean) -> Unit)
    /** Nobody wants it any more that waits. */
    fun stopWaiting()
    /** A moment later, so that it is not let go between two chapters. */
    fun abandon()
}

class AudioFocus(private val context: Context) : SoundFocus {
    override var happened: (PlayerEvent) -> Unit = {}
    private val manager = context.getSystemService(AudioManager::class.java)
    private val main = Handler(Looper.getMainLooper())
    private val waiting = Any()
    private val leaving = Any()

    private val request = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
        .setAudioAttributes(
            AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA).setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
        // A voice that gives directions makes music quieter, but two voices at once nobody understands.
        .setWillPauseWhenDucked(true)
        .setOnAudioFocusChangeListener({ changed(it) }, main)
        .build()

    /** What a change of the focus is for the core. */
    internal fun changed(change: Int) {
        when (change) {
            AudioManager.AUDIOFOCUS_GAIN -> happened(PlayerEvent.InterruptionEnded(true))
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT, AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK ->
                happened(PlayerEvent.InterruptionBegan)
            AudioManager.AUDIOFOCUS_LOSS -> {
                // Another player took over.
                happened(PlayerEvent.InterruptionBegan)
                happened(PlayerEvent.InterruptionEnded(false))
            }
        }
    }

    override fun request(answer: (Boolean) -> Unit) {
        main.removeCallbacksAndMessages(leaving)
        stopWaiting()
        request(SystemClock.uptimeMillis() + 2000, answer)
    }

    /** Since Android 15 only an app in front or with a service in the foreground gets it. After Play on the lock screen the service
     * is about to come there. */
    private fun request(until: Long, answer: (Boolean) -> Unit) {
        when {
            isInFront() -> answer(manager.requestAudioFocus(request) == AudioManager.AUDIOFOCUS_REQUEST_GRANTED)
            SystemClock.uptimeMillis() >= until -> answer(false)
            else -> main.postDelayed({ request(until, answer) }, waiting, 50)
        }
    }

    private fun isInFront(): Boolean {
        val state = RunningAppProcessInfo()
        ActivityManager.getMyMemoryState(state)
        return state.importance <= RunningAppProcessInfo.IMPORTANCE_FOREGROUND_SERVICE
    }

    override fun stopWaiting() = main.removeCallbacksAndMessages(waiting)

    override fun abandon() {
        stopWaiting()
        main.removeCallbacksAndMessages(leaving)
        main.postDelayed({ manager.abandonAudioFocusRequest(request) }, leaving, 1000)
    }

    private val outputs = object : BroadcastReceiver() {
        // It can be on its way when nobody listens any more.
        override fun onReceive(context: Context, intent: Intent) { if (hearsOutput) happened(PlayerEvent.OutputLost) }
    }

    override var hearsOutput = false
        set(value) {
            if (field == value) return
            field = value
            if (value) {
                context.registerReceiver(outputs, IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY), Context.RECEIVER_NOT_EXPORTED)
            } else {
                context.unregisterReceiver(outputs)
            }
        }
}

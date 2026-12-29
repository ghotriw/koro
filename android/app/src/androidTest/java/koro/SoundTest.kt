package koro

import android.os.Handler
import android.os.Looper
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.After
import uniffi.koro.KoroPlayerInterface
import uniffi.koro.PlayerAction
import uniffi.koro.PlayerAnswer
import uniffi.koro.PlayerCommand
import uniffi.koro.PlayerEvent
import uniffi.koro.SoundReport
import uniffi.koro.SpeechSound

/** A player whose speech is made as a test says: silence, from a place on. It is asked on several threads. */
class Speaking : KoroPlayerInterface {
    /** Where the user is, in seconds, and up to where sound is made. */
    @Volatile var start = 0.0
    @Volatile var made = 0.0
    @Volatile var isOver = false
    /** Then it gives nothing before there is enough. */
    @Volatile var ranDry = false
    val makes = mutableListOf<ULong>()
    @Volatile var makeFails = false
    /** How long the next ones take, in milliseconds. */
    @Volatile var makeTakes = listOf<Long>()
    @Volatile var wasOnMain = false
    @Volatile var unloads = 0
    /** So often speech is still wanted. */
    @Volatile var refusals = 0

    override fun handle(event: PlayerEvent) = PlayerAnswer(emptyList(), null, false, false)
    override fun store() = Unit

    override fun make(number: ULong) {
        synchronized(makes) { makes += number }
        if (InstrumentationRegistry.getInstrumentation().targetContext.mainLooper.isCurrentThread) wasOnMain = true
        makeTakes.firstOrNull()?.let {
            makeTakes = makeTakes.drop(1)
            Thread.sleep(it)
        }
        if (makeFails) error("Broken")
    }

    override fun take(number: ULong, from: ULong?, count: UInt): SpeechSound {
        val isOver = isOver
        val end = (made * 24_000).toULong()
        val first = from ?: (start * 24_000).toULong()
        if (first >= end) return if (isOver) SpeechSound.End else SpeechSound.NotYet
        if (ranDry && !isOver && end - first < 72_000u) return SpeechSound.NotYet
        ranDry = false
        return SpeechSound.Samples(first, ByteArray(minOf(end - first, count.toULong()).toInt() * 4))
    }

    override fun unloadModel(): Boolean {
        unloads += 1
        return unloads > refusals
    }
}

/** The focus is there at once, until a test says otherwise. */
class FakeFocus : SoundFocus {
    override var happened: (PlayerEvent) -> Unit = {}
    override var hearsOutput = false
    var isGranted = true
    /** Then the answers wait here. */
    var waits = false
    var waiting: ((Boolean) -> Unit)? = null
    var isHeld = false

    override fun request(answer: (Boolean) -> Unit) {
        if (waits) waiting = answer else answer(isGranted.also { isHeld = it })
    }
    override fun stopWaiting() { waiting = null }
    override fun abandon() { isHeld = false }
}

/** The sound of the app, told what to do as the core tells it. Nothing is heard. */
abstract class SoundTest {
    protected val instrumentation = InstrumentationRegistry.getInstrumentation()!!
    protected val core = Speaking()
    protected val focus = FakeFocus()
    private val sound = SystemSound(instrumentation.targetContext, isMuted = true, focus)
    /** What the core was told of the system. */
    protected val events = mutableListOf<PlayerEvent>()
    /** How long the main thread has other work once something is loaded, in milliseconds. */
    @Volatile protected var busy = 0L
    /** Filled on the main thread. */
    protected val told = mutableListOf<Pair<ULong, SoundReport>>()
    protected val reports get() = synchronized(told) { told.toList() }
    protected val times get() = reports.mapNotNull { (it.second as? SoundReport.Time)?.v1 }

    init {
        sound.happened = { events += it }
        sound.report = { number, report ->
            synchronized(told) { told += number to report }
            if (report is SoundReport.Loaded) Thread.sleep(busy)
        }
        // It hears of a report later, on a thread of its own, and nothing else is waited for here.
        sound.settle = { done ->
            Handler(Looper.getMainLooper()).postDelayed({
                core.ranDry = true
                done()
            }, 300)
        }
        command(0u, PlayerAction.Activate)
        told.clear()
    }

    @After fun end() {
        command(1000u, PlayerAction.Unload)
        command(1001u, PlayerAction.DropPrepared)
    }

    /** As the core shows it. */
    protected fun wants(isWanted: Boolean) = instrumentation.runOnMainSync { sound.isWanted = isWanted }

    protected fun command(number: ULong, action: PlayerAction) =
        instrumentation.runOnMainSync { sound.carryOut(PlayerCommand(number, action), core) }

    /** Waits for a report, and gives its place among all. */
    protected fun waitFor(number: ULong, after: Int = 0, matches: (SoundReport) -> Boolean): Int {
        repeat(1000) {
            val index = reports.withIndex().indexOfFirst { (index, it) -> index >= after && it.first == number && matches(it.second) }
            if (index >= 0) return index
            Thread.sleep(10)
        }
        throw AssertionError("$number was not told: $reports")
    }

    protected fun waitForTime(number: ULong, after: Int = 0, matches: (Double) -> Boolean) =
        waitFor(number, after) { it is SoundReport.Time && matches(it.v1) }

    protected fun count(report: SoundReport) = reports.count { it.second == report }

    /** How fast the time goes for a while, against the clock. */
    protected fun measuredRate(): Double {
        val (start, clock) = times.last() to System.nanoTime()
        Thread.sleep(1500)
        return (times.last() - start) / ((System.nanoTime() - clock) / 1e9)
    }
}

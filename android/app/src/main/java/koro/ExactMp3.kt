package koro

import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.util.UnstableApi
import androidx.media3.extractor.DefaultExtractorsFactory
import androidx.media3.extractor.Extractor
import androidx.media3.extractor.ExtractorInput
import androidx.media3.extractor.ExtractorOutput
import androidx.media3.extractor.ExtractorsFactory
import androidx.media3.extractor.Id3Peeker
import androidx.media3.extractor.IndexSeekMap
import androidx.media3.extractor.MpegAudioUtil
import androidx.media3.extractor.PositionHolder
import androidx.media3.extractor.TrackOutput
import androidx.media3.extractor.mp3.Mp3Extractor
import java.io.EOFException
import java.nio.ByteBuffer

/** The formats of Media3, with exact times in an MP3. */
@OptIn(UnstableApi::class)
val exactFormats = ExtractorsFactory {
    DefaultExtractorsFactory().createExtractors().map { if (it is Mp3Extractor) ExactMp3() else it }.toTypedArray()
}

/**
 * Reads an MP3 after it has counted all its frames, each of which has the same length in time.
 *
 * Media3 works a place out from a table of a hundred entries, or takes the bit rate for constant. In an hour of speech with a
 * variable bit rate that is 3 seconds beside the word, and up to 12. It counts frames too, but only without such a table.
 */
@OptIn(UnstableApi::class)
class ExactMp3 : Extractor {
    private lateinit var output: ExtractorOutput
    private lateinit var track: TrackOutput
    private val header = MpegAudioUtil.Header()
    private val bytes = ByteBuffer.allocate(MpegAudioUtil.MAX_FRAME_SIZE_BYTES)

    /** Where every tenth frame begins. */
    private val positions = ArrayList<Long>()
    private var isCounted = false
    /** How many frames there are, as far as they are counted. */
    private var count = 0L
    /** What all headers have in common; none before the first frame. */
    private var kind: Int? = null

    /** The number of the frame that is read, and how many of its bytes are still to come. */
    private var frame = 0L
    private var rest = 0

    override fun sniff(input: ExtractorInput) = Mp3Extractor().sniff(input)

    override fun init(output: ExtractorOutput) {
        this.output = output
        track = output.track(0, C.TRACK_TYPE_AUDIO)
        output.endTracks()
    }

    override fun seek(position: Long, timeUs: Long) {
        rest = 0
        if (isCounted) {
            frame = positions.binarySearch(position).coerceAtLeast(0) * STEP
        } else {
            positions.clear()
            count = 0
            kind = null
        }
    }

    override fun release() {}

    override fun read(input: ExtractorInput, seekPosition: PositionHolder): Int {
        if (!isCounted) return count(input, seekPosition)
        if (rest == 0) {
            if (!findFrame(input)) return Extractor.RESULT_END_OF_INPUT
            rest = header.frameSize
        }
        val read = track.sampleData(input, rest, true)
        if (read == C.RESULT_END_OF_INPUT) return Extractor.RESULT_END_OF_INPUT
        rest -= read
        if (rest == 0) {
            track.sampleMetadata(time(frame), C.BUFFER_FLAG_KEY_FRAME, header.frameSize, 0, null)
            frame += 1
        }
        return Extractor.RESULT_CONTINUE
    }

    private fun time(frame: Long) = frame * header.samplesPerFrame * C.MICROS_PER_SECOND / header.sampleRate

    /** Some of the frames, so that it can be stopped in between. */
    private fun count(input: ExtractorInput, seekPosition: PositionHolder): Int {
        if (input.position == 0L) {
            // Its pictures can have what looks like a frame.
            Id3Peeker().peekId3Data(input, null, Int.MAX_VALUE)
            input.skipFully((input.peekPosition - input.position).toInt())
        }
        repeat(1000) {
            if (!findFrame(input)) return counted(seekPosition)
            // The first one can be the table, and is silent.
            val isSound = count > 0 || !isTable(input)
            val start = input.position
            // The last one can be cut off.
            if (!orEnd { input.skipFully(header.frameSize, true) }) return counted(seekPosition)
            if (isSound) {
                if (count % STEP == 0L) positions += start
                count += 1
            }
        }
        return Extractor.RESULT_CONTINUE
    }

    private fun counted(seekPosition: PositionHolder): Int {
        isCounted = true
        if (positions.isEmpty()) return Extractor.RESULT_END_OF_INPUT
        val format = Format.Builder().setSampleMimeType(header.mimeType).setMaxInputSize(MpegAudioUtil.MAX_FRAME_SIZE_BYTES)
        track.format(format.setChannelCount(header.channels).setSampleRate(header.sampleRate).build())
        val times = LongArray(positions.size) { time(it * STEP) }
        output.seekMap(IndexSeekMap(positions.toLongArray(), times, time(count)))
        seekPosition.position = positions.first()
        return Extractor.RESULT_SEEK
    }

    /** Goes on to the next frame, over whatever is before it. Its header is then in `header`. */
    private fun findFrame(input: ExtractorInput): Boolean {
        var isBeside = kind == null
        while (true) {
            val found = headerAhead(input, 0) ?: return false
            if (isFrame(found) && header.setForHeaderData(found) && (!isBeside || isFollowed(input, found))) {
                kind = found and KIND
                return true
            }
            isBeside = true
            input.skipFully(1)
        }
    }

    private fun isFrame(found: Int) = MpegAudioUtil.getFrameSize(found) != C.LENGTH_UNSET && (kind == null || found and KIND == kind)

    /** Four bytes can look like a frame. Then another one comes after it, or the end. */
    private fun isFollowed(input: ExtractorInput, found: Int): Boolean {
        val next = headerAhead(input, header.frameSize) ?: return true
        return next and KIND == found and KIND && MpegAudioUtil.getFrameSize(next) != C.LENGTH_UNSET
    }

    /** The four bytes so far from here; none after the end. */
    private fun headerAhead(input: ExtractorInput, distance: Int): Int? {
        input.resetPeekPosition()
        val isThere = orEnd { input.advancePeekPosition(distance, true) && input.peekFully(bytes.array(), 0, 4, true) }
        return if (isThere) bytes.getInt(0) else null
    }

    /** Media3 calls it an error when the file ends in the middle of what was asked for. */
    private inline fun orEnd(read: () -> Boolean): Boolean = try {
        read()
    } catch (_: EOFException) {
        false
    }

    private fun isTable(input: ExtractorInput): Boolean {
        input.resetPeekPosition()
        if (!orEnd { input.peekFully(bytes.array(), 0, header.frameSize, true) }) return false
        val start = String(bytes.array(), 0, minOf(header.frameSize, 40), Charsets.ISO_8859_1)
        return listOf("Xing", "Info", "VBRI").any { it in start }
    }

    private companion object {
        const val STEP = 10L
        /** The version, the layer and the sample rate. */
        const val KIND = 0xFFFE0C00.toInt()
    }
}

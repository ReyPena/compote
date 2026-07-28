package app.compote.transport

import app.compote.protocol.gen.Envelope
import java.io.EOFException
import java.io.InputStream
import java.io.OutputStream

/** Reads/writes a stream of length-prefixed (varint) Envelope frames. */
object FrameStream {
    const val MAX_FRAME_BYTES: Int = 16 * 1024 * 1024

    fun write(out: OutputStream, env: Envelope) {
        val body = env.toByteArray()
        var v = body.size.toLong()
        while (true) {
            val b = (v and 0x7F).toInt()
            v = v ushr 7
            if (v == 0L) { out.write(b); break }
            out.write(b or 0x80)
        }
        out.write(body)
        out.flush()
    }

    /** Next frame, or null on a clean EOF at a frame boundary. */
    fun read(input: InputStream): Envelope? {
        var shift = 0
        var len = 0L
        var started = false
        while (true) {
            val b = input.read()
            if (b < 0) {
                if (!started) return null
                throw EOFException("EOF mid length varint")
            }
            started = true
            len = len or ((b.toLong() and 0x7F) shl shift)
            if (b and 0x80 == 0) break
            shift += 7
            if (shift >= 64) throw IllegalArgumentException("length varint too long")
        }
        if (len < 0 || len > MAX_FRAME_BYTES) throw IllegalArgumentException("frame length out of bounds: $len")
        val body = ByteArray(len.toInt())
        var off = 0
        while (off < body.size) {
            val n = input.read(body, off, body.size - off)
            if (n < 0) throw EOFException("EOF mid frame body")
            off += n
        }
        return Envelope.parseFrom(body)
    }
}

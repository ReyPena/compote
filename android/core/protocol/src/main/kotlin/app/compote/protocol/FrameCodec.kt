package app.compote.protocol

import app.compote.protocol.gen.Envelope

object FrameCodec {
    const val MAX_FRAME_BYTES: Int = 16 * 1024 * 1024 // 16 MiB

    fun encode(env: Envelope): ByteArray {
        val body = env.toByteArray()
        val prefix = ArrayList<Byte>(5)
        var v = body.size.toLong()
        while (true) {
            val b = (v and 0x7F).toInt()
            v = v ushr 7
            if (v == 0L) { prefix.add(b.toByte()); break }
            prefix.add((b or 0x80).toByte())
        }
        val out = ByteArray(prefix.size + body.size)
        for (i in prefix.indices) out[i] = prefix[i]
        System.arraycopy(body, 0, out, prefix.size, body.size)
        return out
    }

    /** Decodes exactly one frame; throws if malformed or if trailing bytes remain. */
    fun decode(bytes: ByteArray): Envelope {
        var index = 0
        var shift = 0
        var len = 0L
        while (true) {
            if (index >= bytes.size) throw IllegalArgumentException("truncated length varint")
            val b = bytes[index].toInt() and 0xFF
            index++
            len = len or ((b.toLong() and 0x7F) shl shift)
            if (b and 0x80 == 0) break
            shift += 7
            if (shift >= 64) throw IllegalArgumentException("length varint too long")
        }
        if (len < 0 || len > MAX_FRAME_BYTES) {
            throw IllegalArgumentException("frame length out of bounds: $len")
        }
        val end = index + len.toInt()
        if (end > bytes.size) throw IllegalArgumentException("truncated frame body")
        if (end != bytes.size) throw IllegalArgumentException("trailing bytes after frame")
        val body = bytes.copyOfRange(index, end)
        return try {
            Envelope.parseFrom(body)
        } catch (e: com.google.protobuf.InvalidProtocolBufferException) {
            throw IllegalArgumentException("malformed Envelope", e)
        }
    }
}

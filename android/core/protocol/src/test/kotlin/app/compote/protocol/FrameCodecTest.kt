package app.compote.protocol

import app.compote.protocol.gen.Envelope
import app.compote.protocol.gen.Ping
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.Assertions.assertArrayEquals
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.assertThrows

class FrameCodecTest {
    private fun pingEnvelope(): Envelope =
        Envelope.newBuilder()
            .setProtocolVersion(1)
            .setMessageId("m1")
            .setPing(Ping.newBuilder().setMessage("hello").build())
            .build()

    @Test
    fun roundTrips() {
        val env = pingEnvelope()
        val bytes = FrameCodec.encode(env)
        val back = FrameCodec.decode(bytes)
        assertEquals(env, back)
        assertEquals("hello", back.ping.message)
    }

    @Test
    fun encodeIsLengthPrefixed() {
        val env = pingEnvelope()
        val body = env.toByteArray()
        val bytes = FrameCodec.encode(env)
        // small body → single-byte varint length prefix
        assertEquals(body.size, bytes[0].toInt() and 0xFF)
        assertArrayEquals(body, bytes.copyOfRange(1, bytes.size))
    }

    @Test
    fun rejectsTrailingBytes() {
        val bytes = FrameCodec.encode(pingEnvelope()) + byteArrayOf(0x00)
        assertThrows<IllegalArgumentException> { FrameCodec.decode(bytes) }
    }

    @Test
    fun rejectsTruncatedFrame() {
        val bytes = byteArrayOf(0x05, 0x00, 0x00) // declares 5 body bytes, supplies 2
        assertThrows<IllegalArgumentException> { FrameCodec.decode(bytes) }
    }

    @Test
    fun rejectsOversizeFrame() {
        // uvarint for 16 MiB + 1 = 0x81 0x80 0x80 0x08
        val bytes = byteArrayOf(0x81.toByte(), 0x80.toByte(), 0x80.toByte(), 0x08)
        assertThrows<IllegalArgumentException> { FrameCodec.decode(bytes) }
    }
}

package app.compote.transport

import app.compote.protocol.gen.Envelope
import app.compote.protocol.gen.Ping
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.assertThrows
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.InputStream

class FrameStreamTest {
    private fun ping(msg: String) = Envelope.newBuilder()
        .setProtocolVersion(1).setPing(Ping.newBuilder().setMessage(msg).build()).build()

    @Test
    fun readsBackMultipleFramesThenNullAtEof() {
        val buf = ByteArrayOutputStream()
        FrameStream.write(buf, ping("a"))
        FrameStream.write(buf, ping("bb"))
        val input = ByteArrayInputStream(buf.toByteArray())
        assertEquals("a", FrameStream.read(input)!!.ping.message)
        assertEquals("bb", FrameStream.read(input)!!.ping.message)
        assertNull(FrameStream.read(input)) // clean EOF at boundary
    }

    @Test
    fun handlesPartialReads() {
        val buf = ByteArrayOutputStream()
        FrameStream.write(buf, ping("chunked"))
        // an InputStream that returns one byte at a time
        val slow = object : InputStream() {
            val data = buf.toByteArray(); var i = 0
            override fun read(): Int = if (i < data.size) data[i++].toInt() and 0xFF else -1
        }
        assertEquals("chunked", FrameStream.read(slow)!!.ping.message)
    }

    @Test
    fun rejectsTruncatedBody() {
        // length says 5 but only 2 bytes follow
        val input = ByteArrayInputStream(byteArrayOf(0x05, 0x00, 0x00))
        assertThrows<Exception> { FrameStream.read(input) }
    }
}

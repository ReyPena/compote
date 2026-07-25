package app.compote.protocol

import org.junit.jupiter.api.DynamicTest
import org.junit.jupiter.api.TestFactory
import org.junit.jupiter.api.Assertions.assertArrayEquals
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.assertThrows
import java.io.File

class ConformanceTest {
    private val fixtures = File(
        System.getProperty("compote.fixtures")
            ?: error("compote.fixtures system property not set")
    )

    private fun binFiles(sub: String): List<File> =
        File(fixtures, sub).listFiles { f -> f.extension == "bin" }
            ?.sortedBy { it.name } ?: emptyList()

    @TestFactory
    fun validFixturesRoundTrip(): List<DynamicTest> {
        val files = binFiles("valid")
        assertTrue(files.isNotEmpty(), "no valid fixtures at ${File(fixtures, "valid")}")
        return files.map { file ->
            DynamicTest.dynamicTest(file.name) {
                val bytes = file.readBytes()
                val env = FrameCodec.decode(bytes)
                val reencoded = FrameCodec.encode(env)
                assertArrayEquals(bytes, reencoded, "round-trip mismatch for ${file.name}")
            }
        }
    }

    @TestFactory
    fun invalidFixturesRejected(): List<DynamicTest> {
        val files = binFiles("invalid")
        assertTrue(files.isNotEmpty(), "no invalid fixtures at ${File(fixtures, "invalid")}")
        return files.map { file ->
            DynamicTest.dynamicTest(file.name) {
                val bytes = file.readBytes()
                assertThrows<IllegalArgumentException> { FrameCodec.decode(bytes) }
            }
        }
    }
}

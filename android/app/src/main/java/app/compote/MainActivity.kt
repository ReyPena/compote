package app.compote

import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import app.compote.protocol.gen.Envelope
import app.compote.protocol.gen.Ping
import java.util.UUID

/**
 * De-risking spike: a minimal Android application module built on top of the
 * existing pure-JVM `:core:protocol` library. This forces the JVM-25-bytecode
 * (that module's `jvmToolchain(25)`) to D8-dexing question to actually resolve
 * on this repo's real toolchain (Gradle 9.3.0 / JDK 25 / AGP).
 */
class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        // Build a real generated protobuf-javalite message from :core:protocol and
        // render one of its fields at runtime -- proves the dependency is not just
        // present on the classpath but actually loadable/usable post-dexing.
        val envelope = Envelope.newBuilder()
            .setProtocolVersion(1)
            .setMessageId(UUID.randomUUID().toString())
            .setPing(Ping.newBuilder().setMessage("hello from :core:protocol").build())
            .build()

        setContent {
            MaterialTheme {
                Surface(modifier = Modifier.fillMaxSize()) {
                    Column(
                        modifier = Modifier.fillMaxSize().padding(24.dp),
                        verticalArrangement = Arrangement.Center,
                        horizontalAlignment = Alignment.CenterHorizontally,
                    ) {
                        Text("Compote")
                        Text("Envelope.ping.message = ${envelope.ping.message}")
                        Text("Envelope.messageId = ${envelope.messageId}")
                    }
                }
            }
        }
    }
}

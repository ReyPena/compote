package app.compote

import android.os.Bundle
import android.util.Log
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import kotlin.concurrent.thread

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContent {
            MaterialTheme {
                Surface(modifier = Modifier.fillMaxSize()) {
                    SelfTestScreen()
                }
            }
        }
    }
}

private const val TRANSPORT_LOG_TAG = "TransportSelfTest"

@Composable
fun SelfTestScreen() {
    var result by remember { mutableStateOf<SelfTestResult?>(null) }
    var transportResult by remember { mutableStateOf<TransportSelfTestResult?>(null) }
    var transportRunning by remember { mutableStateOf(false) }

    Column(
        modifier = Modifier.fillMaxSize().padding(24.dp).verticalScroll(rememberScrollState()),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Text(text = "Compote Self-Test", style = MaterialTheme.typography.headlineSmall)
        Button(onClick = { result = SelfTest.run() }) {
            Text("Run self-test")
        }
        result?.let { r ->
            Text(text = if (r.passed) "SELF-TEST: PASS" else "SELF-TEST: FAIL",
                 style = MaterialTheme.typography.titleMedium)
            r.lines.forEach { line -> Text(text = line) }
        }

        Button(
            enabled = !transportRunning,
            onClick = {
                transportRunning = true
                // Real socket I/O (TLS handshake) — must run off the main thread or
                // NetworkOnMainThreadException is thrown.
                thread(name = "transport-selftest-ui-trigger") {
                    val r = TransportSelfTest.run()
                    Log.i(TRANSPORT_LOG_TAG, if (r.passed) "TRANSPORT: PASS" else "TRANSPORT: FAIL")
                    r.lines.forEach { line -> Log.i(TRANSPORT_LOG_TAG, line) }
                    transportResult = r
                    transportRunning = false
                }
            },
        ) {
            Text(if (transportRunning) "Running transport self-test..." else "Run transport self-test")
        }
        transportResult?.let { r ->
            Text(text = if (r.passed) "TRANSPORT: PASS" else "TRANSPORT: FAIL",
                 style = MaterialTheme.typography.titleMedium)
            r.lines.forEach { line -> Text(text = line) }
        }
    }
}

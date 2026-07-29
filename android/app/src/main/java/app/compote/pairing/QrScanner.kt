package app.compote.pairing

import android.annotation.SuppressLint
import android.util.Log
import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalLifecycleOwner
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.content.ContextCompat
import com.google.mlkit.vision.barcode.BarcodeScanning
import com.google.mlkit.vision.barcode.common.Barcode
import com.google.mlkit.vision.common.InputImage
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

private const val TAG = "QrScanner"
private const val QR_PREFIX = "compote://pair?"

/**
 * A3 — QR scanner. Full-bleed CameraX preview with a centered reticle, one-line guidance, and an
 * ALWAYS-FOCUSABLE "Can't scan? Enter code instead" escape hatch — the scanner is unusable for a
 * blind user, so SAS is the accessible path and must never be buried (design §A3/§5). A decoded
 * `compote://pair?...` value is dispatched ONCE to [PairingViewModel.onQrDecoded] (the same entry
 * the dev inject uses); foreign codes surface an inline notice and keep scanning. The camera is
 * bound to the composable's lifecycle and released on leave (DisposableEffect → unbindAll).
 *
 * CameraX + ML Kit barcode-scanning are both Apache-2.0 (no GPL/copyleft — project constraint).
 */
@SuppressLint("UnsafeOptInUsageError")
@Composable
fun QrScannerScreen(vm: PairingViewModel) {
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val handled = remember { AtomicBoolean(false) }

    Box(modifier = Modifier.fillMaxSize()) {
        AndroidView(
            modifier = Modifier.fillMaxSize(),
            factory = { ctx ->
                val previewView = PreviewView(ctx)
                val analysisExecutor = Executors.newSingleThreadExecutor()
                val scanner = BarcodeScanning.getClient()
                val providerFuture = ProcessCameraProvider.getInstance(ctx)
                providerFuture.addListener({
                    val provider = providerFuture.get()
                    val preview = Preview.Builder().build().also {
                        it.surfaceProvider = previewView.surfaceProvider
                    }
                    val analysis = ImageAnalysis.Builder()
                        .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                        .build()
                    analysis.setAnalyzer(analysisExecutor) { proxy ->
                        processFrame(proxy, scanner, handled) { raw ->
                            // onQrDecoded touches Compose state → hop to the main thread.
                            ContextCompat.getMainExecutor(ctx).execute { vm.onQrDecoded(raw) }
                        }
                    }
                    runCatching {
                        provider.unbindAll()
                        provider.bindToLifecycle(
                            lifecycleOwner, CameraSelector.DEFAULT_BACK_CAMERA, preview, analysis,
                        )
                    }.onFailure { Log.w(TAG, "camera bind failed", it) }
                    // Stash for teardown on the view's tag.
                    previewView.tag = ScannerBundle(provider, scanner, analysisExecutor)
                }, ContextCompat.getMainExecutor(ctx))
                previewView
            },
            onRelease = { view ->
                (view.tag as? ScannerBundle)?.let { bundle ->
                    runCatching { bundle.provider.unbindAll() }
                    runCatching { bundle.scanner.close() }
                    runCatching { bundle.executor.shutdown() }
                }
            },
        )

        // Dim scrim behind the guidance/reticle so it reads on any preview (never color-only cues).
        Column(
            modifier = Modifier.fillMaxSize().padding(24.dp),
            verticalArrangement = Arrangement.spacedBy(16.dp, Alignment.CenterVertically),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            // Reticle.
            Box(
                modifier = Modifier
                    .size(240.dp)
                    .clip(RoundedCornerShape(16.dp))
                    .semantics { contentDescription = "Camera viewfinder. Point at the QR code on your Mac." },
            ) {
                Surface(color = Color.Transparent, modifier = Modifier.fillMaxSize()) {}
            }
            Surface(
                color = MaterialTheme.colorScheme.surface,
                shape = RoundedCornerShape(12.dp),
            ) {
                Text(
                    "Point at the QR code on your Mac.",
                    modifier = Modifier.padding(12.dp),
                    textAlign = TextAlign.Center,
                )
            }
            vm.qrError?.let { err ->
                Surface(
                    color = MaterialTheme.colorScheme.errorContainer,
                    shape = RoundedCornerShape(12.dp),
                ) {
                    Text(
                        err,
                        modifier = Modifier.padding(12.dp)
                            .semantics { liveRegion = LiveRegionMode.Polite },
                        color = MaterialTheme.colorScheme.onErrorContainer,
                        textAlign = TextAlign.Center,
                    )
                }
            }
        }

        // ALWAYS-focusable accessible escape hatch — pinned to the bottom, first-class (§A3/§5).
        Column(
            modifier = Modifier.fillMaxSize().padding(24.dp),
            verticalArrangement = Arrangement.Bottom,
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            Surface(color = MaterialTheme.colorScheme.surface, shape = RoundedCornerShape(12.dp)) {
                TextButton(
                    onClick = vm::onEnterCodeInstead,
                    modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
                ) { Text("Can't scan? Enter code instead") }
            }
            TextButton(onClick = vm::onBackToWelcome, modifier = Modifier.heightIn(min = 48.dp)) {
                Text("Back")
            }
        }
    }
}

private class ScannerBundle(
    val provider: ProcessCameraProvider,
    val scanner: com.google.mlkit.vision.barcode.BarcodeScanner,
    val executor: java.util.concurrent.ExecutorService,
)

@SuppressLint("UnsafeOptInUsageError")
private fun processFrame(
    proxy: ImageProxy,
    scanner: com.google.mlkit.vision.barcode.BarcodeScanner,
    handled: AtomicBoolean,
    onDecoded: (String) -> Unit,
) {
    val media = proxy.image
    if (media == null || handled.get()) {
        proxy.close()
        return
    }
    val input = InputImage.fromMediaImage(media, proxy.imageInfo.rotationDegrees)
    scanner.process(input)
        .addOnSuccessListener { barcodes ->
            val raw = barcodes.firstNotNullOfOrNull { b: Barcode -> b.rawValue }
            if (raw != null && raw.startsWith(QR_PREFIX) && handled.compareAndSet(false, true)) {
                onDecoded(raw)
            }
        }
        .addOnCompleteListener { proxy.close() }
}

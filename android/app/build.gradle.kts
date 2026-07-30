import com.android.build.api.artifact.SingleArtifact

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.plugin.compose")
}

/**
 * SF-5: the `play` flavor is a hard release-gate — its merged manifest must carry ZERO SMS
 * permissions and NO SMS receiver (PROTOCOL.md §8.9). This task reads the variant's PROCESSED merged
 * manifest (via the AGP artifact API, so no brittle hardcoded path) and FAILS the build if any SMS
 * permission (READ_SMS/RECEIVE_SMS/SEND_SMS) or the SmsReceiver leaked into a `play` build — e.g. a
 * future edit that moves an SMS entry into `src/main`. Wired below onto `check` for the play variants.
 */
abstract class VerifyNoSmsTask : DefaultTask() {
    @get:org.gradle.api.tasks.InputFile
    abstract val mergedManifest: org.gradle.api.file.RegularFileProperty

    @org.gradle.api.tasks.TaskAction
    fun verify() {
        val manifest = mergedManifest.get().asFile
        val text = manifest.readText()
        val forbidden = listOf(
            "android.permission.READ_SMS",
            "android.permission.RECEIVE_SMS",
            "android.permission.SEND_SMS",
            "SmsReceiver",
        )
        val found = forbidden.filter { text.contains(it) }
        if (found.isNotEmpty()) {
            throw org.gradle.api.GradleException(
                "SF-5 gate: the `play` flavor merged manifest must be SMS-free but contains ${found} " +
                    "(${manifest.absolutePath}). SMS entries belong in src/full ONLY (PROTOCOL.md §8.9).",
            )
        }
    }
}

android {
    namespace = "app.compote"
    compileSdk = 36

    defaultConfig {
        applicationId = "app.compote"
        minSdk = 26
        targetSdk = 36
        versionCode = 1
        versionName = "0.0.1"
    }

    buildFeatures {
        compose = true
        buildConfig = true // BuildConfig.DEBUG gates the loopback + dev scenarios out of release
    }

    // Distribution flavors gate Google-Play-restricted features (PROTOCOL.md §8.9):
    //  - `play`: for the Play Store. Declares NO SMS permissions; the Messages capability is
    //            unavailable (src/play provides the unavailable SmsSupport stub).
    //  - `full`: sideload/GitHub build. Carries READ_SMS/RECEIVE_SMS/SEND_SMS
    //            (src/full/AndroidManifest.xml) and the SMS code (src/full) so Messages works.
    flavorDimensions += "distribution"
    productFlavors {
        create("play") {
            dimension = "distribution"
        }
        create("full") {
            dimension = "distribution"
        }
    }
}

// SF-5: register the SMS gate for every `play` variant and wire it into the normal `check` path.
// Depending on the MERGED_MANIFEST artifact makes Gradle process the play manifest as needed, so the
// gate has real teeth (it fails if SMS were ever added to a play build) without a hardcoded path.
androidComponents {
    onVariants(selector().withFlavor("distribution" to "play")) { variant ->
        val name = variant.name.replaceFirstChar { it.uppercase() }
        val verify = tasks.register("verify${name}HasNoSms", VerifyNoSmsTask::class.java) {
            mergedManifest.set(variant.artifacts.get(SingleArtifact.MERGED_MANIFEST))
        }
        tasks.named("check").configure { dependsOn(verify) }
    }
}

dependencies {
    implementation(project(":core:protocol"))
    implementation(project(":core:session"))
    implementation(project(":core:transport"))

    val composeBom = platform("androidx.compose:compose-bom:2026.06.01")
    implementation(composeBom)
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.ui:ui-tooling-preview")
    implementation("androidx.activity:activity-compose:1.13.0")
    implementation("androidx.lifecycle:lifecycle-viewmodel-compose:2.9.4")
    // Permission hub (A8) re-checks live grant state on ON_RESUME via LocalLifecycleOwner.
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.9.4")

    // QR scanner (A3): CameraX preview/analysis + ML Kit barcode. Both Apache-2.0 (no GPL).
    // ML Kit bundled model (com.google.mlkit) is used rather than the Play-services thin variant so
    // the scanner works on emulator images without Google Play services; tradeoff is APK size.
    val cameraX = "1.4.2"
    implementation("androidx.camera:camera-core:$cameraX")
    implementation("androidx.camera:camera-camera2:$cameraX")
    implementation("androidx.camera:camera-lifecycle:$cameraX")
    implementation("androidx.camera:camera-view:$cameraX")
    implementation("com.google.mlkit:barcode-scanning:17.3.0")

    testImplementation("junit:junit:4.13.2")
}

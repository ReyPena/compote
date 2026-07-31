import com.android.build.api.artifact.SingleArtifact
import java.util.Properties

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.plugin.compose")
}

/**
 * Release signing (SF-7): credentials live in a gitignored `keystore.properties` at the repo root
 * or the `android/` module dir (both patterns are in .gitignore), NEVER in the build script or VCS.
 * Copy `keystore.properties.example`, fill in the four keys, and point `storeFile` at your keystore.
 * If the file is absent (CI, a fresh clone, another dev's machine) the release build proceeds
 * UNSIGNED rather than failing — install such an APK with `adb install -t`, or sign it out of band.
 */
val keystorePropsFile: java.io.File = listOf(
    rootProject.file("keystore.properties"),        // android/keystore.properties
    rootProject.file("../keystore.properties"),      // repo-root keystore.properties
).firstOrNull { it.exists() } ?: rootProject.file("keystore.properties")
val keystoreProps: Properties? = if (keystorePropsFile.exists()) {
    Properties().apply { keystorePropsFile.inputStream().use { load(it) } }
} else {
    null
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

/**
 * R8 keep gate for ML Kit barcode scanning (regression guard for the `fix/r8-mlkit-scanner` crash).
 *
 * BarcodeScanning.getClient() builds its client from ComponentRegistrar classes referenced ONLY via
 * manifest <meta-data> string values, so under full-mode R8 those classes get stripped/renamed and
 * getClient() returns null — QrScannerScreen then NPEs (QrScanner.kt:73). proguard-rules.pro keeps
 * `com.google.mlkit.**` and `com.google.android.gms.internal.mlkit_**` to prevent that. This task
 * reads the release variant's R8 mapping.txt (via the AGP artifact API — requesting the artifact also
 * makes Gradle run R8, so the gate has real teeth) and FAILS the build if those classes were NOT
 * retained un-renamed. In mapping.txt a KEPT-and-not-renamed class is a non-indented line
 * `original.fqcn -> obfuscated.fqcn:` where original == obfuscated; a stripped class is absent, and a
 * shrunk-but-renamed class has original != obfuscated. If the keep lines are ever deleted, the scanner
 * entry class is renamed and the internal impl classes vanish, so all three assertions below fail.
 */
abstract class VerifyMlKitKeptTask : DefaultTask() {
    @get:org.gradle.api.tasks.InputFile
    abstract val mappingFile: org.gradle.api.file.RegularFileProperty

    @org.gradle.api.tasks.TaskAction
    fun verify() {
        val file = mappingFile.get().asFile
        if (!file.exists()) {
            throw org.gradle.api.GradleException(
                "R8 mapping file not found at ${file.absolutePath}; cannot verify the ML Kit keep rules. " +
                    "Is minification (isMinifyEnabled) enabled for this variant?",
            )
        }
        // Collect classes R8 retained WITHOUT renaming (original == obfuscated). Class-definition
        // lines are non-indented `a.b.C -> x.y.Z:`; member/comment lines are indented or start with '#'.
        val keptUnrenamed = HashSet<String>()
        file.forEachLine { line ->
            if (line.isEmpty() || line[0] == ' ' || line[0] == '\t' || line[0] == '#') return@forEachLine
            if (!line.endsWith(":")) return@forEachLine
            val arrow = line.indexOf(" -> ")
            if (arrow < 0) return@forEachLine
            val original = line.substring(0, arrow)
            val obfuscated = line.substring(arrow + 4, line.length - 1)
            if (original == obfuscated) keptUnrenamed.add(original)
        }

        val entryClass = "com.google.mlkit.vision.barcode.BarcodeScanning"
        val barcodePkg = "com.google.mlkit.vision.barcode."
        val internalPkg = "com.google.android.gms.internal.mlkit_vision_barcode."
        // Floors sit far below the retained counts with the keeps in place (~30 barcode / ~670 internal)
        // and far above what survives without them (~0), so the gate is neither brittle nor toothless.
        val barcodeFloor = 5
        val internalFloor = 50

        val barcodeKept = keptUnrenamed.count { it.startsWith(barcodePkg) }
        val internalKept = keptUnrenamed.count { it.startsWith(internalPkg) }

        val problems = buildList {
            if (entryClass !in keptUnrenamed) {
                add(
                    "scanner entry point `$entryClass` was not retained un-renamed — " +
                        "BarcodeScanning.getClient() would return null and crash QrScanner.kt:73",
                )
            }
            if (barcodeKept < barcodeFloor) {
                add("only $barcodeKept `${barcodePkg}*` classes retained un-renamed (expected >= $barcodeFloor)")
            }
            if (internalKept < internalFloor) {
                add(
                    "only $internalKept `${internalPkg}*` implementation classes retained un-renamed " +
                        "(expected >= $internalFloor) — the manifest-meta-data ComponentRegistrar impl was stripped",
                )
            }
        }
        if (problems.isNotEmpty()) {
            throw org.gradle.api.GradleException(
                "R8 ML Kit keep gate FAILED (${file.absolutePath}):\n  - " + problems.joinToString("\n  - ") +
                    "\nRestore the ML Kit keep rules in app/proguard-rules.pro (fix/r8-mlkit-scanner regression).",
            )
        }
        logger.lifecycle(
            "R8 ML Kit keep gate OK: retained un-renamed $barcodeKept `${barcodePkg}*` + " +
                "$internalKept `${internalPkg}*` classes (entry `$entryClass` present).",
        )
    }
}

android {
    namespace = "app.compote"
    compileSdk = 36

    defaultConfig {
        applicationId = "app.compote"
        minSdk = 26
        targetSdk = 36
        // v1 beta: 1 / "1.0.0-beta.1" (SemVer pre-release; About shows versionName).
        // Bump versionCode on every distributed build so updates install over an older one.
        versionCode = 1
        versionName = "1.0.0-beta.1"
    }

    buildFeatures {
        compose = true
        buildConfig = true // BuildConfig.DEBUG gates the loopback + dev scenarios out of release
    }

    // Robolectric: unit-test framework-dependent classes (ContentResolver/Provider, ClipboardManager,
    // NotificationManager, services) off-device. Merged resources let the sandbox resolve app resources.
    testOptions {
        unitTests.isIncludeAndroidResources = true
    }

    signingConfigs {
        // Populated only when keystore.properties is present (see top of file); otherwise the
        // release build is left unsigned so CI / fresh clones still assemble.
        if (keystoreProps != null) {
            create("release") {
                storeFile = file(keystoreProps.getProperty("storeFile"))
                storePassword = keystoreProps.getProperty("storePassword")
                keyAlias = keystoreProps.getProperty("keyAlias")
                keyPassword = keystoreProps.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = true       // R8 code shrinking + obfuscation
            isShrinkResources = true     // drop unreferenced resources (needs minify on)
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
            // Sign with the release key when keystore.properties supplied it; else stay unsigned.
            signingConfig = signingConfigs.findByName("release")
        }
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

    // R8 ML Kit keep gate: register for every minified (release) variant and wire into `check`.
    // Requesting OBFUSCATION_MAPPING_FILE also drives R8, so the gate runs against the real R8 output.
    onVariants(selector().withBuildType("release")) { variant ->
        val name = variant.name.replaceFirstChar { it.uppercase() }
        val verify = tasks.register("verify${name}KeepsMlKit", VerifyMlKitKeptTask::class.java) {
            mappingFile.set(variant.artifacts.get(SingleArtifact.OBFUSCATION_MAPPING_FILE))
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
    testImplementation("org.robolectric:robolectric:4.16.1")
    testImplementation("androidx.test:core:1.6.1")
}

// Robolectric coverage: Robolectric loads the classes-under-test through its own sandbox classloader,
// which strips the source-file location the JaCoCo agent uses to decide what to record. Without
// `includeNoLocationClasses` the agent silently skips every Robolectric-exercised class (they report
// 0% even when covered). Enabling it (and excluding the JDK internals that then surface) makes the
// PairingViewModel + ContentResolver/Service Robolectric tests actually count toward coverage.
tasks.withType<Test>().configureEach {
    extensions.configure<JacocoTaskExtension> {
        isIncludeNoLocationClasses = true
        excludes = listOf("jdk.internal.*")
    }
}

// JaCoCo report for the app's fullDebug unit tests. The `jacoco` plugin (applied by the
// root convention) attaches its coverage agent to the `testFullDebugUnitTest` JVM task and
// writes build/jacoco/testFullDebugUnitTest.exec; this task turns that into XML + HTML.
// fullDebug is chosen because the sideload/GitHub `full` flavor is the superset that includes
// the SMS/Messages code — the play flavor is a strict subset.
tasks.register<JacocoReport>("jacocoTestReport") {
    group = "verification"
    description = "Line/branch coverage for :app fullDebug unit tests."
    dependsOn("testFullDebugUnitTest")

    // AGP 9 redirects the unit-test JaCoCo agent output here (not build/jacoco/...).
    executionData.setFrom(layout.buildDirectory.file("outputs/unit_test_code_coverage/fullDebugUnitTest/testFullDebugUnitTest.exec"))
    sourceDirectories.setFrom(files("src/main/java", "src/main/kotlin", "src/full/java", "src/full/kotlin"))
    classDirectories.setFrom(
        files(
            fileTree(layout.buildDirectory.dir("intermediates/built_in_kotlinc/fullDebug/compileFullDebugKotlin/classes")) {
                setExcludes(listOf("**/gen/**", "**/BuildConfig.*", "**/R.class", "**/R\$*.class", "**/Manifest*.*"))
            },
            fileTree(layout.buildDirectory.dir("intermediates/javac/fullDebug/compileFullDebugJavaWithJavac/classes")) {
                setExcludes(listOf("**/gen/**", "**/BuildConfig.*", "**/R.class", "**/R\$*.class", "**/Manifest*.*"))
            },
        ),
    )
    reports {
        xml.required.set(true)
        html.required.set(true)
    }
}

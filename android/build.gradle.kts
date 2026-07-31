// -----------------------------------------------------------------------------
// JaCoCo code-coverage convention (feat/test-coverage baseline harness).
//
// Applies the `jacoco` plugin to every module, forces XML + HTML on every
// JacocoReport task, wires each JVM module's auto-created `jacocoTestReport` to
// its `test` run, and adds a repo-wide `jacocoAggregateReport` that UNIONS the
// unit-test coverage of :core:protocol, :core:transport, :core:session and :app
// into one report.
//
//   ./gradlew jacocoAggregateReport          # everything, one report
//   ./gradlew :core:session:jacocoTestReport # a single JVM module
//   ./gradlew :app:jacocoTestReport          # the Android app (fullDebug variant)
//
// Reports land at:
//   <module>/build/reports/jacoco/test/html/index.html            (+ .../jacocoTestReport.xml)
//   app/build/reports/jacoco/jacocoTestReport/html/index.html
//   build/reports/jacoco/aggregate/html/index.html               (+ aggregate.xml)
// -----------------------------------------------------------------------------

plugins {
    jacoco // root also needs it so `jacocoAggregateReport` gets a jacocoClasspath
}

val jacocoToolVersion = "0.8.13"

jacoco { toolVersion = jacocoToolVersion }

// Never count generated / framework-synthesised classes against the baseline:
// the 82 protobuf-javalite gen classes in :core:protocol and Android's R/BuildConfig
// are not hand-written prod code the test effort will target.
val coverageExcludes = listOf(
    "**/gen/**",           // generated protobuf (com.google.protobuf javalite gencode)
    "**/BuildConfig.*",
    "**/R.class",
    "**/R\$*.class",
    "**/Manifest*.*",
    "**/*_Factory*",
)

subprojects {
    apply(plugin = "jacoco")
    configure<JacocoPluginExtension> { toolVersion = jacocoToolVersion }

    tasks.withType<JacocoReport>().configureEach {
        reports {
            xml.required.set(true)
            html.required.set(true)
        }
    }
}

// --- JVM modules: reuse the java plugin's `jacocoTestReport`, but run `test`
//     first and strip generated code from the denominator. -------------------
val jvmModules = listOf(":core:protocol", ":core:transport", ":core:session")
configure(jvmModules.map { project(it) }) {
    afterEvaluate {
        tasks.named<JacocoReport>("jacocoTestReport") {
            dependsOn(tasks.named("test"))
            // Ensure the report reflects a fresh run.
            executionData.setFrom(layout.buildDirectory.file("jacoco/test.exec"))
            classDirectories.setFrom(
                files(classDirectories.files.map { fileTree(it) { setExcludes(coverageExcludes) } }),
            )
        }
    }
}

// --- Per-module source/class/exec descriptors used by the aggregate ---------
data class ModuleCoverage(
    val classDirs: List<File>,
    val sourceDirs: List<File>,
    val execFile: File,
    val testTaskPath: String,
)

fun jvmModuleCoverage(path: String): ModuleCoverage {
    val p = project(path)
    val b = p.layout.buildDirectory.get().asFile
    return ModuleCoverage(
        classDirs = listOf(File(b, "classes/kotlin/main"), File(b, "classes/java/main")),
        sourceDirs = listOf(p.file("src/main/kotlin"), p.file("src/main/java")),
        execFile = File(b, "jacoco/test.exec"),
        testTaskPath = "$path:test",
    )
}

fun appModuleCoverage(): ModuleCoverage {
    val p = project(":app")
    val b = p.layout.buildDirectory.get().asFile
    return ModuleCoverage(
        classDirs = listOf(
            File(b, "intermediates/built_in_kotlinc/fullDebug/compileFullDebugKotlin/classes"),
            File(b, "intermediates/javac/fullDebug/compileFullDebugJavaWithJavac/classes"),
        ),
        // fullDebug = main + the `full` flavor source set.
        sourceDirs = listOf(
            p.file("src/main/java"), p.file("src/main/kotlin"),
            p.file("src/full/java"), p.file("src/full/kotlin"),
        ),
        execFile = File(b, "outputs/unit_test_code_coverage/fullDebugUnitTest/testFullDebugUnitTest.exec"),
        testTaskPath = ":app:testFullDebugUnitTest",
    )
}

tasks.register<JacocoReport>("jacocoAggregateReport") {
    group = "verification"
    description = "Unions the unit-test line coverage of all four Compote modules into one report."

    val modules = jvmModules.map { jvmModuleCoverage(it) } + appModuleCoverage()
    dependsOn(modules.map { it.testTaskPath })

    executionData.setFrom(files(modules.map { it.execFile }))
    sourceDirectories.setFrom(files(modules.flatMap { it.sourceDirs }))
    classDirectories.setFrom(
        files(modules.flatMap { it.classDirs }.map { fileTree(it) { setExcludes(coverageExcludes) } }),
    )

    reports {
        xml.required.set(true)
        html.required.set(true)
        xml.outputLocation.set(layout.buildDirectory.file("reports/jacoco/aggregate/aggregate.xml"))
        html.outputLocation.set(layout.buildDirectory.dir("reports/jacoco/aggregate/html"))
    }
}

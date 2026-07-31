plugins {
    kotlin("jvm") version "2.3.20"
}
dependencies {
    // NOTE: brief pinned 4.28.3, but installed protoc 35.1 emits gencode requiring
    // runtime >= 4.35.1 (RuntimeVersion.validateProtobufGencodeVersion). Bumped to the
    // exact matching release. See task-1-report.md for details.
    // CI pins protoc to the matching v35.1 release (see .github/workflows/protocol-conformance.yml).
    api("com.google.protobuf:protobuf-javalite:4.35.1")
    testImplementation(platform("org.junit:junit-bom:5.11.3"))
    testImplementation("org.junit.jupiter:junit-jupiter")
    testRuntimeOnly("org.junit.platform:junit-platform-launcher")
    // JUnit 4 available for test authors too; the vintage engine runs JUnit 4 tests on the
    // JUnit Platform alongside Jupiter (prefer JUnit 5 for new tests).
    testImplementation("junit:junit:4.13.2")
    testRuntimeOnly("org.junit.vintage:junit-vintage-engine")
}
sourceSets {
    named("main") {
        java.srcDir("src/main/java")
    }
}
tasks.test {
    useJUnitPlatform()
    systemProperty("compote.fixtures", rootDir.resolve("../proto/fixtures").canonicalPath)
}
kotlin { jvmToolchain(25) }

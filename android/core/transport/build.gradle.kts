plugins {
    kotlin("jvm") version "2.3.20"
}
dependencies {
    implementation(project(":core:protocol"))
    implementation("com.google.protobuf:protobuf-javalite:4.35.1")
    implementation("org.bouncycastle:bcprov-jdk18on:1.81")
    implementation("org.bouncycastle:bcpkix-jdk18on:1.81")
    testImplementation(platform("org.junit:junit-bom:5.11.3"))
    testImplementation("org.junit.jupiter:junit-jupiter")
    testRuntimeOnly("org.junit.platform:junit-platform-launcher")
    // JUnit 4 available for test authors too; the vintage engine runs JUnit 4 tests on the
    // JUnit Platform alongside Jupiter (prefer JUnit 5 for new tests).
    testImplementation("junit:junit:4.13.2")
    testRuntimeOnly("org.junit.vintage:junit-vintage-engine")
}
tasks.test { useJUnitPlatform() }
kotlin { jvmToolchain(25) }

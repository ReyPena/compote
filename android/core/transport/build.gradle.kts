plugins {
    kotlin("jvm") version "2.3.20"
}
dependencies {
    implementation(project(":core:protocol"))
    implementation("com.google.protobuf:protobuf-javalite:4.35.1")
    implementation("org.bouncycastle:bcprov-jdk18on:1.78.1")
    implementation("org.bouncycastle:bcpkix-jdk18on:1.78.1")
    testImplementation(platform("org.junit:junit-bom:5.11.3"))
    testImplementation("org.junit.jupiter:junit-jupiter")
    testRuntimeOnly("org.junit.platform:junit-platform-launcher")
}
tasks.test { useJUnitPlatform() }
kotlin { jvmToolchain(25) }

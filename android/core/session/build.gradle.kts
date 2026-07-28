plugins {
    kotlin("jvm") version "2.3.20"
}
dependencies {
    implementation(project(":core:protocol"))
    testImplementation(platform("org.junit:junit-bom:5.11.3"))
    testImplementation("org.junit.jupiter:junit-jupiter")
    testRuntimeOnly("org.junit.platform:junit-platform-launcher")
}
tasks.test { useJUnitPlatform() }
kotlin { jvmToolchain(25) }

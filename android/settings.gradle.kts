pluginManagement {
    repositories { gradlePluginPortal(); mavenCentral(); google() }
    plugins {
        // AGP 9.0+ has Kotlin support for Android built in; org.jetbrains.kotlin.android
        // is no longer applied/needed (see https://kotl.in/gradle/agp-built-in-kotlin).
        id("com.android.application") version "9.0.1"
        id("org.jetbrains.kotlin.plugin.compose") version "2.3.20"
    }
}
dependencyResolutionManagement {
    repositories { mavenCentral(); google() }
}
rootProject.name = "compote"
include(":core:protocol")
include(":core:transport")
include(":core:session")
include(":app")

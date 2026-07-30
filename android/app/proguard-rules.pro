# Compote R8 / ProGuard keep rules (release).
#
# R8 minify + resource shrinking are enabled for the `release` build type (see build.gradle.kts).
# AGP already keeps every class named in the merged AndroidManifest (MainActivity,
# ShareReceiverActivity, CompoteNotificationListenerService, and — in the `full` flavor —
# app.compote.session.SmsReceiver), plus consumer rules bundled in the CameraX and ML Kit AARs.
# The rules below cover the reflection/serialization surfaces R8 cannot see: protobuf-lite and
# BouncyCastle. Keep these tight — do not blanket-keep the app's own code.

# ---------------------------------------------------------------------------
# protobuf-javalite (com.google.protobuf:protobuf-javalite:4.35.1)
# ---------------------------------------------------------------------------
# Lite messages parse/serialize via a per-class MessageInfo built from reflectively-accessed
# fields (GeneratedMessageLite.dynamicMethod / newInstance). Stripping or renaming those fields
# corrupts wire (de)serialization at runtime with no compile-time error, so keep the runtime and
# the generated message field members.
-keep class com.google.protobuf.** { *; }
-keepclassmembers class * extends com.google.protobuf.GeneratedMessageLite {
    <fields>;
}
# Generated Compote proto gencode (option java_package = app.compote.protocol.gen).
-keep class app.compote.protocol.gen.** { *; }
-dontwarn com.google.protobuf.**

# ---------------------------------------------------------------------------
# BouncyCastle (org.bouncycastle:bcprov-jdk18on / bcpkix-jdk18on 1.81)
# ---------------------------------------------------------------------------
# DeviceIdentity uses the JCA/JCE builders (JcaX509v3CertificateBuilder,
# JcaContentSignerBuilder, JcaX509CertificateConverter). BC resolves algorithm implementations by
# name via Class.forName inside its operator/converter helpers, so the concrete provider classes
# must survive shrinking and keep their names. Keep the whole library — it is the only safe rule
# for a JCA provider, and it is a self-contained dependency (no app code leaks into these keeps).
-keep class org.bouncycastle.** { *; }
-dontwarn org.bouncycastle.**
# BC's provider jar references optional JDK crypto interfaces not present on Android; silence them.
-dontwarn javax.naming.**

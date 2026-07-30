package app.compote.session

import app.compote.protocol.gen.Battery
import app.compote.protocol.gen.Envelope

/**
 * A snapshot of the phone's battery, decoupled from Android's `Intent` extras so the envelope build
 * and the send-throttle are unit-testable on the JVM. [level] is 0..100, [charging] true iff plugged
 * in / charging, [low] the OS-reported low-power hint (NOT derived from [level]).
 */
data class BatteryState(
    val level: Int,
    val charging: Boolean,
    val low: Boolean,
) {
    /** Clamps a raw reading to the wire contract (level 0..100). */
    fun sanitized(): BatteryState = copy(level = level.coerceIn(0, 100))
}

/** Builds a `Battery` [Envelope] from a [state] (sanitized to 0..100). Pure/Android-free. */
fun batteryEnvelope(state: BatteryState): Envelope {
    val s = state.sanitized()
    return Envelope.newBuilder()
        .setProtocolVersion(1)
        .setBattery(
            Battery.newBuilder()
                .setLevel(s.level)
                .setCharging(s.charging)
                .setLow(s.low),
        )
        .build()
}

/** Minimum quiet interval between battery reports when only the "heartbeat" (no change) fires. */
const val BATTERY_MIN_INTERVAL_MS: Long = 30_000L

/**
 * Pure throttle for battery reporting (task §3). Sends when: (a) there is no prior report; or (b) the
 * level or charging state changed since the last SENT report; or (c) at least [minIntervalMs] has
 * elapsed since the last send. The [low] flag alone does not force a send (it tracks charging/level).
 */
fun shouldSendBattery(
    lastSent: BatteryState?,
    lastSentAtMs: Long,
    current: BatteryState,
    nowMs: Long,
    minIntervalMs: Long = BATTERY_MIN_INTERVAL_MS,
): Boolean {
    if (lastSent == null) return true
    if (current.level != lastSent.level || current.charging != lastSent.charging) return true
    return nowMs - lastSentAtMs >= minIntervalMs
}

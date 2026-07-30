package app.compote.session

/**
 * `play` flavor: `READ_SMS`/`RECEIVE_SMS`/`SEND_SMS` are Google-Play-restricted permissions, so the
 * Play build declares NONE of them (they exist only in `src/full/AndroidManifest.xml`) and ships NO
 * `SmsPlugin`. The Messages capability is therefore unavailable: the Features screen hides/disables
 * the Messages toggle and the phone never advertises `messages` (PROTOCOL.md §8.9). This stub exists
 * only so shared (`src/main`) code compiles in the Play flavor.
 */
public val smsSupport: SmsSupport = object : SmsSupport {
    override val available: Boolean get() = false
}

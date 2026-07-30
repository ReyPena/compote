package app.compote.session

/**
 * `full` (sideload) flavor: the SMS permissions (`READ_SMS`/`RECEIVE_SMS`/`SEND_SMS`) are declared
 * in `src/full/AndroidManifest.xml`, so the Messages capability is available in this build. The real
 * `SmsPlugin` (read/send/live-receive) is added under `src/full` in Task 2; this seam only reports
 * availability so the Features screen offers the Messages toggle and the capability may be
 * advertised once the runtime permissions are granted.
 */
public val smsSupport: SmsSupport = object : SmsSupport {
    override val available: Boolean get() = true
}

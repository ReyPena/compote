package app.compote.session

import android.content.Context
import app.compote.protocol.gen.Envelope

/**
 * `full` (sideload) flavor: the SMS permissions (`READ_SMS`/`RECEIVE_SMS`/`SEND_SMS`) are declared in
 * `src/full/AndroidManifest.xml`, so the Messages capability is available in this build. This seam
 * wires the real SMS feature (read/send/live-receive) into the shared session plumbing WITHOUT
 * `src/main` ever referencing an SMS class directly:
 *  - [init] stands up the [SmsBridge]'s [SmsController] over `content://sms` + `SmsManager`;
 *  - [registerInto] registers the [SmsPlugin] so it OWNS the Sms* body cases in the router;
 *  - [setSession] / [setCapabilityEnabled] drive the controller's gate + the live SMS_RECEIVED receiver.
 *
 * All flow is gated on `messages` enabled AND a live session; nothing is served/pushed otherwise.
 */
public val smsSupport: SmsSupport = object : SmsSupport {
    override val available: Boolean get() = true

    override fun init(context: Context) = SmsBridge.init(context)

    override fun registerInto(registry: PluginRegistry) {
        registry.register(SmsPlugin { env -> SmsBridge.onInboundFrame(env) })
    }

    override fun setSession(send: ((Envelope) -> Unit)?) = SmsBridge.setSession(send)

    override fun setCapabilityEnabled(enabled: Boolean) = SmsBridge.setCapabilityEnabled(enabled)
}

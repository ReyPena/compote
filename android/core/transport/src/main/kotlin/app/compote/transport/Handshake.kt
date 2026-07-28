package app.compote.transport

import app.compote.protocol.gen.Envelope
import app.compote.protocol.gen.Identity
import java.io.EOFException
import java.io.InputStream
import java.io.OutputStream

object Handshake {
    /** Sends the local Identity and reads the peer's. */
    fun exchange(input: InputStream, output: OutputStream, local: Identity): Identity {
        FrameStream.write(output, Envelope.newBuilder().setProtocolVersion(1).setIdentity(local).build())
        val env = FrameStream.read(input) ?: throw EOFException("peer closed before sending identity")
        require(env.hasIdentity()) { "expected identity, got ${env.bodyCase}" }
        return env.identity
    }

    /** Capabilities usable in at least one direction. */
    fun negotiate(local: Identity, peer: Identity): Set<String> {
        val canSend = local.outgoingCapabilitiesList.toSet() intersect peer.incomingCapabilitiesList.toSet()
        val canReceive = local.incomingCapabilitiesList.toSet() intersect peer.outgoingCapabilitiesList.toSet()
        return canSend union canReceive
    }
}

package org.amnezia.vpn.protocol.xray

import java.io.DataInputStream
import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import java.nio.ByteBuffer
import javax.net.ssl.SNIHostName
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLEngineResult.HandshakeStatus
import kotlin.concurrent.thread
import kotlin.coroutines.resume
import kotlin.random.Random
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.cancelChildren
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONObject

private const val DNS_PORT = 53
private const val HTTPS_PORT = 443
private const val MAX_CONNECTIONS = 3

private const val SOCKS_VERSION = 5
private const val SOCKS_USER_PASSWORD = 2
private const val SOCKS_CONNECT = 1
private const val SOCKS_IPV4 = 1
private const val SOCKS_NAME = 3
private const val SOCKS_IPV6 = 4

// Each time is chosen at random between two limits, so that the attempts have no fixed beat.
private val START_PAUSE_MS = 200L..700L
private val RETRY_PAUSE_MS = 700L..2000L
// The pause grows by one of these for every step of waiting, up to twelve times: with a server that refuses at once and no
// limit the check would otherwise ask twice a second for hours.
private const val WAITING_STEP_MS = 30_000L
private const val MAX_PAUSE_FACTOR = 12L
private val PATIENCE_MS = 11_000L..15_000L

/**
 * CoCo: finds out whether an XRay server really answers, the Android counterpart of
 * client/core/protocols/serverAnswerCheck.cpp. XRay accepts connections on its local port, and even reports success
 * there, before it has reached the server, so only bytes that come after that prove anything. This opens connections
 * through the local port to a few targets in turn and is satisfied with the first byte from any of them: an error reply
 * counts too, because it has come through the server.
 *
 * What is sent: an ordinary TLS greeting (Android's own) or an ordinary DNS question for the root name. Names are given
 * to the local port as they are and never looked up from this device.
 */
internal class ServerAnswerCheck(private val proxy: LocalProxy, private val targets: List<Target>) {

    enum class Greeting { DNS, TLS }

    data class Target(val host: String, val port: Int, val greeting: Greeting)

    class LocalProxy(val port: Int, val user: String, val password: String)

    /** Returns when the server has answered. Cancelling it closes its connections. */
    suspend fun waitForAnswer(): Unit = coroutineScope {
        val answered = CompletableDeferred<Unit>()
        val waiting = ArrayDeque(targets)
        val startedAt = System.nanoTime()
        repeat(minOf(MAX_CONNECTIONS, targets.size)) { index ->
            launch {
                repeat(index) { delay(START_PAUSE_MS.random()) }
                while (true) {
                    // With more targets than connections all get a turn.
                    val target = synchronized(waiting) { waiting.removeFirst() }
                    if (withTimeoutOrNull(PATIENCE_MS.random()) { isAnswering(target) } == true) {
                        answered.complete(Unit)
                    }
                    val steps = (System.nanoTime() - startedAt) / 1_000_000 / WAITING_STEP_MS
                    delay(RETRY_PAUSE_MS.random() * (1 + steps).coerceAtMost(MAX_PAUSE_FACTOR))
                    synchronized(waiting) { waiting.addLast(target) }
                }
            }
        }
        answered.await()
        coroutineContext.cancelChildren()
    }

    private suspend fun isAnswering(target: Target): Boolean = suspendCancellableCoroutine { continuation ->
        val socket = Socket()
        // Ends the blocking calls below
        continuation.invokeOnCancellation { socket.closeQuietly() }
        thread(name = "server-answer-check", isDaemon = true) {
            val isAnswered = try {
                ask(socket, target)
            } catch (ignored: Exception) {
                false // also what the TLS library throws: nothing may end the process from here
            } finally {
                socket.closeQuietly()
            }
            continuation.resume(isAnswered)
        }
    }

    private fun ask(socket: Socket, target: Target): Boolean {
        socket.connect(InetSocketAddress(InetAddress.getByAddress(byteArrayOf(127, 0, 0, 1)), proxy.port))
        openThroughProxy(socket, target)
        socket.getOutputStream().write(
            when (target.greeting) {
                Greeting.DNS -> dnsQuestion()
                Greeting.TLS -> tlsGreeting(target.host, target.port)
            }
        )
        return socket.getInputStream().read() != -1
    }

    // SOCKS 5 by hand: Java's own would look the name up here and takes the password from a setting of the whole process.
    private fun openThroughProxy(socket: Socket, target: Target) {
        val input = DataInputStream(socket.getInputStream())
        val output = socket.getOutputStream()

        output.write(byteArrayOf(SOCKS_VERSION.toByte(), 1, SOCKS_USER_PASSWORD.toByte()))
        input.readByte()
        if (input.readByte().toInt() != SOCKS_USER_PASSWORD) throw IOException("The local port wants no password")

        output.write(byteArrayOf(1) + withLength(proxy.user) + withLength(proxy.password))
        input.readByte()
        if (input.readByte().toInt() != 0) throw IOException("The local port refuses the password")

        val port = byteArrayOf((target.port shr 8).toByte(), target.port.toByte())
        output.write(byteArrayOf(SOCKS_VERSION.toByte(), SOCKS_CONNECT.toByte(), 0) + address(target.host) + port)
        input.readByte()
        if (input.readByte().toInt() != 0) throw IOException("The local port refuses the connection")
        input.readByte()
        val addressLength = when (input.readByte().toInt()) {
            SOCKS_IPV4 -> 4
            SOCKS_IPV6 -> 16
            SOCKS_NAME -> input.readUnsignedByte()
            else -> throw IOException("Unknown address type from the local port")
        }
        input.readFully(ByteArray(addressLength + 2))
    }

    private fun address(host: String): ByteArray {
        if (!isIpAddress(host)) return byteArrayOf(SOCKS_NAME.toByte()) + withLength(host)
        // Nothing is looked up for an address.
        val bytes = InetAddress.getByName(host).address
        return byteArrayOf((if (bytes.size == 4) SOCKS_IPV4 else SOCKS_IPV6).toByte()) + bytes
    }

    private fun withLength(text: String): ByteArray {
        val bytes = text.toByteArray()
        if (bytes.size > 255) throw IOException("Too long for the local port")
        return byteArrayOf(bytes.size.toByte()) + bytes
    }

    private fun Socket.closeQuietly() = try {
        close()
    } catch (ignored: IOException) {
    }

    companion object {
        /**
         * The site in the profile, which a REALITY server contacts for every connection anyway, and the DNS servers of the
         * connection. No other service is asked.
         */
        fun targetsFor(xrayConfig: JSONObject, dnsServers: List<String>): List<Target> {
            val targets = LinkedHashSet<Target>()
            val outbounds = xrayConfig.optJSONArray("outbounds")
            for (i in 0 until (outbounds?.length() ?: 0)) {
                val stream = outbounds?.optJSONObject(i)?.optJSONObject("streamSettings") ?: continue
                for (settings in listOf("realitySettings", "tlsSettings")) {
                    val name = stream.optJSONObject(settings)?.optString("serverName").orEmpty().trim()
                    // An address there is a placeholder or the server itself, not a site.
                    if (name.isNotEmpty() && !isIpAddress(name)) targets.add(Target(name, HTTPS_PORT, Greeting.TLS))
                }
            }
            val addresses = dnsServers.map { it.trim() }.filter { isIpAddress(it) }
            addresses.forEach { targets.add(Target(it, DNS_PORT, Greeting.DNS)) }
            addresses.forEach { targets.add(Target(it, HTTPS_PORT, Greeting.TLS)) }
            return targets.toList()
        }

        private fun isIpAddress(host: String): Boolean =
            ':' in host || (host.isNotEmpty() && host.all { it in '0'..'9' || it == '.' })

        // The name servers of the root, a question every resolver knows. Over TCP a message begins with its length.
        internal fun dnsQuestion(): ByteArray {
            val question = Random.nextBytes(2) + byteArrayOf(
                1, 0, // a question, recursion wanted
                0, 1, 0, 0, 0, 0, 0, 0, // one question, nothing else
                0, // the root name
                0, 2, 0, 1 // NS, IN
            )
            return byteArrayOf(0, question.size.toByte()) + question
        }

        internal fun tlsGreeting(host: String, port: Int): ByteArray {
            val engine = SSLContext.getDefault().createSSLEngine(host, port)
            engine.useClientMode = true
            if (!isIpAddress(host)) {
                try {
                    engine.sslParameters = engine.sslParameters.apply { serverNames = listOf(SNIHostName(host)) }
                } catch (e: IllegalArgumentException) {
                    throw IOException("Not a usable site name", e)
                }
            }
            engine.beginHandshake()
            val greeting = ByteBuffer.allocate(engine.session.packetBufferSize)
            while (engine.handshakeStatus != HandshakeStatus.NEED_UNWRAP) {
                if (engine.handshakeStatus == HandshakeStatus.NEED_TASK) engine.delegatedTask?.run()
                else if (engine.wrap(ByteBuffer.allocate(0), greeting).bytesProduced() == 0) break
            }
            return greeting.array().copyOf(greeting.position())
        }
    }
}

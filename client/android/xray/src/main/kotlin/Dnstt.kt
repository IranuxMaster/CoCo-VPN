package org.amnezia.vpn.protocol.xray

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.VpnService.Builder
import android.os.SystemClock
import java.io.File
import java.io.IOException
import java.net.Inet4Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.URI
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeoutOrNull
import org.amnezia.vpn.protocol.BadConfigException
import org.amnezia.vpn.protocol.Protocol
import org.amnezia.vpn.protocol.ProtocolState.CONNECTED
import org.amnezia.vpn.protocol.ProtocolState.RECONNECTING
import org.amnezia.vpn.protocol.Statistics
import org.amnezia.vpn.protocol.VpnStartException
import org.amnezia.vpn.util.LoadLibraryException
import org.amnezia.vpn.util.Log
import org.json.JSONArray
import org.json.JSONObject

private const val TAG = "Dnstt"
private const val CLIENT_TAG = "dnstt-client"

// Built by recipes/dnstt and copied into this module's jniLibs by client/cmake/android.cmake.
private const val CLIENT_LIBRARY = "libdnstt.so"
private const val LISTEN_TIMEOUT_MS = 10_000L
private const val LISTEN_PROBE_INTERVAL_MS = 200L

// dnstt-client reports the end of its session only for a connection to its local port, so there is one now and then.
private const val SESSION_CHECK_INTERVAL_MS = 30_000L
private const val RESOLVER_CHECK_INTERVAL_MS = 5_000L
// How long one dnstt-client may wait for the server; each one after it waits twice as long, up to the second value.
private const val CLIENT_PATIENCE_MS = 90_000L
private const val MAX_CLIENT_PATIENCE_MS = 720_000L
// The same between attempts when dnstt-client ends at once
private const val CLIENT_RETRY_PAUSE_MS = 2_000L
private const val MAX_CLIENT_RETRY_PAUSE_MS = 60_000L
private const val NO_ANSWER_MESSAGE_MS = 90_000L
// For a first connection: twice what the handshake may take. With every DNS answer one second late it needs less than two
// seconds.
private const val FIRST_ANSWER_TIMEOUT_MS = 60_000L

private const val SPLIT_TUNNEL_DISABLE = 0
private const val SPLIT_TUNNEL_INCLUDE = 1
private const val SPLIT_TUNNEL_EXCLUDE = 2

private val PUBLIC_KEY = Regex("^[0-9a-f]{64}$")

/**
 * CoCo DNS tunnel (docs/plans/D1-dns-tunnel.md), the Android counterpart of client/core/protocols/dnsttProtocol.cpp.
 *
 * dnstt-client runs as a child process and listens on 127.0.0.1:port; XRay (Xray.instance, same service process)
 * gets the account's VLESS config with its server pointed at that port. dnstt-client is a separate process, so
 * VpnService.protect cannot reach its sockets: CoCo's own app is left out of the VPN instead (the system does that
 * per app, which covers the child process).
 *
 * When a person connects, XRay and the VPN interface start only after dnstt-client has reported the server's answer; its
 * handshake proves the server's key. When Android starts the VPN, the interface comes first and keeps the traffic inside.
 *
 * dnstt-client never opens a second session, neither on a new network nor after a long silence of the server. Then it
 * starts again, and the state is RECONNECTING until the server answers. The VPN interface stays meanwhile.
 *
 * The rules match client/core/utils/dnstt/dnsttUtils.cpp: resolver specs "udp:ip[:port]", "dot:ip[:port]" and
 * "doh:https://ip/path", the system resolvers first, then DoH 1.1.1.1 and 8.8.8.8. Android uses IPv4 resolvers only.
 */
class Dnstt : Protocol() {

    private data class Resolver(val flag: String, val address: String, val ip: String)

    private val xray: Xray get() = Xray.instance

    /** What dnstt-client is started with, again after a network change. */
    private class Tunnel(
        val executable: File,
        val publicKey: String,
        val domain: String,
        val resolvers: JSONArray?,
        val localPort: Int
    )

    private var tunnel: Tunnel? = null
    private var reconnectJob: Job? = null
    private var sessionCheckJob: Job? = null
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    @Volatile
    private var process: Process? = null
    @Volatile
    private var stopping = false

    override val statistics: Statistics
        get() = xray.statistics

    override fun internalInit() {
        xray.initialize(context, state, onError, isAutomaticStart)
    }

    override suspend fun startVpn(config: JSONObject, vpnBuilder: Builder, protect: (Int) -> Boolean) {
        val configData = config.optJSONObject("dnstt_config_data")
            ?: throw BadConfigException("dnstt_config_data not found")
        val xrayJsonConfig = JSONObject(configData.optString("config"))
        val block = xrayJsonConfig.optJSONObject("dnstt") ?: throw BadConfigException("dnstt block not found")

        val domain = block.optString("domain").trim().trimEnd('.').lowercase()
        val publicKey = block.optString("pubkey").trim().lowercase()
        if (domain.isEmpty()) throw BadConfigException("DNS tunnel domain is missing")
        if (!PUBLIC_KEY.matches(publicKey)) throw BadConfigException("DNS tunnel public key is invalid")

        val executable = File(context.applicationInfo.nativeLibraryDir, CLIENT_LIBRARY)
        if (!executable.canExecute()) {
            throw LoadLibraryException("DNS tunnel client is missing from this build: ${executable.path}")
        }

        val newTunnel = Tunnel(executable, publicKey, domain, block.optJSONArray("resolvers"), freeLocalPort())
        tunnel = newTunnel
        try {
            suspend fun openXray(resolver: Resolver) = xray.open(
                innerConfig(config, xrayJsonConfig, resolver, newTunnel.localPort), vpnBuilder, protect,
                isServerChecked = true
            )
            if (isAutomaticStart) {
                openXray(resolver(newTunnel))
                waitForServer(newTunnel)
            } else {
                openXray(waitForServer(newTunnel))
            }
            state.value = CONNECTED
            sessionCheckJob = scope.launch { checkSession(newTunnel.localPort) }
            // dnstt-client may have ended while XRay started; its watcher leaves that to this check.
            if (process?.isAlive != true) onSessionEnd()
        } catch (e: Exception) {
            stopClient()
            if (e !is CancellationException) xray.stopVpn() // else the service's stopVpn follows
            throw e
        }
    }

    private suspend fun waitForServer(tunnel: Tunnel): Resolver = coroutineScope {
        val limit = launch {
            delay(FIRST_ANSWER_TIMEOUT_MS)
            onNoAnswer() // the service decides whether to go on
        }
        openTunnelRepeatedly(tunnel).also { limit.cancel() }
    }

    override fun stopVpn() {
        // Before taking the lock: the check may be waiting for it in onSessionEnd.
        runBlocking { sessionCheckJob?.cancelAndJoin() }
        synchronized(this) {
            // It may be starting dnstt-client right now, which must not outlive this.
            runBlocking { reconnectJob?.cancelAndJoin() }
            xray.stopVpn()
            stopClient()
        }
    }

    /** Returns at once; the state is CONNECTED again when the server has answered. */
    @Synchronized
    override fun reconnectVpn(vpnBuilder: Builder, protect: (Int) -> Boolean) = reopenTunnel()

    @Synchronized
    private fun onSessionEnd() {
        // Not when a reconnection or a disconnection has already begun
        if (!state.compareAndSet(CONNECTED, RECONNECTING)) return
        Log.w(TAG, "The DNS tunnel server is silent")
        reopenTunnel()
    }

    private fun reopenTunnel() {
        val current = tunnel ?: return
        val previous = reconnectJob
        reconnectJob = scope.launch {
            previous?.cancelAndJoin()
            val message = launch {
                delay(NO_ANSWER_MESSAGE_MS)
                onNoAnswer()
            }
            openTunnelRepeatedly(current)
            message.cancel()
            // Not after a disconnection that came in between
            state.compareAndSet(RECONNECTING, CONNECTED)
        }
    }

    /** With a DoT resolver that it cannot reach, dnstt-client ends at once, so it starts again after a pause. */
    private suspend fun openTunnelRepeatedly(tunnel: Tunnel): Resolver {
        var pause = CLIENT_RETRY_PAUSE_MS
        while (true) {
            try {
                return openTunnel(tunnel)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                Log.w(TAG, "The DNS tunnel did not open: ${e.message}")
                delay(pause)
                pause = (pause * 2).coerceAtMost(MAX_CLIENT_RETRY_PAUSE_MS)
            }
        }
    }

    /**
     * Starts dnstt-client and returns when the server has answered. It starts again when the network brings another
     * resolver, and after a while, because dnstt-client can lose its way to the resolver for good without ending.
     */
    private suspend fun openTunnel(tunnel: Tunnel): Resolver {
        var patience = CLIENT_PATIENCE_MS
        while (true) {
            val resolver = resolver(tunnel)
            stopClient()
            val answer = startClient(tunnel, resolver)
            // Stays open until then, because dnstt-client reports the answer for a connection.
            waitUntilListening(tunnel.localPort).use {
                val startedAt = SystemClock.uptimeMillis()
                while (SystemClock.uptimeMillis() - startedAt < patience) {
                    if (withTimeoutOrNull(RESOLVER_CHECK_INTERVAL_MS) { answer.await() } != null) {
                        Log.i(TAG, "The DNS tunnel server has answered")
                        return resolver
                    }
                    // A new network is a new chance.
                    if (resolver(tunnel) != resolver) return@use
                }
                patience = (patience * 2).coerceAtMost(MAX_CLIENT_PATIENCE_MS)
            }
        }
    }

    /** Notices the end of dnstt-client's session, or of dnstt-client itself, also when nobody uses the tunnel. */
    private suspend fun checkSession(localPort: Int) {
        while (true) {
            delay(SESSION_CHECK_INTERVAL_MS)
            if (state.value == CONNECTED) {
                try {
                    connectTo(localPort).close()
                } catch (e: IOException) {
                    onSessionEnd()
                }
            }
        }
    }

    // The first one is used: dnstt cannot tell whether a resolver passes the tunnel.
    private fun resolver(tunnel: Tunnel): Resolver =
        resolvers(tunnel.resolvers).firstOrNull()
            ?: throw VpnStartException("No usable DNS resolver for the DNS tunnel")

    /** The result completes when the server answers, and fails when dnstt-client ends before that. */
    private fun startClient(tunnel: Tunnel, resolver: Resolver): CompletableDeferred<Unit> {
        val command = listOf(
            tunnel.executable.path,
            resolver.flag, resolver.address,
            "-pubkey", tunnel.publicKey,
            tunnel.domain,
            "127.0.0.1:${tunnel.localPort}"
        )
        Log.i(TAG, "Start dnstt-client: resolver ${resolver.flag} ${resolver.address}, local port ${tunnel.localPort}")
        val answer = CompletableDeferred<Unit>()
        stopping = false
        val started = try {
            ProcessBuilder(command)
                .directory(context.cacheDir)
                .redirectErrorStream(true)
                .start()
        } catch (e: Exception) {
            throw VpnStartException("Failed to start the DNS tunnel client: ${e.message}")
        }
        process = started

        // dnstt-client logs sessions and errors (no secrets: the public key is not one).
        thread(name = "dnstt-client-log", isDaemon = true) {
            try {
                started.inputStream.bufferedReader().forEachLine {
                    Log.i(CLIENT_TAG, it)
                    when (DnsttClientReport.of(it)) {
                        DnsttClientReport.ANSWERED -> answer.complete(Unit)
                        DnsttClientReport.SESSION_ENDED -> if (process === started) onSessionEnd()
                        DnsttClientReport.OTHER -> {}
                    }
                }
            } catch (ignored: Exception) {
            }
        }
        thread(name = "dnstt-client-watch", isDaemon = true) {
            val exitCode = try {
                started.waitFor()
            } catch (ignored: InterruptedException) {
                return@thread
            }
            if (!stopping && process === started) {
                Log.e(TAG, "dnstt-client exited with code $exitCode")
                val failure = VpnStartException("DNS tunnel client exited with code $exitCode")
                // openTunnel, which waits for the answer, throws that, and the client starts again.
                // Before the first "Connected", startVpn notices it.
                if (answer.completeExceptionally(failure) || state.value != CONNECTED) return@thread
                onError("DNS tunnel client stopped unexpectedly (exit code $exitCode)")
                stopVpn()
            }
        }
        return answer
    }

    private fun stopClient() {
        stopping = true
        val running = process ?: return
        process = null
        running.destroy()
        try {
            if (!running.waitFor(2, TimeUnit.SECONDS)) running.destroyForcibly()
        } catch (ignored: InterruptedException) {
            running.destroyForcibly()
        }
    }

    private fun connectTo(port: Int): Socket {
        val socket = Socket()
        try {
            socket.connect(InetSocketAddress(InetAddress.getByName("127.0.0.1"), port), 200)
        } catch (e: IOException) {
            socket.close()
            throw e
        }
        return socket
    }

    private suspend fun waitUntilListening(port: Int): Socket {
        val deadline = System.currentTimeMillis() + LISTEN_TIMEOUT_MS
        while (System.currentTimeMillis() < deadline) {
            val running = process ?: throw VpnStartException("DNS tunnel client stopped")
            if (!running.isAlive) {
                throw VpnStartException("DNS tunnel client exited with code ${running.exitValue()}")
            }
            try {
                return connectTo(port)
            } catch (ignored: IOException) {
                delay(LISTEN_PROBE_INTERVAL_MS)
            }
        }
        throw VpnStartException("DNS tunnel client did not start listening")
    }

    /** The account's XRay config, pointed at the local dnstt-client port, as an "xray" connection config. */
    private fun innerConfig(config: JSONObject, xrayJsonConfig: JSONObject, resolver: Resolver, localPort: Int): JSONObject {
        val xrayConfig = JSONObject(xrayJsonConfig.toString())
        xrayConfig.remove("dnstt")
        val outbounds = xrayConfig.optJSONArray("outbounds") ?: throw BadConfigException("outbounds not found")
        var found = false
        for (i in 0 until outbounds.length()) {
            val outbound = outbounds.optJSONObject(i) ?: continue
            if (outbound.optString("protocol") != "vless") continue
            val server = outbound.optJSONObject("settings")?.optJSONArray("vnext")?.optJSONObject(0) ?: continue
            server.put("address", "127.0.0.1")
            server.put("port", localPort)
            found = true
            break
        }
        if (!found) throw BadConfigException("vless outbound not found")

        val inner = JSONObject(config.toString())
        inner.remove("dnstt_config_data")
        inner.put("protocol", "xray")
        inner.put("xray_config_data", JSONObject().put("config", xrayConfig.toString()))
        inner.put("hostName", resolver.ip)
        leaveAppOutOfVpn(inner)
        return inner
    }

    /** dnstt-client's queries must not enter the tunnel they carry: keep CoCo's own app (its UID) out of the VPN. */
    private fun leaveAppOutOfVpn(config: JSONObject) {
        val ownPackage = context.packageName
        val apps = config.optJSONArray("splitTunnelApps") ?: JSONArray()
        val list = (0 until apps.length()).map { apps.optString(it) }.filter { it.isNotEmpty() }
        when (config.optInt("appSplitTunnelType")) {
            SPLIT_TUNNEL_INCLUDE -> {
                val others = list.filter { it != ownPackage }
                if (others.isEmpty()) {
                    // Only CoCo itself was listed: tunnel every other app instead.
                    config.put("appSplitTunnelType", SPLIT_TUNNEL_EXCLUDE)
                    config.put("splitTunnelApps", JSONArray().put(ownPackage))
                } else {
                    config.put("splitTunnelApps", JSONArray(others))
                }
            }
            SPLIT_TUNNEL_EXCLUDE -> {
                if (ownPackage !in list) config.put("splitTunnelApps", JSONArray(list + ownPackage))
            }
            else -> {
                config.put("appSplitTunnelType", SPLIT_TUNNEL_EXCLUDE)
                config.put("splitTunnelApps", JSONArray().put(ownPackage))
            }
        }
    }

    private fun resolvers(configured: JSONArray?): List<Resolver> {
        if (configured != null && configured.length() > 0) {
            val list = (0 until configured.length()).mapNotNull { parseResolver(configured.optString(it)) }
            if (list.isNotEmpty()) return list
            Log.w(TAG, "No configured resolver is usable, using the defaults")
        }
        return systemDnsServers().mapNotNull { parseResolver("udp:$it") } +
            listOfNotNull(
                parseResolver("doh:https://1.1.1.1/dns-query"),
                parseResolver("doh:https://8.8.8.8/dns-query")
            )
    }

    private fun parseResolver(spec: String): Resolver? {
        val s = spec.trim()
        val colon = s.indexOf(':')
        if (colon <= 0) return null
        val kind = s.substring(0, colon).lowercase()
        val value = s.substring(colon + 1)
        return when (kind) {
            "udp", "dot" -> {
                val parts = value.split(':')
                val ip = parts[0]
                val port = if (parts.size == 2) parts[1].toIntOrNull() else if (parts.size == 1) {
                    if (kind == "udp") 53 else 853
                } else null
                if (!isIpv4(ip) || port == null || port !in 1..65535) null
                else Resolver(if (kind == "udp") "-udp" else "-dot", "$ip:$port", ip)
            }
            "doh" -> {
                val uri = try { URI(value) } catch (ignored: Exception) { return null }
                val host = uri.host ?: return null
                if (uri.scheme != "https" || !isIpv4(host)) null else Resolver("-doh", value, host)
            }
            else -> null
        }
    }

    private fun systemDnsServers(): List<String> {
        val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager ?: return emptyList()
        val network = cm.activeNetwork ?: return emptyList()
        if (cm.getNetworkCapabilities(network)?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true) {
            return emptyList()
        }
        return cm.getLinkProperties(network)?.dnsServers.orEmpty()
            .filterIsInstance<Inet4Address>()
            .mapNotNull { it.hostAddress }
    }

    private fun isIpv4(value: String): Boolean {
        val parts = value.split('.')
        return parts.size == 4 && parts.all { p -> p.isNotEmpty() && p.length <= 3 && p.all(Char::isDigit) && p.toInt() <= 255 }
    }

    private fun freeLocalPort(): Int =
        try {
            ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { it.localPort }
        } catch (e: Exception) {
            throw VpnStartException("Failed to find a free local port for the DNS tunnel: ${e.message}")
        }

    companion object {
        val instance: Dnstt by lazy { Dnstt() }
    }
}

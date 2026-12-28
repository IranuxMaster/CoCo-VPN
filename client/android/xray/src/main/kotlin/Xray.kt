package org.amnezia.vpn.protocol.xray

import android.content.Context
import android.net.VpnService.Builder
import java.io.File
import java.io.IOException
import java.net.InetAddress
import java.net.ServerSocket
import java.util.UUID
import kotlin.coroutines.coroutineContext
import go.Seq
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import org.amnezia.vpn.protocol.BadConfigException
import org.amnezia.vpn.protocol.Protocol
import org.amnezia.vpn.protocol.ProtocolState.CONNECTED
import org.amnezia.vpn.protocol.ProtocolState.DISCONNECTED
import org.amnezia.vpn.protocol.ProtocolState.RECONNECTING
import org.amnezia.vpn.protocol.Statistics
import org.amnezia.vpn.protocol.VpnStartException
import org.amnezia.vpn.protocol.xray.libXray.DialerController
import org.amnezia.vpn.protocol.xray.libXray.LibXray
import org.amnezia.vpn.protocol.xray.libXray.Logger
import org.amnezia.vpn.protocol.xray.libXray.Tun2SocksConfig
import org.amnezia.vpn.util.Log
import org.amnezia.vpn.util.maskAccessData
import org.amnezia.vpn.util.net.InetNetwork
import org.amnezia.vpn.util.net.ip
import org.amnezia.vpn.util.net.parseInetAddress
import org.json.JSONArray
import org.json.JSONObject

private const val TAG = "Xray"
private const val LIBXRAY_TAG = "libXray"
// Keep synchronized with checkInboundTag in androidVpnProtocol.cpp
private const val CHECK_INBOUND_TAG = "answer-check"

// A working server answers within a few seconds. The same limit as for WireGuard.
private const val ANSWER_TIMEOUT = 30_000L

private fun findSocksInboundIndex(inbounds: JSONArray): Int {
    for (i in 0 until inbounds.length()) {
        val o = inbounds.optJSONObject(i) ?: continue
        if (o.optString("protocol").equals("socks", ignoreCase = true)) {
            return i
        }
    }
    return -1
}

private fun acquireFreeLocalPort(): Int {
    try {
        ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { return it.localPort }
    } catch (e: Exception) {
        throw VpnStartException(
            "Failed to acquire free TCP port on 127.0.0.1 for SOCKS inbound: ${e.message}"
        )
    }
}

class Xray : Protocol() {

    private var isRunning: Boolean = false
    private var isTunnelRunning = false
    // Null when the DNS tunnel does its own check, or the profile does not say where its server is
    private var serverCheck: ServerAnswerCheck? = null
    private var reconnectJob: Job? = null
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    override val statistics: Statistics = Statistics.EMPTY_STATISTICS

    override fun internalInit() {
        Seq.setContext(context)
        if (!isInitialized) {
            LibXray.initLogger(object : Logger {
                override fun warning(s: String) = Log.w(LIBXRAY_TAG, s.maskAccessData())

                override fun error(s: String) = Log.e(LIBXRAY_TAG, s.maskAccessData())

                override fun write(msg: ByteArray): Long {
                    Log.w(LIBXRAY_TAG, String(msg).maskAccessData())
                    return msg.size.toLong()
                }
            }).isNotNullOrBlank { err ->
                Log.w(TAG, "Failed to initialize logger: $err")
            }
        }
    }

    override suspend fun startVpn(config: JSONObject, vpnBuilder: Builder, protect: (Int) -> Boolean) {
        open(config, vpnBuilder, protect, isServerChecked = false)
        state.value = CONNECTED
    }

    /** Everything of startVpn but the report: the DNS tunnel does its own check of the server and reports itself. */
    internal suspend fun open(
        config: JSONObject,
        vpnBuilder: Builder,
        protect: (Int) -> Boolean,
        isServerChecked: Boolean
    ) {
        if (isRunning) {
            Log.w(TAG, "XRay already running")
            return
        }

        val xrayConfigData = config.optJSONObject("xray_config_data")
            ?: config.optJSONObject("ssxray_config_data")
            ?: throw BadConfigException("config_data not found")
        val xrayJsonConfig = JSONObject(xrayConfigData.optString("config"))

        // Inject SOCKS5 auth before starting xray. Re-uses existing credentials if present.
        ensureInboundAuth(xrayJsonConfig)
        val xrayConfig = parseConfig(config, xrayJsonConfig)

        val checkProxy = if (isServerChecked) null else addCheckInbound(xrayJsonConfig)
        serverCheck = checkProxy?.let {
            val dnsServers = listOf(config.optString("dns1"), config.optString("dns2"))
            ServerAnswerCheck(it, ServerAnswerCheck.targetsFor(xrayJsonConfig, dnsServers))
        }

        var xrayJsonConfigString = xrayJsonConfig.toString()
        config.getString("hostName").let { hostName ->
            val ipAddress = parseInetAddress(hostName).ip
            if (hostName != ipAddress) {
                xrayJsonConfigString = xrayJsonConfigString.replace(hostName, ipAddress)
            }
        }

        start(xrayConfig, xrayJsonConfigString, vpnBuilder, protect)
        isRunning = true
        coroutineContext.ensureActive() // a disconnection in the meantime
    }

    private fun parseConfig(config: JSONObject, xrayJsonConfig: JSONObject): XrayConfig {
        return XrayConfig.build {
            addAddress(XrayConfig.DEFAULT_IPV4_ADDRESS)

            config.optString("dns1").let {
                if (it.isNotBlank()) addDnsServer(parseInetAddress(it))
            }

            config.optString("dns2").let {
                if (it.isNotBlank()) addDnsServer(parseInetAddress(it))
            }

            addRoute(InetNetwork("0.0.0.0", 0))
            addRoute(InetNetwork("2000::0", 3))
            // protect() keeps XRay's own sockets out of the VPN; the DNS tunnel keeps the whole app out (Dnstt.kt).

            config.optString("mtu").let {
                if (it.isNotBlank()) setMtu(it.toInt())
            }

            val inbounds = xrayJsonConfig.getJSONArray("inbounds")
            val socksIdx = findSocksInboundIndex(inbounds)
            if (socksIdx < 0) {
                throw BadConfigException("socks inbound not found")
            }
            val socksConfig = inbounds.getJSONObject(socksIdx)
            socksConfig.getInt("port").let { setSocksPort(it) }

            val socksSettings = socksConfig.optJSONObject("settings")
            val accounts = socksSettings?.optJSONArray("accounts")
            if (accounts != null && accounts.length() > 0) {
                val account = accounts.getJSONObject(0)
                setSocksUser(account.optString("user"))
                setSocksPass(account.optString("pass"))
            }

            configSplitTunneling(config)
            configAppSplitTunneling(config)
        }
    }

    // When a person connects, nothing is changed on the phone before the server has answered, so a silent one does not take
    // the internet away. When Android does, the VPN interface comes first and keeps all traffic inside meanwhile.
    private suspend fun start(
        config: XrayConfig,
        configJson: String,
        vpnBuilder: Builder,
        protect: (Int) -> Boolean
    ) {
        try {
            runXray(config, configJson, protect)
            if (isAutomaticStart) startTunnel(config, vpnBuilder)
            serverCheck?.let { waitForServer(it) }
            coroutineContext.ensureActive()
            if (!isAutomaticStart) startTunnel(config, vpnBuilder)
        } catch (e: CancellationException) {
            throw e // stopVpn follows
        } catch (e: Throwable) {
            stopLibraries()
            throw e
        }
    }

    private suspend fun waitForServer(check: ServerAnswerCheck) = coroutineScope {
        Log.d(TAG, "Wait for the server's answer")
        val limit = launch {
            delay(ANSWER_TIMEOUT)
            onNoAnswer() // the service decides whether to go on
        }
        check.waitForAnswer()
        limit.cancel()
        Log.d(TAG, "The server has answered")
    }

    private fun runXray(config: XrayConfig, configJson: String, protect: (Int) -> Boolean) {
        DialerController { protect(it.toInt()) }.also {
            LibXray.registerDialerController(it).isNotNullOrBlank { err ->
                throw VpnStartException("Failed to register dialer controller: $err")
            }
            LibXray.registerListenerController(it).isNotNullOrBlank { err ->
                throw VpnStartException("Failed to register listener controller: $err")
            }
        }

        Log.d(TAG, "Run XRay")
        Log.i(TAG, "xray ${LibXray.xrayVersion()}")
        val assetsPath = context.getDir("assets", Context.MODE_PRIVATE).absolutePath
        LibXray.initXray(assetsPath)
        val geoDir = File(assetsPath, "geo").absolutePath
        val configPath = File(context.cacheDir, "config.json")
        Log.v(TAG, "xray.location.asset: $geoDir")
        Log.v(TAG, "config: $configPath")
        try {
            configPath.writeText(configJson)
        } catch (e: IOException) {
            throw VpnStartException("Failed to write xray config: ${e.message}")
        }
        LibXray.runXray(geoDir, configPath.absolutePath, config.maxMemory).isNotNullOrBlank { err ->
            throw VpnStartException("Failed to start xray: $err")
        }
    }

    private fun startTunnel(config: XrayConfig, vpnBuilder: Builder) {
        buildVpnInterface(config, vpnBuilder)
        vpnBuilder.establish().use { tunFd ->
            if (tunFd == null) {
                throw VpnStartException("Create VPN interface: permission not granted or revoked")
            }
            Log.d(TAG, "Run tun2Socks")
            runTun2Socks(config, tunFd.detachFd())
            isTunnelRunning = true
        }
    }

    override fun stopVpn() {
        reconnectJob?.cancel()
        reconnectJob = null
        stopLibraries()

        isRunning = false
        state.value = DISCONNECTED
    }

    private fun stopLibraries() {
        LibXray.stopXray().isNotNullOrBlank { err ->
            Log.e(TAG, "Failed to stop XRay: $err")
        }
        if (isTunnelRunning) {
            isTunnelRunning = false
            LibXray.stopTun2Socks().isNotNullOrBlank { err ->
                Log.e(TAG, "Failed to stop tun2Socks: $err")
            }
        }
    }

    // The tunnel stays, so nothing goes around it, and the app shows "Reconnecting" until the server answers. After the
    // limit of a first connection it also says that the server does not answer, and goes on waiting.
    override fun reconnectVpn(vpnBuilder: Builder, protect: (Int) -> Boolean) {
        reconnectJob?.cancel()
        reconnectJob = scope.launch {
            serverCheck?.let { waitForServer(it) }
            // Not after a disconnection that came in between
            state.compareAndSet(RECONNECTING, CONNECTED)
        }
    }

    private fun runTun2Socks(config: XrayConfig, fd: Int) {
        val proxyUrl = "socks5://${config.socksUser}:${config.socksPass}@127.0.0.1:${config.socksPort}"
        val tun2SocksConfig = Tun2SocksConfig().apply {
            mtu = config.mtu.toLong()
            proxy = proxyUrl
            device = "fd://$fd"
            logLevel = "warn"
        }
        LibXray.startTun2Socks(tun2SocksConfig, fd.toLong()).isNotNullOrBlank { err ->
            throw VpnStartException("Failed to start tun2socks: $err")
        }
    }

    // Ensures SOCKS5 auth is present on the socks inbound settings.
    // Re-uses existing credentials if already configured; otherwise generates random ones.
    private fun ensureInboundAuth(xrayConfig: JSONObject) {
        val inbounds = xrayConfig.optJSONArray("inbounds") ?: return
        val socksIdx = findSocksInboundIndex(inbounds)
        if (socksIdx < 0) return

        val inbound = inbounds.getJSONObject(socksIdx)
        inbound.put("port", acquireFreeLocalPort())
        // The port is for this device only, whatever the profile says.
        inbound.put("listen", "127.0.0.1")
        val settings = inbound.optJSONObject("settings") ?: JSONObject().also { inbound.put("settings", it) }
        val accounts = settings.optJSONArray("accounts")
        if (accounts != null && accounts.length() > 0) {
            val account = accounts.getJSONObject(0)
            if (account.optString("user").isNotEmpty() && account.optString("pass").isNotEmpty()) {
                // Ensure auth mode is enforced even for imported configs that had accounts
                // but auth: "noauth" (or no auth field).
                settings.put("auth", "password")
                inbound.put("settings", settings)
                inbounds.put(socksIdx, inbound)
                return
            }
        }

        settings.put("auth", "password")
        settings.put("accounts", JSONArray().put(randomAccount()))
        inbound.put("settings", settings)
        inbounds.put(socksIdx, inbound)
    }

    private fun randomAccount(): JSONObject = JSONObject()
        .put("user", UUID.randomUUID().toString().replace("-", "").substring(0, 16))
        .put("pass", UUID.randomUUID().toString().replace("-", ""))

    // A local port of its own for the check. The app has put a rule for it into the profile that always leads to the server,
    // because an imported profile can have rules that send some addresses around it, and an answer from there would prove
    // nothing. Null without that rule: the profile does not say which outbound is the server, or an older app saved it.
    private fun addCheckInbound(xrayConfig: JSONObject): ServerAnswerCheck.LocalProxy? {
        val rule = xrayConfig.optJSONObject("routing")?.optJSONArray("rules")?.optJSONObject(0)
        if (rule?.optJSONArray("inboundTag")?.optString(0) != CHECK_INBOUND_TAG) {
            Log.w(TAG, "The server check is skipped, the profile does not say which outbound is the server")
            return null
        }

        val inbounds = xrayConfig.getJSONArray("inbounds")
        val usedPorts = (0 until inbounds.length()).map { inbounds.optJSONObject(it)?.optInt("port") }
        var port: Int
        do port = acquireFreeLocalPort() while (port in usedPorts) // they are free until XRay starts
        val account = randomAccount()
        inbounds.put(
            JSONObject()
                .put("tag", CHECK_INBOUND_TAG)
                .put("listen", "127.0.0.1")
                .put("port", port)
                .put("protocol", "socks")
                .put("settings", JSONObject().put("auth", "password").put("accounts", JSONArray().put(account)))
        )
        return ServerAnswerCheck.LocalProxy(port, account.getString("user"), account.getString("pass"))
    }

    companion object {
        val instance: Xray by lazy { Xray() }
    }
}

private fun String?.isNotNullOrBlank(block: (String) -> Unit) {
    if (!this.isNullOrBlank()) {
        block(this)
    }
}

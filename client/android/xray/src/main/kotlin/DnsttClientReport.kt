package org.amnezia.vpn.protocol.xray

/**
 * CoCo: what a line of dnstt-client's output says about its session with the server. Only this file knows the wording,
 * which belongs to the version in recipes/dnstt/conanfile.py. Test: deploy/ci/android-dnstt-report-test.kt.
 */
enum class DnsttClientReport {
    /** A connection to the local port has its stream. The first one waits until the server has answered. */
    ANSWERED,

    /** The session is over and there will be no other: nothing came from the server for two to four minutes. */
    SESSION_ENDED,

    OTHER;

    companion object {
        fun of(line: String): DnsttClientReport = when {
            "begin stream " in line -> ANSWERED
            // "timeout" there means only that the line is too busy or slow for now; the session is still open.
            " opening stream: " in line && !line.trimEnd().endsWith("timeout") -> SESSION_ENDED
            else -> OTHER
        }
    }
}

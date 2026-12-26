// Checks DnsttClientReport.kt with what dnstt-client 1.20260501.0 really wrote when its server fell silent.
// Run by .github/workflows/android-emulator.yml with kotlinc.
import kotlin.system.exitProcess
import org.amnezia.vpn.protocol.xray.DnsttClientReport
import org.amnezia.vpn.protocol.xray.DnsttClientReport.*

private val CASES = listOf(
    "2026/12/26 01:42:21 uTLS fingerprint Firefox 120" to OTHER,
    "2026/12/26 01:42:21 effective MTU 134" to OTHER,
    "2026/12/26 01:42:21 begin session c60f1c0b" to OTHER,
    "2026/12/26 01:42:21 begin stream c60f1c0b:3" to ANSWERED,
    "2026/12/26 01:42:21 end stream c60f1c0b:3" to OTHER,
    // Slow, but still open
    "2026/12/26 01:44:11 handle: session c60f1c0b opening stream: timeout" to OTHER,
    "2026/12/26 01:46:21 handle: session c60f1c0b opening stream: io: read/write on closed pipe" to SESSION_ENDED
)

fun main() {
    val wrong = CASES.filter { (line, expected) -> DnsttClientReport.of(line) != expected }
    wrong.forEach { (line, expected) -> println("Not $expected but ${DnsttClientReport.of(line)}: $line") }
    println("${CASES.size - wrong.size} of ${CASES.size} lines are read correctly")
    if (wrong.isNotEmpty()) exitProcess(1)
}

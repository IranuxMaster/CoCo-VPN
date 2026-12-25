package org.amnezia.vpn.util

private const val MASK = "***"

private val SHARE_LINK = Regex("""\b(vpn|vless|vmess|trojan|ss|ssd)://[^\s"']+""", RegexOption.IGNORE_CASE)
private val URL_USER = Regex("""(://)[^/\s"'@]+@""")
private val UUID = Regex("""\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b""", RegexOption.IGNORE_CASE)
private val BASE64_KEY = Regex("""(?<![A-Za-z0-9+/])[A-Za-z0-9+/]{43}=""")
private val LONG_KEY = Regex("""(?<![A-Za-z0-9_-])[A-Za-z0-9_-]{32,}={0,2}""")

/**
 * Removes ids, keys, share links and proxy logins from text written by libraries (xray, tun2socks) before it goes
 * to a log.
 * The desktop copy is common/logger/logMask.h: keep them the same.
 */
fun String.maskAccessData(): String =
    replace(SHARE_LINK, "$1://$MASK")
        .replace(URL_USER, "$1$MASK@")
        .replace(UUID, MASK)
        .replace(BASE64_KEY, MASK)
        .replace(LONG_KEY, MASK)

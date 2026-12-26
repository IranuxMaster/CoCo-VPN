#include "serviceInput.h"

#include <algorithm>

#include <QHostAddress>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QList>
#include <QSet>

namespace
{
    // ---- OpenVPN ----

    // OpenVPN 2.7 reads lines in pieces of 255 bytes and takes at most 16 values per line (options.h).
    constexpr int maxLineLength = 250;
    constexpr int maxValues = 16;

    const QSet<QByteArray> &knownOptions()
    {
        static const QSet<QByteArray> options {
            "allow-compression", "allow-deprecated-insecure-static-crypto", "allow-pull-fqdn", "allow-recursive-routing",
            "auth", "auth-nocache", "auth-retry", "auth-token", "auth-token-user", "auth-user-pass", "auth-user-pass-optional",
            "bind", "block-ipv6", "block-outside-dns", "cipher", "client", "client-nat", "comp-lzo", "comp-noadapt",
            "compat-mode", "compat-names", "compress", "connect-retry", "connect-retry-max", "connect-timeout",
            "data-ciphers", "data-ciphers-fallback", "dev", "dev-node", "dev-type", "dhcp-option", "dhcp-release",
            "dhcp-renew", "disable-dco", "disable-occ", "dns", "ecdh-curve", "explicit-exit-notify", "fast-io", "float",
            "fragment", "hand-window", "http-proxy", "http-proxy-option", "ifconfig", "ifconfig-ipv6", "ifconfig-noexec",
            "ifconfig-nowarn", "inactive", "ip-win32", "keepalive", "key-direction", "link-mtu", "lladdr", "local", "lport",
            "machine-readable-output", "max-packet-size", "max-routes", "mssfix", "mtu-disc", "mtu-dynamic", "mtu-test",
            "multihome", "mute", "mute-replay-warnings", "ncp-ciphers", "no-name-remapping", "no-replay", "nobind",
            "ns-cert-type", "passtos", "peer-fingerprint", "persist-key", "persist-local-ip", "persist-remote-ip",
            "persist-tun", "ping", "ping-exit", "ping-restart", "ping-timer-rem", "port", "prng", "proto", "proto-force",
            "pull", "pull-filter", "push-peer-info", "rcvbuf", "redirect-gateway", "redirect-private", "register-dns",
            "remap-usr1", "remote", "remote-cert-eku", "remote-cert-ku", "remote-cert-tls", "remote-random",
            "remote-random-hostname", "reneg-bytes", "reneg-pkts", "reneg-sec", "replay-window", "resolv-retry", "route",
            "route-delay", "route-gateway", "route-ipv6", "route-ipv6-gateway", "route-method", "route-metric",
            "route-noexec", "route-nopull", "rport", "server-poll-timeout", "session-timeout", "setenv-safe", "shaper",
            "single-session", "sndbuf", "socket-flags", "socks-proxy", "static-challenge", "suppress-timestamps", "tap-sleep",
            "tcp-nodelay", "tls-cert-profile", "tls-cipher", "tls-ciphersuites", "tls-client", "tls-exit", "tls-groups",
            "tls-timeout", "tls-version-max", "tls-version-min", "topology", "tran-window", "tun-ipv6", "tun-mtu",
            "tun-mtu-extra", "tun-mtu-max", "txqueuelen", "use-prediction-resistance", "verb", "verify-hash",
            "verify-x509-name", "x509-username-field",
        };
        return options;
    }

    // Scripts, files and process settings of the author's own system, and what OpenVPN 2.7 no longer knows. The tunnel
    // works without them.
    bool isLeftOut(const QByteArray &option)
    {
        static const QSet<QByteArray> options {
            "cd", "chroot", "daemon", "dns-updown", "down", "down-pre", "echo", "group", "http-proxy-retry",
            "http-proxy-timeout", "ignore-unknown-option", "ipchange", "iproute", "log", "log-append", "mlock", "ncp-disable",
            "nice", "replay-persist", "route-pre-down", "route-up", "script-security", "service", "socks-proxy-retry",
            "status", "status-version", "syslog", "tmp-dir", "up", "up-delay", "up-restart", "user", "windows-driver",
            "writepid",
        };
        return options.contains(option) || option == "management" || option.startsWith("management-");
    }

    // Their value is a file, unless it is given in a block. Only the block is accepted.
    bool isFileOption(const QByteArray &option)
    {
        static const QSet<QByteArray> options {
            "auth-user-pass", "ca", "cert", "crl-verify", "dh", "extra-certs", "http-proxy-user-pass", "key", "pkcs12",
            "secret", "tls-auth", "tls-crypt", "tls-crypt-v2",
        };
        return options.contains(option);
    }

    // Refused, and named in the log and to the user. Any other word could be a part of a key on a damaged line, so it
    // is not repeated.
    bool isRefusedByName(const QByteArray &option)
    {
        static const QSet<QByteArray> options {
            "askpass", "auth-user-pass-verify", "capath", "client-connect", "client-disconnect", "config", "connection",
            "cryptoapicert", "engine", "genkey", "learn-address", "mode", "pkcs11-id", "pkcs11-providers", "plugin", "providers",
            "push", "server", "tls-crypt-v2-verify", "tls-export-cert", "tls-server", "tls-verify", "win-sys",
        };
        return options.contains(option);
    }

    bool isBlockOption(const QByteArray &option)
    {
        return isFileOption(option) || option == "peer-fingerprint" || option == "verify-hash";
    }

    // The environment also reaches the system programs that OpenVPN starts.
    bool isKnownVariable(const QByteArray &name)
    {
        static const QSet<QByteArray> names { "CLIENT_CERT", "FORWARD_COMPATIBLE", "PUSH_PEER_INFO", "REMOTE_RANDOM_HOSTNAME",
                                              "SERVER_POLL_TIMEOUT" };
        return names.contains(name) || (name.startsWith("UV_") && name.size() > 3);
    }

    // OpenVPN hands these values on to the network tools of Windows.
    bool isPlainName(const QByteArray &value)
    {
        // A profile of CoCo's own before the app has put the addresses in.
        if (value == "$PRIMARY_DNS" || value == "$SECONDARY_DNS") {
            return true;
        }
        return std::all_of(value.begin(), value.end(), [](char c) {
            return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || static_cast<uchar>(c) >= 0x80
                    || QByteArrayView(" .:-_/[]{}#").contains(c);
        });
    }

    bool isSpace(char c)
    {
        return c == ' ' || c == '\t';
    }

    QByteArray withoutLeadingSpaces(const QByteArray &line)
    {
        qsizetype start = 0;
        while (start < line.size() && isSpace(line.at(start))) {
            ++start;
        }
        return line.mid(start);
    }

    // The values of a line, as parse_line() in OpenVPN's options_parse.c finds them. False when OpenVPN refuses the line.
    bool readValues(const QByteArray &line, QList<QByteArray> &values)
    {
        enum class State { Between, Plain, Quoted, SingleQuoted };
        State state = State::Between;
        bool isEscaped = false;
        QByteArray value;

        const auto finish = [&] {
            values << value;
            value.clear();
            state = State::Between;
        };

        for (const char c : line) {
            if (!isEscaped && c == '\\' && state != State::SingleQuoted) {
                isEscaped = true;
                continue;
            }
            const bool wasEscaped = isEscaped;
            isEscaped = false;

            if (state == State::Between) {
                if (isSpace(c)) {
                    continue;
                }
                if (c == ';' || c == '#') {
                    return values.size() <= maxValues;
                }
                if (!wasEscaped && (c == '"' || c == '\'')) {
                    state = c == '"' ? State::Quoted : State::SingleQuoted;
                    continue;
                }
                state = State::Plain;
            } else if (!wasEscaped
                       && ((state == State::Plain && isSpace(c)) || (state == State::Quoted && c == '"')
                           || (state == State::SingleQuoted && c == '\''))) {
                finish();
                continue;
            }
            if (wasEscaped && c != '\\' && c != '"' && !isSpace(c)) {
                return false;
            }
            value += c;
        }
        if (isEscaped || state == State::Quoted || state == State::SingleQuoted) {
            return false;
        }
        if (state == State::Plain) {
            finish();
        }
        return values.size() <= maxValues;
    }

    class OpenVpnWriter
    {
    public:
        serviceInput::Result write(const QString &config)
        {
            QByteArray text = config.toUtf8();
            // OpenVPN drops every carriage return at the end of a line.
            qsizetype length = 0;
            for (qsizetype i = 0, returns = 0; i <= text.size(); ++i) {
                const char c = i < text.size() ? text.at(i) : '\n';
                if (c == '\r') {
                    ++returns;
                    continue;
                }
                for (; c != '\n' && returns > 0; --returns) {
                    text[length++] = '\r';
                }
                returns = 0;
                if (i < text.size()) {
                    text[length++] = c;
                }
            }
            text.truncate(length);
            // OpenVPN opens the file as text, where these can end it early.
            for (const char c : std::as_const(text)) {
                const auto code = static_cast<uchar>(c);
                if ((code < 0x20 && c != '\n' && c != '\t') || code == 0x7F) {
                    return { {}, QStringLiteral("control character") };
                }
            }
            if (text.startsWith("\xEF\xBB\xBF")) {
                text.remove(0, 3);
            }
            if (!readLines(text.split('\n'), false)) {
                return { {}, m_refusedFor };
            }
            return { m_text, {} };
        }

    private:
        bool refuse(const QByteArray &option)
        {
            const bool hasName =
                    knownOptions().contains(option) || isLeftOut(option) || isFileOption(option) || isRefusedByName(option);
            m_refusedFor = option.isEmpty() ? QStringLiteral("unreadable line")
                    : hasName               ? QString::fromLatin1(option)
                                            : QStringLiteral("unknown option");
            return false;
        }

        bool writeLine(const QByteArray &line, const QByteArray &option)
        {
            if (line.size() > maxLineLength) {
                return refuse(option);
            }
            m_text += line + '\n';
            return true;
        }

        bool writeOption(const QList<QByteArray> &values)
        {
            QByteArray line = values.first();
            for (qsizetype i = 1; i < values.size(); ++i) {
                QByteArray value = values.at(i);
                value.replace('\\', "\\\\").replace('"', "\\\"");
                line += " \"" + value + '"';
            }
            return writeLine(line, values.first());
        }

        bool readLines(const QList<QByteArray> &lines, bool isInConnection)
        {
            for (qsizetype i = 0; i < lines.size(); ++i) {
                QList<QByteArray> values;
                if (!readValues(lines.at(i), values)) {
                    return refuse(values.value(0));
                }
                if (values.isEmpty()) {
                    continue;
                }
                if (values.first().size() >= 3 && values.first().startsWith("--")) {
                    values.first().remove(0, 2);
                }

                const QByteArray &first = values.first();
                if (values.size() == 1 && first.size() > 2 && first.startsWith('<') && first.endsWith('>')) {
                    if (!readBlock(first.mid(1, first.size() - 2), lines, i, isInConnection)) {
                        return false;
                    }
                } else if (!readOption(values)) {
                    return false;
                }
            }
            return true;
        }

        // "index" moves from the opening line to the closing one.
        bool readBlock(const QByteArray &name, const QList<QByteArray> &lines, qsizetype &index, bool isInConnection)
        {
            const bool isConnection = name == "connection" && !isInConnection;
            if (!isConnection && !isBlockOption(name)) {
                return refuse(name);
            }

            const QByteArray end = "</" + name + '>';
            QList<QByteArray> content;
            for (++index; index < lines.size() && !withoutLeadingSpaces(lines.at(index)).startsWith(end); ++index) {
                // Not at the start of the line, but OpenVPN and this reader must not see it differently.
                if (lines.at(index).contains(end)) {
                    return refuse(name);
                }
                content << lines.at(index);
            }
            if (index == lines.size()) {
                return refuse(name);
            }

            m_text += '<' + name + ">\n";
            if (isConnection) {
                if (!readLines(content, true)) {
                    return false;
                }
            } else {
                for (const QByteArray &line : std::as_const(content)) {
                    if (!writeLine(line, name)) {
                        return false;
                    }
                }
            }
            m_text += end + '\n';
            return true;
        }

        bool readOption(QList<QByteArray> values)
        {
            bool isOptional = false;
            if (values.first() == "setenv") {
                if (values.value(1) != "opt") {
                    return !isKnownVariable(values.value(1)) || writeOption(values);
                }
                if (values.size() == 2) {
                    return true;
                }
                values.remove(0, 2);
                isOptional = true;
            }

            const QByteArray option = values.first();
            if (option == "ignore-unknown-option") {
                for (const QByteArray &name : std::as_const(values)) {
                    m_ignored << name;
                }
                return true;
            }
            if (isLeftOut(option)) {
                return true;
            }
            if (isFileOption(option) && values.value(1) == "[inline]") {
                // The older way to announce a block. Its second value is the direction of the key.
                return values.size() < 3 || writeOption({ "key-direction", values.at(2) });
            }

            const bool needsFile = isFileOption(option) && !(option == "auth-user-pass" && values.size() == 1);
            const bool isProxyWithFile = (option == "http-proxy" && values.size() > 3 && values.at(3) != "auto"
                                          && values.at(3) != "auto-nct")
                    || (option == "socks-proxy" && values.size() > 3);
            if (needsFile || isProxyWithFile) {
                return refuse(option);
            }
            if (!knownOptions().contains(option)) {
                return (!isRefusedByName(option) && (isOptional || m_ignored.contains(option))) || refuse(option);
            }
            static const QSet<QByteArray> forWindowsTools { "dev-node", "dhcp-option", "dns" };
            if (forWindowsTools.contains(option) && !std::all_of(values.begin(), values.end(), isPlainName)) {
                return refuse(option);
            }
            return writeOption(values);
        }

        QByteArray m_text;
        QString m_refusedFor;
        QSet<QByteArray> m_ignored;
    };

    // ---- XRay ----

    // XRay (Go) finds its keys without regard to case, also for some letters outside ASCII.
    class XrayReader
    {
    public:
        QString refusedFor;

        QJsonObject read(const QJsonObject &config)
        {
            static const QSet<QString> parts { "inbounds", "outbounds", "routing", "dns", "policy", "stats",
                                               "fakedns", "observatory", "burstobservatory" };
            QJsonObject result;
            QString logLevel;
            const QJsonObject checked = readObject(config);
            for (auto it = checked.begin(); it != checked.end(); ++it) {
                const QString key = it.key().toLower();
                if (key == QLatin1String("inbounds")) {
                    result.insert(QStringLiteral("inbounds"), readInbounds(it.value().toArray()));
                } else if (key == QLatin1String("log")) {
                    logLevel = valueOf(it.value().toObject(), QStringLiteral("loglevel")).toString().toLower();
                } else if (parts.contains(key)) {
                    result.insert(it.key(), it.value());
                }
            }
            if (!hasSocks) {
                refuse("no local proxy");
            }

            static const QSet<QString> logLevels { "debug", "info", "warning", "error", "none" };
            result.insert(QStringLiteral("log"),
                          QJsonObject { { "loglevel", logLevels.contains(logLevel) ? logLevel : QStringLiteral("error") } });
            return result;
        }

    private:
        bool hasSocks = false;

        void refuse(const char *reason)
        {
            if (refusedFor.isEmpty()) {
                refusedFor = QString::fromLatin1(reason);
            }
        }

        static QJsonValue valueOf(const QJsonObject &object, const QString &lowerKey)
        {
            for (auto it = object.begin(); it != object.end(); ++it) {
                if (it.key().toLower() == lowerKey) {
                    return it.value();
                }
            }
            return QJsonValue::Undefined;
        }

        static bool isExternal(const QString &text)
        {
            static const QStringList prefixes { "ext:", "ext-ip:", "ext-domain:", "ext-site:", "env:" };
            // Some values are lists in one text.
            const QStringList values = text.toLower().split(',');
            return std::any_of(values.begin(), values.end(), [](QString value) {
                value = value.trimmed();
                while (value.startsWith('!')) {
                    value.remove(0, 1);
                }
                return std::any_of(prefixes.begin(), prefixes.end(), [&](const QString &prefix) { return value.startsWith(prefix); });
            });
        }

        QJsonObject readObject(const QJsonObject &object)
        {
            static const QSet<QString> leftOut { "masterkeylog", "webhook" };
            static const QSet<QString> files { "certificatefile", "keyfile" };

            QJsonObject result;
            QSet<QString> keys;
            for (auto it = object.begin(); it != object.end(); ++it) {
                const QString name = it.key();
                const QString key = name.toLower();
                const bool isAscii = std::all_of(name.begin(), name.end(), [](QChar c) { return c.unicode() < 0x80; });
                if (!isAscii || keys.contains(key)) {
                    refuse("name of a setting");
                }
                if (isExternal(key) || (files.contains(key) && !(it.value().isString() && it.value().toString().isEmpty()))) {
                    refuse("name of a file");
                }
                keys << key;
                if (!leftOut.contains(key) && !files.contains(key)) {
                    result.insert(name, readValue(it.value()));
                }
            }
            return result;
        }

        QJsonValue readValue(const QJsonValue &value)
        {
            if (value.isObject()) {
                return readObject(value.toObject());
            }
            if (value.isArray()) {
                QJsonArray result;
                const QJsonArray values = value.toArray();
                for (const QJsonValue &entry : values) {
                    result.append(readValue(entry));
                }
                return result;
            }
            if (value.isString() && isExternal(value.toString())) {
                refuse("name of a file");
            }
            return value;
        }

        // The app needs one local proxy; other kinds can open files, adapters or other doors.
        QJsonArray readInbounds(const QJsonArray &inbounds)
        {
            QJsonArray result;
            for (const QJsonValue &value : inbounds) {
                QJsonObject inbound = value.toObject();
                const QString protocol = valueOf(inbound, QStringLiteral("protocol")).toString().toLower();
                const QJsonValue listen = valueOf(inbound, QStringLiteral("listen"));
                const bool isAddress = listen.isUndefined() || listen.isNull() || listen.toString() == QLatin1String("localhost")
                        || !QHostAddress(listen.toString()).isNull();
                if ((protocol != QLatin1String("socks") && protocol != QLatin1String("http")) || !isAddress) {
                    continue;
                }
                const QStringList keys = inbound.keys();
                for (const QString &key : keys) {
                    if (key.toLower() == QLatin1String("streamsettings") || key.toLower() == QLatin1String("listen")) {
                        inbound.remove(key);
                    }
                }
                // Only for programs on this PC; without an address XRay would listen on all of them.
                const bool isLocal = listen.toString() == QLatin1String("localhost") || QHostAddress(listen.toString()).isLoopback();
                inbound.insert(QStringLiteral("listen"), isLocal ? listen : QJsonValue(QStringLiteral("127.0.0.1")));
                hasSocks = hasSocks || protocol == QLatin1String("socks");
                result.append(inbound);
            }
            return result;
        }
    };
}

serviceInput::Result serviceInput::openVpnConfig(const QString &config)
{
    return OpenVpnWriter().write(config);
}

serviceInput::Result serviceInput::xrayConfig(const QString &config)
{
    const QJsonDocument document = QJsonDocument::fromJson(config.toUtf8());
    if (!document.isObject()) {
        return { {}, QStringLiteral("unreadable text") };
    }
    XrayReader reader;
    const QJsonObject result = reader.read(document.object());
    if (!reader.refusedFor.isEmpty()) {
        return { {}, reader.refusedFor };
    }
    return { QJsonDocument(result).toJson(QJsonDocument::Compact), {} };
}

bool serviceInput::isTunnelValue(const QString &value)
{
    return std::none_of(value.begin(), value.end(), [](QChar c) {
        return c.category() == QChar::Other_Control || c.category() == QChar::Separator_Line
                || c.category() == QChar::Separator_Paragraph || c == '"';
    });
}

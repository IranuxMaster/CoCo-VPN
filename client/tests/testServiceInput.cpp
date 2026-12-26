#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QTest>

#include "serviceInput.h"

using namespace serviceInput;

// What the background service accepts from the app and from an imported profile.
class TestServiceInput : public QObject
{
    Q_OBJECT

    static QString profile(const QString &line)
    {
        return "client\n" + line + "\nremote vpn.example.com 1194\n";
    }

    static QJsonObject xray(const QJsonObject &extra = {})
    {
        QJsonObject config { { "inbounds",
                               QJsonArray { QJsonObject { { "listen", "127.0.0.1" }, { "port", 10808 }, { "protocol", "socks" } } } },
                             { "outbounds", QJsonArray { QJsonObject { { "protocol", "vless" } } } } };
        for (auto it = extra.begin(); it != extra.end(); ++it) {
            config[it.key()] = it.value();
        }
        return config;
    }

    static Result checkXray(const QJsonObject &config)
    {
        return xrayConfig(QJsonDocument(config).toJson());
    }

private slots:
    void testOrdinaryProfile()
    {
        const QString config = "\uFEFFclient\r\n# a comment\r\ndev tun\r\n\r\nremote vpn.example.com 1194 udp ; the server\r\n"
                               "ncp-disable\r\ncipher AES-256-GCM\r\n--auth SHA512\r\nverify-x509-name 'the server' name\r\n"
                               "setenv opt block-outside-dns\r\nsetenv UV_ID 7\r\nauth-user-pass\r\n"
                               "tls-auth [inline] 1\r\n<ca>\r\n-----BEGIN CERTIFICATE-----\r\nMIIB\r\n-----END CERTIFICATE-----\r\n"
                               "</ca>\r\n<tls-auth>\r\n# key\r\n00ff\r\n</tls-auth>\r\n"
                               "<connection>\r\nremote other.example.com 443 tcp\r\n</connection>\r\n";
        const Result result = openVpnConfig(config);
        QCOMPARE(result.refusedFor, QString());
        QCOMPARE(result.text,
                 QByteArray("client\ndev \"tun\"\nremote \"vpn.example.com\" \"1194\" \"udp\"\ncipher \"AES-256-GCM\"\n"
                            "auth \"SHA512\"\nverify-x509-name \"the server\" \"name\"\nblock-outside-dns\n"
                            "setenv \"UV_ID\" \"7\"\nauth-user-pass\nkey-direction \"1\"\n<ca>\n-----BEGIN CERTIFICATE-----\nMIIB\n"
                            "-----END CERTIFICATE-----\n</ca>\n<tls-auth>\n# key\n00ff\n</tls-auth>\n<connection>\n"
                            "remote \"other.example.com\" \"443\" \"tcp\"\n</connection>\n"));
        // Its own output is accepted unchanged.
        QCOMPARE(openVpnConfig(QString::fromUtf8(result.text)).text, result.text);
    }

    void testOpenVpnTemplate()
    {
        QFile file(":/server_scripts/openvpn/template.ovpn");
        QVERIFY(file.open(QIODevice::ReadOnly));
        QString config = QString::fromUtf8(file.readAll());
        config.replace("$OPENVPN_NCP_DISABLE", "ncp-disable").replace("$OPENVPN_ADDITIONAL_CLIENT_CONFIG", "");
        config += "\nredirect-gateway def1 ipv6 bypass-dhcp\nblock-ipv6\n";
        const Result result = openVpnConfig(config);
        QCOMPARE(result.refusedFor, QString());
        for (const char *option : { "remote-cert-tls", "tls-version-min", "block-outside-dns", "redirect-gateway", "<tls-auth>" }) {
            QVERIFY2(result.text.contains(option), option);
        }
    }

    void testKept_data()
    {
        QTest::addColumn<QString>("line");
        for (const char *line : { "redirect-private local", "float\r\r", "peer-fingerprint 00:11", "persist-key", "nobind", "keepalive 10 60",
                                 "ip-win32 netsh", "route-delay 1 30",
                                 "dhcp-option DNS 1.1.1.1", "dhcp-option DOMAIN-SEARCH vpn.example.com", "dns server 0 address [2001:db8::1]:53",
                                 "dev-node {01234567-89AB}" }) {
            QTest::newRow(line) << QString(line);
        }
    }
    void testKept()
    {
        QFETCH(QString, line);
        const Result result = openVpnConfig(profile(line));
        QCOMPARE(result.refusedFor, QString());
        QVERIFY(result.text.contains(line.section(' ', 0, 0).trimmed().toUtf8()));
    }

    void testLeftOut_data()
    {
        QTest::addColumn<QString>("line");
        for (const char *line :
             { "up /etc/openvpn/update-resolv-conf", "--up x", "\"up\" x", "\\up x", "script-security 2", "log C:/x.log", "log-append x",
               "status x 1", "writepid x", "management 0.0.0.0 1", "management-client", "setenv PATH C:/x",
               "setenv opt up x", "ignore-unknown-option abc\nabc x", "replay-persist x", "tmp-dir x", "cd x" }) {
            QTest::newRow(line) << QString(line);
        }
    }
    void testLeftOut()
    {
        QFETCH(QString, line);
        const Result result = openVpnConfig(profile(line == "\\up x" ? QString("up x") : line));
        QCOMPARE(result.refusedFor, QString());
        QCOMPARE(result.text, QByteArray("client\nremote \"vpn.example.com\" \"1194\"\n"));
    }

    void testRefused_data()
    {
        QTest::addColumn<QString>("line");
        QTest::addColumn<QString>("refusedFor");
        const auto add = [](const char *line, const char *option) { QTest::newRow(line) << QString(line) << QString(option); };
        add("plugin x.dll", "plugin");
        add("setenv opt plugin x", "plugin");
        add("ignore-unknown-option tls-verify\ntls-verify x", "tls-verify");
        add("config other.ovpn", "config");
        add("tls-verify x", "tls-verify");
        add("engine x", "engine");
        add("providers x", "providers");
        add("pkcs11-providers x.dll", "pkcs11-providers");
        add("win-sys C:/x", "win-sys");
        add("tls-export-cert x", "tls-export-cert");
        add("genkey secret x", "genkey");
        add("cryptoapicert SUBJ:x", "cryptoapicert");
        add("ca C:/x.crt", "ca");
        add("auth-user-pass C:/x.txt", "auth-user-pass");
        add("http-proxy proxy 80 C:/x.txt basic", "http-proxy");
        add("http-proxy proxy 80 none", "http-proxy");
        add("socks-proxy proxy 1080 C:/x.txt", "socks-proxy");
        add("dhcp-option DOMAIN \"a & b\"", "dhcp-option");
        add("dns search-domains a|b", "dns");
        add("dev-node 'a\"b'", "dev-node");
        add("Client", "unknown option");
        add("0123456789abcdef0123456789abcdef", "unknown option");
        add("<plugin>\nx\n</plugin>", "plugin");
        add("<up>\nx\n</up>", "up");
        add("<ca>\nx", "ca");
        add("<ca>\nx</ca>\n</ca>", "ca");
        add("<connection>\nremote x\nplugin x\n</connection>", "plugin");
        add("<connection>\n<connection>\n</connection>\n</connection>", "connection");
        add("remote \"x", "unreadable line");
        add("remote C:\\x", "remote");
        add("remote x\\", "remote");
        add("remote 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16", "remote");
        add("remote x\vup y", "control character");
        add("remote x\rup y", "control character");
        add("remote x\x1A", "control character");
    }
    void testRefused()
    {
        QFETCH(QString, line);
        QFETCH(QString, refusedFor);
        const Result result = openVpnConfig(profile(line));
        QVERIFY(result.text.isEmpty());
        QCOMPARE(result.refusedFor, refusedFor == "unreadable line" ? QString("remote") : refusedFor);
    }

    void testLongLines()
    {
        QVERIFY(openVpnConfig(profile("cipher " + QString(200, 'a'))).isAccepted());
        QVERIFY(!openVpnConfig(profile("cipher " + QString(260, 'a'))).isAccepted());
        // Short as written by the author, too long with the backslashes doubled, and in bytes.
        QVERIFY(!openVpnConfig(profile("cipher '" + QString(140, '\\') + "'")).isAccepted());
        QVERIFY(!openVpnConfig(profile("cipher " + QString(140, QChar(0x633)))).isAccepted());
        QVERIFY(!openVpnConfig(profile("<ca>\n" + QString(300, 'a') + "\n</ca>")).isAccepted());
    }

    void testXrayKeepsConnection()
    {
        const QJsonObject outbound { { "protocol", "vless" },
                                     { "streamSettings",
                                       QJsonObject { { "security", "reality" },
                                                     { "realitySettings", QJsonObject { { "publicKey", "k" }, { "spiderX", "" } } } } } };
        const Result result = checkXray(xray({ { "outbounds", QJsonArray { outbound } } }));
        QCOMPARE(result.refusedFor, QString());
        const QJsonObject config = QJsonDocument::fromJson(result.text).object();
        QCOMPARE(config.value("outbounds").toArray().at(0).toObject(), outbound);
        QCOMPARE(config.value("inbounds").toArray(), xray().value("inbounds").toArray());
        QCOMPARE(config.value("log").toObject(), (QJsonObject { { "loglevel", "error" } }));
    }

    void testXrayLeftOut()
    {
        const QJsonObject tls { { "serverName", "x" }, { "MasterKeyLog", "C:/x" } };
        const Result result = checkXray(xray(
                { { "Log", QJsonObject { { "access", "C:/x" }, { "error", "C:/x" }, { "loglevel", "Debug" } } },
                  { "api", QJsonObject { { "listen", "/x" } } },
                  { "geodata", QJsonObject {} },
                  { "env", QJsonObject {} },
                  { "metrics", QJsonObject {} },
                  { "routing", QJsonObject { { "rules", QJsonArray { QJsonObject { { "webhook", QJsonObject {} }, { "port", "53" } } } } } },
                  { "outbounds", QJsonArray { QJsonObject { { "streamSettings", QJsonObject { { "tlsSettings", tls } } } } } },
                  { "inbounds",
                    QJsonArray { QJsonObject { { "protocol", "tun" } }, QJsonObject { { "protocol", "http" }, { "listen", "/x" } },
                                 QJsonObject { { "protocol", "socks" }, { "listen", "127.0.0.1" }, { "streamSettings", tls } } } } }));
        QCOMPARE(result.refusedFor, QString());
        QCOMPARE(QJsonDocument::fromJson(result.text).object(),
                 (QJsonObject {
                         { "log", QJsonObject { { "loglevel", "debug" } } },
                         { "routing", QJsonObject { { "rules", QJsonArray { QJsonObject { { "port", "53" } } } } } },
                         { "outbounds",
                           QJsonArray { QJsonObject {
                                   { "streamSettings", QJsonObject { { "tlsSettings", QJsonObject { { "serverName", "x" } } } } } } } },
                         { "inbounds", QJsonArray { QJsonObject { { "protocol", "socks" }, { "listen", "127.0.0.1" } } } } }));
    }

    void testXrayListensOnThisPcOnly_data()
    {
        QTest::addColumn<QJsonValue>("listen");
        QTest::addColumn<QString>("expected");
        QTest::newRow("none") << QJsonValue(QJsonValue::Undefined) << "127.0.0.1";
        QTest::newRow("null") << QJsonValue(QJsonValue::Null) << "127.0.0.1";
        QTest::newRow("all") << QJsonValue("0.0.0.0") << "127.0.0.1";
        QTest::newRow("network") << QJsonValue("192.0.2.1") << "127.0.0.1";
        QTest::newRow("local") << QJsonValue("127.0.0.2") << "127.0.0.2";
        QTest::newRow("local IPv6") << QJsonValue("::1") << "::1";
    }
    void testXrayListensOnThisPcOnly()
    {
        QFETCH(QJsonValue, listen);
        QFETCH(QString, expected);
        const QJsonObject inbound { { "protocol", "socks" }, { "Listen", listen } };
        const Result result = checkXray(xray({ { "inbounds", QJsonArray { inbound } } }));
        QCOMPARE(QJsonDocument::fromJson(result.text).object().value("inbounds").toArray(),
                 (QJsonArray { QJsonObject { { "protocol", "socks" }, { "listen", expected } } }));
    }

    void testXrayRefused_data()
    {
        QTest::addColumn<QByteArray>("part");
        for (const char *part :
             { R"("routing":{"certificateFile":"x"})", R"("routing":{"KEYFILE":"x"})", R"("dns":{"hosts":{"ext:a:b":"1.1.1.1"}})",
               R"("routing":{"rules":[{"ip":["1.1.1.1","!ext-ip:a:b"]}]})", R"("dns":{"servers":["env:x"]})", R"("routing":{"ip":"1.1.1.1, ext:a:b"})",
               R"("routing":{"ma\u017FterKeyLog":"x"})", R"("routing":{"a":1,"A":2})", R"("inbounds":[])",
               R"("inbounds":[{"protocol":"dokodemo-door"}])", R"("inbounds":[{"protocol":"socks","listen":"/x"}])" }) {
            QTest::newRow(part) << QByteArray(part);
        }
    }
    void testXrayRefused()
    {
        QFETCH(QByteArray, part);
        const QByteArray inbounds = part.contains("inbounds") ? "" : R"("inbounds":[{"protocol":"socks"}],)";
        const Result result = xrayConfig(QString::fromUtf8("{" + inbounds + part + "}"));
        QVERIFY(!result.isAccepted());
        QVERIFY(result.text.isEmpty());
    }

    void testXrayUnreadable()
    {
        QVERIFY(!xrayConfig("").isAccepted());
        QVERIFY(!xrayConfig("[]").isAccepted());
    }

    void testTunnelValue()
    {
        QVERIFY(isTunnelValue(""));
        QVERIFY(isTunnelValue("10.8.1.2/32"));
        QVERIFY(isTunnelValue("<b 0xf6ab3267fa><c><r 10>"));
        QVERIFY(!isTunnelValue("1.1.1.1\nPostUp = x"));
        QVERIFY(!isTunnelValue("1.1.1.1\r"));
        QVERIFY(!isTunnelValue("1.1.1.1\" x"));
        QVERIFY(!isTunnelValue(QString("1") + QChar(0x2028)));
    }
};

QTEST_GUILESS_MAIN(TestServiceInput)
#include "testServiceInput.moc"

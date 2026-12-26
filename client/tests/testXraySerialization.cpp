#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QSignalSpy>
#include <QUuid>
#include <QTest>

#include "utils/testCoreController.h"
#include "core/models/serverDescription.h"
#include "core/utils/constants/configKeys.h"
#include "core/utils/serialization/serialization.h"
#include "secureQSettings.h"
#include "vpnConnection.h"

using namespace amnezia;

class TestXraySerialization : public QObject
{
    Q_OBJECT

private:
    TestCoreController *m_coreController;
    SecureQSettings *m_settings;

    // Imports a link the way the app does and checks everything the link types have in common.
    // Returns the XRay config that would be handed to xray-core, empty when a check failed.
    QJsonObject importLink(const QString &link, ConfigTypes configType, const QString &hostName, const QString &description)
    {
        QJsonObject xrayConfig;
        [&] {
            const auto result = m_coreController->m_importCoreController->extractConfigFromData(link);
            QCOMPARE(result.errorCode, ErrorCode::NoError);
            QCOMPARE(static_cast<int>(result.configType), static_cast<int>(configType));

            const bool isShadowSocks = configType == ConfigTypes::ShadowSocks;
            const QString containerName = isShadowSocks ? configKey::amneziaSsxray : configKey::amneziaXray;
            const QString protocolName = isShadowSocks ? configKey::ssxray : configKey::xray;
            QCOMPARE(result.config.value(configKey::hostName).toString(), hostName);
            QCOMPARE(result.config.value(configKey::description).toString(), description);
            QCOMPARE(result.config.value(configKey::defaultContainer).toString(), containerName);

            const QJsonArray containers = result.config.value(configKey::containers).toArray();
            QCOMPARE(containers.size(), 1);
            QCOMPARE(containers.at(0).toObject().value(configKey::container).toString(), containerName);
            const QJsonObject protocol = containers.at(0).toObject().value(protocolName).toObject();
            QVERIFY(protocol.value(configKey::isThirdPartyConfig).toBool());

            const QJsonObject parsed =
                    QJsonDocument::fromJson(protocol.value(configKey::lastConfig).toString().toUtf8()).object();
            QCOMPARE(parsed.value("inbounds").toArray().size(), 1);
            QCOMPARE(parsed.value("inbounds").toArray().at(0).toObject().value("protocol").toString(), QString("socks"));
            QCOMPARE(parsed.value("outbounds").toArray().size(), 1);

            QSignalSpy importFinishedSpy(m_coreController->m_importCoreController, &ImportController::importFinished);
            m_coreController->m_importCoreController->importConfig(result.config);
            QCOMPARE(importFinishedSpy.count(), 1);
            QCOMPARE(m_coreController->m_serversRepository->serversCount(), 1);

            xrayConfig = parsed;
        }();
        return xrayConfig;
    }

    static QJsonObject outbound(const QJsonObject &xrayConfig)
    {
        return xrayConfig.value("outbounds").toArray().at(0).toObject();
    }

    static QJsonObject firstOf(const QJsonObject &object, const QString &arrayKey)
    {
        return object.value(arrayKey).toArray().at(0).toObject();
    }

    static QString base64Json(const QJsonObject &object)
    {
        return QString::fromLatin1(QJsonDocument(object).toJson(QJsonDocument::Compact).toBase64());
    }

    void verifyVmess(const QJsonObject &config, const QString &address)
    {
        const QJsonObject out = outbound(config);
        QCOMPARE(out.value("protocol").toString(), QString("vmess"));
        const QJsonObject server = firstOf(out.value("settings").toObject(), "vnext");
        QCOMPARE(server.value("address").toString(), address);
        QCOMPARE(server.value("port").toInt(), 443);
        const QJsonObject user = firstOf(server, "users");
        QCOMPARE(user.value("id").toString(), QString("11111111-2222-4333-8444-555555555555"));
        QCOMPARE(user.value("alterId").toInt(), 0);

        const QJsonObject stream = out.value("streamSettings").toObject();
        QCOMPARE(stream.value("network").toString(), QString("ws"));
        QCOMPARE(stream.value("security").toString(), QString("tls"));
        QCOMPARE(stream.value("wsSettings").toObject().value("path").toString(), QString("/ws"));
        QCOMPARE(stream.value("wsSettings").toObject().value("headers").toObject().value("Host").toString(),
                 QString("cdn.example.com"));
        QCOMPARE(stream.value("tlsSettings").toObject().value("serverName").toString(), QString("www.example.com"));
    }

    void verifyShadowSocks(const QJsonObject &config, const QString &address)
    {
        const QJsonObject out = outbound(config);
        QCOMPARE(out.value("protocol").toString(), QString("shadowsocks"));
        const QJsonObject server = firstOf(out.value("settings").toObject(), "servers");
        QCOMPARE(server.value("address").toString(), address);
        QCOMPARE(server.value("port").toInt(), 8388);
        QCOMPARE(server.value("method").toString(), QString("chacha20-ietf-poly1305"));
        QCOMPARE(server.value("password").toString(), QString("test-password"));
    }

private slots:
    void initTestCase()
    {
        QString testOrg = "AmneziaVPN-Test-" + QUuid::createUuid().toString();
        m_settings = new SecureQSettings(testOrg, "amnezia-client", nullptr, false);

        auto vpnConnection = QSharedPointer<VpnConnection>::create(nullptr, nullptr);

        m_coreController = new TestCoreController(vpnConnection, m_settings, nullptr, this);
    }

    void cleanupTestCase()
    {
        m_settings->clearSettings();
        delete m_coreController;
        delete m_settings;
    }

    void init()
    {
        m_settings->clearSettings();
        m_coreController->m_serversRepository->invalidateCache();
        if (m_coreController->m_serversModel) {
            m_coreController->m_serversModel->updateModel(QVector<ServerDescription>(), QString{});
        }
    }

    // The links below are made up: documentation addresses (RFC 5737), example names and ids that belong to nobody.

    void testVless()
    {
        const QJsonObject config = importLink(
                "vless://11111111-2222-4333-8444-555555555555@192.0.2.10:443?type=tcp&encryption=none&security=reality"
                "&flow=xtls-rprx-vision&sni=www.example.com&fp=chrome&pbk=test-public-key&sid=0123abcd#CoCo%20vless",
                ConfigTypes::Xray, "192.0.2.10", "CoCo vless");
        QVERIFY(!config.isEmpty());

        const QJsonObject out = outbound(config);
        QCOMPARE(out.value("protocol").toString(), QString("vless"));
        const QJsonObject server = firstOf(out.value("settings").toObject(), "vnext");
        QCOMPARE(server.value("address").toString(), QString("192.0.2.10"));
        QCOMPARE(server.value("port").toInt(), 443);
        const QJsonObject user = firstOf(server, "users");
        QCOMPARE(user.value("id").toString(), QString("11111111-2222-4333-8444-555555555555"));
        QCOMPARE(user.value("encryption").toString(), QString("none"));
        QCOMPARE(user.value("flow").toString(), QString("xtls-rprx-vision"));

        const QJsonObject stream = out.value("streamSettings").toObject();
        QCOMPARE(stream.value("security").toString(), QString("reality"));
        const QJsonObject reality = stream.value("realitySettings").toObject();
        QCOMPARE(reality.value("serverName").toString(), QString("www.example.com"));
        QCOMPARE(reality.value("fingerprint").toString(), QString("chrome"));
        QCOMPARE(reality.value("publicKey").toString(), QString("test-public-key"));
        QCOMPARE(reality.value("shortId").toString(), QString("0123abcd"));
    }

    void testVmessNew()
    {
        const QJsonObject config = importLink(
                "vmess://ws+tls:11111111-2222-4333-8444-555555555555-0@192.0.2.11:443/?host=cdn.example.com&path=%2Fws"
                "&tlsServerName=www.example.com#CoCo%20vmess",
                ConfigTypes::Xray, "192.0.2.11", "CoCo vmess");
        QVERIFY(!config.isEmpty());
        verifyVmess(config, "192.0.2.11");
    }

    void testVmess()
    {
        const QJsonObject link { { "v", "2" },          { "ps", "CoCo vmess 2" },
                                 { "add", "192.0.2.12" }, { "port", "443" },
                                 { "id", "11111111-2222-4333-8444-555555555555" },
                                 { "aid", "0" },        { "scy", "auto" },
                                 { "net", "ws" },       { "type", "none" },
                                 { "host", "cdn.example.com" }, { "path", "/ws" },
                                 { "tls", "tls" },      { "sni", "www.example.com" } };
        const QJsonObject config = importLink("vmess://" + base64Json(link), ConfigTypes::Xray, "192.0.2.12", "CoCo vmess 2");
        QVERIFY(!config.isEmpty());
        verifyVmess(config, "192.0.2.12");
    }

    void testTrojan()
    {
        const QJsonObject config = importLink(
                "trojan://test-password@192.0.2.13:8443?security=tls&sni=www.example.com#CoCo%20trojan",
                ConfigTypes::Xray, "192.0.2.13", "CoCo trojan");
        QVERIFY(!config.isEmpty());

        const QJsonObject out = outbound(config);
        QCOMPARE(out.value("protocol").toString(), QString("trojan"));
        const QJsonObject server = firstOf(out.value("settings").toObject(), "servers");
        QCOMPARE(server.value("address").toString(), QString("192.0.2.13"));
        QCOMPARE(server.value("port").toInt(), 8443);
        QCOMPARE(server.value("password").toString(), QString("test-password"));
        const QJsonObject stream = out.value("streamSettings").toObject();
        QCOMPARE(stream.value("security").toString(), QString("tls"));
        QCOMPARE(stream.value("tlsSettings").toObject().value("serverName").toString(), QString("www.example.com"));
    }

    void testSS()
    {
        const QString userInfo = QString::fromLatin1(
                QByteArray("chacha20-ietf-poly1305:test-password").toBase64(QByteArray::Base64UrlEncoding | QByteArray::OmitTrailingEquals));
        const QJsonObject config =
                importLink("ss://" + userInfo + "@192.0.2.14:8388#CoCo%20ss", ConfigTypes::ShadowSocks, "192.0.2.14", "CoCo ss");
        QVERIFY(!config.isEmpty());
        verifyShadowSocks(config, "192.0.2.14");
    }

    void testSSd()
    {
        // A subscription with two servers: the first one is imported, with the port and password they share.
        const QJsonObject subscription {
            { "airport", "CoCo" },
            { "port", 8388 },
            { "encryption", "chacha20-ietf-poly1305" },
            { "password", "test-password" },
            { "servers", QJsonArray { QJsonObject { { "server", "192.0.2.15" }, { "remarks", "n1" } },
                                      QJsonObject { { "server", "192.0.2.16" }, { "remarks", "n2" } } } }
        };
        const QJsonObject config =
                importLink("ssd://" + base64Json(subscription), ConfigTypes::ShadowSocks, "192.0.2.15", "CoCo - n1 (rate 1)");
        QVERIFY(!config.isEmpty());
        verifyShadowSocks(config, "192.0.2.15");
    }

    // An imported config may open its local port to the whole network and without a password.
    void theLocalPortIsOnlyForThisComputer()
    {
        QJsonObject config {
            { "inbounds",
              QJsonArray { QJsonObject { { "protocol", "socks" },
                                         { "listen", "0.0.0.0" },
                                         { "port", 1 },
                                         { "settings", QJsonObject { { "auth", "noauth" }, { "udp", true } } } } } }
        };
        const auto credentials = serialization::inbounds::EnsureInboundAuth(config);

        const QJsonObject inbound = config.value("inbounds").toArray().at(0).toObject();
        QCOMPARE(inbound.value("listen").toString(), QString("127.0.0.1"));
        QCOMPARE(inbound.value("port").toInt(), credentials.port);
        const QJsonObject settings = inbound.value("settings").toObject();
        QCOMPARE(settings.value("auth").toString(), QString("password"));
        QVERIFY(settings.value("udp").toBool());
        const QJsonObject account = settings.value("accounts").toArray().at(0).toObject();
        QVERIFY(!credentials.username.isEmpty() && !credentials.password.isEmpty());
        QCOMPARE(account.value("user").toString(), credentials.username);
        QCOMPARE(account.value("pass").toString(), credentials.password);
    }

    void anotherLocalPort()
    {
        QJsonObject config { { "inbounds", QJsonArray { QJsonObject { { "protocol", "socks" }, { "port", 1 } } } } };
        const auto own = serialization::inbounds::EnsureInboundAuth(config);
        const QJsonValue before = config.value("inbounds").toArray().at(0);
        const auto added = serialization::inbounds::AddLocalInbound(config, "second");

        QCOMPARE(config.value("inbounds").toArray().size(), 2);
        QCOMPARE(config.value("inbounds").toArray().at(0), before);
        const QJsonObject inbound = config.value("inbounds").toArray().at(1).toObject();
        QCOMPARE(inbound.value("tag").toString(), QString("second"));
        QCOMPARE(inbound.value("listen").toString(), QString("127.0.0.1"));
        QCOMPARE(inbound.value("port").toInt(), added.port);
        QVERIFY(added.port != own.port);
        QCOMPARE(inbound.value("settings").toObject().value("auth").toString(), QString("password"));
        const QJsonObject account = inbound.value("settings").toObject().value("accounts").toArray().at(0).toObject();
        QCOMPARE(account.value("user").toString(), added.username);
        QCOMPARE(account.value("pass").toString(), added.password);
        QVERIFY(!added.password.isEmpty() && added.password != own.password);
    }
};

QTEST_MAIN(TestXraySerialization)
#include "testXraySerialization.moc"

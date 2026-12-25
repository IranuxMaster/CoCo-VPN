#include <QCoreApplication>
#include <QDataStream>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QSignalSpy>
#include <QTcpServer>
#include <QTest>
#include <QUuid>

#include "core/controllers/gatewayController.h"
#include "core/controllers/selfhosted/importController.h"
#include "core/utils/constants/configKeys.h"
#include "core/utils/errorCodes.h"
#include "core/utils/qrCodeUtils.h"
#include "secureQSettings.h"
#include "utils/testCoreController.h"
#include "vpnConnection.h"

using namespace amnezia;

// Amnezia's services are off in CoCo builds (core/utils/amneziaApiPolicy.h): nothing is sent to the gateway, a
// subscription cannot be added, and one saved by an earlier version can only be removed.
namespace
{
    QJsonObject subscription(const QString &serviceType = QStringLiteral("amnezia-premium"))
    {
        QJsonObject serviceInfo;
        serviceInfo["is_ad_visible"] = true;
        serviceInfo["ad_header"] = "Ad";

        QJsonObject apiConfig;
        apiConfig["service_type"] = serviceType;
        apiConfig["user_country_code"] = "XX";
        apiConfig["available_countries"] = QJsonArray { QJsonObject { { "server_country_code", "XX" } } };
        apiConfig["service_info"] = serviceInfo;

        QJsonObject json;
        json["config_version"] = 2;
        json["description"] = "Old subscription";
        json["name"] = "Old subscription";
        json["api_config"] = apiConfig;
        json["auth_data"] = QJsonObject { { "api_key", "made-up" } };
        json["hostName"] = "192.0.2.20";
        json["defaultContainer"] = "amnezia-awg";
        json["containers"] = QJsonArray { QJsonObject { { "container", "amnezia-awg" } } };
        return json;
    }

    QJsonObject ownServer()
    {
        QJsonObject json;
        json[configKey::hostName] = "192.0.2.10";
        json[configKey::userName] = "root";
        json[configKey::password] = "made-up";
        json[configKey::port] = 22;
        json[configKey::description] = "Own server";
        return json;
    }

    QByteArray bytes(const QJsonObject &json)
    {
        return QJsonDocument(json).toJson(QJsonDocument::Compact);
    }

    QByteArray base64(const QByteArray &data)
    {
        return data.toBase64(QByteArray::Base64UrlEncoding | QByteArray::OmitTrailingEquals);
    }

    QString vpnKey(const QJsonObject &json)
    {
        return "vpn://" + QString::fromUtf8(base64(qCompress(bytes(json), 8)));
    }

    QString qrChunk(const QByteArray &data, quint8 count, quint8 id)
    {
        QByteArray chunk;
        QDataStream stream(&chunk, QIODevice::WriteOnly);
        stream << qrCodeUtils::qrMagicCode << count << id << data;
        return QString::fromUtf8(base64(chunk));
    }
} // namespace

class TestAmneziaApiOff : public QObject
{
    Q_OBJECT

private:
    TestCoreController *m_coreController = nullptr;
    SecureQSettings *m_settings = nullptr;

    ImportController *importer() const
    {
        return m_coreController->m_importCoreController;
    }

    int serversCount() const
    {
        return m_coreController->m_serversRepository->serversCount();
    }

    // What an earlier version left in the settings.
    void saveServers(const QJsonArray &servers)
    {
        m_settings->setValue("Servers/serversList", QJsonDocument(servers).toJson());
        m_coreController->m_serversRepository->invalidateCache();
        m_coreController->m_serversUiController->updateModel();
    }

    void verifyRefused(const ImportController::ImportResult &result)
    {
        QCOMPARE(result.errorCode, ErrorCode::AmneziaApiDisabledError);
        QVERIFY(result.config.isEmpty());
    }

private slots:
    void initTestCase()
    {
        const QString testOrg = "AmneziaVPN-Test-" + QUuid::createUuid().toString();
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
        saveServers({});
    }

    void testNoDefaultGateway()
    {
        QVERIFY(m_coreController->m_appSettingsRepository->getGatewayEndpoint().isEmpty());
    }

    void testGatewayRequestsAreNotSent()
    {
        QTcpServer server;
        QVERIFY(server.listen(QHostAddress::LocalHost));
        const QString endpoint = QString("http://127.0.0.1:%1/").arg(server.serverPort());
        GatewayController gateway(endpoint, false, 2000, false, m_coreController->m_appSettingsRepository);

        QByteArray response;
        QCOMPARE(gateway.post("%1v1/news", QJsonObject(), response), ErrorCode::AmneziaApiDisabledError);
        QVERIFY(response.isEmpty());

        auto future = gateway.postAsync("%1v1/news", QJsonObject());
        QVERIFY(future.isFinished());
        QCOMPARE(future.result().first, ErrorCode::AmneziaApiDisabledError);

        QTest::qWait(300);
        QVERIFY(!server.hasPendingConnections());
    }

    void testKeyIsRefused()
    {
        for (const QString serviceType : { "amnezia-premium", "amnezia-free", "external-premium", "not-known-yet" }) {
            verifyRefused(importer()->extractConfigFromData(vpnKey(subscription(serviceType))));
        }
        verifyRefused(importer()->extractConfigFromData(QString::fromUtf8(bytes(subscription()))));
    }

    void testQrDataIsRefused()
    {
        const QByteArray compressed = qCompress(bytes(subscription()), 8);
        verifyRefused(importer()->extractConfigFromQr(bytes(subscription())));
        verifyRefused(importer()->extractConfigFromQr(compressed));
        verifyRefused(importer()->extractConfigFromQr(base64(compressed)));
    }

    // The camera: scanning ends at the refusal. ImportUiController has this part only on phones.
    void testScannedCodesAreRefused()
    {
        const QByteArray compressed = qCompress(bytes(subscription()), 8);
        const QByteArray firstHalf = compressed.left(compressed.size() / 2);
        const QByteArray secondHalf = compressed.mid(firstHalf.size());

        importer()->startDecodingQr();
        auto result = importer()->parseQrCodeChunk(qrChunk(firstHalf, 2, 0));
        QVERIFY(!result.success);
        QCOMPARE(result.importResult.errorCode, ErrorCode::NoError);
        QVERIFY(importer()->isQrDecodingActive());
        result = importer()->parseQrCodeChunk(qrChunk(secondHalf, 2, 1));
        QVERIFY(!result.success);
        verifyRefused(result.importResult);
        QVERIFY(!importer()->isQrDecodingActive());

        importer()->startDecodingQr();
        result = importer()->parseQrCodeChunk(QString::fromUtf8(base64(compressed)));
        QVERIFY(!result.success);
        verifyRefused(result.importResult);
        QVERIFY(!importer()->isQrDecodingActive());

        // Any other code that is not a VPN configuration is still ignored, and scanning goes on.
        importer()->startDecodingQr();
        result = importer()->parseQrCodeChunk("not a VPN code");
        QVERIFY(!result.success);
        QVERIFY(result.importResult.errorCode != ErrorCode::AmneziaApiDisabledError);
        QVERIFY(importer()->isQrDecodingActive());
    }

    void testImportConfigIsRefused()
    {
        QSignalSpy finishedSpy(importer(), &ImportController::importFinished);
        QSignalSpy errorSpy(importer(), &ImportController::importErrorOccurred);

        importer()->importConfig(subscription());

        QCOMPARE(finishedSpy.count(), 0);
        QCOMPARE(errorSpy.count(), 1);
        QCOMPARE(errorSpy.first().at(0).value<ErrorCode>(), ErrorCode::AmneziaApiDisabledError);
        QCOMPARE(serversCount(), 0);
    }

    void testOwnServerStillImports()
    {
        const auto result = importer()->extractConfigFromData(vpnKey(ownServer()));
        QCOMPARE(result.errorCode, ErrorCode::NoError);
        importer()->importConfig(result.config);
        QCOMPARE(serversCount(), 1);
    }

    void testSavedSubscriptionDoesNotConnect()
    {
        saveServers({ subscription() });
        QCOMPARE(serversCount(), 1);
        const QString serverId = m_coreController->m_serversController->getServerId(0);

        VpnConnection vpnConnection(nullptr, nullptr);
        ConnectionController connection(m_coreController->m_serversRepository, m_coreController->m_appSettingsRepository,
                                        &vpnConnection);
        QSignalSpy openSpy(&connection, &ConnectionController::openConnectionRequested);
        QCOMPARE(connection.isConnectionSupported(serverId), ErrorCode::AmneziaApiDisabledError);
        QCOMPARE(connection.openConnection(serverId), ErrorCode::AmneziaApiDisabledError);
        QCOMPARE(openSpy.count(), 0);

        // The button on the home page offers to remove the server.
        QSignalSpy drawerSpy(m_coreController->m_connectionUiController,
                             &ConnectionUiController::unsupportedConnectDrawerRequested);
        QSignalSpy prepareSpy(m_coreController->m_connectionUiController, &ConnectionUiController::prepareConfig);
        m_coreController->m_connectionUiController->toggleConnection();
        QCOMPARE(drawerSpy.count(), 1);
        QCOMPARE(prepareSpy.count(), 0);
    }

    void testSavedSubscriptionShowsNoServices()
    {
        saveServers({ ownServer(), subscription() });
        auto *servers = m_coreController->m_serversUiController;
        const QString serverId = m_coreController->m_serversController->getServerId(1);

        QVERIFY(!servers->hasServersFromGatewayApi());
        QVERIFY(!servers->isServerFromApi(serverId));
        QVERIFY(!servers->isServerCountrySelectionAvailable(serverId));
        QVERIFY(!servers->isServerRenewalAvailable(serverId));
        QVERIFY(!servers->isServerHasWriteAccess(serverId));
        QVERIFY(!servers->serverHasInstalledContainers(serverId));
        QVERIFY(m_coreController->m_serversController->getServerContainersMap(serverId).isEmpty());

        m_coreController->m_serversController->setDefaultServer(serverId);
        servers->updateModel();
        QVERIFY(!servers->isAdVisible());
        QVERIFY(!servers->getDefaultServerDescriptionCollapsed().isEmpty());
    }

    void testSavedSubscriptionCanBeRemoved()
    {
        saveServers({ ownServer(), subscription() });
        m_coreController->m_installUiController->removeServer(m_coreController->m_serversController->getServerId(1));
        QCOMPARE(serversCount(), 1);
        QVERIFY(m_coreController->m_serversUiController->isServerHasWriteAccess(
                m_coreController->m_serversController->getServerId(0)));
    }

    void testBackupWithSubscriptionIsRestored()
    {
        QJsonObject backup;
        backup["Servers/serversList"] =
                QString::fromUtf8(QJsonDocument(QJsonArray { ownServer(), subscription() }).toJson());
        QSignalSpy restoredSpy(m_coreController->m_settingsUiController, &SettingsUiController::restoreBackupFinished);

        m_coreController->m_settingsUiController->restoreAppConfigFromData(QJsonDocument(backup).toJson());

        QCOMPARE(restoredSpy.count(), 1);
        QCOMPARE(serversCount(), 2);
        QVERIFY(!m_coreController->m_serversUiController->hasServersFromGatewayApi());
        m_coreController->m_installUiController->removeServer(m_coreController->m_serversController->getServerId(1));
        QCOMPARE(serversCount(), 1);
    }

    void testDevMenuStaysHidden()
    {
        m_coreController->m_settingsController->enableDevMode();
        QVERIFY(!m_coreController->m_settingsController->isDevModeEnabled());
    }
};

QTEST_MAIN(TestAmneziaApiOff)
#include "testAmneziaApiOff.moc"

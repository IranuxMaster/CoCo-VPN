#include <QJsonDocument>
#include <QJsonObject>
#include <QDebug>
#include <QUuid>
#include <QSignalSpy>
#include <QTest>

#include "utils/testCoreController.h"
#include "utils/testUtils.h"
#include "vpnConnection.h"
#include "secureQSettings.h"
#include "core/utils/containerEnum.h"
#include "core/utils/containers/containerUtils.h"
#include "core/utils/errorCodes.h"
#include "core/utils/utilities.h"
#include "version.h"

using namespace amnezia;
using namespace amnezia::test;

class TestConnection : public QObject
{
    Q_OBJECT

private:
    TestCoreController* m_coreController;
    SecureQSettings* m_settings;

private slots:
    void initTestCase() {
        QString testOrg = "AmneziaVPN-Test-" + QUuid::createUuid().toString();
        m_settings = new SecureQSettings(testOrg, "amnezia-client", nullptr, false);

        auto vpnConnection = QSharedPointer<VpnConnection>::create(nullptr, nullptr);

        m_coreController = new TestCoreController(vpnConnection, m_settings, nullptr, this);
    }

    void cleanupTestCase() {
        m_settings->clearSettings();
        delete m_coreController;
        delete m_settings;
    }

    void init() {
        m_settings->clearSettings();
        m_coreController->m_serversRepository->invalidateCache();
        if (m_coreController->m_serversModel) {
            m_coreController->m_serversModel->updateModel(QVector<ServerDescription>(), "");
        }
    }

    void testConnect() {
        QString awgKey = getEnvValue("THIRD_PARTY_AWG_VPN_KEY");
        QString xrayKey = getEnvValue("THIRD_PARTY_XRAY_VPN_KEY");
        QString wgKey = getEnvValue("THIRD_PARTY_WIRE_GUARD_VPN_KEY");
        QString ovpnKey = getEnvValue("THIRD_PARTY_OPEN_VPN_KEY");
        QString ikevKey = getEnvValue("THIRD_PARTY_IKEV_VPN_KEY");

        logEnvValueState("THIRD_PARTY_AWG_VPN_KEY");
        logEnvValueState("THIRD_PARTY_XRAY_VPN_KEY");
        logEnvValueState("THIRD_PARTY_WIRE_GUARD_VPN_KEY");
        logEnvValueState("THIRD_PARTY_OPEN_VPN_KEY");
        logEnvValueState("THIRD_PARTY_IKEV_VPN_KEY");

        // toggleConnection() silently refuses to emit prepareConfig when the
        // AmneziaVPN service process is not running (isConnectionSupported returns
        // AmneziaServiceNotRunning), so this test needs an installed client.
        if (!Utils::processIsRunning(Utils::executable(SERVICE_NAME, false), true)) {
            QSKIP("AmneziaVPN service is not running - connection flow cannot be tested");
        }

        QSignalSpy prepareConfigSpy(m_coreController->m_connectionUiController, &ConnectionUiController::prepareConfig);
        QSignalSpy connectionErrorSpy(m_coreController->m_connectionUiController, &ConnectionUiController::connectionErrorOccurred);

        // The app answers prepareConfig by checking the config in the background and then connecting. This test never
        // returns to the event loop, so it stops at "preparing"; going back to Disconnected allows the next attempt.
        int expectedPrepareCount = 0;
        const QList<QPair<QString, QString>> keys = {
            { "AWG", awgKey }, { "XRay", xrayKey }, { "WireGuard", wgKey }, { "OpenVPN", ovpnKey }
        };
        for (const auto &[name, key] : keys) {
            const auto importResult = m_coreController->m_importCoreController->extractConfigFromData(key);
            QVERIFY2(importResult.errorCode == ErrorCode::NoError, qPrintable(name + " key should be imported"));
            m_coreController->m_importCoreController->importConfig(importResult.config);

            for (int toggle = 0; toggle < 2; ++toggle) {
                m_coreController->m_connectionUiController->toggleConnection();
                ++expectedPrepareCount;
                QVERIFY2(prepareConfigSpy.count() == expectedPrepareCount,
                         qPrintable(QString("%1: prepareConfig should be emitted %2 times, got %3")
                                            .arg(name).arg(expectedPrepareCount).arg(prepareConfigSpy.count())));
                QVERIFY2(!m_coreController->m_connectionUiController->isConnected(), "Connection should NOT be active");
                m_coreController->m_connectionUiController->onConnectionStateChanged(Vpn::ConnectionState::Disconnected);
            }
        }
        QCOMPARE(connectionErrorSpy.count(), 0);

        const auto ikevResult = m_coreController->m_importCoreController->extractConfigFromData(ikevKey);
        QVERIFY2(ikevResult.errorCode == ErrorCode::NoError, "IKEv2 key should be imported");
        m_coreController->m_importCoreController->importConfig(ikevResult.config);
        m_coreController->m_connectionUiController->toggleConnection();

        if (ContainerUtils::isSupportedByCurrentPlatform(DockerContainer::Ipsec)) {
            QCOMPARE(prepareConfigSpy.count(), expectedPrepareCount + 1);
        } else {
            // IKEv2 has no client on this platform: the app has to say so instead of trying to connect.
            QCOMPARE(prepareConfigSpy.count(), expectedPrepareCount);
            QCOMPARE(connectionErrorSpy.count(), 1);
            QCOMPARE(connectionErrorSpy.at(0).at(0).value<ErrorCode>(), ErrorCode::NotSupportedOnThisPlatform);
        }
        QVERIFY2(!m_coreController->m_connectionUiController->isConnected(), "Connection should NOT be active");
    }
};

QTEST_MAIN(TestConnection)
#include "testConnection.moc"

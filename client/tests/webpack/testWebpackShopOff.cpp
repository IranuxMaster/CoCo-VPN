#include <QJsonArray>
#include <QJsonDocument>
#include <QTest>
#include <QUuid>

#include "core/controllers/webpack/webpackIntegration.h"
#include "core/controllers/webpack/webpackPurchases.h"
#include "core/controllers/webpack/webpackSession.h"
#include "core/controllers/webpack/webpackStore.h"
#include "fakeNetwork.h"
#include "secureQSettings.h"
#include "ui/controllers/webpack/webpackUiController.h"

using namespace webpack;

// "Buy a server from webpack" is not part of this build (webpackShopPolicy.h). The other webpack tests run the purchase
// code itself, whatever the switch says.
class TestWebpackShopOff : public QObject
{
    Q_OBJECT

private:
    SecureQSettings *m_settings = nullptr;

private slots:
    void initTestCase()
    {
        m_settings = new SecureQSettings("AmneziaVPN-Test-" + QUuid::createUuid().toString(), "amnezia-client", nullptr, false);
    }

    void cleanupTestCase()
    {
        m_settings->clearSettings();
        delete m_settings;
    }

    void entryFollowsTheSwitch()
    {
        // What the app itself constructs: PageSetupWizardConfigSource.qml shows the entry by this property.
        Integration asBuilt(m_settings);
        QVERIFY(!WebpackUiController(&asBuilt, nullptr).property("shopEnabled").toBool());

        Integration on(m_settings, nullptr, true);
        QVERIFY(WebpackUiController(&on, nullptr).property("shopEnabled").toBool());
    }

    void savedPurchaseIsNotFollowed()
    {
        Purchase purchase;
        purchase.id = "p1";
        purchase.orderPublicId = "ord_1";
        purchase.stage = Purchase::Stage::Building;
        m_settings->setValue(keys::purchases,
                             QJsonDocument(QJsonObject { { "purchases", QJsonArray { purchase.toJson() } } }).toJson());
        m_settings->setValue(keys::session, QByteArray("{\"sessionId\":\"ds_1\",\"refreshToken\":\"made-up\"}"));

        FakeNetwork networkOff;
        FakeNetwork networkOn;
        Integration off(m_settings, nullptr, isShopEnabled, &networkOff);
        Integration on(m_settings, nullptr, true, &networkOn);
        QVERIFY(off.session()->isSignedIn());
        QCOMPARE(off.purchases()->purchases().size(), 1);
        emit off.session()->stateChanged();

        // Both would ask after the same pause, and "off" was there first.
        QTRY_VERIFY_WITH_TIMEOUT(!networkOn.seen.isEmpty(), 20000);
        QVERIFY(networkOff.seen.isEmpty());
    }
};

QTEST_MAIN(TestWebpackShopOff)
#include "testWebpackShopOff.moc"

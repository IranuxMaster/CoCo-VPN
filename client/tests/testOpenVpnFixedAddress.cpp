#include <QTest>

#include "core/protocols/openVpnFixedAddress.h"

// OpenVPN on Windows sets the address of its adapter itself, except for profiles that need or choose another way.
class TestOpenVpnFixedAddress : public QObject
{
    Q_OBJECT

private slots:
    void anOrdinaryProfileGetsAFixedAddress()
    {
        const QString config = "client\ndev tun\nproto udp\nremote 192.0.2.1 1194\ndhcp-option DNS 1.1.1.1\n<ca>\nx\n</ca>";
        QCOMPARE(OpenVpnFixedAddress::addTo(config), config + "\nip-win32 netsh\nroute-delay 1 30\n");
    }

    void theProfilesOwnWaitForRoutesStays()
    {
        const QString config = "client\r\ndev tun\r\nroute-delay 7\r\n";
        QCOMPARE(OpenVpnFixedAddress::addTo(config), config + "\nip-win32 netsh\n");
    }

    void aCommentIsNoOption()
    {
        const QString config = "client\ndev tun\n# ip-win32 dynamic\n;route-delay 7\n";
        QCOMPARE(OpenVpnFixedAddress::addTo(config), config + "\nip-win32 netsh\nroute-delay 1 30\n");
    }

    void otherProfilesStayAsTheyAre_data()
    {
        QTest::addColumn<QString>("config");
        QTest::newRow("its own way") << "client\ndev tun\nip-win32 dynamic\n";
        QTest::newRow("with dashes") << "client\ndev tun\n  --ip-win32 adaptive\n";
        QTest::newRow("no address set by OpenVPN") << "client\ndev tun\nifconfig-noexec\n";
        QTest::newRow("time server by DHCP") << "client\ndev tun\ndhcp-option NTP 192.0.2.1\n";
        QTest::newRow("no NetBIOS by DHCP") << "client\ndev tun\ndhcp-option DISABLE-NBT\n";
        QTest::newRow("bridge") << "client\ndev tap\n";
        QTest::newRow("bridge by type") << "client\ndev tunnel\ndev-type tap\n";
        QTest::newRow("no server that sends the address") << "dev tun\nifconfig 10.8.0.2 10.8.0.1\n";
        QTest::newRow("empty") << "";
    }

    void otherProfilesStayAsTheyAre()
    {
        QFETCH(QString, config);
        QCOMPARE(OpenVpnFixedAddress::addTo(config), config);
    }
};

QTEST_GUILESS_MAIN(TestOpenVpnFixedAddress)
#include "testOpenVpnFixedAddress.moc"

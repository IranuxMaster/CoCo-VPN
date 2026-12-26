#include <QJsonArray>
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

    void namesAreAskedInTheTunnelFirst()
    {
        const QString config = "client\ndev tun\ndhcp-option DNS 1.1.1.1\n# block-outside-dns\n";
        QCOMPARE(OpenVpnFixedAddress::askTunnelFirst(config, {}), config + "\nblock-outside-dns\n");
    }

    void theLineDependsOnTheConnection_data()
    {
        QTest::addColumn<QString>("dns");
        QTest::addColumn<QJsonObject>("connection");
        QTest::addColumn<bool>("isAdded");
        const QString named = "dhcp-option DNS 1.1.1.1\n";
        const QJsonObject open { { "killSwitchOption", "false" }, { "splitTunnelType", 0 }, { "allowedDnsServers", QJsonArray() } };
        QJsonObject closed = open;
        closed["killSwitchOption"] = "true";
        QJsonObject allowed = closed;
        allowed["allowedDnsServers"] = QJsonArray { "9.9.9.9" };
        QJsonObject onlySites = closed;
        onlySites["splitTunnelType"] = 1;
        QJsonObject exceptSites = closed;
        exceptSites["splitTunnelType"] = 2;
        QTest::newRow("DNS server named, kill switch off") << named << open << true;
        QTest::newRow("DNS server named, kill switch on") << named << closed << true;
        QTest::newRow("DNS server named, another one allowed") << named << allowed << true;
        QTest::newRow("no DNS server named, kill switch off") << "" << open << false;
        QTest::newRow("no DNS server named, kill switch on") << "" << closed << true;
        QTest::newRow("no DNS server named, another one allowed") << "" << allowed << false;
        QTest::newRow("only listed sites") << named << onlySites << false;
        QTest::newRow("all but listed sites") << named << exceptSites << false;
    }

    void theLineDependsOnTheConnection()
    {
        QFETCH(QString, dns);
        QFETCH(QJsonObject, connection);
        QFETCH(bool, isAdded);
        const QString config = "client\ndev tun\n" + dns;
        QCOMPARE(OpenVpnFixedAddress::askTunnelFirst(config, connection), isAdded ? config + "\nblock-outside-dns\n" : config);
    }

    void aProfileThatDecidesAboutDnsStaysAsItIs_data()
    {
        QTest::addColumn<QString>("config");
        QTest::newRow("has the line") << "client\r\ndhcp-option DNS 1.1.1.1\r\nblock-outside-dns\r\n";
        QTest::newRow("for some systems") << "client\ndhcp-option DNS 1.1.1.1\nsetenv opt block-outside-dns\n";
        QTest::newRow("refuses it from the server") << "client\ndns server 0 address 1.1.1.1\npull-filter ignore \"block-outside-dns\"\n";
        QTest::newRow("names no DNS server") << "client\ndev tun\ndhcp-option DOMAIN example.com\n";
    }

    void aProfileThatDecidesAboutDnsStaysAsItIs()
    {
        QFETCH(QString, config);
        QCOMPARE(OpenVpnFixedAddress::askTunnelFirst(config, {}), config);
    }
};

QTEST_GUILESS_MAIN(TestOpenVpnFixedAddress)
#include "testOpenVpnFixedAddress.moc"

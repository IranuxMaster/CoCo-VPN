#include <QHostAddress>
#include <QTest>

#include "core/utils/localDns.h"
#include "daemon/interfaceconfig.h"

using Dns = QPair<QString, QString>;

// Which DNS servers a connection uses with the kill switch on, and which of them the tunnel leads to.
class TestTunnelDns : public QObject
{
    Q_OBJECT

private slots:
    void replacesServersOnTheLocalNetwork_data()
    {
        QTest::addColumn<Dns>("chosen");
        QTest::addColumn<Dns>("used");
        QTest::newRow("public servers") << Dns("9.9.9.9", "8.8.8.8") << Dns("9.9.9.9", "8.8.8.8");
        QTest::newRow("router first") << Dns("192.168.1.1", "8.8.8.8") << Dns("8.8.8.8", "8.8.8.8");
        QTest::newRow("router second") << Dns("9.9.9.9", "192.168.1.1") << Dns("9.9.9.9", "9.9.9.9");
        QTest::newRow("router only") << Dns("192.168.1.1", "") << Dns("1.1.1.1", "1.0.0.1");
        QTest::newRow("two local servers") << Dns("192.168.1.1", "192.168.1.2") << Dns("1.1.1.1", "1.0.0.1");
        QTest::newRow("allowed by the user") << Dns("192.168.1.3", "192.168.1.1") << Dns("192.168.1.3", "192.168.1.3");
        QTest::newRow("another private network") << Dns("192.168.2.1", "10.8.0.1") << Dns("192.168.2.1", "10.8.0.1");
        QTest::newRow("the app's own server") << Dns("172.29.172.254", "1.0.0.1") << Dns("172.29.172.254", "1.0.0.1");
        QTest::newRow("this computer") << Dns("127.0.0.1", "192.168.1.7") << Dns("127.0.0.1", "192.168.1.7");
        QTest::newRow("local IPv6 server") << Dns("fd00:1::1", "9.9.9.9") << Dns("9.9.9.9", "9.9.9.9");
        QTest::newRow("no servers") << Dns("", "") << Dns("", "");
    }

    void replacesServersOnTheLocalNetwork()
    {
        QFETCH(Dns, chosen);
        QFETCH(Dns, used);
        const QList<localDns::Network> networks { { QHostAddress("192.168.1.7"), 24 },
                                                  { QHostAddress("172.29.160.1"), 20 },
                                                  { QHostAddress("10.8.1.2"), 32 },
                                                  { QHostAddress("192.0.2.1"), 0 },
                                                  { QHostAddress("fd00:1::7"), 64 } };
        QCOMPARE(localDns::withoutLocalServers(chosen, networks, Dns("1.1.1.1", "1.0.0.1"), { "192.168.1.3" }), used);
    }

    // Only these get no route into the tunnel.
    void leavesAllowedLocalServersOutsideTheTunnel()
    {
        const QList<localDns::Network> networks { { QHostAddress("192.168.1.7"), 24 } };
        const QStringList servers { "192.168.1.1", "192.168.1.2", "9.9.9.9", "8.8.8.8" };
        QCOMPARE(localDns::inTunnel(servers, networks, { "192.168.1.1", "9.9.9.9" }),
                 QStringList({ "192.168.1.2", "9.9.9.9", "8.8.8.8" }));
    }

    void knowsWhatTheTunnelLeadsTo_data()
    {
        QTest::addColumn<QStringList>("ranges");
        QTest::addColumn<bool>("isInTunnel");
        QTest::newRow("everything") << QStringList { "0.0.0.0/0", "::/0" } << true;
        QTest::newRow("some sites and the DNS server") << QStringList { "198.51.100.0/24", "9.9.9.9/32" } << true;
        QTest::newRow("a profile with its own ranges") << QStringList { "10.0.0.0/8", "192.168.0.0/16" } << false;
        QTest::newRow("only IPv6") << QStringList { "::/0" } << false;
        QTest::newRow("nothing") << QStringList {} << false;
    }

    void knowsWhatTheTunnelLeadsTo()
    {
        QFETCH(QStringList, ranges);
        QFETCH(bool, isInTunnel);
        InterfaceConfig config;
        for (const QString &range : std::as_const(ranges)) {
            config.m_allowedIPAddressRanges.append(IPAddress(range));
        }
        QCOMPARE(config.isInTunnel(QHostAddress("9.9.9.9")), isInTunnel);
        QVERIFY(!config.isInTunnel(QHostAddress()));
    }
};

QTEST_GUILESS_MAIN(TestTunnelDns)
#include "testTunnelDns.moc"

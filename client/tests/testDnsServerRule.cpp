// Which DNS servers the Windows kill switch allows outside the tunnel (dnsserverrule.h).
#include <QTest>

#include "platforms/windows/daemon/dnsserverrule.h"

class TestDnsServerRule : public QObject
{
    Q_OBJECT

private slots:
    void isReachedWithoutTunnel_data()
    {
        const QStringList all { "0.0.0.0/0", "::/0" };
        QTest::addColumn<QString>("server");
        QTest::addColumn<QStringList>("ranges");
        QTest::addColumn<bool>("expected");
        QTest::newRow("public server") << "1.1.1.1" << all << false;
        QTest::newRow("public IPv6 server") << "2606:4700:4700::1111" << all << false;
        QTest::newRow("server in the tunnel's own network") << "10.8.1.1" << all << false;
        QTest::newRow("the VPN server's own address") << "203.0.113.5" << all << true;
        QTest::newRow("the VPN server's own IPv6 address") << "2001:db8::5" << all << true;
        QTest::newRow("site kept out of the tunnel") << "9.9.9.9" << all << true;
        QTest::newRow("in a range kept out of the tunnel") << "198.51.100.53" << all << true;
        QTest::newRow("home router") << "192.168.1.1" << all << true;
        QTest::newRow("this computer") << "192.168.1.7" << all << true;
        QTest::newRow("this computer, loopback") << "127.0.0.1" << all << true;
        QTest::newRow("outside the ranges") << "1.1.1.1" << QStringList { "10.0.0.0/8" } << true;
        QTest::newRow("inside narrow ranges") << "10.20.0.1" << QStringList { "10.0.0.0/8" } << false;
    }

    void isReachedWithoutTunnel()
    {
        QFETCH(QString, server);
        QFETCH(QStringList, ranges);
        QFETCH(bool, expected);
        InterfaceConfig config;
        config.m_serverIpv4AddrIn = "203.0.113.5";
        config.m_serverIpv6AddrIn = "2001:db8::5";
        config.m_excludedAddresses = QStringList { "9.9.9.9", "198.51.100.0/24", "" };
        for (const QString &range : ranges) {
            config.m_allowedIPAddressRanges.append(IPAddress(range));
        }
        const QList<DnsServerRule::Address> own { { QHostAddress("192.168.1.7"), 24, false },
                                                  { QHostAddress("fe80::7"), 64, false },
                                                  { QHostAddress("10.8.1.2"), 24, true } };
        QCOMPARE(DnsServerRule::isReachedWithoutTunnel(QHostAddress(server), config, own), expected);
    }
};

QTEST_APPLESS_MAIN(TestDnsServerRule)
#include "testDnsServerRule.moc"

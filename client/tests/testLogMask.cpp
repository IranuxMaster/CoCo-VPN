#include <QTest>

#include "../../common/logger/logMask.h"

class TestLogMask : public QObject
{
    Q_OBJECT

private slots:
    void masksAccessData_data()
    {
        QTest::addColumn<QString>("text");
        QTest::addColumn<QString>("expected");

        QTest::newRow("uuid") << "invalid user 11111111-2222-3333-4444-555555555555." << "invalid user ***.";
        QTest::newRow("proxy login") << "proxy \"socks5://user:pa+ss@127.0.0.1:1080\" failed"
                                     << "proxy \"socks5://***@127.0.0.1:1080\" failed";
        QTest::newRow("share link") << "bad link vless://id@host:443?pbk=abc#name end" << "bad link vless://*** end";
        QTest::newRow("app link") << "vpn://AAAAAA_BBBB-CC" << "vpn://***";
        QTest::newRow("wireguard key") << "key AAAAAAAAAA/BBBBBBBBBB+CCCCCCCCCC/DDDDDDDDDD=, end" << "key ***, end";
        QTest::newRow("url-safe key") << "invalid \"password\": AAAAAAAAAA-BBBBBBBBBB_CCCCCCCCCC-DDDDDDDDDD"
                                      << "invalid \"password\": ***";
        QTest::newRow("hex key") << "secret=0123456789abcdef0123456789abcdef" << "secret=***";
    }

    void masksAccessData()
    {
        QFETCH(QString, text);
        QFETCH(QString, expected);
        QCOMPARE(logMask::maskAccessData(text), expected);
    }

    void keepsOtherText_data()
    {
        QTest::addColumn<QString>("text");

        QTest::newRow("tun2socks start") << "[STACK] tun://tun2 <-> socks5://127.0.0.1:1080";
        QTest::newRow("address") << "dial tcp 203.0.113.7:443: i/o timeout";
        QTest::newRow("path") << "open C:\\Program Files\\CoCoVPN\\xray\\geosite.dat: file not found";
        QTest::newRow("module path") << "infra/conf/serial: failed to parse json config > unexpected end of JSON input";
        QTest::newRow("persian") << QString::fromUtf8("اتصال برقرار نشد");
        QTest::newRow("empty") << "";
    }

    void keepsOtherText()
    {
        QFETCH(QString, text);
        QCOMPARE(logMask::maskAccessData(text), text);
    }
};

QTEST_APPLESS_MAIN(TestLogMask)
#include "testLogMask.moc"

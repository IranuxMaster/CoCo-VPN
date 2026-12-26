#include <QTest>
#include <QtEndian>

#include "core/utils/tunnelSettings.h"

class TestTunnelSettings : public QObject
{
    Q_OBJECT

private:
    // 32 zero bytes, not a key of anything
    const QString m_key = QString::fromLatin1(QByteArray(32, '\0').toBase64());
    const QString m_settings = QStringLiteral("[Interface]\nPrivateKey = ") + m_key
            + QStringLiteral("\nMTU = 1280\n# \u0633\u0631\u0648\u0631\n");

private slots:
    void settingsArriveUnchanged()
    {
        // The reader sees whole memory pages, with zeros after the end.
        QCOMPARE(tunnelSettings::unpack(tunnelSettings::pack(m_settings) + QByteArray(4096, '\0')), m_settings);
    }

    void unusableSettingsAreRefused()
    {
        QVERIFY(tunnelSettings::pack(QString()).isEmpty());
        QVERIFY(tunnelSettings::pack(QStringLiteral("MTU = 1280")).isEmpty());
        QVERIFY(tunnelSettings::pack(m_settings + QString(tunnelSettings::maxSize, 'a')).isEmpty());
    }

    void unusableKeysAreRefused()
    {
        const QString start = QStringLiteral("[Interface]\nPrivateKey = ");
        QVERIFY(tunnelSettings::pack(QStringLiteral("[Interface]\nMTU = 1280")).isEmpty());
        QVERIFY(tunnelSettings::pack(start + "AAAA\n").isEmpty());
        QVERIFY(tunnelSettings::pack(start + "?" + m_key.mid(1)).isEmpty());
        QVERIFY(tunnelSettings::pack(start + m_key.chopped(1)).isEmpty());
        QVERIFY(!tunnelSettings::pack(start + m_key + " # a comment\n").isEmpty());
        QVERIFY(tunnelSettings::pack(m_settings + "HeaderProtectionKey = AAAA\n").isEmpty());
        QVERIFY(!tunnelSettings::pack(m_settings + "HeaderProtectionKey = " + m_key + "\n").isEmpty());
    }

    void damagedDataIsRefused()
    {
        const QByteArray data = tunnelSettings::pack(m_settings);
        QVERIFY(tunnelSettings::unpack(QByteArray()).isEmpty());
        QVERIFY(tunnelSettings::unpack(data.first(6)).isEmpty());
        QVERIFY(tunnelSettings::unpack(data.chopped(1)).isEmpty());
        QVERIFY(tunnelSettings::unpack("X" + data.sliced(1)).isEmpty());

        QByteArray tooLong = data;
        qToLittleEndian<quint32>(0xffffffff, tooLong.data() + 4);
        QVERIFY(tunnelSettings::unpack(tooLong).isEmpty());
    }

    void eachStartHasItsOwnId()
    {
        const QString id = tunnelSettings::createId();
        QVERIFY(tunnelSettings::isValidId(id));
        QVERIFY(id != tunnelSettings::createId());
    }

    void otherIdsAreRefused()
    {
        const QString id(32, 'a');
        QVERIFY(tunnelSettings::isValidId(id));
        QVERIFY(!tunnelSettings::isValidId(QString()));
        QVERIFY(!tunnelSettings::isValidId(id + 'a'));
        QVERIFY(!tunnelSettings::isValidId(id.first(31) + 'A'));
        QVERIFY(!tunnelSettings::isValidId(id.first(31) + '\\'));
    }

    void serviceCommand()
    {
        QCOMPARE(tunnelSettings::serviceCommand("C:/Program Files/a.exe", "0123"),
                 QStringLiteral("\"C:/Program Files/a.exe\" tunneldaemon 0123"));
    }
};

QTEST_GUILESS_MAIN(TestTunnelSettings)
#include "testTunnelSettings.moc"

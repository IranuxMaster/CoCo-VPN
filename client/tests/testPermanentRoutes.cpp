// Which routes count as permanent by the lists of "netsh interface ipv4 show route" (permanentroutes.h).
#include <QTest>

#include "permanentroutes.h"

class TestPermanentRoutes : public QObject
{
    Q_OBJECT

private slots:
    void names_data()
    {
        const QString english = "\r\nPublish  Type      Met  Prefix                    Idx  Gateway/Interface Name\r\n"
                                "-------  --------  ---  ------------------------  ---  ------------------------\r\n"
                                "No       Manual    1    110.0.0.0/8                12  10.8.0.200\r\n"
                                "No       Manual    1    198.51.100.7/32            12  10.8.0.200\r\n";
        // Right-to-left: other words and order, and direction marks directly at the addresses
        const QString persian = QString::fromUtf8("\r\nدروازه  شماره  پیشوند  متریک  نوع  انتشار\r\n")
                + QChar(0x200E) + "10.8.0.200" + QChar(0x200F) + "  12  " + QChar(0x202A) + "198.51.100.7/32" + QChar(0x202C)
                + QString::fromUtf8("  ۱  دستی  خیر\r\n");
        QTest::addColumn<QString>("answer");
        QTest::addColumn<QString>("prefix");
        QTest::addColumn<bool>("expected");
        QTest::newRow("English") << english << "198.51.100.7/32" << true;
        QTest::newRow("English, not in the list") << english << "0.0.0.0/1" << false;
        QTest::newRow("Persian with direction marks") << persian << "198.51.100.7/32" << true;
        QTest::newRow("Persian, not in the list") << persian << "0.0.0.0/1" << false;
        QTest::newRow("Persian, read byte by byte") << QString::fromLatin1(persian.toUtf8()) << "198.51.100.7/32" << true;
        QTest::newRow("prefix first, no spaces") << "198.51.100.7/32;10.8.0.200;12" << "198.51.100.7/32" << true;
        QTest::newRow("end of a longer address") << english << "10.0.0.0/8" << false;
        QTest::newRow("after another number and a dot") << "1.10.0.0.0/8" << "10.0.0.0/8" << false;
        QTest::newRow("start of a longer length") << "0.0.0.0/16" << "0.0.0.0/1" << false;
        QTest::newRow("a dot is only a dot") << "10.0.010/8" << "10.0.0.0/8" << false;
        QTest::newRow("no permanent routes") << "\r\n" << "0.0.0.0/1" << false;
    }

    void names()
    {
        QFETCH(QString, answer);
        QFETCH(QString, prefix);
        QTEST(PermanentRoutes::names(answer, prefix), "expected");
    }

    // An empty permanent list is an answer only when the active one names the route in our form.
    void emptyPermanentList()
    {
        const QString active = "No       Manual    1    0.0.0.0/1                  12  10.8.0.1\r\n";
        QCOMPARE(PermanentRoutes::ask(active, "\r\n", "0.0.0.0/1"), PermanentRoutes::Answer::NotPermanent);
        QCOMPARE(PermanentRoutes::ask(active, active, "0.0.0.0/1"), PermanentRoutes::Answer::Permanent);
    }

    void prefixInAnotherForm()
    {
        const QString other = "No       Manual    1    0.0.0.0 128.0.0.0          12  10.8.0.1\r\n";
        QCOMPARE(PermanentRoutes::ask(other, "\r\n", "0.0.0.0/1"), PermanentRoutes::Answer::Unknown);
        QCOMPARE(PermanentRoutes::ask(other, other, "0.0.0.0/1"), PermanentRoutes::Answer::Unknown);
        QCOMPARE(PermanentRoutes::ask("", "", "0.0.0.0/1"), PermanentRoutes::Answer::Unknown);
    }
};

QTEST_APPLESS_MAIN(TestPermanentRoutes)
#include "testPermanentRoutes.moc"

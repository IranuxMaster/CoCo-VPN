#include <QFile>
#include <QFileInfo>
#include <QStandardPaths>
#include <QTest>

#include "logger.h"

class TestOldLog : public QObject
{
    Q_OBJECT

private slots:
    void initTestCase()
    {
        QStandardPaths::setTestModeEnabled(true);
        QDir(QFileInfo(Logger::userLogsFilePath()).path()).removeRecursively();
    }

    void removesTheOldLogOnce()
    {
        writeLog("old");
        Logger::removeOldLog(false);
        QVERIFY(!QFile::exists(Logger::userLogsFilePath()));

        writeLog("new");
        Logger::removeOldLog(false);
        QVERIFY(QFile::exists(Logger::userLogsFilePath()));
    }

private:
    void writeLog(const QByteArray &text)
    {
        const QString path = Logger::userLogsFilePath();
        QVERIFY(QDir().mkpath(QFileInfo(path).path()));
        QFile file(path);
        QVERIFY(file.open(QIODevice::WriteOnly));
        file.write(text);
    }
};

QTEST_APPLESS_MAIN(TestOldLog)
#include "testOldLog.moc"

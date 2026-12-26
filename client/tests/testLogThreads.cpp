#include <QFile>
#include <QFileInfo>
#include <QRegularExpression>
#include <QStandardPaths>
#include <QTest>
#include <QThread>

#include <algorithm>
#include <memory>
#include <vector>

#include "logger.h"

namespace
{
    constexpr int threadCount = 4;
    constexpr int linesPerThread = 1000;
}

class TestLogThreads : public QObject
{
    Q_OBJECT

private slots:
    void initTestCase()
    {
        QStandardPaths::setTestModeEnabled(true);
        QDir(QFileInfo(Logger::userLogsFilePath()).path()).removeRecursively();
        QVERIFY(Logger::init(false));
    }

    void keepsEveryLineWhole()
    {
        Logger::clearLogs(false);
        writeFromThreads([] {});
        const QList<QByteArray> lines = readLines();
        QCOMPARE(lines.size(), threadCount * linesPerThread);
        QCOMPARE(countWholeLines(lines), lines.size());
    }

    void clearsWhileOthersWrite()
    {
        writeFromThreads([] {
            for (int i = 0; i < 50; ++i) {
                Logger::clearLogs(false);
                QThread::usleep(200);
            }
        });
        const QList<QByteArray> lines = readLines();
        QCOMPARE(countWholeLines(lines), lines.size());
    }

    void cleanupTestCase()
    {
        Logger::deInit();
    }

private:
    template<typename Function> static void writeFromThreads(Function meanwhile)
    {
        std::vector<std::unique_ptr<QThread>> threads;
        for (int t = 0; t < threadCount; ++t) {
            threads.emplace_back(QThread::create([t] {
                Logger logger(QString("writer%1").arg(t));
                for (int i = 0; i < linesPerThread; ++i) {
                    logger.info() << QString(20 + i % 200, QChar('a' + t));
                }
            }));
            threads.back()->start();
        }
        meanwhile();
        for (const auto &thread : threads) {
            thread->wait();
        }
    }

    static QList<QByteArray> readLines()
    {
        QFile file(Logger::userLogsFilePath());
        if (!file.open(QIODevice::ReadOnly | QIODevice::Text)) {
            return {};
        }
        QList<QByteArray> lines = file.readAll().split('\n');
        lines.removeAll(QByteArray());
        return lines;
    }

    static int countWholeLines(const QList<QByteArray> &lines)
    {
        // The writer's number and its letter belong together.
        static const QRegularExpression whole(R"(^\[[^\]]+\] \[INFO\] .*writer(?:0 : a+|1 : b+|2 : c+|3 : d+)$)");
        return static_cast<int>(std::count_if(lines.cbegin(), lines.cend(), [](const QByteArray &line) {
            return whole.match(QString::fromUtf8(line)).hasMatch();
        }));
    }
};

QTEST_APPLESS_MAIN(TestLogThreads)
#include "testLogThreads.moc"

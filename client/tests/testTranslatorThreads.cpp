#include <QTest>
#include <QThread>
#include <QUuid>

#include <atomic>
#include <memory>
#include <vector>

#include "core/utils/errorStrings.h"
#include "secureQSettings.h"
#include "utils/testCoreController.h"
#include "vpnConnection.h"

using namespace amnezia;

namespace
{
    constexpr int threadCount = 4;
    constexpr int textsPerThread = 50000;
}

// The connection has its own thread, and both it and the window make the text of an error.
class TestTranslatorThreads : public QObject
{
    Q_OBJECT

private slots:
    void everyTextIsPersian()
    {
        SecureQSettings settings("AmneziaVPN-Test-" + QUuid::createUuid().toString(), "amnezia-client", nullptr, false);
        TestCoreController coreController(QSharedPointer<VpnConnection>::create(nullptr, nullptr), &settings, nullptr);
        coreController.m_languageUiController->changeLanguage(LanguageSettings::AvailableLanguageEnum::Persian);

        const QString persian = errorString(ErrorCode::XrayExecutableCrashed);
        QVERIFY(persian.contains(QStringLiteral("راه‌اندازی نشد")));

        std::atomic_int wrongTexts = 0;
        std::vector<std::unique_ptr<QThread>> threads;
        for (int t = 0; t < threadCount; ++t) {
            threads.emplace_back(QThread::create([&] {
                for (int i = 0; i < textsPerThread; ++i) {
                    if (errorString(ErrorCode::XrayExecutableCrashed) != persian) {
                        ++wrongTexts;
                    }
                }
            }));
            threads.back()->start();
        }
        for (const auto &thread : threads) {
            thread->wait();
        }
        settings.clearSettings();
        QCOMPARE(wrongTexts.load(), 0);
    }
};

QTEST_MAIN(TestTranslatorThreads)
#include "testTranslatorThreads.moc"

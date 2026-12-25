#include <QHostAddress>
#include <QProcess>
#include <QProcessEnvironment>
#include <QSignalSpy>
#include <QStandardPaths>
#include <QTcpServer>
#include <QTcpSocket>
#include <QTemporaryDir>
#include <QTest>
#include <QtConcurrent>

#include "core/utils/selfhosted/sshClient.h"
#include "core/utils/selfhosted/sshHostKey.h"
#include "core/utils/selfhosted/sshTrustStore.h"
#include "secureQSettings.h"

using sshHostKey::Decision;
using sshHostKey::Entry;

namespace
{
    const QString keyA(43, QLatin1Char('A'));
    const QString keyB(43, QLatin1Char('B'));

    // The system's programs have to use the system's OpenSSL, not the one LD_LIBRARY_PATH may give this test.
    QProcessEnvironment systemProgramEnvironment()
    {
        QProcessEnvironment environment = QProcessEnvironment::systemEnvironment();
        environment.remove("LD_LIBRARY_PATH");
        return environment;
    }

    // A private sshd on localhost with its own host keys and one accepted user key.
    class LocalSshd
    {
    public:
        static bool isAvailable() { return !sshdPath().isEmpty() && !QStandardPaths::findExecutable("ssh-keygen").isEmpty(); }

        LocalSshd() { makeKey(QStringLiteral("user"), QStringLiteral("ed25519")); }
        ~LocalSshd() { stop(); }

        void makeKey(const QString &name, const QString &type)
        {
            QFile::remove(path(name));
            QFile::remove(path(name) + ".pub");
            QProcess keygen;
            keygen.setProcessEnvironment(systemProgramEnvironment());
            keygen.start("ssh-keygen", { "-q", "-t", type, "-N", "", "-f", path(name) });
            keygen.waitForFinished();
            if (name == QLatin1String("user")) {
                QFile::remove(path("authorized_keys"));
                QFile::copy(path("user.pub"), path("authorized_keys"));
            }
        }

        bool start(const QStringList &hostKeys)
        {
            stop();
            if (port == 0) {
                QTcpServer probe;
                probe.listen(QHostAddress::LocalHost);
                port = probe.serverPort();
            }
            QFile config(path("sshd_config"));
            if (!config.open(QIODevice::WriteOnly)) {
                return false;
            }
            config.write(QString("Port %1\nListenAddress 127.0.0.1\nPidFile none\nStrictModes no\nUsePAM no\nLogLevel DEBUG1\n"
                                 "PasswordAuthentication yes\nPermitRootLogin yes\nAuthorizedKeysFile %2\n")
                                 .arg(QString::number(port), path("authorized_keys")).toUtf8());
            for (const QString &key : hostKeys) {
                config.write(QString("HostKey %1\n").arg(path(key)).toUtf8());
            }
            config.close();

            m_process.setProcessEnvironment(systemProgramEnvironment());
            m_process.setProcessChannelMode(QProcess::MergedChannels);
            m_process.start(sshdPath(), { "-D", "-e", "-f", path("sshd_config") });
            if (!m_process.waitForStarted()) {
                return false;
            }
            for (int i = 0; i < 100; ++i) {
                QTcpSocket socket;
                socket.connectToHost(QHostAddress::LocalHost, port);
                if (socket.waitForConnected(100)) {
                    socket.abort();
                    QTest::qWait(100);
                    m_process.readAll();
                    return true;
                }
                QTest::qWait(50);
            }
            return false;
        }

        void stop()
        {
            if (m_process.state() != QProcess::NotRunning) {
                m_process.kill();
                m_process.waitForFinished();
            }
        }

        // True when a client has tried to sign in since the last call.
        bool sawSignInAttempt()
        {
            QTest::qWait(300);
            return m_process.readAll().contains("userauth-request");
        }

        ServerCredentials credentials() const
        {
            ServerCredentials result;
            result.hostName = QStringLiteral("127.0.0.1");
            result.port = port;
            result.userName = qEnvironmentVariable("USER", QStringLiteral("root"));
            QFile key(path("user"));
            if (key.open(QIODevice::ReadOnly)) {
                result.secretData = QString::fromLatin1(key.readAll());
            }
            return result;
        }

        QString path(const QString &name) const { return m_dir.filePath(name); }

        quint16 port = 0;

    private:
        static QString sshdPath() { return QStandardPaths::findExecutable("sshd", { "/usr/sbin", "/usr/local/sbin", "/usr/bin" }); }

        QTemporaryDir m_dir;
        QProcess m_process;
    };

    amnezia::ErrorCode connectOnce(const ServerCredentials &credentials)
    {
        libssh::Client client;
        const amnezia::ErrorCode errorCode = client.connectToHost(credentials);
        client.disconnectFromHost();
        return errorCode;
    }
} // namespace

class TestSshHostKeyTrust : public QObject
{
    Q_OBJECT

    static bool confirm(SshTrustStore &store, const ServerCredentials &credentials)
    {
        const QString hostPort = sshHostKey::hostPortKey(credentials.hostName, credentials.port);
        const auto pending = store.pending(hostPort);
        return pending && store.accept(hostPort, pending->sha256);
    }

private slots:
    void cleanup() { SshTrustStore::setInstance(nullptr); }

    void decides_data()
    {
        QTest::addColumn<QString>("carriedPin");
        QTest::addColumn<QString>("trusted");
        QTest::addColumn<QString>("presented");
        QTest::addColumn<int>("expected");

        QTest::newRow("first contact") << "" << "" << keyA << int(Decision::Unknown);
        QTest::newRow("confirmed key") << "" << keyA << keyA << int(Decision::Accept);
        QTest::newRow("changed key") << "" << keyA << keyB << int(Decision::Changed);
        QTest::newRow("malformed stored key") << "" << "abc" << keyA << int(Decision::Unknown);
        QTest::newRow("carried pin") << "SHA256:" + keyA + "=" << "" << keyA << int(Decision::Accept);
        QTest::newRow("carried pin wins over a confirmed key") << keyA << keyB << keyB << int(Decision::CarriedMismatch);
        QTest::newRow("malformed carried pin") << "SHA256:" << keyA << keyA << int(Decision::CarriedMismatch);
        QTest::newRow("blank carried pin") << " " << keyA << keyA << int(Decision::CarriedMismatch);
        QTest::newRow("unreadable key") << "" << keyA << "" << int(Decision::NoKey);
        QTest::newRow("unreadable key, malformed pin") << "SHA256:" << "" << "" << int(Decision::NoKey);
    }

    void decides()
    {
        QFETCH(QString, carriedPin);
        QFETCH(QString, trusted);
        QFETCH(QString, presented);
        QFETCH(int, expected);
        const auto entry = trusted.isEmpty() ? std::nullopt : std::make_optional(Entry { trusted, "ssh-ed25519" });
        QCOMPARE(int(sshHostKey::decide(carriedPin, entry, Entry { presented, "ssh-ed25519" })), expected);
    }

    void namesServers()
    {
        QCOMPARE(sshHostKey::hostPortKey("Example.COM.", 0), QStringLiteral("[example.com]:22"));
        QCOMPARE(sshHostKey::hostPortKey("1.2.3.4", 2222), QStringLiteral("[1.2.3.4]:2222"));
        QCOMPARE(sshHostKey::hostPortKey("[2001:DB8:0::1]", 22), QStringLiteral("[2001:db8::1]:22"));
        QCOMPARE(sshHostKey::hostPortKey("2001:db8::1", 22), QStringLiteral("[2001:db8::1]:22"));
    }

    void parsesHostInput_data()
    {
        QTest::addColumn<QString>("text");
        QTest::addColumn<bool>("isValid");
        QTest::addColumn<QString>("host");
        QTest::addColumn<int>("port");

        QTest::newRow("host") << " 1.2.3.4 " << true << "1.2.3.4" << 22;
        QTest::newRow("host and port") << "1.2.3.4:2222" << true << "1.2.3.4" << 2222;
        QTest::newRow("bare v6") << "2001:db8::1" << true << "2001:db8::1" << 22;
        QTest::newRow("v6") << "[2001:db8::1]" << true << "2001:db8::1" << 22;
        QTest::newRow("v6 and port") << "[2001:db8::1]:2222" << true << "2001:db8::1" << 2222;
        QTest::newRow("port out of range") << "1.2.3.4:70000" << false << "" << 0;
        QTest::newRow("port zero") << "1.2.3.4:0" << false << "" << 0;
        QTest::newRow("no port after the colon") << "1.2.3.4:" << false << "" << 0;
        QTest::newRow("no host") << ":22" << false << "" << 0;
        QTest::newRow("open bracket") << "[2001:db8::1" << false << "" << 0;
        QTest::newRow("empty") << "" << false << "" << 0;
    }

    void parsesHostInput()
    {
        QFETCH(QString, text);
        QFETCH(bool, isValid);
        QFETCH(QString, host);
        QFETCH(int, port);
        QString parsedHost;
        int parsedPort = 0;
        QCOMPARE(sshHostKey::parseHostInput(text, parsedHost, parsedPort), isValid);
        QCOMPARE(parsedHost, host);
        QCOMPARE(parsedPort, port);
    }

    void offersTheKnownKeyTypeFirst()
    {
        QVERIFY(sshHostKey::hostKeyAlgorithmsFor(QString()).startsWith("ssh-ed25519,"));
        QVERIFY(sshHostKey::hostKeyAlgorithmsFor("ssh-rsa").startsWith("rsa-sha2-512,rsa-sha2-256,"));
        QVERIFY(sshHostKey::hostKeyAlgorithmsFor("ecdsa-sha2-nistp256").startsWith("ecdsa-sha2-nistp256,"));
        QCOMPARE(sshHostKey::hostKeyAlgorithmsFor("nonsense"), sshHostKey::hostKeyAlgorithmsFor(QString()));
        QCOMPARE(sshHostKey::hostKeyAlgorithmsFor("ssh-rsa").count(','), 5);
    }

    void acceptsOnlyTheKeyThatWasShown()
    {
        SshTrustStore store(nullptr);
        const QString server = sshHostKey::hostPortKey("1.2.3.4", 22);
        QVERIFY(!store.accept(server, keyA));
        store.report(server, Entry { keyA, "ssh-ed25519" });
        QVERIFY(!store.trusted(server));
        store.report(server, Entry { keyB, "ssh-ed25519" });
        QVERIFY(!store.accept(server, keyA));
        QVERIFY(!store.trusted(server));
        QVERIFY(store.accept(server, keyB));
        QCOMPARE(store.trusted(server)->sha256, keyB);
        QVERIFY(!store.pending(server));
        store.report(server, Entry { "abc", "ssh-ed25519" });
        QVERIFY(!store.pending(server));
    }

    void keepsKeysAcrossRestartAndBackup()
    {
        const QString server = sshHostKey::hostPortKey("1.2.3.4", 22);
        SecureQSettings settings("CoCoTest", "ssh-trust", nullptr, false);
        settings.clearSettings();
        {
            SshTrustStore store(&settings);
            store.report(server, Entry { keyA, "ssh-rsa" });
            QVERIFY(store.accept(server, keyA));
        }
        SshTrustStore restarted(&settings);
        QVERIFY(restarted.trusted(server));
        QCOMPARE(restarted.trusted(server)->sha256, keyA);
        QCOMPARE(restarted.trusted(server)->keyType, QStringLiteral("ssh-rsa"));

        const QByteArray backup = settings.backupAppConfig();
        settings.clearSettings();
        restarted.reload();
        QVERIFY(!restarted.trusted(server));
        QVERIFY(settings.restoreAppConfig(backup));
        restarted.reload();
        QVERIFY(restarted.trusted(server));
        QCOMPARE(restarted.trusted(server)->sha256, keyA);

        settings.setValue("Servers/sshKnownHosts", QStringLiteral("not json"));
        restarted.reload();
        QVERIFY(!restarted.trusted(server));
        settings.clearSettings();
    }

    void isUsableFromManyThreads()
    {
        SshTrustStore store(nullptr);
        QList<QFuture<void>> workers;
        for (int worker = 0; worker < 8; ++worker) {
            workers << QtConcurrent::run([&store, worker]() {
                for (int i = 0; i < 2000; ++i) {
                    const QString server = sshHostKey::hostPortKey("host", 1 + (i + worker) % 50);
                    store.report(server, Entry { keyA, "ssh-ed25519" });
                    store.trusted(server);
                    store.pending(server);
                }
            });
        }
        for (int i = 0; i < 2000; ++i) {
            store.accept(sshHostKey::hostPortKey("host", 1 + i % 50), keyA);
        }
        for (auto &worker : workers) {
            worker.waitForFinished();
        }
        for (int port = 1; port <= 50; ++port) {
            const auto entry = store.trusted(sshHostKey::hostPortKey("host", port));
            QVERIFY(!entry || entry->sha256 == keyA);
        }
    }

    void asksBeforeSigningInAndStopsOnAChange()
    {
        if (!LocalSshd::isAvailable()) {
            QSKIP("sshd or ssh-keygen not installed");
        }
        LocalSshd sshd;
        sshd.makeKey("host", "ed25519");
        QVERIFY(sshd.start({ "host" }));
        const ServerCredentials credentials = sshd.credentials();

        // Without a store nothing is trusted.
        QCOMPARE(connectOnce(credentials), ErrorCode::SshHostKeyUnknownError);

        SshTrustStore store(nullptr);
        SshTrustStore::setInstance(&store);
        QSignalSpy questions(&store, &SshTrustStore::decisionNeeded);
        QCOMPARE(connectOnce(credentials), ErrorCode::SshHostKeyUnknownError);
        QCOMPARE(questions.count(), 1);
        ServerCredentials withPassword = credentials;
        withPassword.secretData = "a password";
        QCOMPARE(connectOnce(withPassword), ErrorCode::SshHostKeyUnknownError);
        QVERIFY(!sshd.sawSignInAttempt());

        QVERIFY(confirm(store, credentials));
        QCOMPARE(connectOnce(credentials), ErrorCode::NoError);
        QVERIFY(sshd.sawSignInAttempt());

        // The same from a worker thread, as batch accounts do.
        QFuture<ErrorCode> worker = QtConcurrent::run([credentials]() { return connectOnce(credentials); });
        QTRY_VERIFY(worker.isFinished());
        QCOMPARE(worker.result(), ErrorCode::NoError);
        sshd.sawSignInAttempt();

        // Reinstalled server, or someone in the middle.
        sshd.makeKey("host", "ed25519");
        QVERIFY(sshd.start({ "host" }));
        QCOMPARE(connectOnce(credentials), ErrorCode::SshHostKeyChangedError);
        QCOMPARE(connectOnce(withPassword), ErrorCode::SshHostKeyChangedError);
        QVERIFY(!sshd.sawSignInAttempt());
        QVERIFY(confirm(store, credentials));
        QCOMPARE(connectOnce(credentials), ErrorCode::NoError);

        // Reinstalled with another type of key only: still a question, not a dead end.
        sshd.makeKey("host", "ecdsa");
        QVERIFY(sshd.start({ "host" }));
        QCOMPARE(connectOnce(credentials), ErrorCode::SshHostKeyChangedError);
        QVERIFY(confirm(store, credentials));
        QCOMPARE(connectOnce(credentials), ErrorCode::NoError);
    }

    void aCarriedPinIsTheOnlyAuthority()
    {
        if (!LocalSshd::isAvailable()) {
            QSKIP("sshd or ssh-keygen not installed");
        }
        LocalSshd sshd;
        sshd.makeKey("host", "ed25519");
        QVERIFY(sshd.start({ "host" }));
        SshTrustStore store(nullptr);
        SshTrustStore::setInstance(&store);

        ServerCredentials credentials = sshd.credentials();
        QCOMPARE(connectOnce(credentials), ErrorCode::SshHostKeyUnknownError);
        const QString presented = store.pending(sshHostKey::hostPortKey(credentials.hostName, credentials.port))->sha256;
        QVERIFY(confirm(store, credentials));

        credentials.hostKeySha256 = "SHA256:" + keyA;
        QCOMPARE(connectOnce(credentials), ErrorCode::SshHostKeyMismatchError);
        QVERIFY(!sshd.sawSignInAttempt());
        credentials.hostKeySha256 = "SHA256:" + presented;
        QCOMPARE(connectOnce(credentials), ErrorCode::NoError);
    }

    void aNewKeyTypeOnTheServerIsNotAChange()
    {
        if (!LocalSshd::isAvailable()) {
            QSKIP("sshd or ssh-keygen not installed");
        }
        LocalSshd sshd;
        sshd.makeKey("rsa", "rsa");
        sshd.makeKey("ed", "ed25519");
        QVERIFY(sshd.start({ "rsa" }));
        SshTrustStore store(nullptr);
        SshTrustStore::setInstance(&store);
        const ServerCredentials credentials = sshd.credentials();
        QCOMPARE(connectOnce(credentials), ErrorCode::SshHostKeyUnknownError);
        QVERIFY(confirm(store, credentials));

        QVERIFY(sshd.start({ "rsa", "ed" }));
        QCOMPARE(connectOnce(credentials), ErrorCode::NoError);
    }
};

QTEST_GUILESS_MAIN(TestSshHostKeyTrust)
#include "testSshHostKeyTrust.moc"

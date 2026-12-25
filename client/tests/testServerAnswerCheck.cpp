#include <QElapsedTimer>
#include <QJsonArray>
#include <QJsonDocument>
#include <QSignalSpy>
#include <QTcpServer>
#include <QTcpSocket>
#include <QTest>
#include <QTimer>

#include <algorithm>
#include <functional>

#include "core/protocols/serverAnswerCheck.h"

using Target = ServerAnswerCheck::Target;
using Greeting = ServerAnswerCheck::Target::Greeting;

// Stands in for XRay's local port. Like XRay it reports success for every connection at once; what comes after that
// depends on the server far away, which is what the tests choose.
class FakeXray : public QTcpServer
{
public:
    static constexpr auto user = "tester";
    static constexpr auto password = "secret";

    QStringList hosts; // "host:port" of every accepted connection
    QByteArray received;
    int signIns = 0;
    int refusedSignIns = 0;
    int connections = 0;
    int mostConnections = 0;
    std::function<void(QTcpSocket *, const QString &host)> onGreeting = [](QTcpSocket *, const QString &) { };

    FakeXray()
    {
        listen(QHostAddress::LocalHost);
        connect(this, &QTcpServer::newConnection, this, [this]() {
            while (QTcpSocket *socket = nextPendingConnection()) {
                mostConnections = std::max(mostConnections, ++connections);
                connect(socket, &QTcpSocket::disconnected, this, [this, socket]() {
                    --connections;
                    socket->deleteLater();
                });
                connect(socket, &QTcpSocket::readyRead, this, [this, socket]() { read(socket); });
            }
        });
    }

    ServerAnswerCheck::LocalProxy proxy() const { return { serverPort(), user, password }; }

private:
    void read(QTcpSocket *socket)
    {
        QByteArray data = socket->property("data").toByteArray() + socket->readAll();
        int step = socket->property("step").toInt();
        if (step == 0 && data.size() >= 2 && data.size() >= 2 + data.at(1)) {
            data.remove(0, 2 + data.at(1));
            socket->write(QByteArray::fromHex("0502")); // a name and a password are wanted
            ++step;
        }
        if (step == 1 && data.size() >= 2 && data.size() >= 3 + data.at(1)) {
            const int nameLength = data.at(1);
            const int passwordLength = data.at(2 + nameLength);
            if (data.size() >= 3 + nameLength + passwordLength) {
                const bool isKnown = data.mid(2, nameLength) == user && data.mid(3 + nameLength, passwordLength) == password;
                ++(isKnown ? signIns : refusedSignIns);
                socket->write(QByteArray::fromHex(isKnown ? "0100" : "0101"));
                data.remove(0, 3 + nameLength + passwordLength);
                ++step;
            }
        }
        if (step == 2 && data.size() >= 5) {
            const bool isName = data.at(3) == 3;
            const int length = isName ? data.at(4) : 4;
            const int start = isName ? 5 : 4;
            if (data.size() >= start + length + 2) {
                const QByteArray address = data.mid(start, length);
                const QString host = isName ? QString::fromLatin1(address)
                                            : QStringLiteral("%1.%2.%3.%4")
                                                      .arg(quint8(address[0])).arg(quint8(address[1]))
                                                      .arg(quint8(address[2])).arg(quint8(address[3]));
                const int port = quint8(data[start + length]) * 256 + quint8(data[start + length + 1]);
                hosts.append(QStringLiteral("%1:%2").arg(host).arg(port));
                socket->setProperty("host", hosts.last());
                socket->write(QByteArray::fromHex("05000001000000000000"));
                data.remove(0, start + length + 2);
                ++step;
            }
        }
        if (step == 3 && !data.isEmpty()) {
            received += data;
            data.clear();
            onGreeting(socket, socket->property("host").toString());
        }
        socket->setProperty("step", step);
        socket->setProperty("data", data);
    }
};

class TestServerAnswerCheck : public QObject
{
    Q_OBJECT

private:
    // What a server says to a greeting it does not like: the fatal TLS alert "unrecognized name"
    static QByteArray refusal() { return QByteArray::fromHex("15030300020270"); }

    const QList<Target> m_targets { { "site.example", 443, Greeting::Tls },
                                    { "192.0.2.53", 53, Greeting::Dns },
                                    { "192.0.2.53", 443, Greeting::Tls } };

    static ServerAnswerCheck::Timing fast() { return { { 5, 20 }, { 20, 60 }, { 250, 350 } }; }

private slots:
    void anyTargetIsEnough_data()
    {
        QTest::addColumn<QString>("answering");
        QTest::newRow("site") << "site.example:443";
        QTest::newRow("dns") << "192.0.2.53:53";
        QTest::newRow("dns server, other port") << "192.0.2.53:443";
    }

    void anyTargetIsEnough()
    {
        QFETCH(QString, answering);
        FakeXray xray;
        xray.onGreeting = [&](QTcpSocket *socket, const QString &host) {
            if (host == answering) {
                socket->write(refusal()); // not even a sensible answer
            }
        };
        ServerAnswerCheck check(xray.proxy(), m_targets);
        check.setTiming(fast());
        QSignalSpy answered(&check, &ServerAnswerCheck::answered);
        QSignalSpy noAnswer(&check, &ServerAnswerCheck::noAnswer);
        check.start(700);
        QVERIFY(answered.wait(600));
        QVERIFY(!check.isRunning());
        QTest::qWait(800);
        QCOMPARE(answered.count(), 1);
        QCOMPARE(noAnswer.count(), 0);
    }

    // The fault this class exists for: XRay says "success" although no server is there.
    void localSuccessIsNoAnswer()
    {
        FakeXray xray;
        ServerAnswerCheck check(xray.proxy(), m_targets);
        check.setTiming(fast());
        QSignalSpy answered(&check, &ServerAnswerCheck::answered);
        QSignalSpy noAnswer(&check, &ServerAnswerCheck::noAnswer);
        QElapsedTimer time;
        time.start();
        check.start(500);
        QVERIFY(noAnswer.wait(2000));
        QVERIFY(time.elapsed() >= 450);
        QVERIFY(xray.signIns >= 3);
        QVERIFY(xray.mostConnections <= ServerAnswerCheck::maxConnections);
        QCOMPARE(xray.refusedSignIns, 0);
        QCOMPARE(answered.count(), 0);
        QVERIFY(!check.isRunning());
    }

    void closedConnectionsAreTriedAgain()
    {
        FakeXray xray;
        int greetings = 0;
        xray.onGreeting = [&](QTcpSocket *socket, const QString &) {
            if (++greetings > 6) {
                socket->write(refusal());
            } else {
                socket->close();
            }
        };
        ServerAnswerCheck check(xray.proxy(), m_targets);
        check.setTiming(fast());
        QSignalSpy answered(&check, &ServerAnswerCheck::answered);
        check.start(3000);
        QVERIFY(answered.wait(2500));
        QVERIFY(greetings > 6);
    }

    void anythingThatIsNotTlsCountsToo()
    {
        FakeXray xray;
        xray.onGreeting = [](QTcpSocket *socket, const QString &) { socket->write("HTTP/1.1 400 Bad Request\r\n\r\n"); };
        ServerAnswerCheck check(xray.proxy(), { m_targets.first() });
        check.setTiming(fast());
        QSignalSpy answered(&check, &ServerAnswerCheck::answered);
        check.start(1000);
        QVERIFY(answered.wait(900));
    }

    // More targets than connections: the ones that say nothing must not keep the last one from its turn.
    void allTargetsGetATurn()
    {
        FakeXray xray;
        QList<Target> targets = m_targets;
        targets += { { "192.0.2.54", 53, Greeting::Dns }, { "192.0.2.54", 443, Greeting::Tls } };
        xray.onGreeting = [](QTcpSocket *socket, const QString &host) {
            if (host == "192.0.2.54:443") {
                socket->write(refusal());
            }
        };
        ServerAnswerCheck check(xray.proxy(), targets);
        check.setTiming(fast());
        QSignalSpy answered(&check, &ServerAnswerCheck::answered);
        check.start(2000);
        QVERIFY(answered.wait(1500));
        QCOMPARE(xray.mostConnections, ServerAnswerCheck::maxConnections);
    }

    void aTlsRefusalCounts()
    {
        FakeXray xray;
        xray.onGreeting = [](QTcpSocket *socket, const QString &) { socket->write(refusal()); };
        ServerAnswerCheck check(xray.proxy(), { m_targets.first() });
        check.setTiming(fast());
        QSignalSpy answered(&check, &ServerAnswerCheck::answered);
        check.start(1000);
        QVERIFY(answered.wait(900));
        QCOMPARE(xray.received.at(0), char(0x16)); // a TLS greeting that names the site
        QVERIFY(xray.received.contains("site.example"));
    }

    // A connection that only ends says nothing about the server: XRay also closes it when it gives up.
    void anEndedConnectionIsNoAnswer()
    {
        FakeXray xray;
        xray.onGreeting = [](QTcpSocket *socket, const QString &) { socket->close(); };
        ServerAnswerCheck check(xray.proxy(), m_targets);
        check.setTiming(fast());
        QSignalSpy answered(&check, &ServerAnswerCheck::answered);
        QSignalSpy noAnswer(&check, &ServerAnswerCheck::noAnswer);
        check.start(600);
        QVERIFY(noAnswer.wait(2000));
        QCOMPARE(answered.count(), 0);
        QVERIFY(xray.hosts.size() > 6);
        QVERIFY(xray.mostConnections <= ServerAnswerCheck::maxConnections);
    }

    void theNameIsNotLookedUpHere()
    {
        FakeXray xray;
        ServerAnswerCheck check(xray.proxy(), { m_targets.first() });
        check.setTiming(fast());
        check.start(1000);
        QTRY_VERIFY(!xray.hosts.isEmpty());
        QCOMPARE(xray.hosts.first(), QStringLiteral("site.example:443"));
    }

    void stopEndsItWithoutASignal()
    {
        FakeXray xray;
        ServerAnswerCheck check(xray.proxy(), m_targets);
        check.setTiming(fast());
        QSignalSpy answered(&check, &ServerAnswerCheck::answered);
        QSignalSpy noAnswer(&check, &ServerAnswerCheck::noAnswer);
        check.start(400);
        QTRY_COMPARE(xray.hosts.size(), 3);
        check.stop();
        QVERIFY(!check.isRunning());
        QTRY_COMPARE(xray.connections, 0);
        const auto connections = xray.hosts.size();
        QTest::qWait(600);
        QCOMPARE(answered.count(), 0);
        QCOMPARE(noAnswer.count(), 0);
        QCOMPARE(xray.hosts.size(), connections);
    }

    void withoutALimitItWaitsForTheServer()
    {
        FakeXray xray;
        bool isServerBack = false;
        xray.onGreeting = [&](QTcpSocket *socket, const QString &) {
            if (isServerBack) {
                socket->write(refusal());
            }
        };
        ServerAnswerCheck check(xray.proxy(), m_targets);
        check.setTiming(fast());
        QSignalSpy answered(&check, &ServerAnswerCheck::answered);
        QSignalSpy noAnswer(&check, &ServerAnswerCheck::noAnswer);
        check.start(ServerAnswerCheck::noLimit);
        QTest::qWait(1500);
        QVERIFY(check.isRunning());
        QCOMPARE(answered.count() + noAnswer.count(), 0);
        QVERIFY(xray.mostConnections <= ServerAnswerCheck::maxConnections);
        isServerBack = true;
        QVERIFY(answered.wait(1000));
        QCOMPARE(noAnswer.count(), 0);
    }

    void canBeDeletedFromItsOwnSignal()
    {
        FakeXray xray;
        xray.onGreeting = [](QTcpSocket *socket, const QString &) { socket->write(refusal()); };
        auto *check = new ServerAnswerCheck(xray.proxy(), m_targets);
        bool isAnswered = false;
        connect(check, &ServerAnswerCheck::answered, this, [&]() {
            isAnswered = true;
            check->deleteLater();
        });
        check->start(1000);
        QTRY_VERIFY(isAnswered);
        QTest::qWait(50);
    }

    void targets()
    {
        const auto config = [](const char *stream) {
            return QJsonObject { { "outbounds",
                                   QJsonArray { QJsonObject {
                                           { "streamSettings", QJsonDocument::fromJson(stream).object() } } } } };
        };
        const QList<Target> dns { { "192.0.2.1", 53, Greeting::Dns }, { "192.0.2.1", 443, Greeting::Tls } };

        QCOMPARE(ServerAnswerCheck::targetsFor(config(R"({"realitySettings":{"serverName":"site.example"}})"),
                                               { "192.0.2.1", "192.0.2.1", "" }),
                 (QList<Target> { { "site.example", 443, Greeting::Tls } } + dns));
        QCOMPARE(ServerAnswerCheck::targetsFor(config(R"({"tlsSettings":{"serverName":"own.example"}})"), {}),
                 (QList<Target> { { "own.example", 443, Greeting::Tls } }));
        QCOMPARE(ServerAnswerCheck::targetsFor(config("{}"), { "192.0.2.1" }), dns);
        // An address where the name of a site belongs: the DNS servers carry the check.
        QCOMPARE(ServerAnswerCheck::targetsFor(config(R"({"realitySettings":{"serverName":"198.51.100.7"}})"), { "192.0.2.1" }), dns);
        QCOMPARE(ServerAnswerCheck::targetsFor(config(R"({"tlsSettings":{"serverName":"2001:db8::1"}})"), { "192.0.2.1" }), dns);
        QCOMPARE(ServerAnswerCheck::targetsFor(config(R"({"realitySettings":{"serverName":""}})"), { "192.0.2.1", "192.0.2.2" }),
                 (QList<Target> { { "192.0.2.1", 53, Greeting::Dns },
                                  { "192.0.2.2", 53, Greeting::Dns },
                                  { "192.0.2.1", 443, Greeting::Tls },
                                  { "192.0.2.2", 443, Greeting::Tls } }));
        QVERIFY(ServerAnswerCheck::targetsFor({}, { "not an address" }).isEmpty());
    }

    void dnsQuestion()
    {
        const QByteArray message = ServerAnswerCheck::dnsQuestion();
        QCOMPARE(message.size(), 2 + 17);
        QCOMPARE(message.left(2), QByteArray::fromHex("0011"));
        QCOMPARE(message.mid(4), QByteArray::fromHex("010000010000000000000000020001"));
    }
};

QTEST_GUILESS_MAIN(TestServerAnswerCheck)
#include "testServerAnswerCheck.moc"

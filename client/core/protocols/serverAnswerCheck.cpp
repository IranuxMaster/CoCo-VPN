#include "serverAnswerCheck.h"

#include <QDebug>
#include <QHostAddress>
#include <QJsonArray>
#include <QNetworkProxy>
#include <QRandomGenerator>
#include <QSslSocket>
#include <QtEndian>

#include <algorithm>

namespace
{
    constexpr quint16 dnsPort = 53;
    constexpr quint16 httpsPort = 443;
}

ServerAnswerCheck::ServerAnswerCheck(const LocalProxy &proxy, const QList<Target> &targets, QObject *parent)
    : QObject(parent), m_proxy(proxy)
{
    for (const Target &target : targets) {
        TargetState state;
        state.target = target;
        m_targets.push_back(std::move(state));
    }

    m_startTimer.setSingleShot(true);
    m_limitTimer.setSingleShot(true);
    m_answerTimer.setSingleShot(true);
    connect(&m_startTimer, &QTimer::timeout, this, &ServerAnswerCheck::startNext);
    connect(&m_limitTimer, &QTimer::timeout, this, [this]() {
        stop();
        emit noAnswer();
    });
    connect(&m_answerTimer, &QTimer::timeout, this, [this]() {
        stop();
        emit answered();
    });
}

ServerAnswerCheck::~ServerAnswerCheck()
{
    stop();
}

void ServerAnswerCheck::setTiming(const Timing &timing)
{
    m_timing = timing;
}

void ServerAnswerCheck::start(int limitMs)
{
    stop();
    m_isRunning = true;
    if (!QSslSocket::supportsSsl()) {
        qWarning() << "ServerAnswerCheck: no TLS library, only the DNS servers can be asked";
    }
    if (limitMs != noLimit) {
        m_limitTimer.start(limitMs);
    }
    startNext();
}

void ServerAnswerCheck::stop()
{
    m_isRunning = false;
    m_startTimer.stop();
    m_limitTimer.stop();
    m_answerTimer.stop();
    for (TargetState &state : m_targets) {
        release(state);
        state.sinceChange.invalidate();
    }
    m_next = 0;
}

bool ServerAnswerCheck::isRunning() const
{
    return m_isRunning;
}

void ServerAnswerCheck::startNext()
{
    int connections = 0;
    bool isTurnOver = false;
    for (TargetState &state : m_targets) {
        if (state.socket && state.sinceChange.elapsed() >= state.waitMs) {
            // It goes to the end of the line, so with more targets than connections all get a turn. The next one starts
            // a moment later, when this one has ended.
            isTurnOver = true;
            release(state);
            state.sinceChange.start();
            state.waitMs = pick(m_timing.retryPause);
        }
        connections += state.socket ? 1 : 0;
    }

    for (std::size_t i = 0; !isTurnOver && i < m_targets.size() && connections < maxConnections; ++i) {
        const std::size_t index = (m_next + i) % m_targets.size();
        TargetState &state = m_targets[index];
        if (!state.socket && (!state.sinceChange.isValid() || state.sinceChange.elapsed() >= state.waitMs)) {
            m_next = index + 1;
            connectTo(state);
            break;
        }
    }

    if (m_isRunning) {
        m_startTimer.start(pick(m_timing.nextStart));
    }
}

void ServerAnswerCheck::connectTo(TargetState &state)
{
    const bool isTls = state.target.greeting == Target::Greeting::Tls;
    auto *const tlsSocket = isTls ? new QSslSocket : nullptr;
    auto *const socket = isTls ? tlsSocket : new QTcpSocket;
    state.socket.reset(socket);
    state.sinceChange.start();
    state.waitMs = pick(m_timing.patience);

    connect(socket, &QTcpSocket::errorOccurred, this, [this, socket](QAbstractSocket::SocketError error) {
        // Something came back that is not TLS, or a refusal: the server has answered all the same.
        if (error == QAbstractSocket::SslHandshakeFailedError) {
            finish();
        } else {
            onEnded(socket);
        }
    });
    connect(socket, &QTcpSocket::disconnected, this, [this, socket]() { onEnded(socket); });

    // The proxy gets the name as it is and looks it up at the far end.
    QNetworkProxy proxy(QNetworkProxy::Socks5Proxy, QHostAddress(QHostAddress::LocalHost).toString(), m_proxy.port, m_proxy.user,
                        m_proxy.password);
    proxy.setCapabilities(QNetworkProxy::TunnelingCapability | QNetworkProxy::HostNameLookupCapability);
    socket->setProxy(proxy);

    if (isTls) {
        // Whose certificate it is does not matter here, only that one came.
        tlsSocket->setPeerVerifyMode(QSslSocket::VerifyNone);
        connect(tlsSocket, &QSslSocket::encrypted, this, &ServerAnswerCheck::finish);
        connect(tlsSocket, &QSslSocket::alertReceived, this, &ServerAnswerCheck::finish);
        tlsSocket->connectToHostEncrypted(state.target.host, state.target.port);
    } else {
        connect(socket, &QTcpSocket::connected, socket, [socket]() { socket->write(dnsQuestion()); });
        connect(socket, &QTcpSocket::readyRead, this, &ServerAnswerCheck::finish);
        socket->connectToHost(state.target.host, state.target.port);
    }
}

// Called by a signal of the socket, so the socket is only let go here and closed when it is deleted.
void ServerAnswerCheck::onEnded(QTcpSocket *socket)
{
    for (TargetState &state : m_targets) {
        if (state.socket.get() == socket) {
            socket->disconnect(this);
            state.socket.release()->deleteLater();
            state.sinceChange.start();
            state.waitMs = pick(m_timing.retryPause);
        }
    }
}

void ServerAnswerCheck::release(TargetState &state)
{
    if (state.socket) {
        state.socket->disconnect(this);
        state.socket->abort();
        state.socket.release()->deleteLater();
    }
}

// Called by a signal of a socket, in the middle of the TLS library's work: closing the sockets has to wait until it is over.
void ServerAnswerCheck::finish()
{
    if (m_isRunning) {
        m_startTimer.stop();
        m_limitTimer.stop();
        m_answerTimer.start(0);
    }
}

int ServerAnswerCheck::pick(const Range &range)
{
    return static_cast<int>(QRandomGenerator::global()->bounded(range.minMs, range.maxMs + 1));
}

QList<ServerAnswerCheck::Target> ServerAnswerCheck::targetsFor(const QJsonObject &xrayConfig, const QStringList &dnsServers)
{
    QList<Target> targets;
    const auto add = [&targets](const Target &target) {
        if (!targets.contains(target)) {
            targets.append(target);
        }
    };

    const QJsonArray outbounds = xrayConfig.value(QLatin1String("outbounds")).toArray();
    for (const QJsonValue &outbound : outbounds) {
        const QJsonObject stream = outbound.toObject().value(QLatin1String("streamSettings")).toObject();
        for (const QLatin1String settings : { QLatin1String("realitySettings"), QLatin1String("tlsSettings") }) {
            const QString name = stream.value(settings).toObject().value(QLatin1String("serverName")).toString().trimmed();
            // An address there is a placeholder or the server itself, not a site.
            if (!name.isEmpty() && QHostAddress(name).isNull()) {
                add({ name, httpsPort, Target::Greeting::Tls });
            }
        }
    }

    for (const QString &dnsServer : dnsServers) {
        const QHostAddress address(dnsServer);
        if (!address.isNull()) {
            add({ address.toString(), dnsPort, Target::Greeting::Dns });
        }
    }
    for (const QString &dnsServer : dnsServers) {
        const QHostAddress address(dnsServer);
        if (!address.isNull()) {
            add({ address.toString(), httpsPort, Target::Greeting::Tls });
        }
    }
    return targets;
}

QByteArray ServerAnswerCheck::dnsQuestion()
{
    // The name servers of the root, a question every resolver knows. Over TCP a message begins with its length.
    QByteArray question(2, '\0');
    qToBigEndian(static_cast<quint16>(QRandomGenerator::global()->bounded(0x10000)), question.data());
    question += QByteArray::fromHex("0100" // a question, recursion wanted
                                    "0001000000000000" // one question, nothing else
                                    "00" // the root name
                                    "00020001"); // NS, IN

    QByteArray message(2, '\0');
    qToBigEndian(static_cast<quint16>(question.size()), message.data());
    return message + question;
}

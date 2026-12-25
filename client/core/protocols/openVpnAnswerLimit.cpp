#include "openVpnAnswerLimit.h"

#include <QHostAddress>
#include <QHostInfo>

#include <algorithm>

OpenVpnAnswerLimit::OpenVpnAnswerLimit(const Times &times, QObject *parent)
    : QObject(parent), m_times(times), m_timer(this), m_handshakeSeconds(times.trySeconds)
{
    m_timer.setSingleShot(true);
    m_timer.setTimerType(Qt::PreciseTimer);
    connect(&m_timer, &QTimer::timeout, this, [this]() {
        stop();
        emit expired();
    });
}

void OpenVpnAnswerLimit::setConfig(const QString &config)
{
    stop();
    m_isStopped = false;
    m_clock.invalidate();
    m_state.clear();
    m_answerDeadline = 0;
    m_handshakeSeconds = m_times.trySeconds;
    m_retrySeconds = 1;
    m_signInSeconds = 0;
    const int number = ++m_configNumber;

    int remoteCount = 0;
    bool hasTcp = false;
    int connectSeconds = m_times.tcpTrySeconds;
    bool isInBlock = false;
    const QStringList lines = config.split('\n');
    for (const QString &line : lines) {
        const QStringList words = line.simplified().split(' ');
        if (words.first() == "<connection>" || words.first() == "</connection>") {
            isInBlock = words.first() == "<connection>";
        }
        if (words.size() < 2) {
            continue;
        }
        const QString &option = words.at(0);
        if (option == "remote") {
            ++remoteCount;
            hasTcp = hasTcp || words.value(3).startsWith("tcp");
            if (QHostAddress(words.at(1)).isNull()) {
                // OpenVPN tries every address of a name.
                QHostInfo::lookupHost(words.at(1), this, [this, number](const QHostInfo &info) {
                    if (number == m_configNumber && info.addresses().size() > 1) {
                        m_addressCount += info.addresses().size() - 1;
                        updateTimer();
                    }
                });
            }
        } else if (option == "proto") {
            hasTcp = hasTcp || words.at(1).startsWith("tcp");
        } else if (option == "hand-window") {
            m_handshakeSeconds = std::clamp(words.at(1).toInt(), m_handshakeSeconds, m_times.waitSeconds);
        } else if (option == "connect-retry") {
            m_retrySeconds = std::clamp(words.at(1).toInt(), m_retrySeconds, m_times.waitSeconds);
        } else if (option == "connect-timeout" || option == "server-poll-timeout") {
            // In a block it is the time of one address, and the others keep theirs.
            connectSeconds = isInBlock ? std::max(connectSeconds, words.at(1).toInt()) : words.at(1).toInt();
        }
    }
    m_addressCount = std::max(remoteCount, 1);
    m_connectSeconds = hasTcp ? connectSeconds : 0;
}

void OpenVpnAnswerLimit::readLine(const QString &line)
{
    if (m_isStopped) {
        return;
    }
    if (!m_clock.isValid()) {
        m_clock.start();
        updateTimer();
    }
    if (!line.startsWith(">STATE:")) {
        return;
    }
    const QString state = line.section(',', 1, 1);
    if (state == "CONNECTED") {
        stop();
    } else if (state != m_state && (state == "AUTH" || state == "GET_CONFIG" || state == "ASSIGN_IP" || state == "ADD_ROUTES")) {
        // A server has answered, so the next step gets the time that OpenVPN gives it. totalSeconds() ends the wait for
        // a server that falls silent again and again.
        const int seconds = (state == "GET_CONFIG" || state == "AUTH") ? m_handshakeSeconds : m_times.routeSeconds;
        m_answerDeadline = std::max(m_answerDeadline, m_clock.elapsed() + qint64(seconds) * m_times.secondMsec);
        updateTimer();
    }
    if (state == "AUTH_PENDING" && state != m_state) {
        // ">STATE:<time>,AUTH_PENDING,timeout 180,...". Without a number OpenVPN waits for one more handshake.
        int seconds = m_handshakeSeconds;
        const QStringList words = line.split(',');
        for (const QString &word : words) {
            if (word.startsWith("timeout ")) {
                seconds = word.section(' ', 1, 1).toInt();
            }
        }
        m_signInSeconds = std::max(m_signInSeconds, std::clamp(seconds, m_handshakeSeconds, m_times.waitSeconds));
        m_answerDeadline = std::max(m_answerDeadline, m_clock.elapsed() + qint64(m_signInSeconds) * m_times.secondMsec);
        updateTimer();
    }
    m_state = state;
}

void OpenVpnAnswerLimit::stop()
{
    m_isStopped = true;
    m_timer.stop();
}

int OpenVpnAnswerLimit::waitSeconds() const
{
    // The longer TCP time matters only when another address comes after it: an open port answers long before.
    const int trySeconds = m_addressCount > 1 ? std::max(m_handshakeSeconds, m_connectSeconds) : m_handshakeSeconds;
    const qint64 seconds = qint64(trySeconds) * m_addressCount + qint64(m_retrySeconds) * (m_addressCount - 1);
    return int(std::min(seconds, qint64(m_times.waitSeconds)));
}

int OpenVpnAnswerLimit::totalSeconds() const
{
    return waitSeconds() + 2 * m_handshakeSeconds + m_signInSeconds + m_times.routeSeconds;
}

void OpenVpnAnswerLimit::updateTimer()
{
    if (m_isStopped || !m_clock.isValid()) {
        return;
    }
    const qint64 wait = qint64(waitSeconds()) * m_times.secondMsec;
    const qint64 total = qint64(totalSeconds()) * m_times.secondMsec;
    m_timer.start(int(std::max(std::min(std::max(wait, m_answerDeadline), total) - m_clock.elapsed(), qint64(0))));
}

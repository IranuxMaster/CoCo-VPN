#include "localserver.h"

#include <QCoreApplication>
#include <QDebug>
#include <QFileInfo>
#include <QLocalServer>
#include <QLocalSocket>
#include <QObject>
#include <QSharedPointer>
#include <QString>
#include <QTimer>

#include "ipc.h"
#include "killswitch.h"
#include "logger.h"

#ifdef Q_OS_WIN
    #include "platforms/windows/daemon/callercheck.h"
    #include "platforms/windows/daemon/pipeguard.h"
    #include "tapcontroller_win.h"
#endif

namespace {
Logger logger("WgDaemonServer");
#ifdef Q_OS_WIN
constexpr int PIPE_RETRY_MSEC = 5000;
#endif
}

LocalServer::LocalServer(QObject *parent) : QObject(parent),
    m_ipcServer(this)
{
    // Create the server and listen outside of QtRO
    m_server = QSharedPointer<QLocalServer>(new QLocalServer(this));
    m_server->setSocketOptions(QLocalServer::WorldAccessOption);
    start();
}

void LocalServer::start()
{
#ifdef Q_OS_WIN
    m_pipeGuard.reset(new PipeGuard(amnezia::getIpcServiceUrl()));
    if (!m_pipeGuard->isHeld()) {
        // Another program has the name: try until it is gone.
        QTimer::singleShot(PIPE_RETRY_MSEC, this, &LocalServer::start);
        return;
    }
#endif
    if (!m_server->listen(amnezia::getIpcServiceUrl())) {
        qDebug() << QString("Unable to start the server: %1.").arg(m_server->errorString());
        return;
    }

    QObject::connect(m_server.data(), &QLocalServer::newConnection, this, [this]() {
        qDebug() << "LocalServer new connection";
        QLocalSocket *socket = m_server->nextPendingConnection();
#ifdef Q_OS_WIN
        if (socket && !CallerCheck::isAllowed(socket)) {
            socket->abort();
            socket->deleteLater();
            return;
        }
#endif
        ++m_clients;
        QObject::connect(socket, &QLocalSocket::disconnected, this, [this]() {
            if (--m_clients == 0) {
                KillSwitch::instance()->clientsGone();
            }
        });
        m_serverNode.addHostSideConnection(socket);

        if (!m_isRemotingEnabled) {
            m_isRemotingEnabled = true;
            m_serverNode.enableRemoting(&m_ipcServer);
        }
    });

    // Init Mozilla Wireguard Daemon
    if (!server.initialize()) {
        logger.error() << "Failed to initialize the server";
        return;
    }

    m_networkWatcher.initialize();
    connect(&m_networkWatcher, &NetworkWatcher::networkChanged, &m_ipcServer, &IpcServer::networkChanged);
    connect(&m_networkWatcher, &NetworkWatcher::wakeup, &m_ipcServer, &IpcServer::wakeup);
    m_ipcServer.onLogsEnabled = [this]() { m_networkWatcher.logState(); };
    KillSwitch::instance()->init();

#ifdef Q_OS_LINUX
    // Signal handling for a proper shutdown.
    QObject::connect(qApp, &QCoreApplication::aboutToQuit,
                     []() { LinuxDaemon::instance()->deactivate(); });
#endif

#ifdef Q_OS_MAC
    // Signal handling for a proper shutdown.
    QObject::connect(qApp, &QCoreApplication::aboutToQuit,
                     []() { MacOSDaemon::instance()->deactivate(); });
#endif

#ifdef Q_OS_WIN
    // Signal handling for a proper shutdown.
    QObject::connect(qApp, &QCoreApplication::aboutToQuit, this,
                     []() { WindowsDaemon::instance()->deactivate(); });
#endif
}

LocalServer::~LocalServer()
{
#ifdef Q_OS_WIN
    // SystemService::stop() deletes this object before the application quits.
    daemon.deactivate();
#endif
    qDebug() << "Local server stopped";
}


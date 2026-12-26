/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#include "daemonlocalserver.h"

#include <QDir>
#include <QFileInfo>
#include <QLocalSocket>

#include "daemon.h"
#include "daemonlocalserverconnection.h"
#include "leakdetector.h"
#include "logger.h"

#if defined(MZ_WINDOWS)
#  include "platforms/windows/daemon/callercheck.h"
#endif

#if defined(MZ_MACOS) || defined(MZ_LINUX)
#  include <sys/stat.h>
#  include <sys/types.h>
#  include <unistd.h>

constexpr const char* TMP_PATH = "/tmp/amneziavpn.socket";
constexpr const char* VAR_PATH = "/var/run/amneziavpn/daemon.socket";
#endif

// CoCo: long enough for the app to replace its connection when the user retries.
constexpr int CLIENTS_GONE_MSEC = 5000;
#if defined(MZ_WINDOWS)
constexpr int PIPE_RETRY_MSEC = 5000;
#endif

namespace {
Logger logger("DaemonLocalServer");
}  // namespace

DaemonLocalServer::DaemonLocalServer(QObject* parent) : QObject(parent) {
  MZ_COUNT_CTOR(DaemonLocalServer);
}

DaemonLocalServer::~DaemonLocalServer() { MZ_COUNT_DTOR(DaemonLocalServer); }

bool DaemonLocalServer::initialize() {
  m_server.setSocketOptions(QLocalServer::WorldAccessOption);

  QString path = daemonPath();
  logger.debug() << "Server path:" << path;

  if (QFileInfo::exists(path)) {
    QFile::remove(path);
  }

  if (!listen(path)) {
    return false;
  }

  m_clientsGoneTimer.setSingleShot(true);
  m_clientsGoneTimer.setInterval(CLIENTS_GONE_MSEC);
  connect(&m_clientsGoneTimer, &QTimer::timeout, this,
          [] { Daemon::instance()->clientsGone(); });
  // The tunnel can also end after the app has gone.
  connect(Daemon::instance(), &Daemon::activationLost, this, [this] {
    if (m_clients == 0) {
      m_clientsGoneTimer.start();
    }
  });

  connect(&m_server, &QLocalServer::newConnection, [&] {
    logger.debug() << "New connection received";

    if (!m_server.hasPendingConnections()) {
      return;
    }

    QLocalSocket* socket = m_server.nextPendingConnection();
    Q_ASSERT(socket);
#if defined(MZ_WINDOWS)
    if (!CallerCheck::isAllowed(socket)) {
      socket->abort();
      socket->deleteLater();
      return;
    }
#endif

    DaemonLocalServerConnection* connection =
        new DaemonLocalServerConnection(&m_server, socket);
    connect(socket, &QLocalSocket::disconnected, connection,
            &DaemonLocalServerConnection::deleteLater);

    ++m_clients;
    m_clientsGoneTimer.stop();
    connect(socket, &QLocalSocket::disconnected, this, [this] {
      if (--m_clients == 0) {
        m_clientsGoneTimer.start();
      }
    });
  });

  return true;
}

bool DaemonLocalServer::listen(const QString& path) {
#if defined(MZ_WINDOWS)
  m_pipeGuard.reset(new PipeGuard(path));
  if (!m_pipeGuard->isHeld()) {
    // CoCo: another program has the name; try until it is gone.
    QTimer::singleShot(PIPE_RETRY_MSEC, this, [this, path] { listen(path); });
    return true;
  }
#endif
  if (!m_server.listen(path)) {
    logger.error() << "Failed to listen the daemon path";
    return false;
  }
  return true;
}

QString DaemonLocalServer::daemonPath() const {
#if defined(MZ_WINDOWS)
  return "\\\\.\\pipe\\cocovpn";
#endif
#if defined(MZ_MACOS) || defined(MZ_LINUX)
  QDir dir("/var/run");
  if (!dir.exists()) {
    logger.warning() << "/var/run doesn't exist. Fallback /tmp.";
    return TMP_PATH;
  }

  if (dir.exists("amneziavpn")) {
    logger.debug() << "/var/run/amneziavpn seems to be usable";
    return VAR_PATH;
  }

  if (!dir.mkdir("amneziavpn")) {
    logger.warning() << "Failed to create /var/run/amneziavpn";
    return TMP_PATH;
  }

  if (chmod("/var/run/amneziavpn", S_IRWXU | S_IRWXG | S_IRWXO) < 0) {
    logger.warning()
        << "Failed to set the right permissions to /var/run/amneziavpn";
    return TMP_PATH;
  }

  return VAR_PATH;
#endif
}

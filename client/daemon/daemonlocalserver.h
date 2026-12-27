/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#ifndef DAEMONLOCALSERVER_H
#define DAEMONLOCALSERVER_H

#include <QLocalServer>
#include <QScopedPointer>
#include <QTimer>

#if defined(MZ_WINDOWS)
#  include "platforms/windows/daemon/pipeguard.h"
#endif

class DaemonLocalServer final : public QObject {
  Q_DISABLE_COPY_MOVE(DaemonLocalServer)

 public:
  explicit DaemonLocalServer(QObject* parent);
  ~DaemonLocalServer();

  bool initialize();

 private:
  QString daemonPath() const;
  bool listen(const QString& path);

 private:
  // Before the server, whose sockets still report to them when it is destroyed.
  int m_clients = 0;
  QTimer m_clientsGoneTimer;
  QLocalServer m_server;
#if defined(MZ_WINDOWS)
  QScopedPointer<PipeGuard> m_pipeGuard;
#endif
};

#endif  // DAEMONLOCALSERVER_H

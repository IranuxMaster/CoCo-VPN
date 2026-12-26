/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#ifndef DAEMON_H
#define DAEMON_H

#include <QDateTime>
#include <QTimer>

#include "daemon/daemonerrors.h"
#include "daemonerrors.h"
#include "dnsutils.h"
#include "interfaceconfig.h"
#include "iputils.h"
#include "wireguardutils.h"

class Daemon : public QObject {
  Q_OBJECT

 public:
  enum Op {
    Up,
    Down,
    Switch,
  };

  explicit Daemon(QObject* parent);
  ~Daemon();

  static Daemon* instance();

  static bool parseConfig(const QJsonObject& obj, InterfaceConfig& config);

  bool hasTunnel() const { return !m_connections.isEmpty(); }
  virtual bool activate(const InterfaceConfig& config);
  virtual bool deactivate(bool emitSignals = true);
  // CoCo: the client activates again right after this.
  virtual bool deactivateForReconnect() { return deactivate(); }
  // CoCo: ends an activation whose first handshake did not come in time, and
  // reports it with activationLost(), also when there is nothing to end. Does
  // nothing once there is a handshake.
  virtual void failActivation() {}
  virtual QJsonObject getStatus();

  // CoCo: whether traffic is being kept blocked after a failed activation, and
  // the notice that no app is connected to the service any more.
  virtual bool isTrafficBlocked() const { return false; }
  virtual void clientsGone() {}

  // CoCo: before the first start of an app with another method.
  virtual bool endLeftTunnel() { return true; }

  // CoCo: whether apps can be kept out of the VPN. The numbers go to the app
  // (AppSplitTunnelingController::State).
  enum AppSplitTunnelState {
    Available = 0,
    TakenByOtherVpn = 1,
    Unavailable = 2,
  };
  virtual int appSplitTunnelState() const { return Available; }

  // Callback before any Activating measure is done
  virtual void prepareActivation(const InterfaceConfig& config, int inetAdapterIndex = 0) {
      Q_UNUSED(config)  };
  virtual void activateSplitTunnel(const InterfaceConfig& config, int vpnAdapterIndex = 0) {
      Q_UNUSED(config)  };

  QString logs();
  void cleanLogs();

 signals:
  void connected(const QString& pubkey);
  /**
   * Can be fired if a call to activate() was unsucessfull
   * and connected systems should rollback
   */
  void activationFailure();
  // CoCo: the tunnel ended after activate() but before its first handshake.
  // "noAnswer": the server did not answer in time.
  void activationLost(bool noAnswer);
  void disconnected();
  void backendFailure(DaemonError reason = DaemonError::ERROR_FATAL);

 private:
  bool maybeUpdateResolvers(const InterfaceConfig& config);
  bool addExclusionRoute(const IPAddress& address);
  bool delExclusionRoute(const IPAddress& address);

 protected:
  virtual bool run(Op op, const InterfaceConfig& config) {
    Q_UNUSED(op);
    Q_UNUSED(config);
    return true;
  }
  virtual bool supportServerSwitching(const InterfaceConfig& config) const;
  virtual bool switchServer(const InterfaceConfig& config);
  virtual WireguardUtils* wgutils() const = 0;
  virtual bool supportIPUtils() const { return false; }
  virtual IPUtils* iputils() { return nullptr; }
  virtual DnsUtils* dnsutils() { return nullptr; }

  static bool parseStringList(const QJsonObject& obj, const QString& name,
                              QStringList& list);

  void checkHandshake();

  class ConnectionState {
   public:
    ConnectionState(){};
    ConnectionState(const InterfaceConfig& config) { m_config = config; }
    QDateTime m_date;
    InterfaceConfig m_config;
  };
  QMap<InterfaceConfig::HopType, ConnectionState> m_connections;
  QHash<IPAddress, int> m_excludedAddrSet;
  QTimer m_handshakeTimer;
};

#endif  // DAEMON_H

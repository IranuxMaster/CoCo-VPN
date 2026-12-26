#ifndef CALLERCHECK_H
#define CALLERCHECK_H

class QLocalSocket;

// CoCo: who may use the pipes of the background service.
class CallerCheck final {
 public:
  // True for the session in use at the PC, the system, administrators, and the
  // person who was let in last, whose VPN has to reconnect after switching away.
  static bool isAllowed(const QLocalSocket* socket);
};

#endif  // CALLERCHECK_H

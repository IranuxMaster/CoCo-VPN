#ifndef CALLERRULE_H
#define CALLERRULE_H

#include <QByteArray>

// CoCo: the decision of CallerCheck, without Windows, so that it can be tested
// on every system.
namespace CallerRule {
struct Caller {
  bool isLocal = false;  // on this PC, not over the network
  bool isKnown = false;  // its session and its account could be read
  bool isAdministrator = false;  // elevated, or the system account
  bool isSessionInUse = false;   // somebody sits in front of its session
  quint32 session = 0;
  QByteArray account;
};

enum class Decision {
  Allowed,
  FromNetwork,
  Unknown,
  OtherSession,
};

// lastPerson is the last caller who was let in for the session in use. After a
// switch to another user, the VPN of the first one still has to reconnect.
inline Decision decide(const Caller& caller, const Caller& lastPerson) {
  if (!caller.isLocal) {
    return Decision::FromNetwork;
  }
  if (!caller.isKnown || caller.account.isEmpty()) {
    return Decision::Unknown;
  }
  if (caller.isAdministrator || caller.isSessionInUse) {
    return Decision::Allowed;
  }
  if (caller.session == lastPerson.session &&
      caller.account == lastPerson.account) {
    return Decision::Allowed;
  }
  return Decision::OtherSession;
}
}  // namespace CallerRule

#endif  // CALLERRULE_H

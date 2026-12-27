#include "callercheck.h"

#include <Windows.h>
#include <wtsapi32.h>

#include <QByteArray>
#include <QDeadlineTimer>
#include <QHash>
#include <QLocalSocket>
#include <QScopeGuard>

#include "callerrule.h"
#include "logger.h"

namespace {
Logger logger("CallerCheck");

// The pipes are served by one thread.
CallerRule::Caller s_lastPerson;

bool isLocal(HANDLE pipe) {
  wchar_t name[256];
  return !GetNamedPipeClientComputerNameW(pipe, name, sizeof(name)) &&
         GetLastError() == ERROR_PIPE_LOCAL;
}

bool isInUse(DWORD session) {
  LPWSTR buffer = nullptr;
  DWORD size = 0;
  if (!WTSQuerySessionInformationW(WTS_CURRENT_SERVER_HANDLE, session,
                                   WTSConnectState, &buffer, &size)) {
    // Windows cannot say it: at least the person at the screen is let in.
    return session == WTSGetActiveConsoleSessionId();
  }
  auto guard = qScopeGuard([&] { WTSFreeMemory(buffer); });
  return size >= sizeof(WTS_CONNECTSTATE_CLASS) &&
         *reinterpret_cast<WTS_CONNECTSTATE_CLASS*>(buffer) == WTSActive;
}

QByteArray accountOf(HANDLE token) {
  DWORD size = 0;
  GetTokenInformation(token, TokenUser, nullptr, 0, &size);
  QByteArray buffer(size, '\0');
  if (size == 0 ||
      !GetTokenInformation(token, TokenUser, buffer.data(), size, &size)) {
    return QByteArray();
  }
  PSID sid = reinterpret_cast<TOKEN_USER*>(buffer.data())->User.Sid;
  return QByteArray(static_cast<const char*>(sid), GetLengthSid(sid));
}

// The system account and elevated administrators.
bool isAdministrator(HANDLE token) {
  BYTE sid[SECURITY_MAX_SID_SIZE];
  DWORD size = sizeof(sid);
  HANDLE copy = nullptr;
  if (!CreateWellKnownSid(WinBuiltinAdministratorsSid, nullptr, sid, &size) ||
      !DuplicateToken(token, SecurityIdentification, &copy)) {
    return false;
  }
  auto guard = qScopeGuard([&] { CloseHandle(copy); });
  BOOL isMember = FALSE;
  return CheckTokenMembership(copy, sid, &isMember) && isMember;
}

CallerRule::Caller readCaller(HANDLE pipe) {
  CallerRule::Caller caller;
  caller.isLocal = isLocal(pipe);
  ULONG session = 0;
  ULONG processId = 0;
  if (!caller.isLocal || !GetNamedPipeClientSessionId(pipe, &session) ||
      !GetNamedPipeClientProcessId(pipe, &processId)) {
    return caller;
  }

  // The caller cannot be impersonated yet, because it has sent nothing so far.
  HANDLE process =
      OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, processId);
  if (!process) {
    return caller;
  }
  auto closeProcess = qScopeGuard([&] { CloseHandle(process); });
  HANDLE token = nullptr;
  if (!OpenProcessToken(process, TOKEN_QUERY | TOKEN_DUPLICATE, &token)) {
    return caller;
  }
  auto closeToken = qScopeGuard([&] { CloseHandle(token); });

  // The process can have ended and its number can belong to another one. The
  // session was noted by Windows when the pipe was opened.
  DWORD tokenSession = 0;
  DWORD size = 0;
  caller.isKnown = GetTokenInformation(token, TokenSessionId, &tokenSession,
                                       sizeof(tokenSession), &size) &&
                   tokenSession == session;
  caller.session = session;
  caller.account = accountOf(token);
  caller.isAdministrator = isAdministrator(token);
  caller.isSessionInUse = isInUse(session);
  return caller;
}

// Programs that try again and again get one line a minute for each reason.
void logRefusal(CallerRule::Decision reason, const char* text) {
  static QHash<int, QDeadlineTimer> quiet;
  QDeadlineTimer& timer = quiet[static_cast<int>(reason)];
  if (!timer.hasExpired()) {
    return;
  }
  timer.setRemainingTime(60000);
  logger.warning() << "A connection was refused:" << text;
}
}  // namespace

bool CallerCheck::isAllowed(const QLocalSocket* socket) {
  const CallerRule::Caller caller =
      readCaller(reinterpret_cast<HANDLE>(socket->socketDescriptor()));
  const CallerRule::Decision decision =
      CallerRule::decide(caller, s_lastPerson);
  switch (decision) {
    case CallerRule::Decision::Allowed:
      if (caller.isSessionInUse) {
        s_lastPerson = caller;
      }
      return true;
    case CallerRule::Decision::FromNetwork:
      logRefusal(decision, "not from this PC");
      break;
    case CallerRule::Decision::Unknown:
      logRefusal(decision, "unknown caller");
      break;
    case CallerRule::Decision::OtherSession:
      logRefusal(decision, "its session is not in use");
      break;
  }
  return false;
}

#include "pipeguard.h"

#include <Windows.h>
#include <sddl.h>

#include <QDeadlineTimer>
#include <QScopeGuard>

#include "logger.h"

namespace {
Logger logger("PipeGuard");

// Everybody who is signed in to this PC may connect, read and write (0x12019b),
// but not open the name as a server (0x4) or change the rights. Who is answered
// is decided by CallerCheck.
constexpr const auto RIGHTS =
    L"D:P(D;;GA;;;NU)(A;;GA;;;SY)(A;;GA;;;BA)(A;;0x12019b;;;AU)";
}  // namespace

PipeGuard::PipeGuard(const QString& name) {
  const QString prefix = QStringLiteral("\\\\.\\pipe\\");
  const QString path = name.startsWith(prefix) ? name : prefix + name;

  SECURITY_ATTRIBUTES attributes = {sizeof(attributes), nullptr, FALSE};
  if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(
          RIGHTS, SDDL_REVISION_1, &attributes.lpSecurityDescriptor, nullptr)) {
    logger.error() << "Cannot make the rights of a pipe:" << GetLastError();
    return;
  }
  auto freeDescriptor =
      qScopeGuard([&] { LocalFree(attributes.lpSecurityDescriptor); });

  // The kind of pipe is that of QLocalServer.
  HANDLE pipe = CreateNamedPipeW(
      reinterpret_cast<const wchar_t*>(path.utf16()),
      PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED | FILE_FLAG_FIRST_PIPE_INSTANCE,
      PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT, PIPE_UNLIMITED_INSTANCES,
      0, 0, 3000, &attributes);
  if (pipe == INVALID_HANDLE_VALUE) {
    // Tried again and again while another program holds the name.
    static QDeadlineTimer quiet;
    if (quiet.hasExpired()) {
      logger.error() << "The name of a pipe is in use:" << GetLastError();
      quiet.setRemainingTime(60000);
    }
    return;
  }
  // Used up, so that nobody can connect to this one; QLocalServer opens those
  // that are answered.
  HANDLE client = CreateFileW(reinterpret_cast<const wchar_t*>(path.utf16()),
                              GENERIC_READ, 0, nullptr, OPEN_EXISTING,
                              FILE_FLAG_OVERLAPPED, nullptr);
  auto closeClient = qScopeGuard([&] {
    if (client != INVALID_HANDLE_VALUE) CloseHandle(client);
  });
  if (!DisconnectNamedPipe(pipe)) {
    logger.error() << "Cannot set a pipe aside:" << GetLastError();
    CloseHandle(pipe);
    return;
  }
  m_pipe = pipe;
}

PipeGuard::~PipeGuard() {
  if (m_pipe) {
    CloseHandle(m_pipe);
  }
}

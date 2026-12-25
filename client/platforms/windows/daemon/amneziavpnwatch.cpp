/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#include "amneziavpnwatch.h"

#include <Windows.h>
#include <tlhelp32.h>

#include <QByteArray>
#include <QDir>
#include <QFileInfo>
#include <QScopeGuard>
#include <QString>

#include "logger.h"

namespace {
Logger logger("AmneziaVpnWatch");

constexpr const auto SERVICE_NAME = L"AmneziaVPN-service";
constexpr const auto TUNNEL_SERVICE_NAME = L"AmneziaWGTunnel$AmneziaVPN";

// The programs that carry an OpenVPN or XRay connection. CoCo and other apps
// have programs with the same names, so only those in AmneziaVPN's own folder
// count.
constexpr const wchar_t* TUNNEL_PROGRAMS[] = {L"openvpn.exe",
                                              L"tun2socks.exe"};

// The folder of AmneziaVPN with a trailing backslash; empty if not installed.
QString installFolder(SC_HANDLE manager) {
  SC_HANDLE service = OpenServiceW(manager, SERVICE_NAME, SERVICE_QUERY_CONFIG);
  if (service == nullptr) {
    return QString();
  }
  auto closeService = qScopeGuard([&] { CloseServiceHandle(service); });

  DWORD size = 0;
  QueryServiceConfigW(service, nullptr, 0, &size);
  if (size == 0) {
    return QString();
  }
  QByteArray buffer(static_cast<qsizetype>(size), '\0');
  auto config = reinterpret_cast<QUERY_SERVICE_CONFIGW*>(buffer.data());
  if (!QueryServiceConfigW(service, config, size, &size)) {
    return QString();
  }

  // Quoted or not, and possibly followed by arguments.
  QString path = QString::fromWCharArray(config->lpBinaryPathName);
  path.remove('"');
  const qsizetype end = path.indexOf(".exe", 0, Qt::CaseInsensitive);
  if (end < 0) {
    return QString();
  }
  path = QDir::toNativeSeparators(QFileInfo(path.left(end + 4)).absolutePath());
  return path.endsWith('\\') ? path : path + '\\';
}

bool isTunnelServiceUp(SC_HANDLE manager) {
  SC_HANDLE service =
      OpenServiceW(manager, TUNNEL_SERVICE_NAME, SERVICE_QUERY_STATUS);
  if (service == nullptr) {
    return false;
  }
  auto closeService = qScopeGuard([&] { CloseServiceHandle(service); });
  SERVICE_STATUS status;
  return QueryServiceStatus(service, &status) &&
         (status.dwCurrentState == SERVICE_RUNNING ||
          status.dwCurrentState == SERVICE_START_PENDING);
}

QString programPath(DWORD processId) {
  HANDLE process =
      OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, processId);
  if (process == nullptr) {
    return QString();
  }
  auto closeProcess = qScopeGuard([&] { CloseHandle(process); });
  wchar_t path[32768];
  DWORD length = ARRAYSIZE(path);
  if (!QueryFullProcessImageNameW(process, 0, path, &length)) {
    return QString();
  }
  return QString::fromWCharArray(path, static_cast<qsizetype>(length));
}

bool hasTunnelProgram(const QString& folder) {
  HANDLE snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
  if (snapshot == INVALID_HANDLE_VALUE) {
    return false;
  }
  auto closeSnapshot = qScopeGuard([&] { CloseHandle(snapshot); });

  PROCESSENTRY32W entry;
  entry.dwSize = sizeof(entry);
  for (BOOL ok = Process32FirstW(snapshot, &entry); ok;
       ok = Process32NextW(snapshot, &entry)) {
    for (const wchar_t* name : TUNNEL_PROGRAMS) {
      if (_wcsicmp(entry.szExeFile, name) == 0 &&
          programPath(entry.th32ProcessID)
              .startsWith(folder, Qt::CaseInsensitive)) {
        return true;
      }
    }
  }
  return false;
}
}  // namespace

// static
bool AmneziaVpnWatch::isConnected() {
  SC_HANDLE manager = OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT);
  if (manager == nullptr) {
    logger.warning() << "Cannot ask Windows for its services";
    return false;
  }
  auto closeManager = qScopeGuard([&] { CloseServiceHandle(manager); });

  if (isTunnelServiceUp(manager)) {
    return true;
  }
  const QString folder = installFolder(manager);
  return !folder.isEmpty() && hasTunnelProgram(folder);
}

#include "tunnelsettingssection.h"

#include <Windows.h>
#include <sddl.h>

#include <QScopeGuard>

#include "platforms/windows/windowsutils.h"

namespace {

// Owned by the system account, with access for it and no one else. An owner can
// change the access, so it is named here too.
constexpr const wchar_t* SECTION_ACCESS = L"O:SYG:SYD:P(A;;GA;;;SY)";

QString sectionName(const QString& id) {
  return QStringLiteral("Global\\CoCoVPN-tunnel-") + id;
}

}  // namespace

TunnelSettingsSection::~TunnelSettingsSection() {
  if (m_view) {
    SecureZeroMemory(m_view, m_size);
    UnmapViewOfFile(m_view);
  }
  if (m_handle) {
    CloseHandle(m_handle);
  }
}

bool TunnelSettingsSection::create(const QString& id, const QByteArray& data) {
  Q_ASSERT(!m_handle && !data.isEmpty());

  SECURITY_ATTRIBUTES attributes = {};
  attributes.nLength = sizeof(attributes);
  if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(
          SECTION_ACCESS, SDDL_REVISION_1, &attributes.lpSecurityDescriptor,
          nullptr)) {
    WindowsUtils::windowsLog("Failed to describe the access to the settings");
    return false;
  }
  auto guard =
      qScopeGuard([&] { LocalFree(attributes.lpSecurityDescriptor); });

  const QString name = sectionName(id);
  SetLastError(ERROR_SUCCESS);
  HANDLE handle = CreateFileMappingW(
      INVALID_HANDLE_VALUE, &attributes, PAGE_READWRITE, 0,
      static_cast<DWORD>(data.size()), (const wchar_t*)name.utf16());
  if (!handle || GetLastError() == ERROR_ALREADY_EXISTS) {
    WindowsUtils::windowsLog("Failed to create the memory for the settings");
    if (handle) {
      CloseHandle(handle);
    }
    return false;
  }

  m_handle = handle;

  m_view = MapViewOfFile(handle, FILE_MAP_WRITE, 0, 0, 0);
  if (!m_view) {
    WindowsUtils::windowsLog("Failed to write the settings");
    return false;
  }
  m_size = data.size();
  memcpy(m_view, data.constData(), m_size);
  return true;
}

// static
QByteArray TunnelSettingsSection::read(const QString& id) {
  const QString name = sectionName(id);
  HANDLE handle =
      OpenFileMappingW(FILE_MAP_READ, FALSE, (const wchar_t*)name.utf16());
  if (!handle) {
    WindowsUtils::windowsLog("Failed to open the memory with the settings");
    return {};
  }
  auto handleGuard = qScopeGuard([&] { CloseHandle(handle); });

  const void* view = MapViewOfFile(handle, FILE_MAP_READ, 0, 0, 0);
  if (!view) {
    WindowsUtils::windowsLog("Failed to read the settings");
    return {};
  }
  auto viewGuard = qScopeGuard([&] { UnmapViewOfFile(view); });

  // Whole pages, so a little more than what was written.
  MEMORY_BASIC_INFORMATION info;
  if (!VirtualQuery(view, &info, sizeof(info))) {
    WindowsUtils::windowsLog("Failed to get the size of the settings");
    return {};
  }
  return QByteArray(static_cast<const char*>(view),
                    static_cast<qsizetype>(info.RegionSize));
}

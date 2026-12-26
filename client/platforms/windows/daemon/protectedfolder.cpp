#include "protectedfolder.h"

#include <Windows.h>
#include <aclapi.h>
#include <sddl.h>

#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QScopeGuard>
#include <QStandardPaths>
#include <QUuid>

#include "logger.h"
#include "opensslFolders.h"

namespace {
Logger logger("ProtectedFolder");

// Full access for the system and administrators; nothing from the parent.
constexpr const auto PRIVATE_RIGHTS =
    L"O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)";
// The app shows and saves the service's log.
constexpr const auto READABLE_RIGHTS =
    L"O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;FRFX;;;BU)";

const wchar_t* toWide(const QString& path) {
  return reinterpret_cast<const wchar_t*>(path.utf16());
}

bool isSystemOrAdministrators(PSID sid) {
  return IsWellKnownSid(sid, WinLocalSystemSid) ||
         IsWellKnownSid(sid, WinBuiltinAdministratorsSid);
}

// Looks at the folder itself, also where it is a link to another one.
bool isProtected(const QString& path, bool isReadable) {
  HANDLE folder = CreateFileW(
      toWide(path), READ_CONTROL | FILE_READ_ATTRIBUTES,
      FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
      OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
      nullptr);
  if (folder == INVALID_HANDLE_VALUE) {
    return false;
  }
  auto closeFolder = qScopeGuard([&] { CloseHandle(folder); });

  FILE_BASIC_INFO info;
  if (!GetFileInformationByHandleEx(folder, FileBasicInfo, &info,
                                    sizeof(info)) ||
      !(info.FileAttributes & FILE_ATTRIBUTE_DIRECTORY) ||
      (info.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT)) {
    return false;
  }

  PSID owner = nullptr;
  PACL acl = nullptr;
  PSECURITY_DESCRIPTOR descriptor = nullptr;
  if (GetSecurityInfo(folder, SE_FILE_OBJECT,
                      OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
                      &owner, nullptr, &acl, nullptr,
                      &descriptor) != ERROR_SUCCESS) {
    return false;
  }
  auto freeDescriptor = qScopeGuard([&] { LocalFree(descriptor); });

  SECURITY_DESCRIPTOR_CONTROL control = 0;
  DWORD revision = 0;
  if (!owner || !acl || !isSystemOrAdministrators(owner) ||
      !GetSecurityDescriptorControl(descriptor, &control, &revision) ||
      !(control & SE_DACL_PROTECTED)) {
    return false;
  }
  constexpr DWORD READ_ONLY = FILE_GENERIC_READ | FILE_GENERIC_EXECUTE;
  for (DWORD i = 0; i < acl->AceCount; ++i) {
    ACCESS_ALLOWED_ACE* ace = nullptr;
    if (!GetAce(acl, i, reinterpret_cast<void**>(&ace)) ||
        ace->Header.AceType != ACCESS_ALLOWED_ACE_TYPE) {
      return false;
    }
    if (!isSystemOrAdministrators(&ace->SidStart) &&
        (!isReadable || (ace->Mask & ~READ_ONLY))) {
      return false;
    }
  }
  return true;
}

bool prepare(const QString& path, bool isReadable) {
  if (isProtected(path, isReadable)) {
    return true;
  }

  if (GetFileAttributesW(toWide(path)) != INVALID_FILE_ATTRIBUTES) {
    const QString aside =
        path + ".old-" + QUuid::createUuid().toString(QUuid::Id128);
    // Moves a link itself, not the folder it leads to.
    if (!MoveFileExW(toWide(path), toWide(aside), 0)) {
      logger.error() << "Cannot move a folder aside:" << GetLastError();
      return false;
    }
  }

  SECURITY_ATTRIBUTES attributes = {sizeof(attributes), nullptr, FALSE};
  if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(
          isReadable ? READABLE_RIGHTS : PRIVATE_RIGHTS, SDDL_REVISION_1,
          &attributes.lpSecurityDescriptor, nullptr)) {
    return false;
  }
  auto freeDescriptor =
      qScopeGuard([&] { LocalFree(attributes.lpSecurityDescriptor); });
  // Fails when somebody has put a folder there meanwhile.
  if (!CreateDirectoryW(toWide(path), &attributes)) {
    logger.error() << "Cannot create a folder:" << GetLastError();
    return false;
  }
  return isProtected(path, isReadable);
}

// Beside the program, in the installation folder.
QString privateFolder() {
  return QString::fromStdWString(opensslFolders::programFolder() + L"\\run");
}
}  // namespace

bool ProtectedFolder::prepareLogFolder(const QString& path) {
  const QString folder = QDir::toNativeSeparators(path);
  const QString parent = QDir::toNativeSeparators(QFileInfo(path).path());
  return !path.isEmpty() && prepare(parent, true) && prepare(folder, true);
}

QString ProtectedFolder::writePrivateFile(const QByteArray& content) {
  if (!prepare(privateFolder(), false)) {
    return QString();
  }
  const QString path =
      privateFolder() + "\\" + QUuid::createUuid().toString(QUuid::Id128);
  QFile file(path);
  if (!file.open(QIODevice::WriteOnly | QIODevice::NewOnly)) {
    logger.error() << "Cannot create a private file";
    return QString();
  }
  const bool isWritten =
      file.write(content) == content.size() && file.flush();
  file.close();
  if (!isWritten) {
    file.remove();
    return QString();
  }
  return path;
}

void ProtectedFolder::removePrivateFiles() {
  if (!isProtected(privateFolder(), false)) {
    return;
  }
  QDir folder(privateFolder());
  for (const QString& name : folder.entryList(QDir::Files)) {
    folder.remove(name);
  }
}

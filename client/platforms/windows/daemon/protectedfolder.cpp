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
#include <string>
#include <vector>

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

bool isTrustedOwner(PSID sid) {
  if (isSystemOrAdministrators(sid)) {
    return true;
  }
  // Windows itself (TrustedInstaller) owns folders like Program Files.
  LPWSTR text = nullptr;
  if (!ConvertSidToStringSidW(sid, &text)) {
    return false;
  }
  auto freeText = qScopeGuard([&] { LocalFree(text); });
  return wcscmp(text,
                L"S-1-5-80-956008885-3418522649-1831038044-1853292631-"
                L"2271478464") == 0;
}

// Whether only the system and administrators can change the file or folder
// itself. Entries that only what is made in a folder takes over count, too.
bool isUnchangeableByOthers(const std::wstring& path) {
  PSID owner = nullptr;
  PACL acl = nullptr;
  PSECURITY_DESCRIPTOR descriptor = nullptr;
  if (GetNamedSecurityInfoW(
          path.c_str(), SE_FILE_OBJECT,
          OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION, &owner,
          nullptr, &acl, nullptr, &descriptor) != ERROR_SUCCESS) {
    return false;
  }
  auto freeDescriptor = qScopeGuard([&] { LocalFree(descriptor); });
  // Without a list everybody may do everything.
  if (!owner || !acl || !isTrustedOwner(owner)) {
    return false;
  }
  constexpr DWORD READ_ONLY = FILE_GENERIC_READ | FILE_GENERIC_EXECUTE |
                              GENERIC_READ | GENERIC_EXECUTE;
  for (DWORD i = 0; i < acl->AceCount; ++i) {
    ACCESS_ALLOWED_ACE* ace = nullptr;
    if (!GetAce(acl, i, reinterpret_cast<void**>(&ace))) {
      return false;
    }
    if (ace->Header.AceType == ACCESS_DENIED_ACE_TYPE) {
      continue;
    }
    if (ace->Header.AceType != ACCESS_ALLOWED_ACE_TYPE ||
        ((ace->Mask & ~READ_ONLY) && !isTrustedOwner(&ace->SidStart))) {
      return false;
    }
  }
  return true;
}

// The folder gets the rights that the installer gives it, and what is in it
// takes them over.
bool setInstallationRights(std::wstring path, bool isTop) {
  PSECURITY_DESCRIPTOR descriptor = nullptr;
  if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(
          READABLE_RIGHTS, SDDL_REVISION_1, &descriptor, nullptr)) {
    return false;
  }
  auto freeDescriptor = qScopeGuard([&] { LocalFree(descriptor); });
  PSID owner = nullptr;
  PACL acl = nullptr;
  BOOL isDefault = FALSE;
  BOOL hasAcl = FALSE;
  ACL nothing = {};
  if (!GetSecurityDescriptorOwner(descriptor, &owner, &isDefault) ||
      !GetSecurityDescriptorDacl(descriptor, &hasAcl, &acl, &isDefault) ||
      !InitializeAcl(&nothing, sizeof(nothing), ACL_REVISION)) {
    return false;
  }
  return SetNamedSecurityInfoW(
             path.data(), SE_FILE_OBJECT,
             OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION |
                 (isTop ? PROTECTED_DACL_SECURITY_INFORMATION
                        : UNPROTECTED_DACL_SECURITY_INFORMATION),
             owner, nullptr, isTop ? acl : &nothing, nullptr) == ERROR_SUCCESS;
}

// Puts a copy in the place of the file. A program that has the old file open
// keeps the old one. A copy gets the rights that the folder passes on.
bool replaceByCopy(const std::wstring& path) {
  const std::wstring id =
      QUuid::createUuid().toString(QUuid::Id128).toStdWString();
  const std::wstring copy = path + L".new-" + id;
  const std::wstring old = path + L".old-" + id;
  if (!CopyFileW(path.c_str(), copy.c_str(), TRUE)) {
    return false;
  }
  if (!MoveFileExW(path.c_str(), old.c_str(), 0)) {
    DeleteFileW(copy.c_str());
    return false;
  }
  if (!MoveFileExW(copy.c_str(), path.c_str(), 0)) {
    MoveFileExW(old.c_str(), path.c_str(), 0);
    DeleteFileW(copy.c_str());
    return false;
  }
  if (!DeleteFileW(old.c_str())) {
    // A program that runs, perhaps this one.
    setInstallationRights(old, false);
    MoveFileExW(old.c_str(), nullptr, MOVEFILE_DELAY_UNTIL_REBOOT);
  }
  return true;
}

struct RepairCount {
  int repaired = 0;
  int left = 0;
};

void repair(const std::wstring& path, bool isTop, RepairCount& count) {
  const DWORD attributes = GetFileAttributesW(path.c_str());
  if (attributes == INVALID_FILE_ATTRIBUTES) {
    ++count.left;
    return;
  }
  // The installer makes no links, and what one leads to is not ours.
  if (attributes & FILE_ATTRIBUTE_REPARSE_POINT) {
    logger.warning() << "A link in the installation folder is left alone:"
                     << QFileInfo(QString::fromStdWString(path)).fileName();
    return;
  }
  const bool isFolder = attributes & FILE_ATTRIBUTE_DIRECTORY;
  if (!isUnchangeableByOthers(path)) {
    const bool isReplaced = isFolder || replaceByCopy(path);
    const bool isRepaired = setInstallationRights(path, isTop) && isReplaced &&
                            isUnchangeableByOthers(path);
    ++(isRepaired ? count.repaired : count.left);
  }
  if (!isFolder) {
    return;
  }
  WIN32_FIND_DATAW entry;
  HANDLE search = FindFirstFileW((path + L"\\*").c_str(), &entry);
  if (search == INVALID_HANDLE_VALUE) {
    ++count.left;
    return;
  }
  // All names first, because copies come and go meanwhile.
  std::vector<std::wstring> names;
  do {
    names.push_back(entry.cFileName);
  } while (FindNextFileW(search, &entry));
  FindClose(search);
  for (const std::wstring& name : names) {
    if (name != L"." && name != L"..") {
      repair(path + L"\\" + name, false, count);
    }
  }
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

void ProtectedFolder::repairInstallationFolder() {
  RepairCount count;
  repair(opensslFolders::programFolder(), true, count);
  if (count.repaired > 0 || count.left > 0) {
    logger.warning() << "Rights in the installation folder repaired:"
                     << count.repaired << "not repaired:" << count.left;
  }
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

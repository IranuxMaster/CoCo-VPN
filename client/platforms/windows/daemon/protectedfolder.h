#ifndef PROTECTEDFOLDER_H
#define PROTECTEDFOLDER_H

#include <QByteArray>
#include <QString>

// CoCo: the service's own folders, which only the system and administrators may
// change.
class ProtectedFolder final {
 public:
  // Makes sure that the folder of the service's log is a real folder with the
  // right access rights. Anything else in its place is moved aside.
  static bool prepareLogFolder(const QString& path);

  // Writes a file that only the system and administrators can read, and returns
  // its path; empty when it failed. The caller removes it.
  static QString writePrivateFile(const QByteArray& content);

  // Looks at the owner and the rights of the installation folder and of
  // everything in it, and sets them right where somebody else could change
  // something; such a file is replaced by a copy of it. Links are left alone.
  // Says so in the log.
  static void repairInstallationFolder();

  // Removes what an earlier service has left behind.
  static void removePrivateFiles();
};

#endif  // PROTECTEDFOLDER_H

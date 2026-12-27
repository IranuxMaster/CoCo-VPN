#ifndef TUNNELSETTINGSSECTION_H
#define TUNNELSETTINGSSECTION_H

#include <QByteArray>
#include <QString>

// Memory shared by the background service and the tunnel service, which only
// the system account can open. The destructor clears and closes it; if the
// process ends early, Windows removes it.
class TunnelSettingsSection final {
  Q_DISABLE_COPY_MOVE(TunnelSettingsSection)

 public:
  TunnelSettingsSection() = default;
  ~TunnelSettingsSection();

  bool create(const QString& id, const QByteArray& data);

  static QByteArray read(const QString& id);

 private:
  void* m_handle = nullptr;  // a HANDLE
  void* m_view = nullptr;
  qsizetype m_size = 0;
};

#endif  // TUNNELSETTINGSSECTION_H

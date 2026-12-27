#ifndef PIPEGUARD_H
#define PIPEGUARD_H

#include <QString>

// CoCo: the access rights of a pipe that QLocalServer opens. Qt can only give
// everybody all rights. The rights belong to the name and come from the first
// program that opens it, so this opens the name first and keeps it.
class PipeGuard final {
 public:
  // Create it right before QLocalServer::listen() with the same name, and keep
  // it as long as the server.
  explicit PipeGuard(const QString& name);
  ~PipeGuard();
  Q_DISABLE_COPY_MOVE(PipeGuard)

  // False when another program already uses the name.
  bool isHeld() const { return m_pipe != nullptr; }

 private:
  void* m_pipe = nullptr;
};

#endif  // PIPEGUARD_H

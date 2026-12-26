#ifndef SERVICECONNECTION_H
#define SERVICECONNECTION_H

#include <QLocalSocket>
#include <QtRemoteObjects/QtROClientFactory>

// CoCo: the app's side of the pipes to the background service. Keys go over them, so on Windows the app talks only to the
// installed service and not to another program that uses the same name.
namespace serviceConnection
{
    // True when the connected socket is served by the installed service. Always true on other systems.
    bool isService(const QLocalSocket *socket);

    // The address of a pipe for QRemoteObjectNode::connectToNode().
    QUrl url(const QString &pipeName);
}

// As Qt's own "local" connection, plus the check before anything is read or sent.
class ServiceClientIo : public QtROClientIoDevice
{
    Q_OBJECT

public:
    explicit ServiceClientIo(QObject *parent = nullptr);
    ~ServiceClientIo() override;

    QIODevice *connection() const override;
    void connectToServer() override;
    bool isOpen() const override;

protected:
    void doClose() override;
    void doDisconnectFromServer() override;

private:
    void onStateChanged(QLocalSocket::LocalSocketState state);

    QLocalSocket *m_socket;
    bool m_isChecked = false;
};

#endif // SERVICECONNECTION_H

#include "serviceConnection.h"

#include <QDebug>
#include <QRemoteObjectNode>
#include <QUrl>

#ifdef Q_OS_WIN
    #include <QScopeGuard>
    #include <Windows.h>

    #include "version.h"
#endif

bool serviceConnection::isService(const QLocalSocket *socket)
{
#ifdef Q_OS_WIN
    // The number of the process alone could be used again after its end. Programs of a user never run in session 0.
    const HANDLE pipe = reinterpret_cast<HANDLE>(socket->socketDescriptor());
    ULONG processId = 0;
    ULONG session = 1;
    if (!GetNamedPipeServerProcessId(pipe, &processId) || !GetNamedPipeServerSessionId(pipe, &session) || session != 0) {
        return false;
    }

    // Windows knows the process of the installed service. Only an administrator can add a service or change its path.
    SC_HANDLE manager = OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT);
    if (!manager) {
        return false;
    }
    auto closeManager = qScopeGuard([&] { CloseServiceHandle(manager); });
    const QString name = QStringLiteral(SERVICE_NAME);
    SC_HANDLE service = OpenServiceW(manager, reinterpret_cast<const wchar_t *>(name.utf16()), SERVICE_QUERY_STATUS);
    if (!service) {
        return false;
    }
    auto closeService = qScopeGuard([&] { CloseServiceHandle(service); });
    SERVICE_STATUS_PROCESS status = {};
    DWORD size = 0;
    return QueryServiceStatusEx(service, SC_STATUS_PROCESS_INFO, reinterpret_cast<BYTE *>(&status), sizeof(status), &size)
           && status.dwProcessId != 0 && status.dwProcessId == processId;
#else
    Q_UNUSED(socket)
    return true;
#endif
}

QUrl serviceConnection::url(const QString &pipeName)
{
    static const QString scheme = [] {
        const QString name = QStringLiteral("cocoservice");
        qRegisterRemoteObjectsClient<ServiceClientIo>(name);
        return name;
    }();
    QUrl url;
    url.setScheme(scheme);
    url.setPath(pipeName);
    return url;
}

ServiceClientIo::ServiceClientIo(QObject *parent) : QtROClientIoDevice(parent), m_socket(new QLocalSocket(this))
{
    connect(m_socket, &QLocalSocket::readyRead, this, [this] {
        if (m_isChecked) {
            emit readyRead();
        }
    });
    connect(m_socket, &QLocalSocket::errorOccurred, this, [this](QLocalSocket::LocalSocketError error) {
        switch (error) {
#ifdef Q_OS_UNIX
        case QLocalSocket::ConnectionError:
        case QLocalSocket::ConnectionRefusedError:
#endif
        case QLocalSocket::ServerNotFoundError:
        // Another program has taken the name; the service can come back.
        case QLocalSocket::SocketAccessError:
        case QLocalSocket::UnknownSocketError:
        case QLocalSocket::PeerClosedError: emit shouldReconnect(this); break;
        default: qWarning() << "The connection to the service failed:" << error;
        }
    });
    connect(m_socket, &QLocalSocket::stateChanged, this, &ServiceClientIo::onStateChanged);
}

ServiceClientIo::~ServiceClientIo()
{
    close();
}

QIODevice *ServiceClientIo::connection() const
{
    return m_socket;
}

void ServiceClientIo::connectToServer()
{
    if (!isOpen()) {
        m_socket->connectToServer(url().path());
    }
}

bool ServiceClientIo::isOpen() const
{
    return !isClosing()
           && (m_socket->state() == QLocalSocket::ConnectedState || m_socket->state() == QLocalSocket::ConnectingState);
}

void ServiceClientIo::doClose()
{
    if (m_socket->isOpen()) {
        connect(m_socket, &QLocalSocket::disconnected, this, &QObject::deleteLater);
        m_socket->disconnectFromServer();
    } else {
        deleteLater();
    }
}

void ServiceClientIo::doDisconnectFromServer()
{
    m_socket->disconnectFromServer();
}

void ServiceClientIo::onStateChanged(QLocalSocket::LocalSocketState state)
{
    if (state == QLocalSocket::ConnectedState) {
        m_isChecked = serviceConnection::isService(m_socket);
        if (m_isChecked) {
            initializeDataStream();
            return;
        }
        qWarning() << "Another program answers in place of the CoCo VPN service";
    }
    // Refused here, or closed by the service.
    if ((state == QLocalSocket::ConnectedState || state == QLocalSocket::ClosingState) && !isClosing()) {
        m_isChecked = false;
        m_socket->abort();
        emit shouldReconnect(this);
    }
}

#ifndef XRAY_H
#define XRAY_H

#include <QString>

class Xray
{
public:
    static Xray& getInstance()
    {
        static Xray instance;
        return instance;
    }

    bool startXray(const QString& cfg);
    bool stopXray();

    // Every connection calls this first. An app that ended while connected with XRay or the DNS tunnel has left tun2socks
    // (Windows) and XRay running, and their routes would win against those of the new tunnel. The firewall stays as it is.
    void endLeftTunnel();
    bool isRunning() const { return m_isConfigured; }

private:
    static void ctxSockCallback(uintptr_t fd, void* ctx) {
        reinterpret_cast<Xray*>(ctx)->sockCallback(fd);
    }
    static void ctxLogHandler(char* str, void* ctx) {
        reinterpret_cast<Xray*>(ctx)->logHandler(str);
    }

    void sockCallback(uintptr_t fd);
    void logHandler(char* str);

    bool m_isConfigured = false;

#ifdef Q_OS_LINUX
    QByteArray m_defaultIfaceName;
#else
    int m_defaultIfaceIdx;
#endif

#ifdef Q_OS_MAC
    QString m_uplinkIfaceName;
    QString m_uplinkGateway;
#endif
};

#endif // XRAY_H

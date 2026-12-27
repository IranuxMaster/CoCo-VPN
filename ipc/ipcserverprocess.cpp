#include "ipcserverprocess.h"
#include "ipc.h"
#include "xray.h"
#include "serviceInput.h"
#include <QFile>
#include <QProcess>

#ifdef Q_OS_WIN
    #include "../client/platforms/windows/daemon/protectedfolder.h"
    #include "openvpnleftovers_win.h"
#endif

#ifndef Q_OS_IOS

IpcServerProcess::IpcServerProcess(QObject *parent) :
    IpcProcessInterfaceSource(parent),
    m_process(QSharedPointer<QProcess>(new QProcess()))
{
    connect(m_process.data(), &QProcess::errorOccurred, this, &IpcServerProcess::errorOccurred);
    connect(m_process.data(), QOverload<int, QProcess::ExitStatus>::of(&QProcess::finished), this, &IpcServerProcess::finished);
    connect(m_process.data(), &QProcess::readyRead, this, &IpcServerProcess::readyRead);
    connect(m_process.data(), &QProcess::readyReadStandardError, this, &IpcServerProcess::readyReadStandardError);
    connect(m_process.data(), &QProcess::readyReadStandardOutput, this, &IpcServerProcess::readyReadStandardOutput);
    connect(m_process.data(), &QProcess::started, this, &IpcServerProcess::started);
    connect(m_process.data(), &QProcess::stateChanged, this, &IpcServerProcess::stateChanged);

    connect(m_process.data(), &QProcess::errorOccurred, [&](QProcess::ProcessError error){
        qDebug() << "IpcServerProcess errorOccurred " << error;
        if (error == QProcess::FailedToStart) {
            removeConfigFile();
        }
    });
    connect(m_process.data(), &QProcess::finished, this, &IpcServerProcess::removeConfigFile);

}

IpcServerProcess::~IpcServerProcess()
{
    qDebug() << "IpcServerProcess::~IpcServerProcess";
    if (m_process->state() != QProcess::NotRunning) {
        m_process->kill();
        m_process->waitForFinished(1000);
    }
    removeConfigFile();
}

void IpcServerProcess::start()
{
    if (m_process->program().isEmpty()) {
        qDebug() << "IpcServerProcess failed to start, program is empty";
        emit errorOccurred(QProcess::FailedToStart);
        return;
    }
#ifdef Q_OS_WIN
    if (m_program == amnezia::PermittedProcess::OpenVPN) {
        if (m_process->state() != QProcess::NotRunning) {
            qWarning() << "IpcServerProcess: OpenVPN runs already";
            return;
        }
        if (m_config.isEmpty()) {
            qWarning() << "IpcServerProcess failed to start, OpenVPN has no accepted configuration";
            emit errorOccurred(QProcess::WriteError);
            return;
        }
        // The file is there only while OpenVPN runs.
        m_configFile = ProtectedFolder::writePrivateFile(m_config);
        m_config.clear();
        if (m_configFile.isEmpty()) {
            qWarning() << "The OpenVPN configuration cannot be written";
            emit errorOccurred(QProcess::WriteError);
            return;
        }
        // Level 1: OpenVPN may call the network tools of Windows, but no scripts.
        m_process->setArguments({ "--config", m_configFile, "--script-security", "1", "--verb", "3", "--management", "127.0.0.1",
                                  QString::number(m_managementPort), "--management-client" });
    }
#endif

    // One that was left, for example by an app that ended while connected, still holds the network adapter.
    if (m_program == amnezia::PermittedProcess::OpenVPN || m_program == amnezia::PermittedProcess::Tun2Socks) {
        Utils::killProcessByName(m_process->program());
    }
    if (m_program == amnezia::PermittedProcess::OpenVPN) {
        Xray::getInstance().endLeftTunnel();
#ifdef Q_OS_WIN
        OpenVpnLeftovers::removeRoutes(m_configFile);
#endif
    }
    m_process->start();
    qDebug() << "IpcServerProcess started, " << m_process->program();

    m_process->waitForStarted();
}

void IpcServerProcess::terminate() {
    m_process->terminate();
}

void IpcServerProcess::kill() {
    m_process->kill();
}

void IpcServerProcess::close()
{
    m_process->close();
}

void IpcServerProcess::setArguments(const QStringList &arguments)
{
#ifdef Q_OS_WIN
    if (m_program == amnezia::PermittedProcess::OpenVPN) {
        qWarning() << "Arguments for OpenVPN are refused, the service sets them";
        return;
    }
#endif
    const QStringList accepted = amnezia::sanitizeArguments(m_program, arguments);
    if (accepted.size() != arguments.size()) {
        qWarning() << "Unknown arguments were left out:" << arguments.size() - accepted.size();
    }
    m_process->setArguments(accepted);
}

bool IpcServerProcess::setOpenVpnConfig(const QString &config, int managementPort)
{
#ifdef Q_OS_WIN
    if (m_program != amnezia::PermittedProcess::OpenVPN || m_process->state() != QProcess::NotRunning || managementPort <= 0
        || managementPort > 65535) {
        qWarning() << "The OpenVPN configuration is refused: it does not fit the state of the process";
        return false;
    }
    m_config.clear();
    const serviceInput::Result result = serviceInput::openVpnConfig(config);
    if (!result.isAccepted()) {
        qWarning() << "The OpenVPN configuration is refused because of" << result.refusedFor;
        return false;
    }
    m_config = result.text;
    m_managementPort = managementPort;
    return !m_config.isEmpty();
#else
    Q_UNUSED(config)
    Q_UNUSED(managementPort)
    return false;
#endif
}

void IpcServerProcess::removeConfigFile()
{
    if (!m_configFile.isEmpty()) {
        QFile::remove(m_configFile);
        m_configFile.clear();
    }
}

void IpcServerProcess::setInputChannelMode(QProcess::InputChannelMode mode)
{
     m_process->setInputChannelMode(mode);
}

void IpcServerProcess::setProcessChannelMode(QProcess::ProcessChannelMode mode)
{
    m_process->setProcessChannelMode(mode);
}

void IpcServerProcess::setProgram(int programId)
{
    if (m_process->state() != QProcess::NotRunning) {
        qWarning() << "Another program is refused while one runs";
        return;
    }
    m_config.clear();
    if (programId <= static_cast<int>(amnezia::PermittedProcess::Invalid)
        || programId >= static_cast<int>(amnezia::PermittedProcess::PermittedProcessCount)) {
        qWarning() << "An unknown program is refused";
        programId = static_cast<int>(amnezia::PermittedProcess::Invalid);
    }
    m_program = static_cast<amnezia::PermittedProcess>(programId);
    m_process->setProgram(amnezia::permittedProcessPath(m_program));
    m_process->setArguments({});
}

QByteArray IpcServerProcess::readAll()
{
    return m_process->readAll();
}

QByteArray IpcServerProcess::readAllStandardError()
{
    return m_process->readAllStandardError();
}

QByteArray IpcServerProcess::readAllStandardOutput()
{
    return m_process->readAllStandardOutput();
}

bool IpcServerProcess::waitForStarted() {
    return m_process->waitForStarted();
}

bool IpcServerProcess::waitForStarted(int msecs) {
    return m_process->waitForStarted(msecs);
}

bool IpcServerProcess::waitForFinished() {
    return m_process->waitForFinished();
}

bool IpcServerProcess::waitForFinished(int msecs) {
    return m_process->waitForFinished(msecs);
}

#endif

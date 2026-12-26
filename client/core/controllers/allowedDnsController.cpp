#include "allowedDnsController.h"

AllowedDnsController::AllowedDnsController(SecureAppSettingsRepository* appSettingsRepository)
    : m_appSettingsRepository(appSettingsRepository)
{
}

bool AllowedDnsController::addDns(const QString &ip)
{
    QStringList dnsServers = getCurrentDnsServers();
    if (dnsServers.contains(ip)) {
        return false;
    }

    dnsServers.append(ip);
    m_appSettingsRepository->setAllowedDnsServers(dnsServers);
    return true;
}

void AllowedDnsController::addDnsList(const QStringList &dnsServers, bool replaceExisting)
{
    QStringList newDnsServers = replaceExisting ? QStringList() : getCurrentDnsServers();
    for (const QString &ip : dnsServers) {
        if (!newDnsServers.contains(ip)) {
            newDnsServers.append(ip);
        }
    }

    m_appSettingsRepository->setAllowedDnsServers(newDnsServers);
}

void AllowedDnsController::removeDns(int index)
{
    QStringList dnsServers = getCurrentDnsServers();
    if (index < 0 || index >= dnsServers.size()) {
        return;
    }

    dnsServers.removeAt(index);
    m_appSettingsRepository->setAllowedDnsServers(dnsServers);
}

QStringList AllowedDnsController::getCurrentDnsServers() const
{
    // Read every time: restoring a backup and resetting the settings change the list too
    return m_appSettingsRepository->getAllowedDnsServers();
}

bool AllowedDnsController::isListFromBackup() const
{
    return m_appSettingsRepository->areAllowedDnsServersFromBackup();
}

#ifndef ALLOWEDDNSCONTROLLER_H
#define ALLOWEDDNSCONTROLLER_H

#include <QStringList>

#include "core/repositories/secureAppSettingsRepository.h"

class AllowedDnsController
{
public:
    explicit AllowedDnsController(SecureAppSettingsRepository* appSettingsRepository);

    bool addDns(const QString &ip);
    void addDnsList(const QStringList &dnsServers, bool replaceExisting);
    void removeDns(int index);
    QStringList getCurrentDnsServers() const;
    bool isListFromBackup() const;

private:
    SecureAppSettingsRepository* m_appSettingsRepository;
};

#endif // ALLOWEDDNSCONTROLLER_H


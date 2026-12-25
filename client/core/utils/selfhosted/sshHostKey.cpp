#include "sshHostKey.h"

#include <QCryptographicHash>
#include <QHostAddress>
#include <QStandardPaths>

namespace sshHostKey
{
    QString normalizeFingerprint(const QString &value)
    {
        QString trimmed = value.trimmed();
        if (trimmed.startsWith(QLatin1String("SHA256:"))) {
            trimmed = trimmed.mid(7);
        }
        while (trimmed.endsWith(QLatin1Char('='))) {
            trimmed.chop(1);
        }
        return trimmed;
    }

    QString fingerprintOfBlob(const QByteArray &publicKeyBlob)
    {
        return normalizeFingerprint(QString::fromLatin1(QCryptographicHash::hash(publicKeyBlob, QCryptographicHash::Sha256).toBase64()));
    }

    bool isValidFingerprint(const QString &normalized)
    {
        if (normalized.size() != 43) {
            return false;
        }
        for (const QChar c : normalized) {
            const ushort u = c.unicode();
            const bool isBase64 = (u >= 'A' && u <= 'Z') || (u >= 'a' && u <= 'z') || (u >= '0' && u <= '9') || u == '+' || u == '/';
            if (!isBase64) {
                return false;
            }
        }
        return true;
    }

    Entry presentedKey(ssh_session session)
    {
        Entry entry;
        ssh_key key = nullptr;
        if (ssh_get_server_publickey(session, &key) != SSH_OK || key == nullptr) {
            return entry;
        }
        unsigned char *hash = nullptr;
        size_t length = 0;
        const int rc = ssh_get_publickey_hash(key, SSH_PUBLICKEY_HASH_SHA256, &hash, &length);
        entry.keyType = QString::fromLatin1(ssh_key_type_to_char(ssh_key_type(key)));
        ssh_key_free(key);
        if (rc != SSH_OK || hash == nullptr) {
            return {};
        }
        const QByteArray digest(reinterpret_cast<const char *>(hash), int(length));
        ssh_clean_pubkey_hash(&hash);
        entry.sha256 = normalizeFingerprint(QString::fromLatin1(digest.toBase64()));
        return entry;
    }

    QString serverFingerprint(ssh_session session)
    {
        return presentedKey(session).sha256;
    }

    bool matchesPin(ssh_session session, const QString &expected)
    {
        const QString pin = normalizeFingerprint(expected);
        if (pin.isEmpty()) {
            return true;
        }
        const QString presented = serverFingerprint(session);
        return !presented.isEmpty() && presented == pin;
    }

    Decision decide(const QString &carriedPin, const std::optional<Entry> &trusted, const Entry &presented)
    {
        if (!isValidFingerprint(presented.sha256)) {
            return Decision::NoKey;
        }
        if (!carriedPin.isEmpty()) {
            return normalizeFingerprint(carriedPin) == presented.sha256 ? Decision::Accept : Decision::CarriedMismatch;
        }
        if (!trusted || !isValidFingerprint(trusted->sha256)) {
            return Decision::Unknown;
        }
        return trusted->sha256 == presented.sha256 ? Decision::Accept : Decision::Changed;
    }

    QString hostPortKey(const QString &host, int port)
    {
        QString name = host.trimmed().toLower();
        if (name.startsWith(QLatin1Char('[')) && name.endsWith(QLatin1Char(']'))) {
            name = name.mid(1, name.size() - 2);
        }
        if (name.contains(QLatin1Char(':'))) {
            const QHostAddress address(name);
            if (!address.isNull()) {
                name = address.toString().toLower();
            }
        }
        while (name.endsWith(QLatin1Char('.'))) {
            name.chop(1);
        }
        return QStringLiteral("[%1]:%2").arg(name, QString::number(port > 0 ? port : 22));
    }

    bool parseHostInput(const QString &text, QString &host, int &port)
    {
        const QString value = text.trimmed();
        QString parsedHost = value;
        QString portText;
        if (value.startsWith(QLatin1Char('['))) {
            const qsizetype end = value.indexOf(QLatin1Char(']'));
            if (end < 0) {
                return false;
            }
            parsedHost = value.mid(1, end - 1);
            const QString rest = value.mid(end + 1);
            if (!rest.isEmpty()) {
                if (!rest.startsWith(QLatin1Char(':'))) {
                    return false;
                }
                portText = rest.mid(1);
                if (portText.isEmpty()) {
                    return false;
                }
            }
        } else if (value.count(QLatin1Char(':')) == 1) {
            const qsizetype colon = value.indexOf(QLatin1Char(':'));
            parsedHost = value.left(colon);
            portText = value.mid(colon + 1);
            if (portText.isEmpty()) {
                return false;
            }
        }

        int parsedPort = 22;
        if (!portText.isEmpty()) {
            bool ok = false;
            parsedPort = portText.toInt(&ok);
            if (!ok || parsedPort < 1 || parsedPort > 65535) {
                return false;
            }
        }
        if (parsedHost.isEmpty()) {
            return false;
        }
        host = parsedHost;
        port = parsedPort;
        return true;
    }

    QByteArray hostKeyAlgorithmsFor(const QString &keyType)
    {
        const QByteArray rsa = QByteArrayLiteral("rsa-sha2-512,rsa-sha2-256");
        QByteArrayList algorithms { QByteArrayLiteral("ssh-ed25519"), QByteArrayLiteral("ecdsa-sha2-nistp521"),
                                    QByteArrayLiteral("ecdsa-sha2-nistp384"), QByteArrayLiteral("ecdsa-sha2-nistp256"), rsa };
        const QByteArray preferred = keyType == QLatin1String("ssh-rsa") ? rsa : keyType.toLatin1();
        if (algorithms.removeOne(preferred)) {
            algorithms.prepend(preferred);
        }
        return algorithms.join(',');
    }

    void isolateSession(ssh_session session, const QString &keyType)
    {
        bool processConfig = false;
        ssh_options_set(session, SSH_OPTIONS_PROCESS_CONFIG, &processConfig);

        // A file that does not exist reads as "no known hosts"; '%' would start an expansion in libssh.
        QString noFile = QStandardPaths::writableLocation(QStandardPaths::AppDataLocation) + QStringLiteral("/ssh/none");
        noFile.replace(QLatin1Char('%'), QLatin1String("%%"));
        const QByteArray path = noFile.toUtf8();
        ssh_options_set(session, SSH_OPTIONS_KNOWNHOSTS, path.constData());
        ssh_options_set(session, SSH_OPTIONS_GLOBAL_KNOWNHOSTS, path.constData());

        ssh_options_set(session, SSH_OPTIONS_HOSTKEYS, hostKeyAlgorithmsFor(keyType).constData());
    }
} // namespace sshHostKey

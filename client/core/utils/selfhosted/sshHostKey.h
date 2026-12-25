#ifndef SSHHOSTKEY_H
#define SSHHOSTKEY_H

#include <optional>

#include <QByteArray>
#include <QString>

#include <libssh/libssh.h>

namespace sshHostKey
{
    // A host key as CoCo remembers it: the normalized SHA-256 fingerprint and the OpenSSH key type.
    struct Entry
    {
        QString sha256;
        QString keyType;
    };

    enum class Decision {
        Accept,
        Unknown, // no confirmed key for this server
        Changed, // differs from the key the user confirmed
        CarriedMismatch, // differs from the key the server's own settings require (webpack.ir)
        NoKey // the presented key could not be read
    };

    // "SHA256:abc=" or "abc" -> "abc": the form OpenSSH prints without prefix and padding.
    QString normalizeFingerprint(const QString &value);

    // True for the normalized form of a SHA-256 digest (43 base64 characters).
    bool isValidFingerprint(const QString &normalized);

    // OpenSSH-style SHA-256 fingerprint (base64 without padding, no prefix) of a public key blob.
    QString fingerprintOfBlob(const QByteArray &publicKeyBlob);

    // The host key a connected session presents; an empty fingerprint on failure.
    Entry presentedKey(ssh_session session);

    // The fingerprint of the host key a connected session presents, or empty on failure.
    QString serverFingerprint(ssh_session session);

    // True when expected is empty (no pin) or equals the presented host key.
    bool matchesPin(ssh_session session, const QString &expected);

    // The one rule for whether authentication may start. A carried pin, when there is one, is the only
    // authority; a malformed pin or stored entry never leads to Accept.
    Decision decide(const QString &carriedPin, const std::optional<Entry> &trusted, const Entry &presented);

    // Lookup key of a server: "[host]:port", so that IPv6 addresses stay unambiguous.
    QString hostPortKey(const QString &host, int port);

    // "host", "host:port", "[v6]", "[v6]:port" or a bare IPv6 address. False when it is none of these.
    bool parseHostInput(const QString &text, QString &host, int &port);

    // Host key algorithms to offer, the known key type first: a server with several keys then keeps
    // presenting the confirmed one, and a reinstalled server without that type can still be reached.
    QByteArray hostKeyAlgorithmsFor(const QString &keyType);

    // Call before ssh_connect. The session then depends only on CoCo's own settings, not on OpenSSH's
    // config and known_hosts files, so the same server always negotiates the same key.
    void isolateSession(ssh_session session, const QString &keyType = QString());
} // namespace sshHostKey

#endif // SSHHOSTKEY_H

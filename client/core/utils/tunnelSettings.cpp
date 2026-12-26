#include "tunnelSettings.h"

#include <QRandomGenerator>
#include <QStringList>
#include <QtEndian>

#include <algorithm>

namespace
{
    constexpr char magic[] = { 'C', 'V', 'T', '1' };
    constexpr qsizetype headerSize = sizeof(magic) + sizeof(quint32);
    constexpr int idSize = 32;
    constexpr qsizetype keySize = 32;
    constexpr qsizetype keyTextSize = 44; // in base64, with its padding
    const QString settingsStart = QStringLiteral("[Interface]");

    bool areKeysValid(const QString &settings)
    {
        bool hasPrivateKey = false;
        const QStringList lines = settings.split(QLatin1Char('\n'));
        for (const QString &fullLine : lines) {
            const QString line = fullLine.section(QLatin1Char('#'), 0, 0); // without a comment
            const QString name = line.section(QLatin1Char('='), 0, 0).trimmed();
            if (!name.endsWith(QLatin1String("Key"))) {
                continue;
            }
            const QByteArray text = line.section(QLatin1Char('='), 1).trimmed().toUtf8();
            const auto key = QByteArray::fromBase64Encoding(text, QByteArray::AbortOnBase64DecodingErrors);
            if (text.size() != keyTextSize || !key || key.decoded.size() != keySize) {
                return false;
            }
            hasPrivateKey = hasPrivateKey || name == QLatin1String("PrivateKey");
        }
        return hasPrivateKey;
    }
}

QString tunnelSettings::createId()
{
    quint32 random[idSize / 8];
    QRandomGenerator::system()->fillRange(random);
    return QString::fromLatin1(QByteArray::fromRawData(reinterpret_cast<const char *>(random), sizeof(random)).toHex());
}

bool tunnelSettings::isValidId(const QString &id)
{
    return id.size() == idSize && std::all_of(id.begin(), id.end(), [](QChar c) {
        return (c >= QLatin1Char('0') && c <= QLatin1Char('9')) || (c >= QLatin1Char('a') && c <= QLatin1Char('f'));
    });
}

QString tunnelSettings::serviceCommand(const QString &executable, const QString &id)
{
    return QStringLiteral("\"%1\" tunneldaemon %2").arg(executable, id);
}

QByteArray tunnelSettings::pack(const QString &settings)
{
    const QByteArray text = settings.toUtf8();
    if (!settings.startsWith(settingsStart) || !areKeysValid(settings) || text.size() > maxSize - headerSize) {
        return {};
    }
    QByteArray data(magic, sizeof(magic));
    const quint32 size = qToLittleEndian(static_cast<quint32>(text.size()));
    data.append(reinterpret_cast<const char *>(&size), sizeof(size));
    return data + text;
}

QString tunnelSettings::unpack(const QByteArray &data)
{
    if (data.size() < headerSize || !data.startsWith(QByteArray(magic, sizeof(magic)))) {
        return {};
    }
    const quint32 size = qFromLittleEndian<quint32>(data.constData() + sizeof(magic));
    if (size > data.size() - headerSize) {
        return {};
    }
    const QString settings = QString::fromUtf8(data.constData() + headerSize, size);
    return settings.startsWith(settingsStart) ? settings : QString();
}

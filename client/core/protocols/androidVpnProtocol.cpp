#include "androidVpnProtocol.h"

#include <QJsonArray>
#include <QJsonDocument>

#include "core/protocols/serverAnswerCheck.h"
#include "platforms/android/android_controller.h"

namespace
{
    // Keep synchronized with CHECK_INBOUND_TAG in Xray.kt, which adds the local port with this tag.
    const QString checkInboundTag = QStringLiteral("answer-check");

    // CoCo: the VPN service checks whether the XRay server answers, through a local port that must always lead to that
    // server. Which outbound that is, is decided here with the same code as on desktop. Without the rule there is no check.
    void routeServerCheck(QJsonObject &configuration)
    {
        for (const QString &key : { QStringLiteral("xray_config_data"), QStringLiteral("ssxray_config_data") }) {
            QJsonObject data = configuration.value(key).toObject();
            QJsonObject xrayConfig = QJsonDocument::fromJson(data.value(QLatin1String("config")).toString().toUtf8()).object();
            if (xrayConfig.isEmpty()) {
                continue;
            }
            QString ownInboundTag;
            const QJsonArray inbounds = xrayConfig.value(QLatin1String("inbounds")).toArray();
            for (const QJsonValue &inbound : inbounds) {
                const QJsonObject object = inbound.toObject();
                // The first one, as in Xray.kt
                if (object.value(QLatin1String("protocol")).toString().compare(QLatin1String("socks"), Qt::CaseInsensitive) == 0) {
                    ownInboundTag = object.value(QLatin1String("tag")).toString();
                    break;
                }
            }
            if (ServerAnswerCheck::routeToServer(xrayConfig, checkInboundTag, ownInboundTag)) {
                data["config"] = QString::fromUtf8(QJsonDocument(xrayConfig).toJson(QJsonDocument::Compact));
                configuration[key] = data;
            }
        }
    }
}

AndroidVpnProtocol::AndroidVpnProtocol(const QJsonObject &configuration, QObject* parent)
    : VpnProtocol(configuration, parent)
{ }

ErrorCode AndroidVpnProtocol::start()
{
    qDebug() << "AndroidVpnProtocol::start()";
    QJsonObject configuration = m_rawConfig;
    routeServerCheck(configuration);
    return AndroidController::instance()->start(configuration);
}

void AndroidVpnProtocol::stop()
{
    qDebug() << "AndroidVpnProtocol::stop()";
    setConnectionState(Vpn::ConnectionState::Disconnecting);
    AndroidController::instance()->stop();
}

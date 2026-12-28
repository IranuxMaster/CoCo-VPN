#include "errorStrings.h"

using namespace amnezia;

QString errorString(ErrorCode code) {
    QString errorMessage;

    switch (code) {

    // General error codes
    case(ErrorCode::NoError): errorMessage = QObject::tr("No error"); break;
    case(ErrorCode::UnknownError): errorMessage = QObject::tr("Unknown error"); break;
    case(ErrorCode::NotImplementedError): errorMessage = QObject::tr("Function not implemented"); break;
    case(ErrorCode::AmneziaServiceNotRunning): errorMessage = QObject::tr("Background service is not running"); break;
    case(ErrorCode::NotSupportedOnThisPlatform): errorMessage = QObject::tr("The selected protocol is not supported on the current platform"); break;

    // Server errors
    case(ErrorCode::ServerCheckFailed): errorMessage = QObject::tr("Server check failed"); break;
    case(ErrorCode::ServerPortAlreadyAllocatedError): errorMessage = QObject::tr("This port is already in use on your server. Choose another port for this connection method and install it again."); break;
    case(ErrorCode::ServerFixedPortBusyError): errorMessage = QObject::tr("Another program on your server is using a port that this connection method needs, and that port cannot be changed. Stop that program or install another connection method."); break;
    case(ErrorCode::ServerContainerMissingError): errorMessage = QObject::tr("Server error: Docker container missing"); break;
    case(ErrorCode::ServerDockerFailedError): errorMessage = QObject::tr("Docker could not set up this method on your server. Try again. If it happens again, restart the server and try once more."); break;
    case(ErrorCode::ServerCancelInstallation): errorMessage = QObject::tr("Installation canceled by user"); break;
    case(ErrorCode::ServerUserNotInSudo): errorMessage = QObject::tr("The user is not a member of the sudo group"); break;
    case(ErrorCode::ServerPacketManagerError): errorMessage = QObject::tr("Server error: Package manager error"); break;
    case(ErrorCode::ServerSudoPackageIsNotPreinstalled): errorMessage = QObject::tr("The sudo package is not pre-installed on the server"); break;
    case(ErrorCode::ServerUserDirectoryNotAccessible): errorMessage = QObject::tr("The server user's home directory is not accessible"); break;
    case(ErrorCode::ServerUserNotAllowedInSudoers): errorMessage = QObject::tr("Action not allowed in sudoers"); break;
    case(ErrorCode::ServerUserPasswordRequired): errorMessage = QObject::tr("The user's password is required"); break;
    case(ErrorCode::ServerDockerOnCgroupsV2): errorMessage = QObject::tr("Docker error: runc doesn't work on cgroups v2"); break;
    case(ErrorCode::ServerCgroupMountpoint): errorMessage = QObject::tr("Server error: cgroup mountpoint does not exist"); break;
    case(ErrorCode::DockerPullRateLimit): errorMessage = QObject::tr("Docker error: The pull rate limit has been reached"); break;
    case(ErrorCode::ServerLinuxKernelTooOld): errorMessage = QObject::tr("Server error: Linux kernel is too old"); break;
    case(ErrorCode::XrayServerConfigInvalid):
        errorMessage = QObject::tr("Server error: invalid or unreadable XRay server configuration");
        break;
    case(ErrorCode::XrayServerNoVlessClients):
        errorMessage = QObject::tr("Server error: XRay server has no VLESS clients");
        break;
    case(ErrorCode::XrayRealityKeysReadFailed):
        errorMessage = QObject::tr("Server error: failed to read XRay Reality keys from the server");
        break;
    case(ErrorCode::DnsttPublicKeyReadFailed):
        errorMessage = QObject::tr("Server error: failed to read the DNS tunnel key from the server");
        break;
    case(ErrorCode::ServerContainerRuntimeNotSupported): errorMessage = QObject::tr("Server error: The default container runtime available for installation on this server is not supported.\n Install Docker Engine on the server manually and try again."); break;
    case(ErrorCode::ContainerRuntimeServiceNotRunning): errorMessage = QObject::tr("Container runtime error: The container runtime service is not running.\n Check the container runtime service on the server, or wait about a minute and try again."); break;

    // Libssh errors
    case(ErrorCode::SshRequestDeniedError): errorMessage = QObject::tr("SSH request was denied"); break;
    case(ErrorCode::SshInterruptedError): errorMessage = QObject::tr("SSH request was interrupted"); break;
    case(ErrorCode::SshInternalError): errorMessage = QObject::tr("SSH internal error"); break;
    case(ErrorCode::SshPrivateKeyError): errorMessage = QObject::tr("Invalid private key or invalid passphrase entered"); break;
    case(ErrorCode::SshPrivateKeyFormatError): errorMessage = QObject::tr("The selected private key format is not supported, use openssh ED25519 key types or PEM key types"); break;
    case(ErrorCode::SshTimeoutError): errorMessage = QObject::tr("Timeout connecting to server"); break;
    case(ErrorCode::SshHostKeyMismatchError): errorMessage = QObject::tr("The server's identity (SSH host key) does not match the one webpack.ir confirmed. The connection was stopped to protect you. Contact webpack support."); break;
    case(ErrorCode::SshHostKeyUnknownError): errorMessage = QObject::tr("This server's code (SSH host key) has not been confirmed yet. Confirm it and try again."); break;
    case(ErrorCode::SshHostKeyChangedError): errorMessage = QObject::tr("The code of this server (SSH host key) has changed. The connection was stopped before your password or key was sent. Did you reinstall or rebuild this server? Then open its settings, choose Server identity and check the new code. If you did not, do not continue and check with your server provider: another computer may be answering in place of your server."); break;

    // Ssh scp errors
    case(ErrorCode::SshScpFailureError): errorMessage = QObject::tr("SCP error: Generic failure"); break;

    // Local errors
    case (ErrorCode::OpenVpnConfigMissing): errorMessage = QObject::tr("The saved settings of this server are incomplete or damaged. Import its config again, or ask for a new one"); break;
    case (ErrorCode::OpenVpnManagementServerError): errorMessage = QObject::tr("The network settings of the VPN could not be applied. Close other VPN apps and connect again. If this happens again, restart the computer"); break;

    // Distro errors
    case (ErrorCode::OpenVpnExecutableMissing): errorMessage = QObject::tr("OpenVPN executable missing"); break;
    case (ErrorCode::AmneziaServiceConnectionFailed): errorMessage = QObject::tr("The app cannot reach its background service. Restart the computer and connect again. If this happens again, reinstall CoCo VPN"); break;
    case (ErrorCode::OpenSslFailed): errorMessage = QObject::tr("OpenSSL failed"); break;
    case (ErrorCode::DnsttClientExecutableMissing): errorMessage = QObject::tr("A file of the DNS tunnel is missing. Reinstall CoCo VPN, and check that your antivirus did not remove it"); break;
    case (ErrorCode::DnsttClientFailed): errorMessage = QObject::tr("DNS tunnel could not start. Check the DNS records of the tunnel domain, or try another DNS resolver"); break;
    case (ErrorCode::DnsttResolverUnreachable): errorMessage = QObject::tr("DNS tunnel: no usable DNS resolver. Add one in the protocol settings"); break;

    // VPN errors
    case (ErrorCode::XrayExecutableCrashed): errorMessage = QObject::tr("XRay could not be started. Connect again. If this happens again, import the config of this server again or use another connection method"); break;
    case (ErrorCode::Tun2SockExecutableCrashed): errorMessage = QObject::tr("The network adapter of the VPN stopped working. Close other VPN apps and connect again. If this happens again, restart the computer"); break;
    case (ErrorCode::ConnectionConfigInvalid): errorMessage = QObject::tr("The saved settings of this server are incomplete or damaged. Import its config again, or ask for a new one"); break;
    case (ErrorCode::TunnelNetworkSetupFailed): errorMessage = QObject::tr("The network settings of the VPN could not be applied. Close other VPN apps and connect again. If this happens again, restart the computer"); break;
    case (ErrorCode::ServerAddressNotFound): errorMessage = QObject::tr("The address of the server was not found. Check your internet connection, or try another network"); break;
    case (ErrorCode::OpenVpnConfigNotAllowed): errorMessage = QObject::tr("This OpenVPN profile has a setting that CoCo VPN does not allow, such as a plugin or the path of another file. Ask the provider for a profile without it"); break;
    case (ErrorCode::ServiceStopped): errorMessage = QObject::tr("CoCo VPN's background service stopped unexpectedly. The VPN is off and your internet is not protected now. Connect again"); break;
    case (ErrorCode::ServiceStoppedKillSwitchOn): errorMessage = QObject::tr("CoCo VPN's background service stopped unexpectedly and the VPN is off. Your internet is not protected until KillSwitch blocks it again. Connect again to bring the VPN back"); break;
    case (ErrorCode::OpenVpnAdaptersInUseError): errorMessage = QObject::tr("Can't connect: another VPN connection is active"); break;
    case (ErrorCode::OpenVpnUnknownError): errorMessage = QObject::tr("The VPN connection ended unexpectedly. The VPN no longer protects your internet traffic. Connect again, or try another connection method or server"); break;
    case (ErrorCode::OpenVpnTapAdapterError): errorMessage = QObject::tr("Can't setup OpenVPN TAP network adapter"); break;
    case (ErrorCode::AddressPoolError): errorMessage = QObject::tr("VPN pool error: no available addresses"); break;
    case (ErrorCode::TunnelActivationFailed): errorMessage = QObject::tr("The VPN tunnel could not be started. Check the server settings and try again"); break;
    case (ErrorCode::TunnelActivationFailedTrafficBlocked): errorMessage = QObject::tr("The VPN connection was lost or failed. KillSwitch is blocking the internet until you connect again or disconnect. To use another server, disconnect first"); break;
    case (ErrorCode::TunnelNoAnswer): errorMessage = QObject::tr("The server did not answer. It may be blocked on this network. Try another connection method or another server"); break;
    case (ErrorCode::TunnelNoAnswerTrafficBlocked): errorMessage = QObject::tr("The server did not answer. It may be blocked on this network. KillSwitch is blocking the internet: disconnect, then try another connection method or another server"); break;
    case (ErrorCode::TunnelNoAnswerStillTrying): errorMessage = QObject::tr("The server has not answered for a while. It may be blocked on this network. CoCo VPN keeps trying, and until then the apps that use the VPN have no internet. To stop, disconnect, then try another connection method or another server"); break;
    case (ErrorCode::AmneziaVpnConnected): errorMessage = QObject::tr("AmneziaVPN is connected, and only one of the two apps can be connected at a time. Disconnect AmneziaVPN, then connect again"); break;
    case (ErrorCode::DisconnectedForAmneziaVpn): errorMessage = QObject::tr("AmneziaVPN connected. Two VPNs do not work at the same time, so CoCo VPN disconnected"); break;
    case (ErrorCode::TunnelLostNoAnswer): errorMessage = QObject::tr("The VPN connection was lost and the server did not answer. The VPN no longer protects your internet traffic. Connect again, or try another connection method or server"); break;

    case (ErrorCode::ImportInvalidConfigError): errorMessage = QObject::tr("The config does not contain any containers and credentials for connecting to the server"); break;
    case (ErrorCode::ImportBackupFileUseRestoreInstead): errorMessage = QObject::tr("Backup files cannot be imported here. Use 'Restore from backup' instead."); break;
    case (ErrorCode::RestoreBackupInvalidError): errorMessage = QObject::tr("Backup file is corrupted or has invalid format"); break;
    case (ErrorCode::LegacyApiV1NotSupportedError): errorMessage = QObject::tr("This legacy subscription format is no longer supported"); break;
    case (ErrorCode::ConfigFormatVersionNotSupportedError): errorMessage = QObject::tr("This configuration was created in a newer version of the application and is not fully supported. Please update the application"); break;
    case (ErrorCode::RestoreBackupUnsupportedConfigsSkipped): errorMessage = QObject::tr("Some configurations from the backup were not restored because they require a newer version of the application"); break;
    case (ErrorCode::LegacyContainerNotSupportedError): errorMessage = QObject::tr("This protocol is no longer supported. Please select another protocol or remove this container from the server settings."); break;
    case (ErrorCode::ImportOpenVpnNotSupportedError): errorMessage = QObject::tr("This version of CoCo VPN does not support OpenVPN on this device. Ask for a profile with another protocol, such as AmneziaWG or XRay."); break;
    case (ErrorCode::AmneziaApiDisabledError): errorMessage = QObject::tr("CoCo VPN does not work with Amnezia subscriptions. Use a server of your own or a key made with CoCo VPN."); break;
    case (ErrorCode::ImportOpenConfigError): errorMessage = QObject::tr("Unable to open config file"); break;
    case (ErrorCode::NoInstalledContainersError): errorMessage = QObject::tr("VPN Protocols is not installed.\n Please install VPN container at first"); break;

    // Android errors
    case (ErrorCode::AndroidError): errorMessage = QObject::tr("VPN connection error"); break;
    case (ErrorCode::AndroidLibraryError): errorMessage = QObject::tr("A part of the app could not be loaded, so it cannot connect. Save a backup in the app settings first, then download CoCo VPN again and install it."); break;

    // Api errors
    case (ErrorCode::ApiConfigDownloadError): errorMessage = QObject::tr("Error when retrieving configuration from API"); break;
    case (ErrorCode::ApiConfigAlreadyAdded): errorMessage = QObject::tr("This config has already been added to the application"); break;
    case (ErrorCode::ApiConfigEmptyError): errorMessage = QObject::tr("In the response from the server, an empty config was received"); break;
    case (ErrorCode::ApiConfigSslError): errorMessage = QObject::tr("SSL error occurred"); break;
    case (ErrorCode::ApiConfigTimeoutError): errorMessage = QObject::tr("Server response timeout on api request"); break;
    case (ErrorCode::ApiMissingAgwPublicKey): errorMessage = QObject::tr("Missing AGW public key"); break;
    case (ErrorCode::ApiConfigDecryptionError): errorMessage = QObject::tr("Failed to decrypt response payload"); break;
    case (ErrorCode::ApiServicesMissingError): errorMessage = QObject::tr("Missing list of available services"); break;
    case (ErrorCode::ApiConfigLimitError): errorMessage = QObject::tr("The limit of allowed configurations per subscription has been exceeded"); break;
    case (ErrorCode::ApiNotFoundError): errorMessage = QObject::tr("Error when retrieving configuration from API"); break;
    case (ErrorCode::ApiUpdateRequestError): errorMessage = QObject::tr("Please update the application to use this feature"); break;
    case (ErrorCode::ApiSubscriptionExpiredError): errorMessage = QObject::tr("Your Premium subscription has expired.\n Please check your email for renewal instructions.\n If you haven't received an email, please contact our support."); break;
    case (ErrorCode::ApiPurchaseError): errorMessage = QObject::tr("Unable to process purchase"); break;
    case (ErrorCode::ApiSubscriptionNotActiveError): errorMessage = QObject::tr("No active subscription found"); break;
    case (ErrorCode::ApiNoPurchasedSubscriptionsError): errorMessage = QObject::tr("No purchased subscriptions found. Please purchase a subscription first"); break;
    case (ErrorCode::ApiTrialAlreadyUsedError): errorMessage = QObject::tr("This email address has already been used to activate a trial"); break;
    case (ErrorCode::ApiCaptchaRequiredError): errorMessage = QObject::tr("CAPTCHA verification is required"); break;
    case (ErrorCode::ApiCaptchaInvalidError): errorMessage = QObject::tr("CAPTCHA was incorrect. Please try again"); break;
    case (ErrorCode::ApiCaptchaRefreshError): errorMessage = QObject::tr("CAPTCHA refreshed. Please try again"); break;
    case (ErrorCode::ApiRateLimitError): errorMessage = QObject::tr("Too many requests. Please try again later"); break;
    case (ErrorCode::ApiPurchasePendingError):
#if defined(Q_OS_ANDROID)
        errorMessage = QObject::tr("Your payment is pending confirmation in Google Play. Once the payment is completed, the subscription will be added automatically on the next app launch.");
#elif defined(Q_OS_IOS) || defined(MACOS_NE)
        errorMessage = QObject::tr("Your payment is awaiting confirmation. Once it is approved, the subscription will be added automatically.");
#else
        errorMessage = QObject::tr("Your payment is pending confirmation. Please complete the payment and then restore your subscription.");
#endif
        break;
    case (ErrorCode::ApiNoPurchasesToRestore):
#if defined(Q_OS_ANDROID)
        errorMessage = QObject::tr("No purchases to restore. If you have an active subscription, make sure you're signed in with the same Google account used for the purchase.");
#elif defined(Q_OS_IOS) || defined(MACOS_NE)
        errorMessage = QObject::tr("No purchases to restore. If you have an active subscription, make sure you're signed in with the same Apple ID used for the purchase.");
#else
        errorMessage = QObject::tr("No purchases to restore. If you have an active subscription, make sure you're signed in with the same account used for the purchase.");
#endif
        break;

    // QFile errors
    case(ErrorCode::OpenError): errorMessage = QObject::tr("QFile error: The file could not be opened"); break;
    case(ErrorCode::ReadError): errorMessage = QObject::tr("QFile error: An error occurred when reading from the file"); break;
    case(ErrorCode::PermissionsError): errorMessage = QObject::tr("QFile error: The file could not be accessed"); break;
    case(ErrorCode::UnspecifiedError): errorMessage =  QObject::tr("QFile error: An unspecified error occurred"); break;
    case(ErrorCode::FatalError): errorMessage =  QObject::tr("QFile error: A fatal error occurred"); break;
    case(ErrorCode::AbortError): errorMessage =  QObject::tr("QFile error: The operation was aborted"); break;

    // Billing errors
    case(ErrorCode::BillingCanceled): errorMessage = QObject::tr("Transaction was canceled by the user"); break;
    case(ErrorCode::BillingError): errorMessage = QObject::tr("Billing error"); break;
    case(ErrorCode::BillingGooglePlayError): errorMessage = QObject::tr("Internal Google Play error, please try again later"); break;
    case(ErrorCode::BillingUnavailable): errorMessage = QObject::tr("Billing is unavailable, please try again later"); break;
    case(ErrorCode::SubscriptionAlreadyOwned): errorMessage = QObject::tr("You already own this subscription"); break;
    case(ErrorCode::SubscriptionUnavailable): errorMessage = QObject::tr("The requested subscription is not available for purchase"); break;
    case(ErrorCode::BillingNetworkError): errorMessage = QObject::tr("A network error occurred during the operation, please check the Internet connection"); break;

    case(ErrorCode::InternalError):
    default:
        errorMessage = QObject::tr("Internal error"); break;
    }

    return QObject::tr("ErrorCode: %1. ").arg(code) + errorMessage;
}

QDebug operator<<(QDebug debug, const ErrorCode &e)
{
    QDebugStateSaver saver(debug);
    debug.nospace() << "ErrorCode::" << int(e) << "(" << errorString(e) << ")";

    return debug;
}

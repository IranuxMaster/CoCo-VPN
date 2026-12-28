# CoCo VPN Architecture

Updated: 2026-12-26 (from `main` at `67d4113`). When this document and the code disagree, the code
wins: fix this document in the same change.

## 1. What the product is

CoCo VPN is a cross-platform VPN client (Windows, macOS, Linux, Android, iOS) that is a fork of the
open-source [Amnezia VPN Client](https://github.com/amnezia-vpn/amnezia-client), version 5.0.3.1.
Its own version starts at 0.1 (`AMNEZIAVPN_VERSION` in `CMakeLists.txt`). It does two jobs:

1. **Connect** a device to a VPN (OpenVPN, WireGuard, AWG (AmneziaWG, two variants), XRay (VLESS
   REALITY), the DNS tunnel, Shadowsocks over XRay). OpenVPN over Cloak and plain Shadowsocks are still
   in the code but can no longer be installed or used to connect (`ContainerUtils::isUnsupportedContainer`);
   IKEv2 can be managed on a server but not connected to in this version. What 0.1 offers: `docs/FEATURES.md`.
   OpenVPN is not offered on Android for now (`ContainerUtils::isSupportedByCurrentPlatform`,
   `ContainersModel::isInstallationAllowed`).
2. **Manage a self-hosted server**: from SSH credentials, the app installs each protocol as a Docker
   container on the user's own Linux VPS, then creates, renames, revokes and shares client configs.

CoCo-specific work (since the source snapshot of 2026-09-27, commit `323d8eb`) is mostly in the
second job: **batch account creation** with several protocols per account, **share templates**
(HTML / TXT with tags, a guided Persian RTL page per protocol, QR codes), Persian and English only,
the CoCo brand, and a Windows-only CI build. The primary test platform is Windows.

## 2. Repository layout

| Path | What it holds |
|---|---|
| `client/` | The app: C++17 / Qt 6.10 / QML. Everything below is under it unless noted. |
| `client/main.cpp`, `amneziaApplication.*` | Process entry, single-instance check, `QQmlApplicationEngine`, creates `CoreController`. |
| `client/core/controllers/` | Business controllers (no QML). `coreController.*` is the composition root that builds every repository, controller and model and registers them as QML context properties. |
| `client/core/controllers/selfhosted/` | Self-hosted server management: `installController` (install / remove containers over SSH), `exportController` (create client configs), `importController` (parse configs, keys, links), `usersController` (the server's `clientsTable`). |
| `client/core/controllers/api/` | Amnezia commercial service ("Amnezia Premium / Free"): subscriptions, store purchase, services catalog, news. Talks to `gatewayController`. Off in CoCo builds (§4). |
| `client/core/controllers/webpack/` | CoCo's webpack.ir client (`docs/integration/WEBPACK.md`): `webpackApiClient` (`/api/v1` envelope, token refresh), `webpackSession` (device sign-in, PKCE loopback for Google), `webpackDeviceKey` (this device's Ed25519 key), `webpackShop` (plans, wallet, top-up checkout, balance polling), `webpackPurchases` (order with an idempotency key kept until a definite answer, build tracking), `webpackServers` (account servers and their SSH access), `webpackSudoSetup` (one-time passwordless sudo), `webpackIntegration` (owns them all). QML sees them through `WebpackUiController` (`WebpackController`). |
| `client/core/controllers/gatewayController.*` | Encrypted HTTP client for the Amnezia API gateway (RSA + AES, proxy fallback through S3 lists). Refuses every request in CoCo builds (§4). |
| `client/core/configurators/` | Build a client config per protocol (`awgConfigurator`, `xrayConfigurator`, ...). |
| `client/core/installers/` | Per-container install steps (`awgInstaller`, `xrayInstaller`, `sftpInstaller`, ...). |
| `client/core/protocols/` | Runtime VPN protocol drivers on the device (`VpnProtocol` subclasses). |
| `client/core/models/` | Plain data: server descriptions, container / protocol configs, API configs. |
| `client/core/repositories/` | `SecureServersRepository` (the saved servers) and `SecureAppSettingsRepository` (app settings), both over `SecureQSettings` (encrypted settings, keychain-backed key). |
| `client/core/utils/` | Enums (`containerEnum.h`, `protocolEnum.h`, `errorCodes.h`), SSH (`selfhosted/sshClient`, `sshSession`), `scriptsRegistry` (server script lookup), serialization of share links (`serialization/`: vless, vmess, trojan, ss), QR codes, IPC client, migrations. |
| `client/ui/controllers/` | QML-facing controllers (`*UiController`). They adapt core controllers to QML; QML names differ (see `docs/ai/CODE_MAP.md` §1). `selfhosted/exportUiController` holds CoCo's account groups and share templates. |
| `client/ui/models/` | `QAbstractListModel`s for QML (servers, containers, protocol settings, API models). |
| `client/ui/qml/` | QML UI: `main2.qml`, `Pages2/` (one file per page, `Page<Name>.qml`), `Components/`, `Controls2/` (design-system controls), `Config/GlobalConfig.qml`, `qml.qrc`. |
| `client/ui/share/` | CoCo share templates (HTML parts: `document.html` wrapper, `account.html`, one guide per protocol). Bundled through a qrc. |
| `client/server_scripts/` | Bash scripts the app runs on the VPS over SSH: host preparation (`prepare_host.sh`, `install_docker.sh`, `setup_host_firewall.sh`) and one folder per container (`Dockerfile`, `configure_container.sh`, `run_container.sh`, `start.sh`, templates). Bundled by `serverScripts.qrc`; `$VARS` placeholders come from `scriptsRegistry` (`genBaseVars`, `gen<Protocol>Vars`) and are filled by `SshSession::replaceVars`. |
| `client/platforms/` | OS code: `windows/` (daemon, firewall, split tunnel, WireGuard tunnel service), `macos/`, `linux/`, `android/`, `ios/`, `dummy/`. |
| `client/daemon/`, `client/mozilla/` | WireGuard daemon and network-watcher code taken from Mozilla VPN. |
| `client/android/` | Android app (Kotlin/Java, Gradle): `VpnService`, AWG / OpenVPN / XRay modules, billing. |
| `client/ios/`, `client/macos/` | Swift / Objective-C, Network Extension for iOS and macOS NE. |
| `client/translations/` | Qt `.ts` files. Only `amneziavpn_fa_IR.ts` is compiled (English is the source text); the others remain in source unused. |
| `client/tests/` | Qt Test executables (CTest), built with `-DAMNEZIA_BUILD_TESTS=ON`. |
| `service/` | Privileged background service (`CoCoVPN-service` on Windows, `AmneziaVPN-service` elsewhere): routes, kill switch, TUN, DNS, XRay process, TAP driver on Windows. |
| `ipc/` | Qt Remote Objects interfaces (`ipc_interface.rep`, `ipc_process_interface.rep`) between the client and the service. |
| `common/` | Code shared by client and service (logger, crypto utils). |
| `recipes/`, `conanfile.py`, `cmake/` | Conan 2 recipes for native dependencies (OpenVPN, OpenSSL, libssh, awg-*, xray bindings, tun2socks, wintun, ...), CMake platform settings, packaging (CPack, signing). |
| `deploy/` | `build.sh` / `build.bat` (the only supported build entry points), installer scripts (Qt IFW, WiX), OS service files. |
| `.github/workflows/` | `windows-build.yml` (CoCo's working build, on pull requests and pushes to `main`), `linux-tests.yml` (Qt tests against a test server on the runner, scripts in `deploy/ci/`), `release.yml` (runs those on a tag and makes a draft release, `docs/ai/RELEASE.md`), `deploy.yml` (inherited from upstream, multi-platform, started by hand only; see KNOWN_ISSUES), `graphify.yml`, `ai-docs.yml`. |
| `docs/` | This documentation set (`docs/ai/`, `docs/integration/`, `ROADMAP.md`) and upstream PlantUML workflows. |

## 3. Runtime model

```mermaid
flowchart LR
  subgraph Device
    QML[QML UI<br/>client/ui/qml] -->|context properties| UIC[Ui controllers<br/>client/ui/controllers]
    UIC --> CC[Core controllers<br/>client/core/controllers]
    CC --> REPO[(SecureQSettings<br/>servers + settings)]
    CC --> VPNC[VpnConnection]
    VPNC --> PROTO[VpnProtocol drivers<br/>core/protocols]
    PROTO -->|Qt Remote Objects IPC| SVC[CoCoVPN-service<br/>service/ + daemon]
    SVC --> OS[(TUN, routes, firewall,<br/>kill switch, DNS)]
  end
  CC -->|SSH libssh| VPS[(User VPS<br/>Docker containers per protocol)]
  CC -->|HTTPS /api/v1| WP[(webpack.ir<br/>plans, wallet, orders, servers)]
```

- **Composition root.** `CoreController` (`client/core/controllers/coreController.cpp`) creates the
  repositories, core controllers, UI controllers and models, wires their signals
  (`coreSignalHandlers.cpp`) and registers them with `setQmlContextProperty`. There is no DI
  container; a new controller is added there.
- **Two controller layers.** Core controllers hold logic and are testable without QML; UI
  controllers expose `Q_PROPERTY` / `Q_INVOKABLE` / slots to QML and translate errors. Keep new
  logic in `core/` and keep UI controllers thin (CoCo's `ExportUiController` does not yet follow
  this; see KNOWN_ISSUES KI-04).
- **Navigation.** `PageController.goToPage(PageEnum.X)` loads `client/ui/qml/Pages2/X.qml`
  (`PageLoader::PageEnum` in `client/ui/utils/pageEnum.h`; the file must also be in `qml.qrc`).
- **Desktop privilege split.** The UI process is unprivileged. Anything needing root or admin
  (routes, TUN, firewall, kill switch, DNS, starting XRay) is a slot on `IpcInterface`
  (`ipc/ipc_interface.rep`) implemented in `ipc/ipcserver.cpp` inside the service. WireGuard and AWG
  on desktop go through the Mozilla-derived daemon (`client/daemon/`, `platforms/*/daemon/`).
  The service checks the settings it is given and starts nothing else (`ipc/serviceInput`). On Windows it writes the
  OpenVPN configuration itself, into a folder of its own, and answers only the person at the PC, administrators and the
  system; the app talks only to the installed service.
- **"Connected" over XRay and the DNS tunnel (CoCo, desktop).** XRay accepts connections on its local port by itself,
  so `XrayProtocol` asks through that port (`core/protocols/serverAnswerCheck`) and says "Connected" only after bytes
  have come back: an ordinary TLS greeting to the site named in the profile and to the connection's DNS servers, and an
  ordinary DNS question to those servers, at most three at once. The check has a local port of its own with its own
  password and a routing rule that ties it to the profile's server (`ServerAnswerCheck::routeToServer`); if the profile
  does not say clearly which outbound that is, there is no check. `DnsttProtocol` waits for the handshake of
  `dnstt-client` instead. A first connection does this before it changes routes and has a limit (30 s, DNS tunnel
  60 s); a reconnect sets up the tunnel first (`trafficRouted`) and then waits without a limit, with pauses that
  grow to about 30 s, while
  `VpnConnection::checkUplink` starts it again when the computer's network has changed. With the strict kill switch the
  server (`resetKillSwitchAllowedRange`; on Windows XRay runs inside the service, which is allowed anyway) or the DNS
  tunnel (`allowDnsTunnel`; on Windows only the program `dnstt-client`) is allowed before that, until
  `disableKillSwitch`.
  On Android the same questions go through a local port of XRay (`ServerAnswerCheck.kt`; the app's
  `androidVpnProtocol.cpp` adds the rule for the server). When a person connects, the VPN interface comes after the
  answer, with the same limits; when Android starts the VPN itself (always-on), the interface comes first, so nothing
  goes around it, and there is no limit.
- **A DNS tunnel whose server falls silent (CoCo).** `dnstt-client` ends its session two to four minutes after the
  server's last word, also when only the server program has started again, but it runs on. It says so in its output for
  the next connection (`dnstt::isSessionLost`); `DnsttProtocol` then emits `reconnectNeeded`, and `VpnConnection` starts
  the reconnect it also uses after a network change: one new client, which waits without a limit. After ten seconds of
  any reconnect with the kill switch on the home page says on Windows that the internet is blocked meanwhile
  (`ConnectionUiController::isLongReconnectBlocked`; not for IKEv2, which the kill switch does not cover).
- **DNS with the kill switch on (CoCo, Windows).** The connection's DNS servers are allowed on port 53 through the tunnel's
  adapter only (`WindowsFirewall::enablePeerTraffic`, `dnsserverrule.h`). A server on this computer, on a network it is
  attached to (a home router), outside the connection's address ranges or kept out of the tunnel (the VPN server's own
  address, excluded sites) is allowed on every adapter, and so is the user's list of allowed DNS servers.
- On Windows a reconnect of XRay or the DNS tunnel with the ordinary kill switch on starts with `blockTraffic`: the
  service lets only itself (and `dnstt-client`) through until `enablePeerTraffic` has added the rules of the new tunnel.
  The service never ends this block after a time (`KillSwitch`): a start that takes too long has to end in the app with
  `fail()`, which shows the block. Without a network the tunnel's rules go in all the same, and `checkUplink` starts the
  reconnect again when it is back. When such a connection is lost for good (`tun2socks` or
  `dnstt-client` ends, or the reconnect fails) the same block stays, and the app shows it like the block of
  a lost WireGuard connection (`trafficBlockedChanged`, error 705). It ends when the user disconnects and
  when no app is connected to the service any more (`LocalServer`). "Connect again" with WireGuard, AmneziaWG, XRay or the
  DNS tunnel starts inside the block (`keepTrafficBlocked`, `takeTrafficBlock`), so XRay then gets the address of a server
  that its profile names (`addServerAddress`). A lost OpenVPN connection hands its own block (`disableAllTraffic`) over in
  the same way on Windows; where it cannot, the request is refused. OpenVPN and IKEv2 cannot start inside the block, so the app asks first
  (`openInternetQuestionRequested`), and only "Connect anyway" goes on: it disconnects, which opens the internet, and
  connects (`connectAnyway`). `VpnConnection` itself refuses a request that would have to end the block. With the strict
  kill switch the internet stays closed without a tunnel, so nothing is asked.
- Ending the app ends such a block too. "Quit" in the tray and "Close application" therefore go through
  `ConnectionUiController::closeApplication`, which asks first while the internet is blocked (`closeQuestionRequested`).
  So does `AmneziaApplication::forceQuit`, where a request from another program ends up, such as "Close window" in the
  taskbar while another program is in front. `osSignalHandler.cpp` keeps such a request from Qt, whose close event would
  hide the window again.
  The installer, the uninstaller and the end of the Windows session do not come through there.
- On Windows `VpnConnection` watches the service through the state of its `IpcInterface` replica, for every protocol. When
  the service ends during a connection, the connection ends with a message and a notification (errors 715 and 716).
  When the replica is valid again and the kill switch is on, the app asks for `blockTraffic`, shows the block, and only
  then ends what is left of the old tunnel (`blockAfterServiceLoss`): the protocol leaves the firewall alone
  (`leaveTrafficBlock`), and the service ends programs that the service before it had started (`endLeftTunnel`). The user
  goes on from the block of a lost connection. The app does not connect by itself. If the block cannot be set, a second
  message (715) says that the internet is not protected.
- **DNS tunnel (CoCo, `DockerContainer::Dnstt`).** Server: container `amnezia-dnstt` = dnstt-server on UDP 53
  (published on the default-route address only) in front of a loopback VLESS inbound; it reuses
  `XrayProtocolConfig` (with a `dnstt` block), `XrayConfigurator` and `XrayInstaller` (subclass
  `DnsttInstaller`). Desktop: `DnsttProtocol` routes the chosen resolver around the tunnel, starts the
  unprivileged `dnstt-client` (Conan recipe `recipes/dnstt`, installed beside `tun2socks` on Windows) and wraps an
  `XrayProtocol` pointed at it; the service skips the uplink socket binding for loopback-only XRay configs. The
  connection's DNS servers are kept different from the resolver (`withDnsServersApartFrom`).
  Android: `VpnProto.DNSTT` runs `Dnstt.kt` (xray module) in the XRay service process; it starts `dnstt-client`
  (shipped as `libdnstt.so` in that module's jniLibs) as a child process, keeps CoCo's own app out of the VPN
  so the child's queries bypass the tunnel, and hands `Xray.instance` the config pointed at the local port.
  Rules shared by all of these: `core/utils/dnstt/dnsttUtils`. Plan: `docs/plans/D1-dns-tunnel.md`.
- **Mobile.** Android runs the tunnel in `client/android` (`AmneziaVpnService.kt`), each protocol family in its own
  service process. Never link a VPN library to the app or list it in `QT_ANDROID_EXTRA_LIBS`: Qt would load it into
  the screen process too, and two Go runtimes in one process crash it (`client/cmake/android.cmake`). iOS and macOS NE
  run the tunnel in a Network Extension (`client/ios`, `client/platforms/ios`); `androidVpnProtocol.cpp` and the iOS
  controller bridge from C++.
- **Persistence.** All state is local: `SecureQSettings` (`client/secureQSettings.*`) encrypts values;
  the key lives in the OS keychain (qtkeychain submodule). Keys of note: servers (`Servers/...` via
  `SecureServersRepository`), `Conf/gatewayEndpoint`, and CoCo's `Sharing/accountGroups`,
  `Sharing/templates`, `Sharing/templateDefaults` (JSON, written by `ExportUiController`), and the
  encrypted `Webpack/*` keys (`session` holds only the refresh token and profile, `deviceKey`,
  `purchases`, `servers`; `Webpack/baseUrl` is plain). `Webpack/*` is not part of backups. SSH host keys: `sshClient` settles the
  server's identity before it signs in. A server from webpack.ir carries `cocoHostKeySha256`, the only key accepted for
  it; for every other server the key must be one the user confirmed, kept per host and port in
  `Servers/sshKnownHosts` (`SshTrustStore`, encrypted, part of backups). An unknown or changed key stops the
  operation with an error code, and `SshTrustUiController` opens `HostKeyDrawer.qml`; the user then starts the
  operation again (the add-server page does so itself). OpenSSH's own config and known_hosts are not used. Settings
  migrations: `client/core/utils/migrations.cpp`.

## 4. Main flows

| Flow | Path through the code |
|---|---|
| Add a self-hosted server | `PageSetupWizardCredentials.qml` -> `InstallController` (QML) = `InstallUiController` -> `core/controllers/selfhosted/installController` -> `sshClient` runs `server_scripts/prepare_host.sh`, `install_docker.sh`, then per container `build_container.sh` + `<container>/configure_container.sh` + `run_container.sh` -> the server is saved through `SecureServersRepository`. |
| Connect | `ConnectButton.qml` -> `ConnectionController` (QML) = `ConnectionUiController` -> `connectionController` -> `VpnConnection` -> a `VpnProtocol` subclass -> IPC to the service (desktop) or the platform VPN service (mobile). |
| Create one client config | `PageShare.qml` -> `ExportController` (QML) = `ExportUiController` -> `core/.../exportController` -> the protocol's configurator adds the peer / user on the server over SSH and `usersController` updates the server's `clientsTable`. |
| Batch accounts (CoCo) | `PageShare.qml` -> `ExportUiController::startAccountBatch` -> `createNextBatchAccount` (one account and protocol per step; each step runs `ExportController::generate*Config` and `UsersController::appendClient` on a private instance in a `QtConcurrent` worker, `handleBatchResult` updates the group on the GUI thread; `cancelAccountBatch` stops before the next step) -> group saved to `Sharing/accountGroups`. |
| Share templates (CoCo) | `PageSettingsShareTemplates.qml` and `PageShare.qml` -> `ExportUiController` (`upsertShareTemplate`, `renderAccountsWithTemplates`, `openHtmlPreview`); the parts come from `client/ui/share/*.html`; tags are replaced in one pass. |
| Buy a server (CoCo, webpack.ir) | Entry hidden in 0.1 (`CLIENT_ENABLE_WEBPACK_SHOP` is 0, read through `webpackShopPolicy.h`; saved purchases are not followed then). `PageSetupWizardConfigSource.qml` -> `PageWebpackShop.qml` -> `WebpackController` = `WebpackUiController` -> `webpack::Shop` (plans, wallet; for a shortfall a checkout opened in the system browser and the balance polled) -> `webpack::Purchases::placeOrder` (wallet payment with this device's key and a CoCo-made login) -> order and `/access` polled until installed -> `PageWebpackServers.qml` Config -> `webpackSudoSetup` (host key pinned, `webpack_grant_sudo.sh`) -> `InstallUiController::setProcessedServerCredentials` -> `PageSetupWizardEasy` (the normal install). |
| Import | Text key, file, QR or `vpn://` link -> `ImportController` (QML) = `ImportUiController` -> `core/.../importController` (also parses vless/vmess/ss/trojan through `utils/serialization`). |
| Amnezia Premium / Free (off) | `CLIENT_ENABLE_AMNEZIA_API` is 0 in `client/cmake/branding/common.cmake`, read through `core/utils/amneziaApiPolicy.h`. Then no gateway address or key is compiled in, `GatewayController` refuses every request before it looks up a host, imports of Amnezia subscriptions are refused, and a saved subscription is an ordinary list entry without protocols that cannot connect and can be removed. Android's `AmneziaVpnService.kt` also refuses a saved subscription configuration. With 1, the upstream path: `PageSetupWizardApiServicesList.qml` and the `PageSettingsApi*` pages -> `SubscriptionUiController` / `ServicesCatalogUiController` -> `core/controllers/api/*` -> `GatewayController`. Update checks use the same gateway (`updateController.cpp`). |

## 5. Build

Only through `deploy/build.sh` (Linux, macOS, Android, iOS) or `deploy\build.bat` (Windows). They run
CMake with the Conan provider (`cmake/conan_provider.cmake`), which builds the native recipes on the
first run (slow). Requirements: CMake 3.25+, Qt 6.10 with `qtremoteobjects qt5compat qtshadertools`,
Conan 2.28, a compiler for the target (MSVC 2022 on Windows), Go for some recipes, and
`git submodule update --init --recursive` (qtkeychain, SortFilterProxyModel, qtgamepad,
amneziawg-apple). The Windows CI build (`.github/workflows/windows-build.yml`) is the reference:
`deploy\build.bat --installer ifw` produces `deploy/build/CoCoVPN_*_windows_x64.exe`. Amnezia's
build-time values (`PROD_AGW_PUBLIC_KEY`, `*_S3_ENDPOINT`, `DEV_AGW_ENDPOINT`, `FREE_V2_ENDPOINT`,
`PREM_V1_ENDPOINT`) are defined empty in CoCo builds, whatever the environment holds
(`client/CMakeLists.txt`, `CLIENT_ENABLE_AMNEZIA_API`).

The app's internal names are still Amnezia's (`PROJECT AmneziaVPN`, `AmneziaApplication`,
`amnezia::` namespace, `AmneziaVPN-service` outside Windows, translation file names). The brand is set in
`client/cmake/branding/common.cmake`, installer scripts, `metadata/` and `.rc.in` files. On Windows every name that the
system sees is CoCo's own, so that the app works beside an installed AmneziaVPN: `docs/ai/CHANGE_MAP.md`, "Windows
identity". Do not rename
internal identifiers: it would make every upstream merge conflict.

## 6. Relationship to upstream

- CoCo is an independent product that takes selected upstream work after review and test. The policy (which
  paths follow upstream, what is taken and when, how a port is tested, licence) and the review log are in
  `docs/UPSTREAM.md`.
- The repository started as a snapshot (`323d8eb Import CoCo VPN source snapshot`) without upstream
  history, so `git merge upstream/dev` does not work. Fixes are ported one by one; the base to diff
  against is upstream commit `94b51df2` (5.0.3.1, which has no tag).
- Keep CoCo changes in new files or clearly bounded blocks where possible (new pages, new
  controllers, `client/ui/share/`), and keep upstream files' structure, to keep that diff small.
- Licence: GPL-3.0 (inherited). Distributed builds must publish their source.

## 7. Rules that follow from the architecture

1. QML never holds business logic or persistence; it calls a UI controller.
2. A UI controller never talks SSH, the network or `SecureQSettings` directly for new features;
   it calls a core controller or repository (existing CoCo code is the exception being drained, KI-04).
3. Every privileged action on desktop is an `IpcInterface` slot, never a direct system call from the
   UI process.
4. Server-side changes go in `client/server_scripts/`, never as command strings built from user
   input in C++. Values reach scripts as `$VAR` placeholders (`scriptsRegistry`, `SshSession::replaceVars`).
5. Secrets (SSH passwords, private keys, client configs) are stored only through `SecureQSettings`
   and never logged (`common/logger` writes user-visible log files).
6. User-facing text is `qsTr()` / `tr()` with a Persian translation in `client/translations/amneziavpn_fa_IR.ts`;
   layouts must work right-to-left.
7. New network services (for example webpack.ir) get their own client class under
   `client/core/controllers/` and their own settings keys, not new branches inside `GatewayController`
   (see `docs/integration/WEBPACK.md`).

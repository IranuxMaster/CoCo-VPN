# Build, Test and CI

## Build

| Target | Command | Notes |
|---|---|---|
| Windows installer | `deploy\build.bat --installer ifw` | What CI runs. Needs MSVC 2022 x64 (`ilammy/msvc-dev-cmd`), Qt 6.10.1 `win64_msvc2022_64` with `qtremoteobjects qt5compat qtshadertools` and `tools_ifw`, Conan 2.28 (`pip install "conan==2.28.0"`), `QT_INSTALL_DIR` set. Output `deploy/build/CoCoVPN_*_windows_x64.exe`. |
| Linux / macOS | `deploy/build.sh` | `-b <dir>` build folder (default `deploy/build`), `-t <target>`, `-f` clean, `--installer <name>` |
| Android APK | `deploy/build.sh -t android --sign --abi arm64-v8a` (start with a clean `deploy/build` when a native library moved: old copies stay in `android-build/libs`) | What `android-build.yml` runs on `ubuntu-latest`: Qt 6.10.1 `linux_gcc_64` + `android_arm64_v8a`, NDK 27.0.11718014, Java 17, Conan 2.28, `QT_ANDROID_KEYSTORE_*` set. Output `deploy/build/client/android-build/*.apk`, uploaded as `CoCoVPN_<version>_android_arm64-v8a_<release|test>-signed.apk`. |
| iOS / macOS NE | upstream scripts (`deploy.yml` jobs) | Not exercised by CoCo yet. |

The first build compiles the Conan recipes in `recipes/` (OpenSSL, libssh, OpenVPN, awg, xray
bindings, ...), which takes long; later builds reuse the Conan cache. Run
`git submodule update --init --recursive` first.

## Tests

Qt Test executables under `client/tests/`, registered with CTest when the build is configured with
`AMNEZIA_BUILD_TESTS=ON` (environment variable read by both build scripts):

```bash
AMNEZIA_BUILD_TESTS=ON deploy/build.sh
ctest --test-dir deploy/build --output-on-failure            # all
ctest --test-dir deploy/build -R XraySerializationTest       # one
```

| Test (CTest name) | Covers |
|---|---|
| `MultipleImportsTest`, `ConfigFormatVersionTest`, `XraySerializationTest`, `BackupFixtureTest`, `BackupExportImportTest` | Import of keys, files and links; config format versions; vless / vmess / trojan / ss / ssd links (made-up ones in the test itself); settings backup: `BackupFixtureTest` writes the file at `BACKUP_PATH`, `BackupExportImportTest` restores it. Keys come from `THIRD_PARTY_*_VPN_KEY`. |
| `ServerEditTest`, `ServerRenameTest`, `DefaultServerChangeTest`, `ServerEdgeCasesTest`, `ServersModelSyncTest`, `SignalOrderTest`, `SettingsSignalsTest` | `SecureServersRepository`, `ServersModel`, signal ordering |
| `Ui*ModelAndControllerTest` (servers, language, IP and app split tunnelling, allowed DNS, API services, news) | UI controller + model pairs. The API services and news tests have empty bodies (inherited), so they prove nothing. |
| `ConnectionTest`, `OpenSSLLibraryTest` | That the app asks for a connection for each protocol while its background service runs (no VPN connection is made), OpenSSL linkage |
| `AdminSelfHostedExportTest`, `SelfHostedServerSetupTest`, `MultipleExportsTest` (`client/tests/selfHostedAdmin/`) | Real SSH install and export against a live VPS. Need `SELF_HOSTED_SERVER_HOST_NAME`, `SELF_HOSTED_SERVER_SSH_PORT`, `SELF_HOSTED_SERVER_USER_NAME`, `SELF_HOSTED_SERVER_PASSWORD` (and `SELF_HOSTED_ADMIN_EXPORT_ROUND_TRIP_VPN_KEY` for the round trip). `MultipleExportsTest` and `SelfHostedServerSetupTest` save the keys and configs they made in `COCO_TEST_EXPORT_DIR` when set. Never put these values in the repository. They remove every container named `amnezia*` from that server. |
| `DnsttTunnelTest` (`client/tests/selfHostedAdmin/`) | Installs the DNS tunnel container over SSH and moves checksummed data both ways through the real dnstt-client, a DNS resolver, the container and XRay; checks that the traffic comes out of the container, that another server key gets nowhere and that it stops with the container. Also that the install is refused when another DNS server has port 53 on the server's address, and works next to one on a loopback address and on a server whose own traffic leaves through another VPN (the fixture sets this up). Must run on the server itself. Needs the `SELF_HOSTED_SERVER_*` values, `COCO_TEST_DNSTT_CLIENT` (path) and `COCO_TEST_DNS_RESOLVER` (`udp:<ip>:<port>`, a resolver that sends `t.coco-ci.example` to the server) and `COCO_TEST_TARGET_ADDRESS` (an address of that machine outside the private ranges, which XRay blocks), `COCO_TEST_SERVER_ADDRESS` (the address of its default route) and the right to open port 53. Not covered: `DnsttProtocol` (TUN, routes), Windows and Android clients, a delegated domain on the internet, filtered networks. |
| `WebpackApiTest`, `WebpackKeysTest`, `WebpackShopTest` (`client/tests/webpack/`) | webpack.ir client without network (`fakeNetwork.h`): envelope parsing, base-URL rules, token refresh, PKCE and the loopback parser, the device key (compared with `ssh-keygen` when installed), plans, shortfall rounding, checkout, balance polling, the order key kept until a definite answer, build tracking. The sudo setup and host-key pin need a real sshd and are not in CTest. |
| `DnsttUtilsTest` (`client/tests/dnstt/`) | DNS tunnel rules (`core/utils/dnstt/dnsttUtils`): tunnel-domain validation and the NS / glue records, MTU and key checks, resolver specs (`udp:` / `doh:` / `dot:`, IP only), dnstt-client arguments and the XRay config rewrite to the local dnstt port. The container and a real tunnel: `DnsttTunnelTest`. |
| `DnsttProtocolTest` (`client/tests/dnstt/`) | `DnsttProtocol` with a fake inner protocol: `dnstt-client` exits while the inner protocol starts, while one of its handlers waits, and around a stop |
| `ReconnectTest` | `VpnConnection` with a fake protocol: a reconnect starts again after every kind of stop, and a connect or disconnect asked for during a reconnect or a disconnect waits for its turn, the last one winning. An overlap with a real connect is not covered; a lost connection is tried again only while traffic is blocked and the servers are the same; no connection and no reconnect while AmneziaVPN is connected |
| `LogMaskTest` (`client/tests/testLogMask.cpp`) | The function that text from other programs goes through before it is logged (`common/logger/logMask.h`). |
| `OldLogTest` (`client/tests/testOldLog.cpp`) | The log file of an earlier version is removed once, on the first start (`Logger::removeOldLog`). |
| `PressGuardTest` (`client/tests/testPressGuard.cpp`) | The connect button ignores a second press within half a second, by the time of the click or key and not by the app's speed (`ui/utils/pressGuard`). |
| `SshHostKeyTrustTest` (`client/tests/ssh/`) | Server identity: the rule that decides whether sign-in may start, host input and lookup keys, the store of confirmed keys (restart, backup, threads), and real connections to a local `sshd` with new, confirmed and changed keys (skipped when `sshd` or `ssh-keygen` is missing). `HostKeyDrawer.qml` and `SshTrustUiController`: `deploy/ci/ui_add_server.py`. |
| Android (`run_android_tests.sh`) | OpenSSL and backup restore on a device or emulator; not registered with CTest |

Without their variables most of these tests skip their cases and still count as passed in CTest. For real results use
the `linux-tests.yml` workflow, whose `deploy/ci/run_tests.py` supplies the data and fails on any skip.

**Blind spots.** No test covers the webpack pages and `WebpackUiController`, or the share code: batch account creation, account groups, share
templates and their rendering (`ExportUiController`). The tag-replacement and file-name logic is pure
and is the first candidate for a test once it moves out of the UI controller (KNOWN_ISSUES KI-04).

## CI

| Workflow | Trigger | What it does |
|---|---|---|
| `windows-build.yml` | pull requests and pushes to `main` (docs-only changes skipped), manual | Builds the Windows IFW installer and uploads it as an artifact (1 day), then installs it from the command line on the runner, starts the service and the app itself, checks the app's window, takes a screenshot, makes a VPN connection and uninstalls (`deploy/smoke/windows-smoke.ps1`). Then it does so again beside a stand-in for AmneziaVPN and over an older CoCo build, clicking through the installer's own pages, and compares everything of the stand-in before and after each step; there the service and the app also connect although apps were chosen for split tunnelling, the app refuses to connect while the stand-in counts as connected, and when the stand-in connects later the app gives way (kill switch off) or stays connected and says so (kill switch on, also after its tunnel has ended) (`windows-beside-amnezia.ps1`; the real AmneziaVPN is not used; evidence in the `windows-smoke` artifact, 7 days). The connection (`windows-tunnel.ps1`) asks the installed service for a WireGuard and an AmneziaWG tunnel to a user-space peer on the runner (`tunnel-peer/`, Go) and fetches a page through each; a third round checks that a refused server is reported and leaves no tunnel behind, a fourth has the app itself import a profile and connect, then ends the tunnel, takes screenshots of what the user sees and presses the notice's button, then connects to a server that does not answer, and a fifth checks how the service handles the kill switch when a reconnect fails (failed and successful retries, the reconnect itself, a tunnel that ends before or after it connects, a server that does not answer, an idle profile without a keepalive, disconnecting, the app going away, the service stopping). Not covered: the app's other buttons and pages (its messages only by screenshot, except that a server did not answer), its system notification, its retry after a wake-up or Wi-Fi change (only `ReconnectTest`, with a fake protocol), a remote server, the kill switch with all traffic in the tunnel, split tunnelling, a default route through the tunnel, other protocols. Qt tests are off (`AMNEZIA_BUILD_TESTS: OFF`). |
| `linux-tests.yml` | pull requests and pushes to `main` touching the client, service, build or `deploy/ci/`; manual | Builds the client and all Qt tests on `ubuntu-22.04` and runs them against a test server on the runner itself: a throwaway SSH account with Docker, and an unbound resolver (`deploy/ci/linux-fixtures.sh`). `deploy/ci/run_tests.py` runs the tests in the order of `deploy/ci/tests.manifest`, makes the import keys from what `MultipleExportsTest` exported (`make_test_data.py`), and fails on a skipped case, a number of cases other than the manifest's, or a test missing from the manifest. It also collects the real secret values of the run (`secret_values.py`: the SSH password, the keys inside the installed containers, the exported keys and configs) and fails when one appears in a test's output or in the app's own log file, naming only its kind; a test's output is therefore printed when the test has ended. A new test or case needs its line or number in the manifest, and a test that installs something also names the kinds of secrets it makes and saves the configs it exports with `saveForOtherPrograms`. Not checked: the log of the background service and of iOS and Android. Before that, `deploy/ci/ui_add_server.py` starts the built app on a virtual screen (OCR and mouse clicks, English), adds a server through its pages up to the finished installation, changes the server's host key and checks that it is refused until it is replaced under Server identity; pictures in the `add-server-pictures` artifact (14 days). When you change a text on those pages, change it there too. No repository secrets. |
| `android-build.yml` | push to `main` and pull requests touching Android, UI, core code, `recipes/`, `conanfile.py` or CMake; manual | Builds a signed arm64-v8a APK (1 day) and checks its native libraries (`deploy/ci/android_libraries.py`: all VPN libraries present, none written in Go reachable from the screen process). Signs with `ANDROID_RELEASE_KEYSTORE_BASE64` / `_KEY_ALIAS` / `_KEY_PASS` when set, otherwise with a throwaway key made in the run. Gradle takes Maven Central artifacts from Google's mirror first, because Central answers shared runner addresses with HTTP 429 |
| `android-emulator.yml` | pull requests touching Android code, its native recipes or the import code; manual | Builds an x86_64 test APK with a throwaway key and starts it on an Android 14 emulator with the system language set to Persian (`deploy/ci/android-smoke.sh`): the app must start, open its second page after a tap, show readable Persian text there (`tesseract`), stay up, and refuse an OpenVPN file opened from another app with a message in Persian. Its screen process must not have loaded a library written in Go (`android_libraries.py` reads the APK, the test then reads the running process). Evidence (screenshots, logcat) in the `android-emulator` artifact, 7 days. It checks the same sources as the phone APK, not the same file: arm64 still needs a run on a phone. No VPN connection is made. |
| `from-source.yml` | pull requests changing this file or `cmake/recipes_bootstrap.cmake` | Builds the Windows installer and the Android APK with `COCO_CONAN_NO_PREBUILTS=1` and Amnezia's package server blocked, so every recipe compiles in the run. `deploy/smoke/check-source-build.sh` lists where each package came from and fails if one came from that server. Keeps no output. Amnezia's source repositories on GitHub are still needed. The outputs are not installed or started. Windows takes about 90 minutes. |
| `deploy.yml` | manual | Upstream's full multi-platform build and test matrix. Fails in this repository today (missing secrets and self-hosted runners such as `android-runner`); see KNOWN_ISSUES KI-06. |
| `tag-deploy.yml`, `tag-upload.yml` | tags / manual | Upstream release jobs, not adapted to CoCo. |
| `ai-docs.yml` | pull requests touching `client/` or the code map | `tools/codemap/build_codemap.py --check` |
| `graphify.yml` | push to `main` touching source | Rebuilds the Graphify graph and publishes it to the `graphify` branch |

## What an agent can check without a build

- `python3 -I tools/codemap/build_codemap.py --check`
- `bash -n client/server_scripts/<container>/*.sh` for edited server scripts
- That a new QML file is listed in `client/ui/qml/qml.qrc` and a new HTML part in `client/images/images.qrc`
- That new strings have a `fa_IR` entry

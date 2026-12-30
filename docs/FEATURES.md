# What version 0.1 contains

Updated: 2026-12-31. One line per feature: whether 0.1 offers it, and what has been seen to work. "In CI" means an
automated test in this repository. On an ordinary computer only one Windows 11 PC, with a server on its own network, has
been tried (a script pressed the buttons); the rows say what. What a test covers is in
`docs/ai/TESTING.md`, open limits are in `docs/ai/KNOWN_ISSUES.md`. A change that turns a feature on or off changes this
page in the same pull request.

The first published release is 0.1.0.1, with the Windows installer only; the Android column describes the code.

## Connecting

| Feature | Windows | Android | What has been seen to work |
|---|---|---|---|
| AmneziaWG | on | on | The app connects in CI, on Windows and on the emulator. On Windows the server is the test machine itself there; from a server on another computer only the background service is tried in CI. On one Windows 11 PC on Wi-Fi the app connected to a server on the same network, KillSwitch on and off |
| WireGuard | on | on | In CI on Windows through the background service, not from the app itself; not tried on Android |
| XRay (VLESS REALITY) | on | on | The app connects in CI on Windows, also again after the network was gone; the server passes traffic to another client. On that PC it also connected right after AmneziaWG, KillSwitch on. On the Android emulator the app connects, goes on after a change of network, and says so when the server is silent |
| DNS tunnel | on | on | The app connects in CI on the Android emulator, also again after a change of network, and says so when the server is silent; the Windows app connected in trial rounds, but no test in this repository does that yet. The server passes traffic. No settings page, no sharing (KI-15) |
| OpenVPN | on | off | The app connects in CI on Windows, also again after the server was gone, and data arrives whole in both directions; the server passes traffic to another client |
| IKEv2 | off | off | Cannot be installed or used to connect in this version. On a server that already has it, it can still be managed; not tried |
| OpenVPN over Cloak, Shadowsocks | off | off | Can no longer be installed or used to connect. A profile or server that has one is still listed, marked "no longer supported", and Connect says why (`ContainerUtils::isUnsupportedContainer`) |
| Shadowsocks over XRay | profiles only | profiles only | Not tried |
| Kill switch, split tunnelling | on; only sites can be chosen, choosing apps is not offered on Windows in this version | split tunnelling; blocking is a setting of Android itself | Kill switch: in CI on Windows with AmneziaWG, XRay and OpenVPN, also with all traffic in the tunnel; not with WireGuard from the app or the DNS tunnel. Split tunnelling: that a chosen site goes past the VPN is not tried. On the Android emulator the DNS tunnel ran for one chosen app |

## Your own server

| Feature | State | What has been seen to work |
|---|---|---|
| Add a server over SSH, check its identity first | on | In CI, in the running app on Linux |
| Install and remove methods | on | In CI: installing AmneziaWG, WireGuard, OpenVPN, XRay and the DNS tunnel on a real server. Removing one from the page is not tried |
| Extra services (website over Tor, DNS, SFTP, SOCKS5, MTProxy, Telemt, TProxy) | on | Taken over from upstream; not tried |
| Share one account, list of users, revoke | on | In CI: making and exporting accounts. For OpenVPN also that a removed account no longer gets in. Revoking from the page, and with the other methods, is not tried |
| Groups of up to 100 accounts, share pages and templates | on | Not tried; no automated test (ROADMAP S1, S3) |
| Buy a server in the app | off | Returns after one real purchase has gone through |

## The app itself

| Feature | State | What has been seen to work |
|---|---|---|
| Persian and English | on | Pages looked at while they were made; no full walk through the app |
| Import and export of profiles | on | In CI |
| Backup and restore | on | In CI within one version; not tried between two versions (`docs/ROLLBACK.md`) |
| Install over an older CoCo on Windows | on | In CI, with a stand-in for the older version: a saved server is still there afterwards. From a real earlier version it is not tried |
| Use beside an installed AmneziaVPN on Windows, one connected at a time | on | In CI, with a stand-in for AmneziaVPN |
| Updates from inside the app | off | There is no CoCo update feed (KI-02) |
| Amnezia's subscriptions, news and ads | off | Not compiled in (`CLIENT_ENABLE_AMNEZIA_API`) |
| macOS, Linux and iOS | not offered | The code exists and is unfinished (KI-09, KI-17) |

# Upstream policy

How CoCo VPN relates to Amnezia VPN Client (`amnezia-vpn/amnezia-client`), and the log of what was
reviewed and ported. Decided by the owner on 2026-12-24: CoCo VPN is an independent product that takes
selected work from upstream after review and test. No full merges, and no complete split.

## 1. Starting point

- CoCo was imported as a snapshot (`323d8eb`, 2026-09-27) of upstream 5.0.3.1. That version has no tag; upstream
  commit `94b51df2` sets it and is the base to diff against. There is no shared git history, so
  `git merge` with upstream is not possible.
- Between the import and `88f3721` (2026-12-23), outside `client/3rd/`: 217 files changed, +17.5k / -4.3k lines;
  87 files are new and 130 were edited. Against `94b51df2` itself it is 353 files (96 new, 257 edited),
  because the snapshot already carried CoCo branding, Persian text and sharing changes.
- Most edits are in the screens and translations. `ipc/`, `client/daemon/` and `client/mozilla/` are identical to
  the base, and `service/` and `client/platforms/` nearly so, so a fix there usually applies as it is.

A full merge would mostly conflict in the screens, which are ours, and would bring product changes we switch off.
Taking fixes to the connection cores one by one is cheap.

## 2. Who leads where

| Area | Paths | Rule |
|---|---|---|
| **Follows upstream** | `service/`, `ipc/`, `client/daemon/`, `client/mozilla/`, `client/core/protocols/`, `client/platforms/`, the Android protocol modules (`client/android/{awg,openvpn,wireguard,xray,protocolApi}`), `client/ios/`, the upstream containers in `client/server_scripts/` with their installers and configurators, the recipes of the cores (AmneziaWG, XRay, OpenVPN, tun2socks, wintun, split tunnel, OpenSSL, libssh, Go), the `client/3rd/` submodules | Not redesigned here. A change is a port of an upstream fix, or the smallest hook a CoCo feature needs, marked `CoCo:` in a comment. New behaviour goes into a new file. |
| **Ours** | `client/core/controllers/webpack/`, the DNS tunnel (`dnstt*`, its recipe and scripts, `Dnstt.kt`), `client/ui/share/`, batch accounts and templates, `PageWebpack*` and the share pages, branding and identity, the installer's identity, Persian text, workflows, documents, version numbers, release timing | Upstream has no say. |
| **Shared** | every other upstream file we edited (mostly QML pages and `containerUtils`) | Keep each edit small and marked, so an upstream fix to the same file can still be applied by hand. |

Never taken from upstream: its paid and free services, gateway, news, update feed, store identifiers and brand.

## 3. What we take, and when

- **Always:** security fixes that apply to a platform we ship (Windows, Android) or to the servers the app sets up;
  fixes to a connection method that stopped working; newer versions of the connection cores.
- **From the libraries' own projects too:** XRay core, AmneziaWG, OpenVPN, OpenSSL, libssh, Go, Qt and dnstt are
  followed directly, not only through upstream's releases. So is ZXing-C++, the Android QR code scanner, which upstream
  does not use.
- **On request only:** upstream features. The default is no.
- **Never as it is:** work on an unmerged upstream branch. It is a reference for our own change, with our own review.

**Rhythm.** No schedule (the owner's decision, 2026-12-27). A review is done by hand before a release of ours, or when
the owner asks for one. It gives a verdict per item (take, later, not ours) in a private list, and ends at once when
nothing is new. **Immediate** (looked at within two days, a fixed
build within a week): a security fix rated high for a shipped platform or for users' servers, a flaw in a core
library that our use reaches, or a connection method that stops working in Iran while a fix exists.

## 4. How a port is done and tested

1. Add upstream as a second remote in a working copy and `git cherry-pick -x` the commit where it applies; otherwise
   apply it by hand and name the upstream commit in the commit message.
2. One fix per pull request, with a neutral title. This repository is public, so for a security fix the upstream
   commit and the details stay in the private list until a build with the fix is released. That exception wins over
   step 1.
3. Evidence before merge: the unit tests; for a change to server scripts, an install on a real server in which every
   affected method still passes traffic; the Windows install test; and for a change in a connection path, a real connection on that
   platform. A change nobody could test waits.
4. A second, independent review for changes to cryptography, sign-in, the installer or the service.
5. Recipes name a commit or a version, never a branch, so a build cannot change by itself.

## 5. Licence (a working reading, not legal advice)

- CoCo stays GPL-3.0 as a whole, our own code in the app included, and the repository stays public.
- Upstream's licence file and copyright notices stay. The About page and the README say that CoCo is based on Amnezia
  VPN and was changed; the changelog and the git history are the record of changes.
- Every released file maps to a tag, so anyone can get the exact source of a binary. No release without a tag.
- Every bundled component is listed with its licence in `THIRD_PARTY_LICENSES.md`; for the Go modules and
  the Android libraries CI checks that against what was built.
- Amnezia's name and logo are its marks. We say "based on"; we do not use them as our brand, and the app must not
  present itself to the system as Amnezia. Internal code names (`Amnezia*`, `amnezia::`) stay, to keep ports cheap.

## 6. If upstream stops, or changes its licence

- **Stops or disappears:** CoCo builds from source, but some recipes download ready-made packages and code from
  Amnezia's servers and forks. Before the public release, prove once that a build works with those servers
  unreachable, and keep our own copy of the forks we need. After that we follow the cores' own projects.
- **Changes licence:** what was published under GPL-3.0 stays so. We stay on the last GPL commit and take later work
  only if its licence allows it.

## 7. Review log

| Date | Upstream `dev` reviewed up to | Size since the base, outside `client/3rd/` and `client/translations/` |
|---|---|---|
| 2026-12-24 | `e99f13bf` (2026-12-22) | 71 commits in total, 513 files, +35.3k / -24.4k lines |
| 2026-12-26 | `e99f13bf`, unchanged | as above |

**Ports taken.** A port is listed here once a build that contains it is released.

| Released in | Upstream commit | What |
|---|---|---|
| v0.1.0.1 | `3f6ecacf` (its firewall part only) and `7b736259` | One more firewall rule on servers with an older Linux kernel, set when the app installs a method; adapted: the install goes on when a server refuses the rule |
| v0.1.0.1 | `4cc439fd` | The path of the Windows service is written in quotes by the installer |

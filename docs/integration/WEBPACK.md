# Integration with webpack.ir

Status: W0, W1 (password and Google sign-in, without the account chip in settings) and W5 (buy a
server, configure it) are implemented in `client/core/controllers/webpack/` and
`Pages2/PageWebpack{Shop,Servers}.qml`, not yet run on Windows; the entry to them is not part of 0.1
(`CLIENT_ENABLE_WEBPACK_SHOP`, `docs/ROADMAP.md` §3.1). W2 to W4 and W6 are open. Written 2026-11-14
from the API documentation of that day. webpack.ir is a separate project: CoCo only calls its API. This document
describes those calls and nothing about how webpack.ir is built; what CoCo needs from it is asked outside this repository.

## 1. What webpack.ir is

webpack (وب‌پک, `https://webpack.ir`, also `webpack.site`) is a platform from the same owner that sells virtual
servers: accounts, a wallet (toman, USD or EUR) with online payment, monthly renewal, notifications, and a setup wizard
that installs apps on the servers. Its own desktop app signs in to the site and manages "servers bought from webpack";
CoCo follows the same path.

## 2. API facts CoCo depends on

| Topic | Behaviour |
|---|---|
| Base | `https://webpack.ir/api/v1` (configurable; only HTTPS, or HTTP on loopback for development) |
| Auth | `Authorization: Bearer wpa_…` device access token (15 min) with a rotating `wpr_…` refresh token (30 days; a replayed refresh ends the session). At most 10 sessions per account. A password change, "sign out everywhere" or a suspension ends every device. |
| Envelope | `ApiResult<T> { success, data, error { code, message, validationErrors? }, correlationId }`; paging `PagedResult<T> { items, page, pageSize, totalCount }` |
| Errors | 400 / 401 `invalid_token` / 402 / 403 `password_change_required` / 404 / 409 with a stable `code`; 429 on rate limits (60 per minute per caller for most routes; device sign-in 5 per minute per IP) |
| IDs | Only public ids (`server_…`, `plan_…`, `order_…`, ...). Provider names never appear. |
| Correlation | Send `X-Correlation-ID` (1 to 64 letters, digits, hyphens) and log it, so a support case can be traced on both sides. |

Endpoints CoCo would use (all exist today):

| Purpose in CoCo | Endpoint |
|---|---|
| Sign in with email and password | `POST /auth/device-sessions` `{ email, password, deviceName }` |
| Sign in with Google | `POST /auth/device-sessions/google` `{ deviceName, codeChallenge, redirectPort }` -> system browser -> one-time code on `http://127.0.0.1:<port>/webpack-signin` -> `POST /auth/device-sessions/google/exchange` `{ requestId, code, codeVerifier }` |
| Refresh, profile, sign out | `POST /auth/device-sessions/refresh`, `GET /auth/device-sessions/current`, `DELETE /auth/device-sessions/{id}` |
| My servers | `GET /vps/servers`, `GET /vps/servers/{id}` (ip, sshPort, location, image, plan), `GET /vps/servers/{id}/capabilities` |
| SSH access from this device | `GET /vps/ssh-keys`, `POST /vps/ssh-keys` `{ name, publicKey }`, `PUT /vps/servers/{id}/access/key` `{ sshKeyPublicId }`, `GET /vps/servers/{id}/access` (`loginUsername`, `installState`, `clientKeyFingerprint`, `hostKeySha256`) |
| Power and health | `POST /vps/servers/{id}/actions/{start,stop,reboot}`, `GET /vps/servers/{id}/metrics` (CPU, memory, disk, monthly traffic and its % of the allowance) |
| Buy a server | `GET /vps/plans`, `POST /vps/orders` (with `idempotencyKey`, `expectedAmount`, `expectedCurrencyCode`), `GET /vps/orders/{id}` |
| Wallet | `GET /wallet/balance`, `GET /wallet/transactions`; top-up stays on the website (`POST /wallet/payment-checkouts` returns a `checkoutUrl` for the browser) |
| Renewal | `GET /billing/invoices`, `PUT /billing/servers/{id}/auto-renew` |
| Notices | `GET /notifications`, `/notifications/unread-count`, `POST /notifications/{id}/read`, `/read-all` |
| Apps from the catalog | `GET /catalog/scripts`, `POST /vps/servers/{id}/build-jobs`, `GET /vps/build-jobs/{id}` (see §4 F6 for why CoCo should not use this for its VPN protocols yet) |

## 3. Design inside CoCo

```mermaid
flowchart LR
  QML[Pages2/PageWebpack*.qml] --> UI[ui/controllers/webpack/WebpackUiController]
  UI --> INT[webpack::Integration]
  INT --> AUTH[webpack::Session]
  INT --> SRV[webpack::Servers]
  INT --> SHOP[webpack::Shop]
  INT --> BUY[webpack::Purchases]
  BUY --> KEY[webpack::DeviceKey]
  SRV --> KEY
  AUTH --> API[webpack::ApiClient]
  SRV --> API
  SHOP --> API
  BUY --> API
  API -->|HTTPS + Bearer| WP[(webpack.ir /api/v1)]
  SRV -->|existing InstallController + SSH key| VPS[(Server bought from webpack)]
  AUTH --> KC[(SecureQSettings / keychain<br/>refresh token only)]
```

Class names as built (namespace `webpack`, files `webpack<Name>.{h,cpp}`): `ApiClient`, `Session`,
`DeviceKey`, `Shop`, `Purchases`, `Servers`, `SudoSetup` (a function), `Integration` (owns them).
The bullets below keep the design names.

- **`WebpackApiClient`** (`client/core/controllers/webpack/`): one `QNetworkAccessManager`,
  base URL from settings (`Webpack/baseUrl`, default `https://webpack.ir/`), JSON envelope parsing
  into `{ ok, data, errorCode, message, httpStatus, correlationId }`, `X-Correlation-ID` per call,
  bearer header, one automatic refresh and retry on 401, `Retry-After` on 429, a timeout per call
  (orders longer, 120 s). It does not reuse `GatewayController`, whose
  RSA/AES envelope and proxy logic belong to Amnezia's gateway.
- **`WebpackSession`**: sign-in (password and Google PKCE with a `QTcpServer` on `127.0.0.1` that
  accepts one request on `/webpack-signin`, 10-minute cap, never follows a redirect), refresh,
  sign-out, the cached profile (`GET /auth/device-sessions/current`). Stores only the refresh token
  and the profile, through `SecureQSettings` (keys under `Webpack/`); never the password or the access
  token. Device name: `CoCo VPN · <OS> · <host name>`.
- **`WebpackServersController`**: lists the account's servers, their state, capabilities, metrics,
  power actions, and "Set up access" (§4 flow F2). Produces a normal CoCo `ServerCredentials` so the
  existing install, connect and share flows work unchanged.
- **`WebpackShopController`**: plans, order with a kept idempotency key, order polling, wallet
  balance; top-up opens the website.
- **UI**: a "webpack account" section in settings, a "Servers bought from webpack" group in the
  servers list, and a server-buying page. Persian first, RTL, the same words as the webpack desktop
  app where possible.
- The account is optional: CoCo keeps working fully without it.

## 4. Flows

### F1. Sign in

1. Email and password -> `POST /auth/device-sessions`. Map the refusals to plain Persian messages
   (`invalid_credentials`, lockout, `password_change_required` opens the website account page,
   unconfirmed email, unapproved account, unreachable site).
2. Or Google: make a PKCE verifier and S256 challenge, open a loopback listener on a free port,
   `POST /auth/device-sessions/google`, open the returned URL in the system browser, wait for the
   code, exchange it. Hide the button for the run when the site answers `google_unavailable`.
3. Keep the refresh token; refresh at start and before expiry; on `invalid_token` from refresh,
   sign out locally and say so.

### F2. Use a server bought from webpack in CoCo (the main integration)

1. `GET /vps/servers` and `/vps/servers/{id}`; show state in words.
2. "Set up access": create this device's Ed25519 key once (libssh `ssh_pki_generate`, private key in
   `SecureQSettings`), `GET /vps/ssh-keys`, add it with `POST /vps/ssh-keys` unless the fingerprint is
   there, then `PUT /vps/servers/{id}/access/key`. Poll `GET /access` until `installState` is
   `installed` and `clientKeyFingerprint` matches.
3. Pin the host key to `hostKeySha256` from `/access` (do not connect until it is set; a mismatch
   stops, never re-pins silently).
4. Build `ServerCredentials { hostName = ipAddress, port = sshPort, userName = loginUsername, key }`
   and hand it to the existing setup wizard (`InstallController`), which installs AWG / XRay /
   WireGuard / OpenVPN containers exactly as today. Batch accounts and share templates then work on
   that server unchanged.
5. CoCo's installer needs passwordless sudo (`check_user_in_sudo.sh` runs `sudo -n`). For servers
   bought in CoCo, CoCo chose the password and installs a `NOPASSWD` sudoers file on first Config
   (plan `W5-buy-vps-in-app.md`). For servers bought on the website: CoCo's installer runs `sudo`. The platform does not give devices a sudo password; the login password the person chose or saw at purchase is the
   sudo password. CoCo asks for it once per install (not stored, or stored only with consent), unless
   webpack adds another way.

### F3. Buy a server from CoCo

Planned in detail in `docs/plans/W5-buy-vps-in-app.md`. In short: plans and review in the app; the
order is paid from the wallet (`POST /vps/orders` has no other way to pay); when the wallet is short,
CoCo opens `POST /wallet/payment-checkouts` for the exact shortfall in the **system browser** (never an
embedded web view) and polls `GET /wallet/balance` until it covers the price, then orders by itself.
The order carries this device's `sshKeyPublicId` and a CoCo-generated `loginUsername` /
`loginPassword`, so the key is installed at build time and CoCo knows the sudo password. The idempotency
key is kept until a definite answer. CoCo then polls the order and
`/access` until the server is ready, and continues with F2 (sudo bootstrap, pinned host key, install).

### F4. Server health in CoCo

The server page shows CPU, memory, disk and monthly traffic (`/metrics`), and the power actions that
`/capabilities` allows (`locked` ones as "enabled by support"). Useful for VPN operators: traffic
near the allowance is the most common reason a VPN stops.

### F5. Notices and renewal

Poll `GET /notifications/unread-count` every few minutes while signed in (the desktop app uses 2
minutes), show renewal and expiry notices in the tray, and link each notice's `link` to the website.
Before a server expires, the server card says so and offers auto-renew (`PUT /billing/.../auto-renew`).

### F6. Why not install VPNs through webpack build jobs (yet)

The catalog has scripts for several VPN protocols, but:

- their client links and files stay on the server and are not returned by the API, so CoCo could not import them;
- they are not CoCo's Docker containers, so CoCo's client management (`clientsTable`, revoke,
  rename, batch accounts) would not see them, and their ports can collide with CoCo's.

So CoCo keeps its own installer for VPN protocols on webpack servers (F2).

## 5. Security rules for the integration

- Never log access or refresh tokens, passwords, private keys or the `Authorization` header; log
  the correlation id and the error code only.
- Only the public half of the device key leaves the device. Host keys are pinned from `/access`.
- HTTPS only (loopback HTTP only in development builds); no TLS bypass; no proxy fallback lists.
- Honour 429 and back off; never retry `POST /vps/orders` with a new idempotency key after an unclear
  answer.
- Show webpack's user-facing messages, not raw server errors; never show internal ids beyond the
  public ones.
- The account and its data stay optional and removable ("Sign out" deletes the refresh token, the
  device key's account entry stays until the person removes it on the website).

## 6. Phased plan

| Phase | Scope | Depends on |
|---|---|---|
| W0 | `WebpackApiClient`, settings keys, health check (`GET /health/ready` is outside `/api/v1`) and a hidden developer page | nothing |
| W1 | Sign-in (password, then Google), account chip, sign-out, device list link | W0 |
| W2 | "Servers bought from webpack" list, state, metrics, power actions | W1 |
| W3 | "Set up access" + hand-off to the install wizard (F2) | W2, the sudo answer in F2 step 5 |
| W4 | Notices and renewal (F5) | W1 |
| W5 | Buy a server natively (F3; plan `docs/plans/W5-buy-vps-in-app.md`) | W1, device key + host-key pin |
| W6 | Put webpack offers where the Amnezia Premium / Free flows were (off since roadmap S4) | owner decision |

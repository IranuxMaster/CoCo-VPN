---
name: webpack-api
description: Call webpack.ir /api/v1 from the CoCo VPN client - device sign-in, servers, SSH access, metrics, orders, wallet, notifications. Use for any work on the webpack integration (docs/integration/WEBPACK.md).
---

# Work on the webpack.ir integration

1. Read `docs/integration/WEBPACK.md` (design, flows F1 to F6, phases W0 to W6, security rules).
2. webpack.ir is a separate project and its contract is its own. If the live API differs from `WEBPACK.md`, the API
   wins: update `WEBPACK.md` in your PR, with what CoCo calls and nothing about how webpack.ir is built.
3. Code goes in `client/core/controllers/webpack/` (client, session, servers, shop), models in
   `client/core/models/webpack/`, the QML adapter in `client/ui/controllers/webpack/`, settings keys
   under `Webpack/` through `SecureAppSettingsRepository`. Do not extend `GatewayController` (it is
   Amnezia's encrypted gateway).
4. Rules: HTTPS only; send `X-Correlation-ID`; parse the `ApiResult` envelope; refresh once on 401;
   back off on 429; keep only the refresh token and profile (never the password or access token);
   never log tokens, keys or the `Authorization` header; pin host keys from `/access`; keep order
   idempotency keys until a definite answer.
5. Never change webpack.ir from a CoCo task. Tell the person what CoCo needs from it; do not write it into this
   repository.
6. Tests: the envelope parser, the token refresh state machine and the PKCE / loopback parser are
   pure and get Qt tests (`client/tests/`), with a fake `QNetworkAccessManager` reply; no test calls
   the real site.

# RowFrame

RowFrame is a web-first pivot analysis app. `Web` contains the React client,
`Service` contains the Vapor executable, and `Core` is a standalone Swift
package with no external dependencies.

## Build locally

Install Swift 6.2 or later and Node.js 24 with npm. Run the commands below from
the repository root.

```sh
npm --prefix Web ci
npm --prefix Web run build
swift test --package-path Core
swift build --package-path Service --force-resolved-versions
```

The web build checks strict TypeScript and writes the browser assets to
`Web/dist`. Rebuild the web client after changing its source.

## Launch over HTTPS and sign in

Use an existing trusted development certificate for `127.0.0.1`, or install
[mkcert](https://github.com/FiloSottile/mkcert) and create one. Run the commands
from the repository root.

```sh
mkdir -p .tls
mkcert -install
mkcert -cert-file .tls/localhost.pem -key-file .tls/localhost-key.pem localhost 127.0.0.1
```

In one terminal, create the shared development client secret once and start the
fixture identity provider.

```sh
(umask 077; test -s .tls/oidc-client-secret || openssl rand -hex 32 > .tls/oidc-client-secret)
npm --prefix Identity ci
npm --prefix Identity start
```

In a second terminal, start RowFrame.

```sh
# Only for a certificate signed by mkcert:
export ROWFRAME_OIDC_TRUST_FILE="$(mkcert -CAROOT)/rootCA.pem"
swift run --package-path Service --skip-build RowFrameService serve
```

For an existing self-signed certificate trusted by macOS, omit the export.
Open [https://127.0.0.1:8443](https://127.0.0.1:8443), click **Sign in**, and
choose **Fixture analyst**. After consent, the fixture workspace displays **Order
lines**, its grain, fields, and measures. The provider listens at
`https://127.0.0.1:8444`. Both processes use loopback. Fixture accounts use a
passwordless account picker for local development, and RowFrame sessions
expire after one hour or when Vapor restarts.

The service defaults to `Web/dist`, `.tls/localhost.pem`, and
`.tls/localhost-key.pem` relative to its working directory. Override these with
`ROWFRAME_WEB_ROOT`, `ROWFRAME_TLS_CERT`, and `ROWFRAME_TLS_KEY` if needed.
Use absolute paths for certificate or secret overrides shared with the provider.
Both processes read `.tls/oidc-client-secret` by default. Set
`ROWFRAME_OIDC_SECRET_FILE` to share a different file. The provider secret
and TLS key are local ignored files.

GitHub Actions builds the client and service, runs the core tests, and checks
the HTTPS shell, published schema, fixture sign-in, dataset access, and CSRF
protection on macOS and Linux.

## v1 API contract

The [OpenAPI document](Service/Sources/RowFrameService/Resources/openapi.yaml)
defines dataset discovery, member search, asynchronous pivots, and saved reports.
The local service publishes it at `/api/v1/openapi.yaml`. Session and dataset
metadata endpoints are available. The public examples use a separate sample
catalog. Member search, pivot, and report operations are specified here for
later slices.

Run these commands from the repository root after changing the contract.

```sh
npm --prefix API ci
npm --prefix API run generate
npm --prefix API run check
```

CI validates the documented examples against their operation schemas and checks
that the generated TypeScript is current. The Swift core validates catalog rules
such as field placements, required inputs, and matching filter value types.
Decimal values, large integers, and database member IDs are strings in JSON.

## Desktop browser targets

Target the current stable Safari on macOS and the current stable Microsoft
Edge on macOS, Windows, and supported Linux distributions. The first complete
pivot workflow will be verified against these browsers in RF08.

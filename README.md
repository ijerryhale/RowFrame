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

## Launch over HTTPS

Install [mkcert](https://github.com/FiloSottile/mkcert) and create a certificate
trusted by your development machine. Run these commands from the repository root.

```sh
mkdir -p .tls
mkcert -install
mkcert -cert-file .tls/localhost.pem -key-file .tls/localhost-key.pem localhost 127.0.0.1
swift run --package-path Service --skip-build RowFrameService serve
```

Open [https://127.0.0.1:8443](https://127.0.0.1:8443). The app should show
**Connected to the API** after fetching `/api/v1/health` from the same HTTPS
origin. **View API health** opens the JSON response directly.

The service defaults to `Web/dist`, `.tls/localhost.pem`, and
`.tls/localhost-key.pem` relative to its working directory. Override these with
`ROWFRAME_WEB_ROOT`, `ROWFRAME_TLS_CERT`, and `ROWFRAME_TLS_KEY` if needed.

GitHub Actions builds the client and service, runs the core tests, and checks
the HTTPS shell, assets, and health endpoint on macOS and Linux.

## Desktop browser targets

Target the current stable Safari on macOS and the current stable Microsoft
Edge on macOS, Windows, and supported Linux distributions. The first complete
pivot workflow will be verified against these browsers in RF08.

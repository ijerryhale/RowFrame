#!/usr/bin/env bash

#
#  launch-local.sh
#  RowFrame
#
#  Copyright (c) 2026 Jerry Hale.
#
#  This file is part of RowFrame and is licensed under the GNU Affero
#  General Public License, version 3 only. See LICENSE for the full text.
#
#  SPDX-License-Identifier: AGPL-3.0-only
#

# Build and start the development service and fixture sign-in providers over HTTPS.
# Keep this launcher running during the browser session. Ctrl+C stops its child processes.

set -euo pipefail

fail() {
    printf '%s\n' "$*" >&2
    exit 1
}

open_browser=true
case "${1:-}" in
    '') ;;
    --no-open) open_browser=false ;;
    --help) printf 'Usage: bash launch-local.sh [--no-open]\n'; exit 0 ;;
    *) fail 'Usage: bash launch-local.sh [--no-open]' ;;
esac
(( $# <= 1 )) || fail 'Usage: bash launch-local.sh [--no-open]'

cd "$(dirname "${BASH_SOURCE[0]}")"
for command in node npm swift openssl curl; do
    command -v "$command" >/dev/null || fail "Required command missing: $command"
done

node --input-type=module <<'JS'
import { createServer } from 'node:net';

for (const port of [8443, 8444, 8445]) {
  const server = createServer();
  try {
    await new Promise((resolve, reject) => {
      server.once('error', reject).listen(port, '127.0.0.1', resolve);
    });
  } catch (error) {
    console.error(`Cannot listen on 127.0.0.1:${port}: ${error.message}`);
    process.exit(1);
  }
  await new Promise((resolve) => server.close(resolve));
}
JS

export ROWFRAME_TLS_CERT=${ROWFRAME_TLS_CERT:-"$PWD/.tls/localhost.pem"}
export ROWFRAME_TLS_KEY=${ROWFRAME_TLS_KEY:-"$PWD/.tls/localhost-key.pem"}
export ROWFRAME_OIDC_SECRET_FILE=${ROWFRAME_OIDC_SECRET_FILE:-"$PWD/.tls/oidc-client-secret"}

if [[ ! -e "$ROWFRAME_TLS_CERT" && ! -e "$ROWFRAME_TLS_KEY" &&
      "$ROWFRAME_TLS_CERT" == "$PWD/.tls/localhost.pem" &&
      "$ROWFRAME_TLS_KEY" == "$PWD/.tls/localhost-key.pem" ]]; then
    command -v mkcert >/dev/null || fail 'Install mkcert to create the local HTTPS certificate.'
    (
        umask 077
        mkdir -p .tls
        mkcert -install
        mkcert -cert-file "$ROWFRAME_TLS_CERT" -key-file "$ROWFRAME_TLS_KEY" localhost 127.0.0.1
    )
fi
for file in "$ROWFRAME_TLS_CERT" "$ROWFRAME_TLS_KEY"; do
    [[ -r "$file" && -s "$file" ]] || fail "Missing or unreadable TLS file: $file. Provide a complete certificate and key pair."
done

if [[ -z ${ROWFRAME_OIDC_TRUST_FILE:-} ]]; then
    ROWFRAME_OIDC_TRUST_FILE=$ROWFRAME_TLS_CERT
    if command -v mkcert >/dev/null; then
        mkcert_ca="$(mkcert -CAROOT)/rootCA.pem"
        if [[ -r "$mkcert_ca" ]] && openssl verify -CAfile "$mkcert_ca" "$ROWFRAME_TLS_CERT" >/dev/null 2>&1; then
            ROWFRAME_OIDC_TRUST_FILE=$mkcert_ca
        fi
    fi
fi
export ROWFRAME_OIDC_TRUST_FILE
[[ -r "$ROWFRAME_OIDC_TRUST_FILE" ]] || fail "Unreadable OIDC trust file: $ROWFRAME_OIDC_TRUST_FILE"

if [[ ! -s "$ROWFRAME_OIDC_SECRET_FILE" ]]; then
    (umask 077; mkdir -p "$(dirname "$ROWFRAME_OIDC_SECRET_FILE")"; openssl rand -hex 32 > "$ROWFRAME_OIDC_SECRET_FILE")
fi

install_dependencies() {
    local package=$1
    local installed_lock="$package/node_modules/.package-lock.json"
    if [[ ! -s "$installed_lock" || "$package/package-lock.json" -nt "$installed_lock" ||
          "$package/package.json" -nt "$installed_lock" ]]; then
        npm --prefix "$package" ci
    fi
}

install_dependencies Identity
if [[ -z ${ROWFRAME_WEB_ROOT:-} ]]; then
    install_dependencies Web
    npm --prefix Web run build
fi
swift build --package-path Service --force-resolved-versions
service_bin="$(swift build --package-path Service --show-bin-path --force-resolved-versions)/RowFrameService"

provider_pid= service_pid=
cleanup() {
    local pid
    for pid in "$service_pid" "$provider_pid"; do
        if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; fi
    done
    wait || true
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

node Identity/provider.mjs &
provider_pid=$!
"$service_bin" serve --env development &
service_pid=$!

wait_for_https() {
    local error
    if ! error=$(curl -fsS --noproxy 127.0.0.1 --cacert "$ROWFRAME_OIDC_TRUST_FILE" \
        --retry 15 --retry-connrefused --retry-delay 1 --connect-timeout 2 --max-time 5 \
        -o /dev/null "$1" 2>&1); then
        fail "HTTPS startup failed at $1" "$error"
    fi
}

origin=https://127.0.0.1:8443
for port in 8444 8445; do
    wait_for_https "https://127.0.0.1:$port/.well-known/openid-configuration"
done
wait_for_https "$origin/"
kill -0 "$provider_pid" "$service_pid" 2>/dev/null || fail 'A RowFrame process exited during startup.'

sign_in_url="$origin/auth/sign-in?workspace=fixture"
printf '\nDevelopment sign-in: %s\nRowFrame workspace chooser: %s/\nPress Ctrl-C to stop both processes.\n\n' "$sign_in_url" "$origin"
if "$open_browser"; then
    case "$(uname -s)" in
        Darwin) open "$sign_in_url" || true ;;
        Linux) if command -v xdg-open >/dev/null; then xdg-open "$sign_in_url" || true; fi ;;
    esac
fi

while kill -0 "$provider_pid" "$service_pid" 2>/dev/null; do
    sleep 1
done
fail 'A RowFrame process exited. See its output above.'

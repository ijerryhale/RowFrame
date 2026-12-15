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

usage() {
    printf '%s\n' \
        'Usage: bash launch-local.sh [--no-open]' \
        'Uses ROWFRAME_REPORT_STORE_ENGINE (mysql by default).' \
        'To select a store explicitly, use launch-local-mysql.sh or launch-local-postgres.sh.'
}

if (( $# > 1 )); then
    usage >&2
    exit 1
fi
open_browser=true
case "${1:-}" in
    '') ;;
    --no-open) open_browser=false ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 1 ;;
esac

cd "$(dirname "${BASH_SOURCE[0]}")"
sign_in_workspace=${ROWFRAME_LOCAL_SIGN_IN_WORKSPACE:-fixture}
case "$sign_in_workspace" in
    fixture) sign_in_label=Development ;;
    fixture-test) sign_in_label=Test ;;
    *) fail 'ROWFRAME_LOCAL_SIGN_IN_WORKSPACE must be fixture or fixture-test.' ;;
esac
export ROWFRAME_REPORT_STORE_ENGINE=${ROWFRAME_REPORT_STORE_ENGINE-mysql}
case "$ROWFRAME_REPORT_STORE_ENGINE" in
    mysql) ;;
    postgresql)
        store_port=${ROWFRAME_POSTGRES_REPORT_STORE_PORT-5432}
        if [[ -z "$store_port" ]]; then
            fail 'ROWFRAME_POSTGRES_REPORT_STORE_PORT is empty. Set it to the PostgreSQL report-store port, or unset it to use 5432.'
        fi
        if [[ ! "$store_port" =~ ^\+?0*([0-9]{1,5})$ ]] ||
            (( 10#${BASH_REMATCH[1]} < 1 || 10#${BASH_REMATCH[1]} > 65535 )); then
            fail 'ROWFRAME_POSTGRES_REPORT_STORE_PORT must be a TCP port from 1 to 65535.'
        fi
        for setting in ROWFRAME_POSTGRES_REPORT_STORE_HOST ROWFRAME_POSTGRES_REPORT_STORE_ADDRESS \
            ROWFRAME_POSTGRES_REPORT_STORE_CA ROWFRAME_POSTGRES_REPORT_STORE_PASSWORD_FILE; do
            [[ -n ${!setting:-} ]] || fail "Set $setting to use the PostgreSQL report store. See docs/local-development.md."
        done
        for setting in ROWFRAME_POSTGRES_REPORT_STORE_CA ROWFRAME_POSTGRES_REPORT_STORE_PASSWORD_FILE; do
            [[ -r ${!setting} && -s ${!setting} ]] || fail "$setting must point to a readable, nonempty file. See docs/local-development.md."
        done
        ;;
    *) fail 'ROWFRAME_REPORT_STORE_ENGINE must be mysql or postgresql.' ;;
esac

for command in node npm swift openssl curl; do
    command -v "$command" >/dev/null || fail "Required command missing: $command"
done

[[ ! -L .rowframe ]] || fail 'Use a checkout-local .rowframe directory.'
(umask 077; mkdir -p .rowframe)
launch_lock=.rowframe/launcher.lock
mkdir "$launch_lock" 2>/dev/null || fail "Cannot acquire $launch_lock. Stop the other launcher or see docs/local-development.md."
provider_pid= service_pid=
cleanup() {
    local pid
    for pid in "$service_pid" "$provider_pid"; do
        if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; fi
    done
    wait || true
    rmdir "$launch_lock"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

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
local_ca_dir="$PWD/.tls/mkcert"

if [[ ! -e "$ROWFRAME_TLS_CERT" && ! -e "$ROWFRAME_TLS_KEY" &&
      "$ROWFRAME_TLS_CERT" == "$PWD/.tls/localhost.pem" &&
      "$ROWFRAME_TLS_KEY" == "$PWD/.tls/localhost-key.pem" ]]; then
    command -v mkcert >/dev/null || fail 'Install mkcert to create the local HTTPS certificate.'
    (
        umask 077
        [[ ! -L .tls && ! -L $local_ca_dir ]] || fail 'Use a checkout-local .tls directory for the browser CA.'
        mkdir -p "$local_ca_dir"
        export CAROOT="$local_ca_dir" TRUST_STORES=system,nss
        mkcert_args=(-cert-file "$ROWFRAME_TLS_CERT" -key-file "$ROWFRAME_TLS_KEY" localhost 127.0.0.1)
        if [[ $(uname -s) == Darwin || -n ${DISPLAY:-}${WAYLAND_DISPLAY:-} ]]; then
            mkcert_args=(-install "${mkcert_args[@]}")
        fi
        mkcert "${mkcert_args[@]}"
    )
fi
for file in "$ROWFRAME_TLS_CERT" "$ROWFRAME_TLS_KEY"; do
    [[ -r "$file" && -s "$file" ]] || fail "Missing or unreadable TLS file: $file. Provide a complete certificate and key pair."
done

if [[ -z ${ROWFRAME_OIDC_TRUST_FILE:-} ]]; then
    ROWFRAME_OIDC_TRUST_FILE=$ROWFRAME_TLS_CERT
    if [[ -r $local_ca_dir/rootCA.pem ]] && openssl verify -CAfile "$local_ca_dir/rootCA.pem" "$ROWFRAME_TLS_CERT" >/dev/null 2>&1; then
        ROWFRAME_OIDC_TRUST_FILE="$local_ca_dir/rootCA.pem"
    elif command -v mkcert >/dev/null; then
        mkcert_ca="$(mkcert -CAROOT)/rootCA.pem"
        if [[ -r "$mkcert_ca" ]] && openssl verify -CAfile "$mkcert_ca" "$ROWFRAME_TLS_CERT" >/dev/null 2>&1; then
            ROWFRAME_OIDC_TRUST_FILE=$mkcert_ca
        elif [[ $ROWFRAME_TLS_CERT == "$PWD/.tls/localhost.pem" ]]; then
            printf '%s\n' 'The default browser certificate does not verify with the current mkcert CA. See "Recover the browser certificate" in docs/local-development.md if your browser rejects it.' >&2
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

sign_in_url="$origin/auth/sign-in?workspace=$sign_in_workspace"
printf '\nReport store: %s\n%s sign-in: %s\nRowFrame workspace chooser: %s/\nPress Ctrl-C to stop RowFrame.\n\n' \
    "$ROWFRAME_REPORT_STORE_ENGINE" "$sign_in_label" "$sign_in_url" "$origin"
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

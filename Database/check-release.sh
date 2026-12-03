#!/usr/bin/env bash

#
#  check-release.sh
#  RowFrame
#
#  Copyright (c) 2026 Jerry Hale.
#
#  This file is part of RowFrame and is licensed under the GNU Affero
#  General Public License, version 3 only. See LICENSE for the full text.
#
#  SPDX-License-Identifier: AGPL-3.0-only
#

# Run the live database release gates, report migrations, and a mixed-workspace smoke test.

set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
mode=${1:-}
if [[ $# -gt 1 || ( -n "$mode" && "$mode" != --mysql-only && "$mode" != --staging && "$mode" != --pilot-sql && "$mode" != --qualify && "$mode" != --qualify-mixed ) ]]; then
    printf 'Usage: bash Database/check-release.sh [--mysql-only|--staging|--pilot-sql|--qualify|--qualify-mixed]\n' >&2
    exit 2
fi
export ROWFRAME_TEST_MYSQL_VERSION=26.10.0.1
export ROWFRAME_REPORT_STORE_ENGINE=mysql
ROWFRAME_MYSQL_VERIFIER="$(swift build --package-path Service --configuration release --show-bin-path)/RowFrameService"
export ROWFRAME_MYSQL_VERIFIER
if [[ ! -x "$ROWFRAME_MYSQL_VERIFIER" ]]; then
    printf 'Build the optimized RowFrame service before running the release checks.\n' >&2
    exit 1
fi

if [[ "$mode" == --qualify || "$mode" == --qualify-mixed ]]; then
    : "${ROWFRAME_OIDC_TRUST_FILE:?Use the PEM CA already trusted by Safari for the loopback certificate.}"
    export ROWFRAME_TLS_CERT="${ROWFRAME_TLS_CERT:-$PWD/.tls/localhost.pem}"
    export ROWFRAME_TLS_KEY="${ROWFRAME_TLS_KEY:-$PWD/.tls/localhost-key.pem}"
else
    tls_dir=$(mktemp -d "${TMPDIR:-/tmp}/rowframe-release-tls.XXXXXX")
    trap 'rm -rf "$tls_dir"' EXIT
    bash Database/make-local-tls.sh "$tls_dir" > "$tls_dir/setup.log" 2>&1 || { cat "$tls_dir/setup.log" >&2; exit 1; }
    export ROWFRAME_TLS_CERT="$tls_dir/server-cert.pem"
    export ROWFRAME_TLS_KEY="$tls_dir/server-key.pem"
    export ROWFRAME_OIDC_TRUST_FILE="$tls_dir/ca.pem"
fi
export NODE_EXTRA_CA_CERTS="$ROWFRAME_OIDC_TRUST_FILE"

case "$mode" in
    --staging|--pilot-sql|--qualify|--qualify-mixed)
        bash Database/check-workspace-workflow.sh "$mode"
        ;;
    ''|--mysql-only)
        printf '\nMySQL workspace checks\n'
        bash Database/check-workspace-workflow.sh
        printf '\nMySQL report migrations\n'
        bash Database/check-workspace-workflow.sh --report-migrations
        if [[ -z "$mode" ]]; then
            printf '\nPostgreSQL live driver checks\n'
            bash Database/check-workspace-workflow.sh --postgres-driver
            printf '\nMixed-workspace HTTPS smoke test\n'
            bash Database/check-workspace-workflow.sh --mixed-smoke
        fi
        ;;
esac

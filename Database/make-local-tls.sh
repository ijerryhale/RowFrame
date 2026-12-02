#!/usr/bin/env bash

#
#  make-local-tls.sh
#  RowFrame
#
#  Copyright (c) 2026 Jerry Hale.
#
#  This file is part of RowFrame and is licensed under the GNU Affero
#  General Public License, version 3 only. See LICENSE for the full text.
#
#  SPDX-License-Identifier: AGPL-3.0-only
#

# Generate the CA certificate, server certificate, and private key for local MySQL TLS.
# The output directory is supplied by the caller. MySQL must be configured to use the files.

set -euo pipefail
umask 077

out=${1:?Usage: bash Database/make-local-tls.sh OUTPUT_DIRECTORY}
mkdir -p "$out"
for file in ca.pem server-cert.pem server-key.pem; do
    if [[ -e "$out/$file" ]]; then
        printf 'Certificate file already exists: %s\n' "$out/$file" >&2
        exit 1
    fi
done

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 365 \
    -subj '/CN=RowFrame MySQL Development CA' \
    -addext 'basicConstraints=critical,CA:TRUE,pathlen:0' \
    -addext 'keyUsage=critical,keyCertSign,cRLSign' \
    -out "$work/ca.pem" -keyout "$work/ca-key.pem"
openssl req -new -newkey rsa:2048 -nodes -subj /CN=localhost \
    -out "$work/server.csr" -keyout "$work/server-key.pem"
cat > "$work/server.ext" <<'EXTENSIONS'
basicConstraints=critical,CA:FALSE
subjectAltName=DNS:localhost,IP:127.0.0.1
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
EXTENSIONS
openssl x509 -req -sha256 -days 365 -in "$work/server.csr" \
    -CA "$work/ca.pem" -CAkey "$work/ca-key.pem" -CAcreateserial \
    -extfile "$work/server.ext" -out "$work/server-cert.pem"
openssl verify -purpose sslserver -verify_ip 127.0.0.1 -CAfile "$work/ca.pem" "$work/server-cert.pem"
for file in ca.pem server-cert.pem server-key.pem; do
    mv "$work/$file" "$out/$file"
done

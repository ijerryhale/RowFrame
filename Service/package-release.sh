#!/usr/bin/env bash

#
#  package-release.sh
#  RowFrame
#
#  Copyright (c) 2026 Jerry Hale.
#
#  This file is part of RowFrame and is licensed under the GNU Affero
#  General Public License, version 3 only. See LICENSE for the full text.
#
#  SPDX-License-Identifier: AGPL-3.0-only
#

# Collect the built release service and web assets in the new directory supplied by the caller.

set -euo pipefail

if [[ $# -ne 1 || -z "$1" ]]; then
    printf 'Usage: bash Service/package-release.sh NEW_RELEASE_DIRECTORY\n' >&2
    exit 2
fi
destination=$1
[[ "$destination" == /* ]] || destination="$PWD/$destination"
cd "$(dirname "${BASH_SOURCE[0]}")/.."
bin_dir=$(swift build --package-path Service --configuration release --show-bin-path)
if [[ ! -x "$bin_dir/RowFrameService" || ! -f Web/dist/index.html ]]; then
    printf 'Build the optimized RowFrame service and web client before packaging.\n' >&2
    exit 1
fi
if [[ ! -d "$bin_dir/RowFrameService_RowFrameService.bundle" && ! -d "$bin_dir/RowFrameService_RowFrameService.resources" ]]; then
    printf 'Missing the RowFrameService resource bundle. Rebuild the optimized service.\n' >&2
    exit 1
fi

mkdir -p "$(dirname "$destination")"
mkdir "$destination"
mkdir "$destination/web"
cp "$bin_dir/RowFrameService" "$destination/"
shopt -s nullglob
cp -R "$bin_dir"/*.bundle "$bin_dir"/*.resources "$destination/"
cp -R Web/dist/. "$destination/web/"

#!/usr/bin/env bash

#
#  launch-local-postgres.sh
#  RowFrame
#
#  Copyright (c) 2026 Jerry Hale.
#
#  This file is part of RowFrame and is licensed under the GNU Affero
#  General Public License, version 3 only. See LICENSE for the full text.
#
#  SPDX-License-Identifier: AGPL-3.0-only
#

export ROWFRAME_REPORT_STORE_ENGINE=postgresql
exec "$BASH" "$(dirname "${BASH_SOURCE[0]}")/launch-local.sh" "$@"

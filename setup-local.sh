#!/usr/bin/env bash

#
#  setup-local.sh
#  RowFrame
#
#  Copyright (c) 2026 Jerry Hale.
#
#  This file is part of RowFrame and is licensed under the GNU Affero
#  General Public License, version 3 only. See LICENSE for the full text.
#
#  SPDX-License-Identifier: AGPL-3.0-only
#

set -euo pipefail
umask 077
cd "$(dirname "${BASH_SOURCE[0]}")"
repo=$(pwd -P)

fail() {
    printf '%s\n' "$*" >&2
    exit 1
}

usage() {
    printf '%s\n' 'Usage: bash setup-local.sh <mysql|postgres|mixed> [--no-open] [--database-only] [--existing-mysql]' \
        '       bash setup-local.sh --help' \
        'Starts RowFrame with persistent, loopback-only sample databases.' \
        'Prompts for a read-only SQL client password on first use.' \
        '--database-only leaves the fixtures running in this terminal and writes .rowframe/launch.env.' \
        'mixed uses PostgreSQL reporting in Test and a MySQL report store.' \
        'With mixed, --existing-mysql uses the configured MySQL server instead of starting one.'
}

case ${1:-} in
    -h|--help) usage; exit 0 ;;
    mysql|postgres|mixed) mode=$1; shift ;;
    *) usage >&2; exit 2 ;;
esac
launch_args=()
existing_mysql=false
database_only=false
for option in "$@"; do
    case "$option" in
        --no-open) launch_args=(--no-open) ;;
        --database-only) database_only=true ;;
        --existing-mysql) existing_mysql=true ;;
        *) usage >&2; exit 2 ;;
    esac
done
if "$existing_mysql" && [[ $mode != mixed ]]; then
    fail '--existing-mysql requires mixed.'
fi
[[ $(id -u) != 0 ]] || fail 'Run setup as your regular user. Installers will request sudo when needed.'

platform=$(uname -s)
case "$platform" in
    Darwin)
        if ! xcode-select -p >/dev/null 2>&1; then
            xcode-select --install
            fail 'Finish installing the Apple Command Line Tools, then run setup again.'
        fi
        ;;
    Linux)
        # shellcheck source=/dev/null
        . /etc/os-release
        case "${ID:-}:${VERSION_ID:-}" in
            ubuntu:24.04|ubuntu:26.04) ;;
            *) fail 'The Linux bootstrap targets Ubuntu 24.04 and 26.04. See docs/local-development.md for manual setup.' ;;
        esac
        ;;
    *) fail "Unsupported setup platform: $platform" ;;
esac

state="$repo/.rowframe"
[[ ! -L $state ]] || fail "Use a checkout-local directory for $state."
mkdir -p "$state"
lock="$state/run.lock"
mkdir "$lock" 2>/dev/null || fail "Cannot acquire $lock. Stop the other setup session or see docs/local-development.md."
work= staging_dir= launcher_pid= mysql_pid= pg_data= pg_bin=

cleanup() {
    if [[ -n $launcher_pid ]]; then
        kill "$launcher_pid" 2>/dev/null || true
        wait "$launcher_pid" 2>/dev/null || true
    fi
    if [[ -n $pg_data ]] && "$pg_bin/pg_ctl" -D "$pg_data" status >/dev/null 2>&1; then
        if ! "$pg_bin/pg_ctl" -D "$pg_data" -s -w -t 30 -m fast stop; then
            printf 'Could not stop PostgreSQL. The run directory and lock are retained. See %s/postgresql.log.\n' "$state/postgres" >&2
            if [[ -n $mysql_pid ]]; then kill "$mysql_pid" 2>/dev/null || true; fi
            return 1
        fi
    fi
    if [[ -n $mysql_pid ]]; then
        kill "$mysql_pid" 2>/dev/null || true
        wait "$mysql_pid" 2>/dev/null || true
    fi
    if [[ -n $staging_dir ]]; then rm -rf "$staging_dir"; fi
    if [[ -n $work ]]; then rm -rf "$work"; fi
    rm -f "$state/launch.env" "$state/launch.env.tmp"
    rmdir "$lock"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# Keep sockets inside a short private path, even when the checkout path is long.
work=$(mktemp -d /tmp/rowframe-local.XXXXXX)

# shellcheck source=Database/local-fixtures.sh
. Database/local-fixtures.sh
# shellcheck source=Database/local-setup-tools.sh
. Database/local-setup-tools.sh
install_setup_tools

export ROWFRAME_REPORT_STORE_ENGINE=mysql ROWFRAME_LOCAL_SIGN_IN_WORKSPACE=fixture
if [[ $mode != postgres ]] && ! "$existing_mysql"; then
    start_local_mysql
fi
if [[ $mode != mysql ]]; then
    export ROWFRAME_LOCAL_SIGN_IN_WORKSPACE=fixture-test
    if [[ $mode == postgres ]]; then export ROWFRAME_REPORT_STORE_ENGINE=postgresql; fi
    start_local_postgres
fi

if "$database_only"; then
    for setting in PATH SWIFTLY_HOME_DIR SWIFTLY_BIN_DIR SWIFTLY_TOOLCHAINS_DIR MYSQL_BIN MYSQLD_BIN POSTGRES_BIN_DIR \
        ROWFRAME_REPORT_STORE_ENGINE ROWFRAME_LOCAL_SIGN_IN_WORKSPACE ROWFRAME_MYSQL_HOST \
        ROWFRAME_MYSQL_PORT ROWFRAME_MYSQL_CA ROWFRAME_MYSQL_QUERY_PASSWORD_FILE ROWFRAME_MYSQL_REPORT_PASSWORD_FILE \
        ROWFRAME_MYSQL_PROFILE_DIR ROWFRAME_MYSQL_NETWORK_POLICY_FILE ROWFRAME_MYSQL_PROFILE_RESOURCES_FILE \
        ROWFRAME_POSTGRES_REPORT_STORE_HOST ROWFRAME_POSTGRES_REPORT_STORE_ADDRESS ROWFRAME_POSTGRES_REPORT_STORE_PORT \
        ROWFRAME_POSTGRES_REPORT_STORE_CA ROWFRAME_POSTGRES_REPORT_STORE_PASSWORD_FILE; do
        if [[ ${!setting+x} ]]; then
            printf 'export %s=%q\n' "$setting" "${!setting}"
        else
            printf 'unset %s\n' "$setting"
        fi
    done > "$state/launch.env.tmp"
    mv "$state/launch.env.tmp" "$state/launch.env"
    printf 'Database settings are in .rowframe/launch.env. Press Ctrl-C to stop the managed databases.\n'
else
    # On Bash 3.2, an empty array is unset under nounset.
    bash launch-local.sh ${launch_args[@]+"${launch_args[@]}"} &
    launcher_pid=$!
fi
while [[ -z $launcher_pid ]] || kill -0 "$launcher_pid" 2>/dev/null; do
    if [[ -n $mysql_pid ]] && ! kill -0 "$mysql_pid" 2>/dev/null; then
        fail 'MySQL stopped. See .rowframe/mysql/mysql.log.'
    fi
    if [[ -n $pg_data ]] && ! "$pg_bin/pg_ctl" -D "$pg_data" status >/dev/null 2>&1; then
        fail 'PostgreSQL stopped. See .rowframe/postgres/postgresql.log.'
    fi
    sleep 1
done
if wait "$launcher_pid"; then status=0; else status=$?; fi
launcher_pid=
exit "$status"

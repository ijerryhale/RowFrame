#!/usr/bin/env bash

#
#  uninstall-local.sh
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
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
repo=$(pwd -P)

fail() {
    printf '%s\n' "$*" >&2
    exit 1
}

usage() {
    printf '%s\n' 'Usage: bash uninstall-local.sh [--dry-run] [--yes] [--remove-homebrew]' \
        'Lists the paths in each group and asks which groups to delete.' \
        '--dry-run previews the groups. --yes selects all displayed groups without prompting.' \
        '--remove-homebrew offers Homebrew and its packages as a separate group.'
}

dry_run=false assume_yes=false remove_homebrew=false
for option in "$@"; do
    case "$option" in
        --dry-run) dry_run=true ;;
        --yes) assume_yes=true ;;
        --remove-homebrew) remove_homebrew=true ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done

[[ -f setup-local.sh && -f Service/Package.swift && -f Web/package.json ]] || fail 'Could not identify the RowFrame checkout.'
[[ $(id -u) != 0 ]] || fail 'Run this from the original administrator account without sudo. The trust and Homebrew tools request elevation when needed.'
state="$repo/.rowframe"
run_lock="$state/run.lock"
launch_lock="$state/launcher.lock"
ca_dir="$repo/.tls/mkcert"
[[ ! -L .rowframe ]] || fail "Refusing to clean through a symlink: $state"

checkout_ca_exists() {
    [[ ! -L .tls && ! -L $ca_dir && -f $ca_dir/rootCA.pem && ! -L $ca_dir/rootCA.pem ]]
}

confirm_group() {
    if "$dry_run"; then return 1; fi
    if "$assume_yes"; then return 0; fi
    [[ -t 0 ]] || fail 'Use --yes to select all groups in a noninteractive uninstall, or --dry-run to preview.'
    local answer
    printf 'Delete this group? [y/n] '
    IFS= read -r answer || fail 'Uninstall canceled before any groups were deleted.'
    case "$answer" in [yY]|[yY][eE][sS]) return 0 ;; *) return 1 ;; esac
}

selected_paths=()
review_group() {
    local label=$1 path group_paths=()
    shift
    for path in "$@"; do
        if [[ -e $path || -L $path ]]; then group_paths+=("$path"); fi
    done
    if [[ ${#group_paths[@]} -eq 0 ]]; then return 0; fi

    printf '\n%s\n' "$label"
    for path in "${group_paths[@]}"; do
        printf '  %s\n' "$path"
        if [[ $path == .tls/mkcert ]] && checkout_ca_exists; then
            printf '  Trust entries for the CA in .tls/mkcert\n'
        fi
    done
    if confirm_group; then selected_paths+=("${group_paths[@]}"); fi
}

is_selected() {
    local path
    for path in ${selected_paths[@]+"${selected_paths[@]}"}; do
        if [[ $path == "$1" ]]; then return 0; fi
    done
    return 1
}

# shellcheck source=Database/local-setup-tools.sh
. Database/local-setup-tools.sh
brew_bin= brew_prefix= mkcert_bin=
uninstall_brew=false
if "$remove_homebrew" && brew_bin=$(find_brew); then
    brew_prefix=$("$brew_bin" --prefix)
    [[ $brew_prefix == /* && $brew_prefix != / && -x $brew_prefix/bin/brew ]] || fail 'Could not verify the Homebrew prefix.'
fi

printf 'RowFrame checkout: %s\n' "$repo"
if ! "$dry_run" && ! "$assume_yes"; then printf 'Deletions start after the last group is reviewed.\n'; fi
review_group 'Managed MySQL data, saved reports, profiles, and credentials' .rowframe/mysql
review_group 'Managed PostgreSQL data, saved reports, credentials, and mixed-workspace profiles' .rowframe/postgres
review_group 'Legacy MySQL fixture files and local credentials' .mysql
if [[ -L .tls || ( -e .tls && ! -d .tls ) ]]; then
    review_group 'Local TLS path' .tls
else
    review_group 'Legacy PostgreSQL fixture, saved reports, profiles, and credentials' .tls/postgres-local
    review_group 'Browser HTTPS certificates and checkout CA' .tls/localhost.pem .tls/localhost-key.pem .tls/mkcert
    review_group 'Development sign-in secret' .tls/oidc-client-secret
fi
review_group 'JavaScript dependencies' API/node_modules Identity/node_modules Web/node_modules
review_group 'Web build output' Web/dist
review_group 'Swift build outputs' Core/.build Service/.build
review_group 'SwiftPM workspace settings' Core/.swiftpm Service/.swiftpm

shopt -s dotglob nullglob
other_state=()
for path in .rowframe/*; do
    case "$path" in
        .rowframe/mysql|.rowframe/postgres|.rowframe/run.lock|.rowframe/launcher.lock) ;;
        *) other_state+=("$path") ;;
    esac
done
if [[ ! -L .tls ]]; then
    for path in .tls/*; do
        case "$path" in
            .tls/postgres-local|.tls/localhost.pem|.tls/localhost-key.pem|.tls/mkcert|.tls/oidc-client-secret) ;;
            *) other_state+=("$path") ;;
        esac
    done
fi
review_group 'Other files under .rowframe and .tls' ${other_state[@]+"${other_state[@]}"}

if [[ -n $brew_prefix ]]; then
    printf '\nHomebrew and its installed packages\n  %s\n' "$brew_prefix"
    if confirm_group; then uninstall_brew=true; fi
elif "$remove_homebrew"; then
    printf '\nHomebrew was not found.\n'
fi
if "$dry_run"; then exit 0; fi
if [[ ${#selected_paths[@]} -eq 0 ]] && ! "$uninstall_brew"; then
    printf '\nNo groups selected.\n'
    exit 0
fi
if "$uninstall_brew"; then
    case "$repo/" in "$brew_prefix/"*) fail 'Move the checkout outside the Homebrew prefix before removing Homebrew.' ;; esac
fi

for path in ${selected_paths[@]+"${selected_paths[@]}"}; do
    if [[ $path == */* && -L ${path%%/*} ]]; then
        fail "Refusing to clean through a symlink: $repo/$path"
    fi
done
if [[ -e .git && ${#selected_paths[@]} -gt 0 ]]; then
    tracked=$(git ls-files -- "${selected_paths[@]}")
    [[ -z $tracked ]] || fail "The selected groups contain tracked files. Review these paths first: $tracked"
fi
if is_selected .tls/mkcert && checkout_ca_exists; then
    if ! mkcert_bin=$(command -v mkcert); then
        if [[ -z $brew_bin ]]; then brew_bin=$(find_brew || true); fi
        if [[ -n $brew_bin ]]; then mkcert_bin="$("$brew_bin" --prefix mkcert)/bin/mkcert"; fi
    fi
    [[ -x $mkcert_bin ]] || fail 'Install mkcert or put it on PATH so this checkout’s HTTPS CA can be removed before deleting its files.'
fi

owns_run_lock=false owns_launch_lock=false work=
cleanup() {
    if "$owns_launch_lock"; then rmdir "$launch_lock"; fi
    if "$owns_run_lock"; then rmdir "$run_lock"; fi
    rmdir "$state" 2>/dev/null || true
    if [[ -n $work ]]; then rm -rf -- "$work"; fi
}
mkdir -p "$state"
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir "$run_lock" 2>/dev/null || fail 'Stop the active setup session before uninstalling. See docs/local-development.md for stale locks.'
owns_run_lock=true
mkdir "$launch_lock" 2>/dev/null || fail 'Stop the active RowFrame launcher before uninstalling. See docs/local-development.md for stale locks.'
owns_launch_lock=true

check_database_stopped() {
    local pid_file=$1 pid
    if [[ -f $pid_file ]]; then
        read -r pid < "$pid_file" || true
        if [[ $pid =~ ^[1-9][0-9]*$ ]] && kill -0 "$pid" 2>/dev/null; then
            fail "Stop the database using $pid_file (PID $pid) before uninstalling."
        fi
    fi
}
if is_selected .rowframe/mysql || "$uninstall_brew"; then check_database_stopped "$state/mysql/mysql.pid"; fi
if is_selected .rowframe/postgres || "$uninstall_brew"; then check_database_stopped "$state/postgres/data/postmaster.pid"; fi
if is_selected .tls/postgres-local || "$uninstall_brew"; then check_database_stopped .tls/postgres-local/data/postmaster.pid; fi

if "$uninstall_brew"; then
    work=$(mktemp -d "${TMPDIR:-/tmp}/rowframe-uninstall.XXXXXX")
    curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/uninstall.sh -o "$work/uninstall-brew.sh"
fi
if is_selected .tls/mkcert && checkout_ca_exists; then
    CAROOT="$ca_dir" TRUST_STORES=system,nss "$mkcert_bin" -uninstall
fi

if [[ ${#selected_paths[@]} -gt 0 ]]; then
    rm -rf -- "${selected_paths[@]}"
    for path in "${selected_paths[@]}"; do
        if [[ $path == .tls/* ]]; then rmdir .tls 2>/dev/null || true; break; fi
    done
    printf '\nRemoved the selected RowFrame files.\n'
fi

if "$uninstall_brew"; then
    /bin/bash "$work/uninstall-brew.sh" --path="$brew_prefix" --force
fi

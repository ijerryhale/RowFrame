#!/usr/bin/env bash

# Copyright (c) 2026 Jerry Hale.
# SPDX-License-Identifier: AGPL-3.0-only

# Sourced by setup-local.sh after selecting the host OS and fixture mode.

node_is_supported() {
    local version
    version=$(node --version 2>/dev/null) && command -v npm >/dev/null &&
        [[ $version =~ ^v([0-9]+)\. ]] && (( BASH_REMATCH[1] >= 24 ))
}

swift_is_supported() {
    local version
    version=$(swift --version 2>/dev/null) && [[ $version =~ Swift\ version\ ([0-9]+)\.([0-9]+) ]] &&
        (( BASH_REMATCH[1] > 6 || (BASH_REMATCH[1] == 6 && BASH_REMATCH[2] >= 2) ))
}

openssl_is_supported() {
    local version
    version=$(openssl version 2>/dev/null) && [[ $version =~ ^OpenSSL\ [3-9]\. ]]
}

install_ubuntu_prerequisites() {
    local package missing=()
    local packages=(build-essential ca-certificates curl file git procps gnupg2 libnss3-tools
        libcurl4-openssl-dev libedit2 libncurses-dev libpython3-dev libsqlite3-0 libxml2-dev libz3-dev
        pkg-config tzdata unzip zip zlib1g-dev)
    if [[ $VERSION_ID == 26.04 ]]; then packages+=(binutils-gold libgcc-15-dev libstdc++-15-dev); fi
    for package in "${packages[@]}"; do
        if [[ $(dpkg-query -W -f='${db:Status-Status}' "$package" 2>/dev/null) != installed ]]; then
            missing+=("$package")
        fi
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        sudo apt-get update
        sudo apt-get install "${missing[@]}"
    fi
}

find_brew() {
    local candidate
    if command -v brew >/dev/null; then
        command -v brew
        return
    fi
    for candidate in /opt/homebrew/bin/brew /usr/local/bin/brew /home/linuxbrew/.linuxbrew/bin/brew; do
        if [[ -x $candidate ]]; then printf '%s\n' "$candidate"; return; fi
    done
    return 1
}

install_setup_tools() {
    local brew_bin tools=() node_prefix ssl_prefix default_swiftly_dir swiftly_dir swiftly_bin swift_bin
    if [[ $platform == Linux ]]; then install_ubuntu_prerequisites; fi
    if ! brew_bin=$(find_brew); then
        curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh -o "$work/install-brew.sh"
        /bin/bash "$work/install-brew.sh"
        brew_bin=$(find_brew) || fail 'Homebrew was not found. Follow the installer’s Next steps and rerun setup.'
    fi
    local brew_environment
    brew_environment=$("$brew_bin" shellenv bash)
    eval "$brew_environment"

    if ! node_is_supported; then tools+=(node); fi
    if ! openssl_is_supported; then tools+=(openssl@3); fi
    if ! command -v mkcert >/dev/null; then tools+=(mkcert); fi
    if [[ $mode != postgres ]] && ! "$existing_mysql" &&
        ! { command -v "${MYSQL_BIN:-mysql}" >/dev/null && command -v "${MYSQLD_BIN:-mysqld}" >/dev/null; }; then
        tools+=(mysql)
    fi
    if [[ $mode != mysql && -z ${POSTGRES_BIN_DIR:-} ]]; then
        pg_bin="$(brew --prefix postgresql@19)/bin"
        if [[ ! -x $pg_bin/postgres ]]; then tools+=(postgresql@19); fi
    fi
    if [[ ${#tools[@]} -gt 0 ]]; then brew install "${tools[@]}"; fi

    if ! node_is_supported; then
        node_prefix=$(brew --prefix node)
        export PATH="$node_prefix/bin:$PATH"
    fi
    if ! openssl_is_supported; then
        ssl_prefix=$(brew --prefix openssl@3)
        export PATH="$ssl_prefix/bin:$PATH"
    fi

    default_swiftly_dir="$HOME/.swiftly"
    if [[ $platform == Linux ]]; then default_swiftly_dir="${XDG_DATA_HOME:-$HOME/.local/share}/swiftly"; fi
    if ! swift_is_supported; then
        if [[ $platform == Linux && $VERSION_ID == 26.04 &&
              -z ${SWIFTLY_HOME_DIR:-}${SWIFTLY_BIN_DIR:-}${SWIFTLY_TOOLCHAINS_DIR:-} ]]; then
            # Swiftly remembers its download platform, even when Ubuntu is upgraded.
            export SWIFTLY_HOME_DIR="$default_swiftly_dir-ubuntu-26.04"
            export SWIFTLY_BIN_DIR="$SWIFTLY_HOME_DIR/bin"
            export SWIFTLY_TOOLCHAINS_DIR="$SWIFTLY_HOME_DIR/toolchains"
        fi
        swiftly_dir=${SWIFTLY_HOME_DIR:-$default_swiftly_dir}
        if [[ -r $swiftly_dir/env.sh ]]; then
            . "$swiftly_dir/env.sh"
        else
            export PATH="${SWIFTLY_BIN_DIR:-$swiftly_dir/bin}:$PATH"
        fi
        if ! swift_is_supported; then
            if [[ $platform == Linux ]]; then
                swiftly_bin="${SWIFTLY_BIN_DIR:-$swiftly_dir/bin}/swiftly"
                if [[ ! -x $swiftly_bin ]]; then
                    curl -fsSL "https://download.swift.org/swiftly/linux/swiftly-$(uname -m).tar.gz" -o "$work/swiftly.tar.gz"
                    tar -xzf "$work/swiftly.tar.gz" -C "$work"
                    swiftly_bin="$work/swiftly"
                fi
            else
                if ! swiftly_bin=$(command -v swiftly); then
                    brew install swiftly
                    swiftly_bin=$(command -v swiftly)
                fi
            fi
            export SWIFTLY_HOME_DIR="$swiftly_dir"
            if [[ ! -r $swiftly_dir/config.json || $swiftly_bin == "$work/swiftly" ]]; then
                (cd "$work"; SHELL=/bin/bash "$swiftly_bin" init --assume-yes --no-modify-profile --quiet-shell-followup --skip-install)
                . "$swiftly_dir/env.sh"
                swiftly_bin=$(command -v swiftly)
            fi
            # Use the selected toolchain even when Swiftly's command links are missing.
            if ! swift_bin=$("$swiftly_bin" run /bin/bash -c 'command -v swift' 2>/dev/null) ||
                ! (export PATH="${swift_bin%/*}:$PATH"; swift_is_supported); then
                # Swiftly can write .swift-version in a Git checkout when selecting a toolchain.
                (cd "$work"; "$swiftly_bin" install latest --use --assume-yes)
                swift_bin=$("$swiftly_bin" run /bin/bash -c 'command -v swift')
            fi
            export PATH="${swift_bin%/*}:$PATH"
            hash -r
        fi
    fi
    node_is_supported || fail 'Setup requires Node.js 24 or later and npm.'
    swift_is_supported || fail 'Setup requires Swift 6.2 or later.'
    openssl_is_supported || fail 'Setup requires OpenSSL 3 or later.'
    command -v mkcert >/dev/null || fail 'Setup could not find mkcert.'
}

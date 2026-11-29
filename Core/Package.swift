// swift-tools-version: 6.0

//
//  Package.swift
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import PackageDescription

let package = Package(
    name: "RowFrameCore",
    products: [.library(name: "RowFrameCore", targets: ["RowFrameCore"])],
    targets: [
        .target(name: "RowFrameCore"),
        .testTarget(name: "RowFrameCoreTests", dependencies: ["RowFrameCore"]),
    ]
)

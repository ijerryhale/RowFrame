//
//  RowFrameCoreTests.swift
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import RowFrameCore
import Testing

@Test func corePackageExposesProductName() {
    #expect(RowFrameCore.productName == "RowFrame")
}

//
//  PivotJobCache.swift
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

protocol PivotJobCacheEntry {
    var finishedAt: ContinuousClock.Instant? { get }
}

struct PivotJobCache<Entry: PivotJobCacheEntry> {
    private(set) var entries: [String: Entry] = [:]

    subscript(id: String) -> Entry? {
        get { entries[id] }
        set { entries[id] = newValue }
    }

    mutating func insert(_ entry: Entry, id: String) {
        if entries.count >= 64 {
            let oldest = entries.compactMap { id, entry in entry.finishedAt.map { (id, $0) } }
                .min { left, right in
                    left.1 == right.1 ? left.0 < right.0 : left.1 < right.1
                }
            if let (id, _) = oldest { entries.removeValue(forKey: id) }
        }
        entries[id] = entry
    }

    mutating func prune(at now: ContinuousClock.Instant) {
        let cutoff = now.advanced(by: .seconds(-300))
        entries = entries.filter { _, entry in entry.finishedAt.map { $0 >= cutoff } ?? true }
    }
}

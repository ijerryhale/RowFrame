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
            let finishedEntries: [(id: String, finishedAt: ContinuousClock.Instant)] = entries.compactMap { id, entry in
                entry.finishedAt.map { (id, $0) }
            }
            let oldest = finishedEntries.min { left, right in
                left.finishedAt == right.finishedAt ? left.id < right.id : left.finishedAt < right.finishedAt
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

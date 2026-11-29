//
//  refresh-queue.test.mjs
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import assert from "node:assert/strict";
import { setImmediate } from "node:timers/promises";
import { test } from "node:test";
import { createRefreshQueue } from "../src/reports/refreshQueue.ts";

test("refreshes are limited to two at a time and repeated requests keep their place", async () => {
  const started = [];
  const jobs = new Map([1, 2, 3, 4].map((id) => [id, Promise.withResolvers()]));
  let queued;
  const queue = createRefreshQueue((id) => {
    started.push(id);
    return jobs.get(id).promise;
  }, (ids) => { queued = [...ids]; });

  queue.enqueue([1, 2, 3]);
  queue.enqueue([1, 3, 4]);
  assert.deepEqual(started, [1, 2]);
  assert.deepEqual(queued, [3, 4]);
  jobs.get(2).reject(new Error("Refresh failed"));
  await setImmediate();
  assert.deepEqual(started, [1, 2, 3]);
  assert.deepEqual(queued, [4]);
  jobs.get(3).resolve();
  await setImmediate();
  assert.deepEqual(started, [1, 2, 3, 4]);
  assert.deepEqual(queued, []);
  jobs.get(1).resolve();
  jobs.get(4).resolve();
});

test("cancel removes one waiting report and clearing drops everything waiting before active work finishes", async () => {
  const started = [];
  const active = Promise.withResolvers();
  let queued;
  const queue = createRefreshQueue((id) => { started.push(id); return active.promise; }, (ids) => { queued = [...ids]; });
  queue.enqueue([1, 2, 3, 4]);
  assert.equal(queue.cancel(3), true);
  assert.equal(queue.cancel(1), false);
  assert.deepEqual(queued, [4]);
  queue.clear();
  active.resolve();
  await setImmediate();
  assert.deepEqual(started, [1, 2]);
  assert.deepEqual(queued, []);
});

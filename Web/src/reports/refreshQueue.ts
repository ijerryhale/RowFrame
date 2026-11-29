//
//  refreshQueue.ts
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

const maxConcurrentRefreshes = 2;

export function createRefreshQueue(refresh: (instance: number) => Promise<void>, publish: (queued: ReadonlySet<number>) => void) {
  const pending = new Set<number>();
  const running = new Set<number>();

  function drain() {
    while (pending.size && running.size < maxConcurrentRefreshes) {
      const instance = pending.values().next().value!;
      pending.delete(instance);
      running.add(instance);
      const finished = () => {
        running.delete(instance);
        drain();
      };
      void refresh(instance).then(finished, finished);
    }
    publish(new Set(pending));
  }

  return {
    enqueue(instances: readonly number[]) {
      for (const instance of instances) {
        if (!running.has(instance)) pending.add(instance);
      }
      drain();
    },
    cancel(instance: number) {
      if (!pending.delete(instance)) return false;
      publish(new Set(pending));
      return true;
    },
    clear() {
      if (!pending.size) return;
      pending.clear();
      publish(new Set());
    },
  };
}

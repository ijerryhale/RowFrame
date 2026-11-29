//
//  DatasetBrowser.tsx
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import { useId, useMemo, useState, type Ref } from "react";
import type { DatasetSummary } from "../api/client";

function sourceType(dataset: DatasetSummary) {
  const type = dataset.sourceType === "view" ? "View" : "Table";
  return dataset.kind === "curated" ? `Shared definition · ${type}` : type;
}

function qualifiedName({ source }: DatasetSummary) {
  return `${source.schema}.${source.name}`;
}

function DatasetItem({ dataset, disabled, onOpen }: {
  dataset: DatasetSummary;
  disabled: boolean;
  onOpen: (id: string, opener: HTMLButtonElement) => void;
}) {
  const detailsId = useId();
  const name = qualifiedName(dataset);
  return (
    <li className="dataset-item">
      <button type="button" className="dataset-link" aria-describedby={detailsId} disabled={disabled}
        onClick={(event) => onOpen(dataset.id, event.currentTarget)}>{dataset.label}</button>
      <div className="dataset-details" id={detailsId}>
        <p className="dataset-type">{sourceType(dataset)}</p>
        {name !== dataset.label && <p>{name}</p>}
        <p>{dataset.grain}</p>
        {dataset.description && <p>{dataset.description}</p>}
      </div>
    </li>
  );
}

export function DatasetBrowser({ datasets, searchRef, disabled, onOpen }: {
  datasets?: DatasetSummary[];
  searchRef: Ref<HTMLInputElement>;
  disabled: boolean;
  onOpen: (id: string, opener: HTMLButtonElement) => void;
}) {
  const [query, setQuery] = useState("");
  const search = query.trim().toLowerCase();
  const { groups, count } = useMemo(() => {
    const groups = new Map<string, DatasetSummary[]>();
    const terms = search ? search.split(/\s+/) : [];
    let count = 0;
    for (const dataset of datasets ?? []) {
      const text = [dataset.label, qualifiedName(dataset), sourceType(dataset), dataset.grain, dataset.description]
        .join(" ").toLowerCase();
      if (!terms.every((term) => text.includes(term))) continue;
      const schema = dataset.source.schema;
      const group = groups.get(schema);
      if (group) group.push(dataset);
      else groups.set(schema, [dataset]);
      count += 1;
    }
    return { groups, count };
  }, [datasets, search]);

  return (
    <div>
      <label className="dataset-search">
        Search datasets
        <input type="search" ref={searchRef} value={query} onChange={({ target }) => setQuery(target.value)} />
      </label>
      {datasets && <>
        {datasets.length === 0 ? <p className="status">This account has no dataset access.</p> : search && (
          <p className="status" role="status">
            {count === 0 ? "No datasets match your search." : `${count} ${count === 1 ? "dataset" : "datasets"} found.`}
          </p>
        )}
        {[...groups.entries()].sort(([left], [right]) => left.localeCompare(right)).map(([schema, entries]) => (
          <div className="dataset-group" key={schema}>
            <h4>{schema}</h4>
            <ul role="list" aria-label={schema}>
              {entries.map((dataset) => <DatasetItem key={dataset.id} dataset={dataset} disabled={disabled} onOpen={onOpen} />)}
            </ul>
          </div>
        ))}
      </>}
    </div>
  );
}

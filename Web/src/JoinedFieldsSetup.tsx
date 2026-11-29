//
//  JoinedFieldsSetup.tsx
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import { useEffect, useState } from "react";
import type { CuratedJoin, JoinApproval, MySQLCatalogColumn, WorkspaceApi } from "./api/client";

type ConnectionApi = ReturnType<WorkspaceApi["connectionSetup"]>;

function usableColumn({ dataType, columnType }: MySQLCatalogColumn): boolean {
  if (dataType === "char" || dataType === "varchar") {
    const width = /^(?:var)?char\((\d+)\)$/.exec(columnType ?? "");
    return width !== null && Number(width[1]) <= 128;
  }
  return ["tinyint", "smallint", "mediumint", "int", "bigint", "decimal", "date"].includes(dataType);
}

function JoinedColumns({ approval, path, connection, onChange }: {
  approval: JoinApproval; path: CuratedJoin; connection: ConnectionApi; onChange: (path: CuratedJoin) => void;
}) {
  const target = approval.candidate.path.target;
  const [columns, setColumns] = useState<MySQLCatalogColumn[]>();
  const [error, setError] = useState("");
  useEffect(() => {
    const controller = new AbortController();
    void connection.readJoinTarget(target, controller.signal).then(
      (source) => { if (!controller.signal.aborted) setColumns(source.columns.filter(usableColumn)); },
      (failure: Error) => { if (!controller.signal.aborted) setError(failure.message); },
    );
    return () => controller.abort();
  }, [connection, target]);
  const available = columns?.filter(({ name }) => !path.fields.some(({ column }) => column === name)) ?? [];
  return <>
    {error && <p className="report-error" role="alert">{error}</p>}
    {!columns && !error && <p role="status">Loading target fields…</p>}
    {path.joinType !== approval.joinType && <button type="button" onClick={() => onChange({ ...path, joinType: approval.joinType })}>
      Use approved {approval.joinType} join
    </button>}
    {columns && <label>Add joined field
      <select value="" disabled={available.length === 0 || path.fields.length >= 64} onChange={({ target }) =>
        onChange({ ...path, fields: [...path.fields, { column: target.value, label: target.value }] })}>
        <option value="">Choose a target field</option>
        {available.map(({ name }) => <option value={name} key={name}>{name}</option>)}
      </select>
    </label>}
    {path.fields.map(({ column, label }) => <div key={column} className="connection-fields">
      <label>{columns && !columns.some(({ name }) => name === column) ? `Unavailable ${column}` : `Label for ${column}`}
        <input required maxLength={120} value={label} onChange={({ target }) => onChange({ ...path,
          fields: path.fields.map((field) => field.column === column ? { ...field, label: target.value } : field),
        })} />
      </label>
      <button type="button" onClick={() => onChange({ ...path, fields: path.fields.filter((field) => field.column !== column) })}>
        Remove {column}
      </button>
    </div>)}
  </>;
}

export function JoinedFieldsSetup({ sourceId, grain, paths, connection, onChange }: {
  sourceId: string; grain: string; paths: CuratedJoin[]; connection: ConnectionApi; onChange: (paths: CuratedJoin[]) => void;
}) {
  const [open, setOpen] = useState(false);
  const [version, setVersion] = useState(0);
  const [approvals, setApprovals] = useState<JoinApproval[]>();
  const [error, setError] = useState("");
  useEffect(() => {
    if (!open) return;
    const controller = new AbortController();
    void connection.reviewJoins(sourceId, controller.signal).then(
      ({ approvals: current }) => { if (!controller.signal.aborted) setApprovals(current); },
      (failure: Error) => { if (!controller.signal.aborted) setError(failure.message); },
    );
    return () => controller.abort();
  }, [connection, open, sourceId, version]);

  const enabled = approvals?.filter(({ status }) => status === "approved") ?? [];
  return <details onToggle={(event) => {
    if (event.target === event.currentTarget) setOpen(event.currentTarget.open);
  }}>
    <summary>Joined fields</summary>
    <button type="button" onClick={() => {
      setError("");
      setApprovals(undefined);
      setVersion((current) => current + 1);
    }}>Refresh approved paths</button>
    {error && <p className="report-error" role="alert">{error}</p>}
    {!approvals && !error && <p role="status">Checking approved paths…</p>}
    {approvals && enabled.length === 0 && <p>Approve a path under Join paths to attach its target fields.</p>}
    {enabled.map((approval) => {
      const { id, path: { target } } = approval.candidate;
      const attached = paths.find(({ pathId }) => pathId === id);
      const label = `${target.schema}.${target.name}`;
      return <div className="shared-option" key={id}>
        <label className="checkbox-label">
          <input type="checkbox" checked={!!attached} disabled={!attached && (approval.baseGrain !== grain || paths.length >= 8)}
            onChange={({ target }) => onChange(target.checked ? [...paths, { pathId: id, joinType: approval.joinType, fields: [] }]
              : paths.filter(({ pathId }) => pathId !== id))} />
          Attach {label} ({approval.joinType} join)
        </label>
        {approval.baseGrain !== grain && <p>Approved for base grain “{approval.baseGrain}”.</p>}
        {attached && <JoinedColumns approval={approval} path={attached} connection={connection}
          onChange={(next) => onChange(paths.map((path) => path.pathId === id ? next : path))} />}
      </div>;
    })}
    {approvals && paths.filter(({ pathId }) => !enabled.some(({ candidate }) => candidate.id === pathId)).map(({ pathId }) =>
      <button type="button" key={pathId} onClick={() => onChange(paths.filter((path) => path.pathId !== pathId))}>
        Detach unavailable path {approvals.find(({ candidate }) => candidate.id === pathId)?.candidate.path.target.name ?? ""}
      </button>)}
  </details>;
}

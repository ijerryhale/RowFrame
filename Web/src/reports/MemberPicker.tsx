//
//  MemberPicker.tsx
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import { useEffect, useId, useRef, useState } from "react";
import type { MemberPage, PivotInput, WorkspaceApi } from "../api/client";
import { pivotValue, restoreValue, valueLabel, type DraftValue } from "./state";

function choiceText(text: string) {
  if (text === "") return "Empty text";
  return text.trim() ? text : JSON.stringify(text);
}

export function memberLabel(value: DraftValue, field?: { joined?: unknown; dateBucket?: unknown }): string {
  if (value.type === "member" && (field?.joined || field?.dateBucket)) {
    if (value.memberId === "null") return "NULL";
    if (field.joined && value.memberId === "unmatched") return "Unmatched";
    if (field.joined && value.memberId?.startsWith("value.")) return choiceText(value.memberId.slice(6));
  }
  return choiceText(valueLabel(value));
}

function valueKey(value: DraftValue): string { return JSON.stringify(pivotValue(value)); }

export function MemberPicker({ id, errorId, autoFocus, datasetId, fieldId, inputs, api, selected, maxValues, multiple, onChange }: {
  id: string;
  errorId?: string;
  autoFocus?: boolean;
  datasetId: string;
  fieldId: string;
  inputs?: PivotInput[];
  api: WorkspaceApi;
  selected: readonly DraftValue[];
  maxValues: number;
  multiple: boolean;
  onChange: (values: DraftValue[]) => void;
}) {
  const [query, setQuery] = useState("");
  const [page, setPage] = useState<MemberPage>();
  const [paging, setPaging] = useState(false);
  const [error, setError] = useState<string>();
  const [attempt, setAttempt] = useState(0);
  const [labels, setLabels] = useState(() => new Map<string, string>());
  const activeSearch = useRef<AbortController | null>(null);
  const group = useId();

  function search(cursor: string | undefined, signal: AbortSignal) {
    const request = { q: query, cursor, limit: 25 };
    return inputs === undefined ? api.searchInputMembers(datasetId, fieldId, request, signal)
      : api.searchFilterMembers(datasetId, fieldId, { ...request, inputs }, signal);
  }

  useEffect(() => {
    const controller = new AbortController();
    activeSearch.current = controller;
    const timeout = window.setTimeout(() => {
      void search(undefined, controller.signal).then(
        (result) => { if (!controller.signal.aborted) setPage(result); },
        (failure: Error) => { if (!controller.signal.aborted) setError(failure.message); },
      );
    }, query ? 250 : 0);
    return () => {
      window.clearTimeout(timeout);
      controller.abort();
    };
  }, [api, attempt, datasetId, fieldId, inputs, query]);

  function reset() {
    activeSearch.current?.abort();
    setPage(undefined);
    setError(undefined);
    setPaging(false);
  }

  async function more() {
    const controller = activeSearch.current;
    if (!controller || controller.signal.aborted || !page?.nextCursor || paging) return;
    setPaging(true);
    setError(undefined);
    try {
      const result = await search(page.nextCursor, controller.signal);
      if (!controller.signal.aborted) {
        const members = new Map(page.members.map((member) => [member.id, member]));
        for (const member of result.members) members.set(member.id, member);
        setPage({ ...result, members: [...members.values()] });
      }
    } catch (failure) {
      if (!controller.signal.aborted) setError(failure instanceof Error ? failure.message : "Could not load more members.");
    } finally {
      if (!controller.signal.aborted) setPaging(false);
    }
  }

  const keys = new Set(selected.map(valueKey));
  function choose(value: DraftValue, label: string, checked: boolean) {
    const key = valueKey(value);
    const kept = selected.filter((entry) => valueKey(entry) !== key);
    setLabels((previous) => {
      const next = multiple ? new Map(previous) : new Map<string, string>();
      if (checked) next.set(key, label);
      else next.delete(key);
      return next;
    });
    onChange(checked ? multiple ? [...kept, value] : [value] : kept);
  }

  return <div className="member-picker">
    <label>Search members by ID or label
      <input id={id} type="search" autoFocus={autoFocus} maxLength={inputs === undefined ? 256 : 768} value={query}
        aria-invalid={!!errorId} aria-describedby={errorId} onChange={({ target }) => {
          reset();
          setQuery(target.value);
        }} onKeyDown={(event) => { if (event.key === "Enter") event.preventDefault(); }} />
    </label>
    {!page && !error && <p role="status">Searching members…</p>}
    {error && <p className="report-error" role="alert">{error}</p>}
    {error && <button type="button" onClick={() => { reset(); setAttempt((previous) => previous + 1); }}>Restart search</button>}
    {page?.members.length === 0 && <p role="status">No matching members.</p>}
    {!!page?.members.length && <ul className="member-choices" role="list">
      {page.members.map((member) => {
        if (!member.value && inputs !== undefined) return null;
        const value = member.value ? restoreValue(member.value) : { type: "member" as const, memberId: member.id };
        const text = choiceText(member.label);
        const label = value.type === "member" && text !== member.id ? `${text} (${member.id})` : text;
        const checked = keys.has(valueKey(value));
        return <li key={member.id}>
          <label className="checkbox-label">
            <input type={multiple ? "checkbox" : "radio"} name={multiple ? undefined : group} checked={checked}
              disabled={!checked && (maxValues <= 0 || (multiple && keys.size >= maxValues))}
              onChange={({ target }) => choose(value, label, target.checked)} />
            {label}
          </label>
        </li>;
      })}
    </ul>}
    {page?.nextCursor && !error && <button type="button" disabled={paging} onClick={() => void more()}>
      {paging ? "Loading members…" : "Load more members"}
    </button>}
    <p role="status">{selected.length} selected</p>
    {selected.length > 0 && <ul className="placement-items" role="list">
      {selected.map((value) => {
        const key = valueKey(value);
        const label = labels.get(key) ?? memberLabel(value);
        return <li key={key}>
          <span>{label}</span>
          <button type="button" aria-label={`Remove ${label} from selection`} onClick={() => choose(value, label, false)}>×</button>
        </li>;
      })}
    </ul>}
  </div>;
}

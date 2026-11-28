import { useEffect, useRef, useState } from "react";
import type { Dataset, MemberPage, PivotInput, WorkspaceApi } from "../api/client";
import { filterValues } from "./fieldPlacement";
import { pivotValue, restoreValue, valueLabel, type DraftFilter, type DraftValue } from "./state";

type Field = Dataset["fields"][number];
type Choice = MemberPage["members"][number];
type Selection = { value: DraftValue; label: string };

function valueKey(value: DraftValue): string {
  return JSON.stringify(pivotValue(value));
}

function choiceLabel(choice: Choice, field: Field): string {
  if (field.dateBucket || field.joined) return choice.label || "Empty text";
  // Member labels can repeat even across separate pages.
  return choice.value?.type === "member" ? `${choice.label} (${choice.id})` : choice.label || "Empty text";
}

function selectedLabel(value: DraftValue, field?: Field): string {
  if (field?.dateBucket && value.type === "member" && value.memberId === "null") return "NULL";
  if (field?.joined && value.type === "member") {
    if (value.memberId === "unmatched") return "Unmatched";
    if (value.memberId === "null") return "NULL";
    if (value.memberId?.startsWith("value.")) return value.memberId.slice(6) || "Empty text";
  }
  return valueLabel(value) || "Empty text";
}

export function filterSummary(filter: DraftFilter, field?: Field) {
  const values = filterValues(filter).map((value) => selectedLabel(value, field));
  switch (filter.operator) {
    case "isNull": return "Is NULL";
    case "isBlank": return "Is blank";
    case "between": return `Between ${values[0]} and ${values[1]}`;
    case "notEquals": return `≠ ${values[0]}`;
    case "lessThan": return `< ${values[0]}`;
    case "lessThanOrEqual": return `≤ ${values[0]}`;
    case "greaterThan": return `> ${values[0]}`;
    case "greaterThanOrEqual": return `≥ ${values[0]}`;
    default: return values.join(", ");
  }
}

export function FilterEditor({ datasetId, field, api, inputs, initial, maxValues, disabled, onApply, onCancel }: {
  datasetId: string;
  field: Field;
  api: WorkspaceApi;
  inputs: PivotInput[];
  initial: readonly DraftValue[];
  maxValues: number;
  disabled: boolean;
  onApply: (values: DraftValue[]) => void;
  onCancel: () => void;
}) {
  const [query, setQuery] = useState("");
  const [page, setPage] = useState<MemberPage>();
  const [paging, setPaging] = useState(false);
  const [error, setError] = useState<string>();
  const [attempt, setAttempt] = useState(0);
  const [selected, setSelected] = useState(() => new Map<string, Selection>(
    initial.map((value) => [valueKey(value), { value, label: selectedLabel(value, field) }]),
  ));
  const activeSearch = useRef<AbortController | null>(null);

  useEffect(() => {
    const controller = new AbortController();
    activeSearch.current = controller;
    const timeout = window.setTimeout(() => {
      void api.searchFilterMembers(datasetId, field.id, { q: query, inputs, limit: 25 }, controller.signal).then(
        (result) => { if (!controller.signal.aborted) setPage(result); },
        (failure: Error) => { if (!controller.signal.aborted) setError(failure.message); },
      );
    }, query ? 250 : 0);
    return () => {
      window.clearTimeout(timeout);
      controller.abort();
    };
  }, [api, attempt, datasetId, field.id, inputs, query]);

  function search(text: string) {
    activeSearch.current?.abort();
    setQuery(text);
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
      const result = await api.searchFilterMembers(datasetId, field.id, { q: query, inputs, limit: 25, cursor: page.nextCursor }, controller.signal);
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

  function setChoice(value: DraftValue, label: string, checked: boolean) {
    const key = valueKey(value);
    setSelected((previous) => {
      const updated = new Map(previous);
      if (!checked) updated.delete(key);
      else if (previous.size < maxValues) updated.set(key, { value, label });
      return updated;
    });
  }

  return (
    <fieldset className="placement member-filter" disabled={disabled}>
      <legend>Filter {field.label}</legend>
      <label>Search members by ID or label
        <input type="search" autoFocus maxLength={768} value={query} onChange={({ target }) => search(target.value)}
          onKeyDown={(event) => { if (event.key === "Enter") event.preventDefault(); }} />
      </label>
      {!page && !error && <p role="status">Searching members…</p>}
      {error && <p className="report-error" role="alert">{error}</p>}
      {error && <button type="button" onClick={() => {
        setPage(undefined);
        setError(undefined);
        setAttempt((previous) => previous + 1);
      }}>Restart search</button>}
      {page?.members.length === 0 && <p role="status">No matching members.</p>}
      {!!page?.members.length && <ul className="member-choices">
        {page.members.map((member) => {
          if (!member.value) return null;
          const value = restoreValue(member.value);
          const label = choiceLabel(member, field);
          const checked = selected.has(valueKey(value));
          return (
            <li key={member.id}>
              <label className="checkbox-label">
                <input type="checkbox" checked={checked} disabled={!checked && selected.size >= maxValues}
                  onChange={({ target }) => setChoice(value, label, target.checked)} />
                {label}
              </label>
            </li>
          );
        })}
      </ul>}
      {page?.nextCursor && !error && <button type="button" disabled={paging} onClick={() => void more()}>
        {paging ? "Loading members…" : "Load more members"}
      </button>}
      <p role="status">{selected.size} selected{selected.size >= maxValues && " · Selection limit reached"}</p>
      {selected.size > 0 && <ul className="placement-items">
        {[...selected].map(([key, { value, label }]) => <li key={key}>
          <span>{label}</span>
          <button type="button" aria-label={`Remove ${label} from selection`} onClick={() => setChoice(value, label, false)}>×</button>
        </li>)}
      </ul>}
      <div className="report-actions">
        <button type="button" disabled={selected.size === 0 || selected.size > maxValues}
          onClick={() => onApply([...selected.values()].map(({ value }) => value))}>Apply filter</button>
        <button type="button" onClick={onCancel}>Cancel filter</button>
      </div>
    </fieldset>
  );
}

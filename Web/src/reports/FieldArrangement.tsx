//
//  FieldArrangement.tsx
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import { useEffect, useLayoutEffect, useRef, useState, type DragEvent } from "react";
import type { Dataset, PivotInput, WorkspaceApi } from "../api/client";
import type { components } from "../api/v1.generated";
import { arrangeFields, coarserDateBucket, remainingFilterValues, zoneLabels, type Axis, type Dimension, type Item, type Measure,
  type PlacementCommand, type PlacementOption, type Position, type Zone } from "./fieldPlacement";
import { FilterEditor, filterSummary } from "./MemberFilters";
import { filterControlId } from "./selections";
import type { DraftFilter, ReportDraft } from "./state";

const addLabels: Record<Zone, string> = {
  rows: "Add row field", columns: "Add column field", measures: "Add measure", filters: "Add filter field",
};
const zones = ["rows", "columns", "measures", "filters"] as const;
type EditingFilter = { id: string; index: number; existing: boolean };

function AddPlacement({ zone, options, disabled, onAdd }: {
  zone: Zone;
  options: readonly PlacementOption[];
  disabled?: boolean;
  onAdd: (id: string) => void;
}) {
  const label = addLabels[zone];
  const suggested = options.filter((option) => option.suggested);
  const other = options.filter((option) => !option.suggested);
  const option = ({ id, label }: PlacementOption) => <option value={id} key={id}>{label}</option>;
  return <select data-placement-add aria-label={label} disabled={disabled || options.length === 0}
    value="" onChange={({ target }) => onAdd(target.value)}>
    <option value="" disabled>{options.length ? label : "No more options"}</option>
    {suggested.length ? <>
      <optgroup label="Suggested">{suggested.map(option)}</optgroup>
      {other.length > 0 && <optgroup label="Other choices">{other.map(option)}</optgroup>}
    </> : options.map(option)}
  </select>;
}

export function FieldArrangement({ dataset, api, inputs, inputScope, draft, fields, measures, isWide, budget, disabled, errors, onEdit }: {
  dataset: Dataset;
  api: WorkspaceApi;
  inputs: PivotInput[] | undefined;
  inputScope: string;
  draft: ReportDraft;
  fields: readonly Dimension[];
  measures: readonly Measure[];
  isWide: (id: string) => boolean;
  budget?: components["schemas"]["PivotBudgetFailure"];
  disabled: boolean;
  errors: ReadonlyMap<string, string>;
  onEdit: (draft: ReportDraft) => void;
}) {
  const [search, setSearch] = useState("");
  const [filterEdit, setFilterEdit] = useState<EditingFilter & { filters: ReportDraft["filters"]; inputScope: string }>();
  const [error, setError] = useState<string>();
  const [announcement, setAnnouncement] = useState("");
  const [dropTarget, setDropTarget] = useState<Position>();
  const dragged = useRef<Item | null>(null);
  const focus = useRef<Position | null>(null);
  const placementRoot = useRef<HTMLDivElement>(null);
  const catalog = { fields: new Map(fields.map((field) => [field.id, field])),
    measures: new Map(measures.map((measure) => [measure.id, measure])) };
  const filterFields = new Map(dataset.fields.map((field) => [field.id, field]));
  const used = new Set([...draft.rows, ...draft.columns]);
  const filterFull = draft.filters.length >= 16;
  const editing = filterEdit?.filters === draft.filters && filterEdit.inputScope === inputScope ? filterEdit : undefined;
  const filterLocked = !!editing;

  useEffect(() => setFilterEdit(undefined), [inputScope, draft.filters]);
  useLayoutEffect(() => {
    const target = focus.current;
    if (!target) return;
    focus.current = null;
    const zone = placementRoot.current?.querySelector<HTMLElement>(`[data-placement-zone="${target.zone}"]`);
    const item = zone?.querySelector<HTMLElement>(`[data-placement-index="${target.index}"]`);
    const control = item?.querySelector<HTMLElement>("select:not(:disabled), button:not(:disabled)") ??
      zone?.querySelector<HTMLElement>("[data-placement-add]:not(:disabled)") ?? zone;
    control?.focus();
  }, [draft, editing]);

  function labelAt(position: Position, current: ReportDraft): string {
    const { zone, index } = position;
    if (zone === "filters") {
      const id = current.filters[index]?.fieldId;
      return id ? catalog.fields.get(id)?.label ?? id : "Unavailable field";
    }
    const id = current[zone][index];
    return (zone === "measures" ? catalog.measures : catalog.fields).get(id)?.label ?? id;
  }

  function editFilter(filter: EditingFilter) {
    setFilterEdit({ ...filter, inputScope, filters: draft.filters });
  }

  function execute(command: PlacementCommand) {
    if (disabled) return;
    setError(undefined);
    setAnnouncement("");
    const result = arrangeFields(draft, catalog, command);
    if (result.status === "invalid") {
      setError(result.message);
    } else if (result.status === "filter") {
      const label = catalog.fields.get(result.id)?.label ?? result.id;
      if (!inputs) setError(`Complete the required inputs before editing the ${label} filter.`);
      else if (filterLocked) setError(`Apply or cancel the current filter before editing the ${label} filter.`);
      else editFilter(result);
    } else if (result.status === "changed") {
      if (result.focus?.zone === "filters" && filterLocked) {
        setError("Apply or cancel the current filter before arranging Filters.");
        return;
      }
      focus.current = result.focus ?? null;
      onEdit(result.draft);
      if (command.type === "swap") setAnnouncement("Rows and columns swapped.");
      else if (command.type === "remove") setAnnouncement(`${labelAt(command.position, draft)} removed from ${zoneLabels[command.position.zone]}.`);
      else if (result.focus) setAnnouncement(`${labelAt(result.focus, result.draft)} in ${zoneLabels[result.focus.zone]}, position ${result.focus.index + 1}.`);
    }
  }

  function budgetRecovery() {
    if (!budget) return null;
    const axes: Axis[] = budget.resource === "rowPaths" ? ["rows"] : budget.resource === "columnPaths" ? ["columns"] : ["rows", "columns"];
    const placed = axes.flatMap((axis) => draft[axis].map((id, index) => ({ axis, id, index })));
    const preferred = placed.find(({ id }) => id === budget.fieldId) ?? placed.at(-1);
    const ordered = preferred ? [preferred, ...placed.filter((item) => item !== preferred)] : placed;
    const filter = ordered.map(({ id }) => filterFields.get(id)).find((field) => field?.allowedPlacements.includes("filters"));
    const coarser = ordered.flatMap(({ axis, id }) => {
      const bucket = coarserDateBucket(dataset.fields, id, axis, used);
      return bucket ? [{ axis, id, bucket }] : [];
    })[0];
    const move = budget.resource === "columnPaths" ? ordered.find(({ id }) => filterFields.get(id)?.allowedPlacements.includes("rows")) : undefined;
    const actualResult = budget.phase === "result";
    const buttons = [
      actualResult && filter && <button key="filter" type="button" disabled={disabled || !inputs || filterLocked ||
        (filterFull && !draft.filters.some(({ fieldId }) => fieldId === filter.id))}
        onClick={() => execute({ type: "place", item: { placement: "field", id: filter.id }, to: "filters" })}>Filter {filter.label}</button>,
      actualResult && coarser && <button key="bucket" type="button" disabled={disabled}
        onClick={() => execute({ type: "replace-axis-field", axis: coarser.axis, from: coarser.id, id: coarser.bucket.id })}>Use {coarser.bucket.label}</button>,
      actualResult && move && <button key="move" type="button" disabled={disabled}
        onClick={() => execute({ type: "place", item: { placement: "columns", id: move.id }, to: "rows" })}>
        Move {filterFields.get(move.id)?.label} to Rows
      </button>,
    ];
    if (!buttons.some(Boolean) && preferred) {
      buttons.push(<button key="remove" type="button" disabled={disabled}
        onClick={() => execute({ type: "remove", position: { zone: preferred.axis, index: preferred.index } })}>
        Remove {filterFields.get(preferred.id)?.label} from {zoneLabels[preferred.axis]}
      </button>);
    }
    return buttons.some(Boolean) ? <div className="report-actions" role="group" aria-label="Reduce the pivot size">{buttons}</div> : null;
  }

  function startDrag(event: DragEvent, item: Item) {
    dragged.current = item;
    event.dataTransfer.effectAllowed = "copyMove";
    event.dataTransfer.setData("application/x-rowframe-placement", item.placement);
  }

  function stopDrag() {
    dragged.current = null;
    setDropTarget(undefined);
  }

  function dropIndex(event: DragEvent, zone: Zone) {
    const item = (event.target as Element).closest<HTMLElement>("[data-placement-index]");
    if (!item || !event.currentTarget.contains(item)) return draft[zone].length;
    const { top, height } = item.getBoundingClientRect();
    return Number(item.dataset.placementIndex) + (event.clientY >= top + height / 2 ? 1 : 0);
  }

  function hover(event: DragEvent, zone: Zone) {
    if (!dragged.current || disabled) return;
    event.preventDefault();
    const index = dropIndex(event, zone);
    setDropTarget((previous) => previous?.zone === zone && previous.index === index ? previous : { zone, index });
  }

  function drop(event: DragEvent, zone: Zone) {
    const item = dragged.current;
    if (!item || disabled) return;
    event.preventDefault();
    const at = dropIndex(event, zone);
    stopDrag();
    execute({ type: "place", item, to: zone, at });
  }

  function paletteItem(option: Dimension | Measure) {
    const { id, label } = option;
    const dimension = "allowedPlacements" in option;
    const item: Item = { placement: dimension ? "field" : "measure", id };
    const available = dimension ? option.allowedPlacements.filter((zone) => zone === "filters" || !draft[zone].includes(id))
      : draft.measures.includes(id) || option.blocked ? [] : ["measures"] as const;
    const blocked = !dimension && option.blocked;
    return <li key={id} data-library-id={id}>
      <span draggable={!disabled && !blocked} onDragStart={(event) => startDrag(event, item)} onDragEnd={stopDrag}>{label}</span>
      {blocked ? <small>Currency policy required</small> : <select value="" aria-label={`Place ${label}`}
        disabled={disabled || available.length === 0} onChange={({ target }) => execute({ type: "place", item, to: target.value as Zone })}>
        <option value="" disabled>Place in…</option>
        {available.map((zone) => <option key={zone} value={zone} disabled={zone === "filters" && (!inputs || filterLocked)}>
          {zoneLabels[zone]}{zone === "columns" && isWide(id) ? " (wide in sample)" : ""}
        </option>)}
      </select>}
    </li>;
  }

  function placedItem(zone: Zone, index: number) {
    const position = { zone, index };
    const filter = zone === "filters" ? draft.filters[index] : undefined;
    const id = zone === "filters" ? filter?.fieldId : draft[zone][index];
    const label = labelAt(position, draft);
    const item: Item = zone === "filters" ? { placement: zone, index } : { placement: zone, id: draft[zone][index] };
    const field = zone !== "measures" && id ? catalog.fields.get(id) : undefined;
    const destinations = field?.allowedPlacements.filter((target) => target !== zone &&
      (target === "filters" ? !!inputs && !filterLocked : !draft[target].includes(field.id))) ?? [];
    const locked = disabled || (zone === "filters" && filterLocked);
    const earlier = index > 0;
    const later = index + 1 < draft[zone].length;
    const editable = !!filter && !!inputs && field?.allowedPlacements.includes("filters");
    const controlId = filter ? filterControlId(index) : undefined;
    const validation = controlId && errors.get(controlId);
    return <li key={zone === "filters" ? index : id} data-placement-index={index} data-placement-id={id}
      data-drop-before={dropTarget?.zone === zone && dropTarget.index === index || undefined}>
      <span draggable={!locked} onDragStart={(event) => startDrag(event, item)} onDragEnd={stopDrag}>
        {label}{filter && ` · ${filterSummary(filter, filterFields.get(id ?? ""))}`}
      </span>
      <div className="placement-controls">
        <select id={controlId} value="" aria-label={`Arrange ${label} in ${zoneLabels[zone]}`}
          aria-invalid={!!validation} aria-describedby={validation ? `${controlId}-error` : undefined}
          disabled={locked || !(earlier || later || destinations.length || editable)} onChange={({ target }) => {
            switch (target.value) {
              case "earlier": execute({ type: "place", item, to: zone, at: index - 1 }); break;
              case "later": execute({ type: "place", item, to: zone, at: index + 2 }); break;
              case "edit":
                setError(undefined);
                if (field) editFilter({ id: field.id, index, existing: true });
                break;
              default: execute({ type: "place", item, to: target.value as Zone });
            }
          }}>
          <option value="" disabled>Arrange…</option>
          {earlier && <option value="earlier">Move earlier</option>}
          {later && <option value="later">Move later</option>}
          {editable && <option value="edit">Edit filter</option>}
          {destinations.map((target) => <option key={target} value={target}>
            {target === "filters" ? "Filter by this field" : `${zone === "filters" ? "Place in" : "Move to"} ${zoneLabels[target]}`}
          </option>)}
        </select>
        <button type="button" disabled={locked} aria-label={`Remove ${label} from ${zoneLabels[zone]}`}
          onClick={() => execute({ type: "remove", position })}>×</button>
      </div>
      {validation && <p className="selection-error placement-error" role="alert" id={`${controlId}-error`}>{validation}</p>}
    </li>;
  }

  function closeFilter(value?: DraftFilter | null) {
    if (!editing) return;
    const index = value === null ? Math.min(editing.index, draft.filters.length - 2) :
      value || editing.existing ? editing.index : -1;
    focus.current = { zone: "filters", index };
    if (value !== undefined) {
      const filters = [...draft.filters];
      filters.splice(editing.index, editing.existing ? 1 : 0, ...(value ? [value] : []));
      onEdit({ ...draft, filters });
    }
    setFilterEdit(undefined);
  }

  const query = search.trim().toLowerCase();
  const matches = ({ id, label }: PlacementOption) => label.toLowerCase().includes(query) || id.toLowerCase().includes(query);
  const dimensions = fields.filter(matches);
  const visibleMeasures = measures.filter(matches);
  const editingField = editing && filterFields.get(editing.id);

  return <div className="field-arrangement" ref={placementRoot}>
    <section className="field-library" aria-labelledby="field-library-heading">
      <h4 id="field-library-heading">Available fields</h4>
      <label>Search fields and measures
        <input type="search" value={search} onChange={({ target }) => setSearch(target.value)}
          onKeyDown={(event) => { if (event.key === "Enter") event.preventDefault(); }} />
      </label>
      {dimensions.length > 0 && <><h5 id="dimensions-heading">Dimensions</h5>
        <ul role="list" aria-labelledby="dimensions-heading">{dimensions.map(paletteItem)}</ul></>}
      {visibleMeasures.length > 0 && <><h5 id="measures-heading">Measures</h5>
        <ul role="list" aria-labelledby="measures-heading">{visibleMeasures.map(paletteItem)}</ul></>}
      {!dimensions.length && !visibleMeasures.length && <p className="status" role="status">No fields or measures match your search.</p>}
    </section>
    <div>
      <div className="placements">
        {zones.map((zone) => {
          const fieldsForZone = zone === "measures" ? measures.filter(({ id, blocked }) => !blocked && !draft.measures.includes(id))
            : fields.filter(({ id, allowedPlacements }) => allowedPlacements.includes(zone) &&
              (zone === "filters" ? !draft.filters.some(({ fieldId }) => fieldId === id) : !used.has(id)))
              .map((field) => zone === "columns" && isWide(field.id) ? { ...field, label: `${field.label} (wide in sample)` } : field);
          return <fieldset key={zone} id={zone === "filters" ? "report-filters" : undefined} className="placement" data-placement-zone={zone} tabIndex={-1} disabled={disabled}
            data-drop-end={dropTarget?.zone === zone && dropTarget.index === draft[zone].length || undefined}
            onDragOver={(event) => hover(event, zone)} onDrop={(event) => drop(event, zone)} onDragLeave={(event) => {
              if (!(event.relatedTarget instanceof Node) || !event.currentTarget.contains(event.relatedTarget)) setDropTarget(undefined);
            }}>
            <legend>{zoneLabels[zone]}</legend>
            <ol className="placement-items" role="list">{draft[zone].map((_, index) => placedItem(zone, index))}</ol>
            <AddPlacement zone={zone} options={fieldsForZone} disabled={zone === "filters" && (!inputs || filterLocked || filterFull)}
              onAdd={(id) => execute({ type: "place", item: { placement: zone === "measures" ? "measure" : "field", id }, to: zone })} />
            {zone === "filters" && !inputs && <p className="status">Complete the required inputs to add filters.</p>}
            {zone === "filters" && errors.has("report-filters") && <p className="selection-error" role="alert">{errors.get("report-filters")}</p>}
          </fieldset>;
        })}
      </div>
      <div className="report-actions">
        <button type="button" className="swap-axes" disabled={disabled || !(draft.rows.length || draft.columns.length)}
          onClick={(event) => {
            event.currentTarget.focus();
            execute({ type: "swap" });
          }}><span aria-hidden="true">⇄</span> Swap rows and columns</button>
      </div>
      {budgetRecovery()}
      {error && <p className="report-error" role="alert">{error}</p>}
      <p className="visually-hidden" role="status">{announcement}</p>
      {editing && editingField && inputs && <FilterEditor key={`${inputScope}:${editing.id}:${editing.index}`} api={api}
        datasetId={dataset.id} field={editingField} inputs={inputs} disabled={disabled}
        initial={editing.existing ? draft.filters[editing.index] : undefined}
        maxValues={remainingFilterValues(draft.filters, editing.existing ? editing.index : undefined)}
        onCancel={() => closeFilter()} onApply={closeFilter} onClear={editing.existing ? () => closeFilter(null) : undefined} />}
    </div>
  </div>;
}

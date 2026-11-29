//
//  ReportInspection.tsx
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import { useRef } from "react";
import type { Dataset, SavedReport } from "../api/client";
import { filterValues } from "./fieldPlacement";
import { memberLabel } from "./MemberPicker";
import { measureLabel, measurePrefixes } from "./measureDisplay";
import { defaultReportLayout, type DraftInput, type DraftValue, type ReportDraft } from "./state";

type Placement = "rows" | "columns" | "measures" | "filters" | "inputs";
type Choice = { id: string; label: string };
type Reference = { placement: Placement; index: number; label: string; choices?: Choice[] };

const placements: Record<Placement, string> = {
  rows: "Row field", columns: "Column field", measures: "Measure", filters: "Filter", inputs: "Input",
};

const operators = {
  equals: "Equals", notEquals: "Does not equal", oneOf: "Is one of", between: "Between",
  lessThan: "Less than", lessThanOrEqual: "At most", greaterThan: "Greater than", greaterThanOrEqual: "At least",
  isNull: "Is NULL", isBlank: "Is blank",
};

function inputValues(input: DraftInput): readonly DraftValue[] {
  return "values" in input ? input.values : "lower" in input ? [input.lower, input.upper] : [input.value];
}

function savedIdentifier(id: string) {
  const match = /^(field|input|sum|min|max|average|distinctCount)\.([\w-]+)$/.exec(id);
  if (!match) return id;
  try {
    const bytes = Uint8Array.from(atob(match[2].replace(/-/g, "+").replace(/_/g, "/")), (byte) => byte.charCodeAt(0));
    const label = new TextDecoder("utf-8", { fatal: true }).decode(bytes);
    if (!label) return id;
    const kind = match[1] as "field" | "input" | keyof typeof measurePrefixes;
    return kind === "field" || kind === "input" ? label : `${measurePrefixes[kind]} ${label}`;
  } catch {
    return id;
  }
}

function catalogMeasureLabel(dataset: Dataset, measure: Dataset["measures"][number]) {
  return measureLabel(measure, dataset.kind === "curated");
}

function unavailableReferences(draft: ReportDraft, dataset: Dataset): Reference[] {
  const fields = new Map(dataset.fields.map((field) => [field.id, field]));
  const used = new Set([...draft.rows, ...draft.columns]);
  const references: Reference[] = [];
  for (const axis of ["rows", "columns"] as const) {
    const choices = dataset.fields.filter(({ id, allowedPlacements }) => !used.has(id) && allowedPlacements.includes(axis));
    draft[axis].forEach((id, index) => {
      const field = fields.get(id);
      if (!field?.allowedPlacements.includes(axis)) {
        references.push({ placement: axis, index, label: field?.label ?? savedIdentifier(id), choices });
      }
    });
  }

  const measures = dataset.measures.filter((measure) => !("requiresCurrencyPolicy" in measure && measure.requiresCurrencyPolicy));
  const eligible = new Set(measures.map(({ id }) => id));
  const choices = measures.filter(({ id }) => !draft.measures.includes(id))
    .map((measure) => ({ id: measure.id, label: catalogMeasureLabel(dataset, measure) }));
  draft.measures.forEach((id, index) => {
    if (!eligible.has(id)) {
      const match = dataset.measures.find((measure) => measure.id === id);
      references.push({ placement: "measures", index, label: match ? catalogMeasureLabel(dataset, match) : savedIdentifier(id), choices });
    }
  });

  draft.filters.forEach((filter, index) => {
    const field = filter.fieldId ? fields.get(filter.fieldId) : undefined;
    if (!field?.allowedPlacements.includes("filters") ||
        (field.filterOperators && !field.filterOperators.includes(filter.operator)) ||
        filterValues(filter).some(({ type }) => type !== field.valueType)) {
      references.push({ placement: "filters", index, label: field?.label ?? savedIdentifier(filter.fieldId ?? "Unassigned") });
    }
  });
  const inputs = new Map(dataset.inputs.map((input) => [input.id, input]));
  draft.inputs.forEach((selection, index) => {
    const input = inputs.get(selection.inputId);
    if (!input || (input.kind === "range") !== ("lower" in selection) ||
        ("values" in selection && input.kind !== "members") ||
        inputValues(selection).some(({ type }) => type !== input.valueType)) {
      references.push({ placement: "inputs", index, label: input?.label ?? savedIdentifier(selection.inputId) });
    }
  });
  return references;
}

function repairReference(draft: ReportDraft, reference: Reference, replacement?: string): ReportDraft {
  const { placement, index } = reference;
  if (placement === "inputs" || placement === "filters") {
    return { ...draft, [placement]: draft[placement].filter((_, position) => position !== index) };
  }
  const id = draft[placement][index];
  const layout = draft.layout ?? defaultReportLayout;
  const levels = layout.levels.flatMap((level) => {
    if (placement === "measures" && level.measureId === id) return [{ ...level, measureId: replacement }];
    if (placement !== "measures" && level.fieldId === id) return replacement ? [{ ...level, fieldId: replacement }] : [];
    return [level];
  });
  const next = [...draft[placement]];
  next.splice(index, 1, ...(replacement ? [replacement] : []));
  return { ...draft, [placement]: next, layout: { ...layout, levels } };
}

export function ReportInspection({ dataset, draft, issues, disabled, onEdit }: {
  dataset: Dataset;
  draft: ReportDraft;
  issues?: SavedReport["repairIssues"];
  disabled: boolean;
  onEdit: (draft: ReportDraft) => void;
}) {
  const fields = new Map(dataset.fields.map((field) => [field.id, field]));
  const measureNames = new Map(dataset.measures.map((measure) => [measure.id, catalogMeasureLabel(dataset, measure)]));
  const inputNames = new Map(dataset.inputs.map(({ id, label }) => [id, label]));
  const fieldName = (id: string) => fields.get(id)?.label ?? savedIdentifier(id);
  const settings = draft.layout ?? defaultReportLayout;
  const source = dataset.source && `${dataset.source.schema}.${dataset.source.name}`;
  const levelSettings = new Map(settings.levels.map((level) => [level.fieldId, level]));
  const references = issues ? unavailableReferences(draft, dataset) : [];
  const shown = (value: boolean) => value ? "Shown" : "Hidden";
  const summary = (values: string[]) => values.join(", ") || "None";
  const repairHeading = useRef<HTMLHeadingElement>(null);

  function applyRepair(reference: Reference, replacement?: string) {
    onEdit(repairReference(draft, reference, replacement));
    repairHeading.current?.focus();
  }

  return (
    <>
      {issues && <section className="report-repair" aria-labelledby="repair-heading">
        <h3 id="repair-heading" ref={repairHeading} tabIndex={-1}>Repair saved report</h3>
        <p>Update the definition and save it to enable refresh.</p>
        <ul>
          {issues.map(({ path, message }) => <li key={path}>{message}</li>)}
        </ul>
        {references.length > 0 && <fieldset disabled={disabled}>
          <legend>Unavailable references</legend>
          <ul className="report-repair-references">
            {references.map((reference) => {
              const { placement, index, label, choices } = reference;
              const description = `${placements[placement]} ${label}`;
              return <li key={`${placement}-${index}-${label}`} data-repair-reference={`${placement}/${index}`}>
                <strong>{description}</strong>
                {choices && choices.length > 0 && (
                  <select aria-label={`Replace ${description}`} value="" onChange={({ target }) =>
                    applyRepair(reference, target.value)}>
                    <option value="" disabled>Replace with…</option>
                    {choices.map(({ id, label }) => <option key={id} value={id}>{label}</option>)}
                  </select>
                )}
                <button type="button" className="cancel-pivot" aria-label={`Remove ${description}`}
                  onClick={() => applyRepair(reference)}>Remove</button>
              </li>;
            })}
          </ul>
        </fieldset>}
      </section>}
      <details className="report-definition">
        <summary>Report definition</summary>
        <dl>
          <dt>Dataset</dt>
          <dd>{dataset.label}{source && source !== dataset.label && <> <small>{source}</small></>}</dd>
          {(["rows", "columns"] as const).map((axis) => (
            <div key={axis}>
              <dt>{axis === "rows" ? "Rows" : "Columns"}</dt>
              <dd>{draft[axis].length ? <ol>{draft[axis].map((id, index) => {
                const level = levelSettings.get(id);
                const sort = level?.measureId ? measureNames.get(level.measureId) ?? savedIdentifier(level.measureId) : "Label";
                return <li key={id}>
                  {fieldName(id)} <small>{sort}, {level?.direction === "desc" ? "descending" : "ascending"}
                    {index < draft[axis].length - 1 && ` · Subtotals ${shown(level?.subtotal ?? true).toLowerCase()}`}</small>
                </li>;
              })}</ol> : "None"}</dd>
            </div>
          ))}
          <dt>Values</dt>
          <dd>{summary(draft.measures.map((id) => measureNames.get(id) ?? savedIdentifier(id)))}</dd>
          <dt>Inputs</dt>
          <dd>{draft.inputs.length ? <ul>{draft.inputs.map((input) =>
            <li key={input.inputId}>{inputNames.get(input.inputId) ?? savedIdentifier(input.inputId)} · {
              inputValues(input).map((value) => memberLabel(value)).join("lower" in input ? " to " : ", ")
            }</li>)}</ul> : "None"}</dd>
          <dt>Filters</dt>
          <dd>{draft.filters.length ? <ul>{draft.filters.map((filter, index) => {
            const field = filter.fieldId ? fields.get(filter.fieldId) : undefined;
            const label = filter.fieldId ? fieldName(filter.fieldId) : "Unassigned";
            return <li key={index}>{label} · {operators[filter.operator]} {
              filterValues(filter).map((value) => memberLabel(value, field)).join(filter.operator === "between" ? " and " : ", ")
            }</li>;
          })}</ul> : "None"}</dd>
          <dt>Totals</dt>
          <dd>Row totals {shown(settings.showRowTotals).toLowerCase()}, column totals {shown(settings.showColumnTotals).toLowerCase()},
            grand total {shown(settings.showGrandTotal).toLowerCase()}</dd>
          <dt>Display</dt>
          <dd>{{ label: "Labels", id: "IDs", both: "Labels and IDs" }[draft.display.memberLabels]},
            measures on {draft.display.measureAxis}, exclude zeros {draft.display.excludeZeros ? "on" : "off"}</dd>
        </dl>
      </details>
    </>
  );
}

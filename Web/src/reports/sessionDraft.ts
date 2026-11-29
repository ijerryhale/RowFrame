//
//  sessionDraft.ts
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import type { Dataset, Session } from "../api/client";
import type { DraftValue, ReportDraft } from "./state";

export interface SessionDraft {
  draft: ReportDraft;
  name: string;
  savedId?: string;
  savedUpdatedAt?: string;
}

const storageKey = "rowframe:unsaved-report:v1";

export function sessionDraftScope(session: Extract<Session, { status: "signedIn" }>): string {
  return JSON.stringify([session.user.issuer, session.user.id, session.workspace.id]);
}

function tabStorage(): Storage | undefined {
  try {
    return window.sessionStorage;
  } catch {
    return undefined;
  }
}

export function clearSessionDrafts(storage = tabStorage()) {
  try {
    storage?.removeItem(storageKey);
  } catch {
    // Storage may be disabled by the browser.
  }
}

export function writeSessionDrafts(scope: string, drafts: readonly SessionDraft[], active: number, storage = tabStorage()) {
  if (!drafts.length) {
    clearSessionDrafts(storage);
    return;
  }
  try {
    storage?.setItem(storageKey, JSON.stringify({ scope, active, drafts: drafts.map(({ draft, name, savedId, savedUpdatedAt }) =>
      ({ draft, name, savedId, savedUpdatedAt })) }));
  } catch {
    // Avoid leaving an older snapshot if this edit cannot be stored.
    clearSessionDrafts(storage);
  }
}

function readDraft(saved: Partial<SessionDraft> | null | undefined): SessionDraft | undefined {
  if (typeof saved?.name !== "string" || typeof saved.draft?.datasetId !== "string" ||
      (saved.savedId !== undefined && typeof saved.savedId !== "string") ||
      (saved.savedUpdatedAt !== undefined && typeof saved.savedUpdatedAt !== "string")) return;
  const { name, draft, savedId, savedUpdatedAt } = saved;
  return { name, draft, savedId, ...(savedUpdatedAt === undefined ? {} : { savedUpdatedAt }) };
}

export function readSessionDrafts(scope: string, storage = tabStorage()): { drafts: SessionDraft[]; active: number } | undefined {
  try {
    const raw = storage?.getItem(storageKey);
    if (!raw) return;
    const saved: Partial<SessionDraft> & { scope?: string; drafts?: Partial<SessionDraft>[]; active?: number } = JSON.parse(raw);
    if (saved?.scope === scope) {
      const drafts = (Array.isArray(saved.drafts) ? saved.drafts : [saved]).map(readDraft);
      const active = saved.active !== undefined && drafts[saved.active] ? drafts.slice(0, saved.active).filter(Boolean).length : -1;
      const valid = drafts.filter((draft) => draft !== undefined);
      if (valid.length) return { drafts: valid, active };
    }
  } catch {
    // Treat missing or invalid browser storage as an empty draft.
  }
  clearSessionDrafts(storage);
}

function hasValueType(value: DraftValue | null, expected?: DraftValue["type"]): boolean {
  if (!value) return value === null;
  if (expected && value.type !== expected) return false;
  switch (value.type) {
    case "boolean": return typeof value.selected === "boolean" || value.selected === null;
    case "member": return typeof value.memberId === "string" || value.memberId === null;
    case "text":
    case "decimal":
    case "integer":
    case "date": return typeof value.text === "string";
    default: return false;
  }
}

export function canRestoreDraft(draft: ReportDraft, dataset: Dataset): boolean {
  if (draft.datasetId !== dataset.id || !Array.isArray(draft.measures) ||
      !Array.isArray(draft.filters) || !Array.isArray(draft.inputs)) return false;
  const fields = new Map(dataset.fields.map((field) => [field.id, field]));
  for (const axis of ["rows", "columns"] as const) {
    if (!Array.isArray(draft[axis]) || !draft[axis].every((id) => fields.get(id)?.allowedPlacements.includes(axis))) return false;
  }
  const measures = new Map(dataset.measures.map((measure) => [measure.id, measure]));
  if (!draft.measures.every((id) => {
    const measure = measures.get(id);
    if (!measure) return false;
    if (measure.aggregation === "rowCount") return true;
    if (measure.aggregation === "percentOfTotal") {
      const base = measures.get(measure.percentOfTotal.baseMeasureId);
      if (base?.aggregation === "rowCount") return true;
      if (base?.aggregation !== "sum") return false;
      const type = fields.get(base.fieldId)?.valueType;
      return type === "integer" || type === "decimal";
    }
    if (measure.aggregation === "weightedRatio") {
      return [measure.weightedRatio.numeratorFieldId, measure.weightedRatio.denominatorFieldId].every((fieldId) => {
        const type = fields.get(fieldId)?.valueType;
        return type === "integer" || type === "decimal";
      });
    }
    return fields.has(measure.fieldId);
  })) return false;
  for (const filter of draft.filters) {
    if (!filter) return false;
    const field = filter.fieldId === null ? undefined : fields.get(filter.fieldId);
    if (filter.fieldId !== null && !field?.allowedPlacements.includes("filters")) return false;
    if (field?.filterOperators && !field.filterOperators.includes(filter.operator)) return false;
    switch (filter.operator) {
      case "oneOf":
        if (!Array.isArray(filter.values) || !filter.values.every((value: DraftValue) => value !== null && hasValueType(value, field?.valueType))) return false;
        break;
      case "between":
        if (!filter.lower || !filter.upper || !hasValueType(filter.lower, field?.valueType) || !hasValueType(filter.upper, field?.valueType)) return false;
        break;
      case "isNull": case "isBlank": break;
      case "equals": case "notEquals": case "lessThan": case "lessThanOrEqual": case "greaterThan": case "greaterThanOrEqual":
        if (!hasValueType(filter.value, field?.valueType)) return false;
        break;
      default: return false;
    }
  }
  for (const input of draft.inputs) {
    const definition = input && dataset.inputs.find(({ id }) => id === input.inputId);
    if (!definition) return false;
    const { kind, valueType } = definition;
    if ("values" in input) {
      if (kind !== "members" || !Array.isArray(input.values) || !input.values.length ||
          !input.values.every((value: DraftValue) => value !== null && hasValueType(value, "member"))) return false;
    } else if ("lower" in input) {
      if (kind !== "range" || !input.lower || !input.upper ||
          !hasValueType(input.lower, valueType) || !hasValueType(input.upper, valueType)) return false;
    } else if (kind === "range" || !input.value || !hasValueType(input.value, valueType)) {
      return false;
    }
  }
  const layout = draft.layout;
  if (layout !== undefined && (!layout || !Array.isArray(layout.levels) ||
      typeof layout.showRowTotals !== "boolean" || typeof layout.showColumnTotals !== "boolean" ||
      typeof layout.showGrandTotal !== "boolean" ||
      !layout.levels.every((level) => level && typeof level.fieldId === "string" &&
        (level.direction === "asc" || level.direction === "desc") && typeof level.subtotal === "boolean" &&
        (level.measureId === undefined || typeof level.measureId === "string")) ||
      new Set(layout.levels.map(({ fieldId }) => fieldId)).size !== layout.levels.length)) return false;
  return ["label", "id", "both"].includes(draft.display?.memberLabels) &&
    ["rows", "columns"].includes(draft.display?.measureAxis) && typeof draft.display?.excludeZeros === "boolean";
}

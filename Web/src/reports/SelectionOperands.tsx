//
//  SelectionOperands.tsx
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import { useId, useState } from "react";
import type { PivotInput, WorkspaceApi } from "../api/client";
import { MemberPicker } from "./MemberPicker";
import { isOrderedType, reversedRange, scalarValue, type ScalarType, type ValueType } from "./selections";
import { valueLabel, type DraftValue } from "./state";

export type OperandMode = "none" | "single" | "members" | "range";
export type Operands = { empty: true } | { value: DraftValue } | { values: DraftValue[] } | { lower: DraftValue; upper: DraftValue };

function ValueControl({ id, label, type, value, error, autoFocus, onChange }: {
  id: string;
  label: string;
  type: ScalarType;
  value: string;
  error?: string;
  autoFocus?: boolean;
  onChange: (value: string) => void;
}) {
  const errorId = error ? `${id}-error` : undefined;
  return <div>
    <label htmlFor={id}>{label}</label>
    {type === "boolean" ? <select id={id} value={value} autoFocus={autoFocus} aria-invalid={!!error} aria-describedby={errorId}
      onChange={({ target }) => onChange(target.value)}>
      <option value="">Choose a value</option><option value="true">True</option><option value="false">False</option>
    </select> : <input id={id} value={value} autoFocus={autoFocus} type={type === "date" ? "date" : "text"}
      min={type === "date" ? "0001-01-01" : undefined} max={type === "date" ? "9999-12-31" : undefined}
      maxLength={type === "text" ? undefined : 128} inputMode={type === "integer" ? "numeric" : type === "decimal" ? "decimal" : undefined}
      aria-invalid={!!error} aria-describedby={errorId} onChange={({ target }) => onChange(target.value)}
      onKeyDown={(event) => { if (event.key === "Enter") event.preventDefault(); }} />}
    {error && <p id={errorId} className="selection-error" role="alert">{error}</p>}
  </div>;
}

export function SelectionOperands({ mode, valueType, initial, api, datasetId, fieldId, inputs, maxValues, noun, autoFocus,
  onApply, onClear, onCancel }: {
  mode: OperandMode;
  valueType: ValueType;
  initial: readonly DraftValue[];
  api: WorkspaceApi;
  datasetId: string;
  fieldId?: string;
  inputs?: PivotInput[];
  maxValues: number;
  noun: "input" | "filter";
  autoFocus?: boolean;
  onApply: (operands: Operands) => void;
  onClear?: () => void;
  onCancel: () => void;
}) {
  const id = useId();
  const [lower, setLower] = useState(() => valueLabel(initial[0] ?? null));
  const [upper, setUpper] = useState(() => valueLabel(initial[1] ?? null));
  const [selected, setSelected] = useState(() => (mode === "single" ? initial.slice(0, 1) : [...initial])
    .filter((value) => (value.type !== "member" || value.memberId !== null) && (value.type !== "boolean" || value.selected !== null)));
  const [errors, setErrors] = useState<{ lower?: string; upper?: string }>({});
  const picker = mode === "members" || (mode === "single" && valueType === "member");
  const unsupportedRange = mode === "range" && !isOrderedType(valueType);
  const lowerId = `${id}-value`;
  const upperId = `${id}-upper`;

  function apply() {
    if (mode === "none") return onApply({ empty: true });
    const count = picker ? selected.length : mode === "range" ? 2 : 1;
    if (count > maxValues || maxValues <= 0) {
      setErrors({ lower: maxValues <= 0 ? `This ${noun} has no remaining value slots.` : `Choose up to ${maxValues} values for this ${noun}.` });
      document.getElementById(lowerId)?.focus();
      return;
    }
    if (picker) {
      if (selected.length === 0) {
        setErrors({ lower: mode === "single" ? "Choose a member." : "Choose at least one member." });
        document.getElementById(lowerId)?.focus();
        return;
      }
      return onApply(mode === "single" ? { value: selected[0] } : { values: selected });
    }
    if (valueType === "member") return;
    const first = scalarValue(valueType, lower);
    const last = mode === "range" ? scalarValue(valueType, upper) : undefined;
    if (typeof first === "string" || typeof last === "string") {
      setErrors({ lower: typeof first === "string" ? first : undefined, upper: typeof last === "string" ? last : undefined });
      document.getElementById(typeof first === "string" ? lowerId : upperId)?.focus();
      return;
    }
    if (last && isOrderedType(valueType) && reversedRange(valueType, lower, upper)) {
      setErrors({ upper: "Enter an end at or after the start." });
      document.getElementById(upperId)?.focus();
      return;
    }
    onApply(last ? { lower: first, upper: last } : { value: first });
  }

  return <>
    {picker && fieldId && <>
      <MemberPicker id={lowerId} errorId={errors.lower ? `${lowerId}-error` : undefined} autoFocus={autoFocus}
        datasetId={datasetId} fieldId={fieldId} inputs={inputs} api={api} selected={selected}
        maxValues={maxValues} multiple={mode === "members"} onChange={(values) => { setSelected(values); setErrors({}); }} />
      {errors.lower && <p id={`${lowerId}-error`} role="alert" className="selection-error">{errors.lower}</p>}
    </>}
    {picker && !fieldId && <p role="alert" className="selection-error">Member choices are unavailable for this input.</p>}
    {!picker && mode !== "none" && valueType !== "member" && <div className="selection-values">
      <ValueControl id={lowerId} label={mode === "range" ? "Start" : "Value"} type={valueType} value={lower} error={errors.lower}
        autoFocus={autoFocus} onChange={(value) => { setLower(value); setErrors({}); }} />
      {mode === "range" && <ValueControl id={upperId} label="End" type={valueType} value={upper} error={errors.upper}
        onChange={(value) => { setUpper(value); setErrors({}); }} />}
    </div>}
    {unsupportedRange && <p role="alert" className="selection-error">A range requires a date or number field.</p>}
    <div className="report-actions">
      <button type="button" className="run-pivot" disabled={(picker && !fieldId) || unsupportedRange} onClick={apply}>Apply {noun}</button>
      {onClear && <button type="button" className="cancel-pivot" onClick={onClear}>Clear {noun}</button>}
      <button type="button" className="cancel-pivot" onClick={onCancel}>Cancel {noun}</button>
    </div>
  </>;
}

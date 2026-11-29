//
//  MemberFilters.tsx
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import { useState } from "react";
import type { Dataset, PivotInput, WorkspaceApi } from "../api/client";
import { filterValues } from "./fieldPlacement";
import { memberLabel } from "./MemberPicker";
import { SelectionOperands, type OperandMode, type Operands } from "./SelectionOperands";
import type { DraftFilter } from "./state";

type Field = Dataset["fields"][number];
type Operator = DraftFilter["operator"];

const operatorLabels: Record<Operator, string> = {
  oneOf: "Is one of", equals: "Equals", notEquals: "Does not equal",
  lessThan: "Less than", lessThanOrEqual: "At most", greaterThan: "Greater than", greaterThanOrEqual: "At least",
  between: "Between", isNull: "Is NULL", isBlank: "Is blank",
};

export function filterSummary(filter: DraftFilter, field?: Field) {
  const values = filterValues(filter).map((value) => memberLabel(value, field));
  switch (filter.operator) {
    case "isNull": case "isBlank": return operatorLabels[filter.operator];
    case "between": return `Between ${values[0]} and ${values[1]}`;
    case "oneOf": case "equals": return values.join(", ");
    default: return `${operatorLabels[filter.operator]} ${values[0]}`;
  }
}

function filterMode(operator: Operator): OperandMode {
  switch (operator) {
    case "isNull": case "isBlank": return "none";
    case "oneOf": return "members";
    case "between": return "range";
    default: return "single";
  }
}

export function FilterEditor({ datasetId, field, api, inputs, initial, maxValues, disabled, onApply, onClear, onCancel }: {
  datasetId: string;
  field: Field;
  api: WorkspaceApi;
  inputs: PivotInput[];
  initial?: DraftFilter;
  maxValues: number;
  disabled: boolean;
  onApply: (filter: DraftFilter) => void;
  onClear?: () => void;
  onCancel: () => void;
}) {
  const allowed = new Set<Operator>(field.filterOperators ?? ["oneOf", "equals"]);
  const [operator, setOperator] = useState<Operator>(() => initial?.operator ??
    (maxValues <= 0 && allowed.has("isNull") ? "isNull" : "oneOf"));
  const mode = filterMode(operator);

  function apply(operands: Operands) {
    const fieldId = field.id;
    switch (operator) {
      case "isNull": case "isBlank": return onApply({ fieldId, operator });
      case "oneOf":
        if ("values" in operands) onApply({ fieldId, operator, values: operands.values });
        return;
      case "between":
        if ("lower" in operands) onApply({ fieldId, operator, lower: operands.lower, upper: operands.upper });
        return;
      default:
        if ("value" in operands) onApply({ fieldId, operator, value: operands.value });
    }
  }

  return <fieldset className="placement selection-editor" disabled={disabled}>
    <legend>Filter {field.label}</legend>
    <label>Operator
      <select value={operator} autoFocus onChange={({ target }) => setOperator(target.value as Operator)}>
        {Object.entries(operatorLabels).map(([key, label]) => (allowed.has(key as Operator) || operator === key) &&
          <option key={key} value={key}>{label}</option>)}
      </select>
    </label>
    <SelectionOperands key={mode} mode={mode} valueType={field.valueType} api={api}
      initial={initial && mode === filterMode(initial.operator) ? filterValues(initial) : []}
      datasetId={datasetId} fieldId={field.id} inputs={inputs} maxValues={maxValues} noun="filter"
      onApply={apply} onClear={onClear} onCancel={onCancel} />
  </fieldset>;
}

//
//  InputPanel.tsx
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import { useLayoutEffect, useRef, useState } from "react";
import type { Dataset, WorkspaceApi } from "../api/client";
import { memberLabel } from "./MemberPicker";
import { SelectionOperands, type Operands } from "./SelectionOperands";
import { inputControlId, inputOperandCount } from "./selections";
import type { DraftInput } from "./state";

function inputValues(input?: DraftInput) {
  if (!input) return [];
  return "values" in input ? input.values : "lower" in input ? [input.lower, input.upper] : [input.value];
}

export function InputPanel({ dataset, api, inputs, disabled, errors, onChange }: {
  dataset: Dataset;
  api: WorkspaceApi;
  inputs: readonly DraftInput[];
  disabled: boolean;
  errors: ReadonlyMap<string, string>;
  onChange: (inputs: DraftInput[]) => void;
}) {
  const [editId, setEditId] = useState<string>();
  const returnFocus = useRef<string | undefined>(undefined);
  const byId = new Map(inputs.map((input) => [input.inputId, input]));
  const definition = dataset.inputs.find(({ id }) => id === editId);

  useLayoutEffect(() => {
    if (editId || !returnFocus.current) return;
    document.getElementById(returnFocus.current)?.focus();
    returnFocus.current = undefined;
  }, [editId]);

  function close(id: string) {
    returnFocus.current = inputControlId(id);
    setEditId(undefined);
  }

  function commit(id: string, input?: DraftInput) {
    const next = [...inputs];
    const index = next.findIndex(({ inputId }) => inputId === id);
    if (index >= 0) next.splice(index, 1, ...(input ? [input] : []));
    else if (input) next.push(input);
    onChange(next);
    close(id);
  }

  function apply(id: string, operands: Operands) {
    if ("empty" in operands) return;
    if ("values" in operands) {
      commit(id, { inputId: id, values: operands.values.filter((value) => value.type === "member") });
    } else {
      commit(id, { inputId: id, ...operands });
    }
  }

  if (dataset.inputs.length === 0) return null;
  return <fieldset className="dataset-inputs placement" id="report-inputs" tabIndex={-1} disabled={disabled}>
    <legend>Inputs</legend>
    <ul className="input-selections" role="list">
      {dataset.inputs.map(({ id, label, required }) => {
        const active = byId.get(id);
        const controlId = inputControlId(id);
        const description = inputValues(active).map((value) => memberLabel(value)).join(active && "lower" in active ? " to " : ", ");
        const error = errors.get(controlId);
        return <li key={id}>
          <div>
            <strong>{label}</strong> <span className="status">{required ? "Required" : "Optional"}</span>
            <p className="status" id={`${controlId}-selection`}>{active ? description : "No selection"}</p>
            {error && <p className="selection-error" role="alert" id={`${controlId}-error`}>{error}</p>}
          </div>
          <button id={controlId} className="selection-trigger" type="button" aria-label={`${active ? "Edit" : "Set"} ${label}`}
            disabled={editId !== undefined && editId !== id}
            aria-expanded={editId === id} aria-invalid={!!error}
            aria-describedby={`${controlId}-selection${error ? ` ${controlId}-error` : ""}`}
            onClick={() => editId === id ? close(id) : setEditId(id)}>{active ? "Edit" : "Set"}</button>
        </li>;
      })}
    </ul>
    {definition && <fieldset className="placement selection-editor" key={definition.id}>
      <legend>{definition.label}</legend>
      <SelectionOperands mode={definition.kind === "range" ? "range" : definition.kind === "members" ? "members" : "single"}
        valueType={definition.valueType} initial={inputValues(byId.get(definition.id))} api={api} datasetId={dataset.id}
        fieldId={definition.memberFieldId} maxValues={128 - inputs.reduce((total, input) =>
          total + (input.inputId === definition.id ? 0 : inputOperandCount(input)), 0)} noun="input" autoFocus
        onApply={(operands) => apply(definition.id, operands)} onCancel={() => close(definition.id)}
        onClear={byId.has(definition.id) ? () => commit(definition.id) : undefined} />
    </fieldset>}
  </fieldset>;
}

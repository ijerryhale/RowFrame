//
//  FieldEstimates.tsx
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import { useEffect, useRef, useState } from "react";
import type { Dataset, FieldProfile, PivotInput, WorkspaceApi } from "../api/client";

export type AvailableFieldProfile = Extract<FieldProfile, { status: "available" }>;

const unavailableReasons = {
  timeout: "The sample exceeded its query deadline. Try again.",
  busy: "MySQL is busy. Try again.",
  sourceUnavailable: "MySQL could not obtain a sample from this source.",
};

export function FieldEstimates({ dataset, inputs, api, disabled, onProfile }: {
  dataset: Dataset;
  inputs: PivotInput[] | undefined;
  api: WorkspaceApi;
  disabled: boolean;
  onProfile: (profile?: AvailableFieldProfile) => void;
}) {
  const fields = dataset.fields.filter(({ allowedPlacements }) =>
    allowedPlacements.includes("rows") || allowedPlacements.includes("columns"));
  const [selected, setSelected] = useState<string[]>([]);
  const [profile, setProfile] = useState<FieldProfile>();
  const [pending, setPending] = useState(false);
  const [error, setError] = useState<string>();
  const request = useRef<AbortController | null>(null);

  useEffect(() => () => request.current?.abort(), []);

  async function estimate() {
    if (!inputs || selected.length === 0 || request.current) return;
    const controller = new AbortController();
    request.current = controller;
    setPending(true);
    setProfile(undefined);
    setError(undefined);
    onProfile();
    try {
      const result = await api.profileFields(dataset.id, selected, inputs, controller.signal);
      if (!controller.signal.aborted && !api.signal.aborted) {
        setProfile(result);
        if (result.status === "available") onProfile(result);
      }
    } catch (failure) {
      if (!controller.signal.aborted && !api.signal.aborted) {
        setError(failure instanceof Error ? failure.message : "Could not estimate the fields.");
      }
    } finally {
      if (!controller.signal.aborted) setPending(false);
      if (request.current === controller) request.current = null;
    }
  }

  if (fields.length === 0) return null;

  return (
    <details className="report-display">
      <summary>Field estimates</summary>
      <fieldset className="placement" disabled={disabled || pending}>
        <label>Choose fields to estimate
          <select value="" disabled={selected.length >= 8 || selected.length === fields.length}
            onChange={({ target }) => setSelected([...selected, target.value])}>
            <option value="" disabled>Choose up to eight fields</option>
            {fields.filter(({ id }) => !selected.includes(id)).map(({ id, label }) => <option key={id} value={id}>{label}</option>)}
          </select>
        </label>
        {selected.length > 0 && <ul className="placement-items">
          {selected.map((id) => {
            const label = fields.find((field) => field.id === id)?.label ?? id;
            return <li key={id}>
              <span>{label}</span>
              <button type="button" aria-label={`Remove ${label} from estimates`}
                onClick={() => setSelected(selected.filter((fieldId) => fieldId !== id))}>×</button>
            </li>;
          })}
        </ul>}
        <button type="button" disabled={!inputs || selected.length === 0} onClick={() => void estimate()}>Estimate fields</button>
      </fieldset>
      {!inputs && <p className="status">Complete the required inputs to estimate fields.</p>}
      {pending && <p role="status">Sampling rows…</p>}
      {error && <p className="report-error" role="alert">{error}</p>}
      {profile?.status === "unavailable" && <p role="status">Estimates unavailable. {unavailableReasons[profile.reason]}</p>}
      {profile?.status === "available" && <div role="status">
        <p>Sample preview. Sampled {profile.sampleSize.toLocaleString()} of up to {profile.rowBudget.toLocaleString()} rows within the current input scope.</p>
        <ul>
          {[...profile.fields].sort((left, right) => left.sampledDistinctCount - right.sampledDistinctCount).map((field) => (
            <li key={field.fieldId}>
              {fields.find(({ id }) => id === field.fieldId)?.label ?? field.fieldId} — {field.sampledDistinctCount.toLocaleString()} distinct in the sample
              {field.estimatedColumns !== undefined && ` · At least ${field.estimatedColumns.toLocaleString()} columns in the preview`}
              {(field.estimatedColumns ?? 0) > profile.detailColumnLimit && " · Preview exceeds the column limit"}
            </li>
          ))}
        </ul>
      </div>}
    </details>
  );
}

//
//  SharedDatasetSetup.tsx
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import { useEffect, useMemo, useState, type FormEvent } from "react";
import type { ConnectionProfile, CuratedDatasetDraft, CuratedDatasetRecord, Dataset, DatasetSummary, WorkspaceApi } from "./api/client";
import { JoinPathReview } from "./JoinPathReview";
import { JoinedFieldsSetup } from "./JoinedFieldsSetup";
import { measureLabel } from "./reports/measureDisplay";
import { isOrderedType } from "./reports/selections";

type ConnectionApi = ReturnType<WorkspaceApi["connectionSetup"]>;
type DraftMeasure = CuratedDatasetDraft["measures"][number];
type RatioDraft = Extract<DraftMeasure, { weightedRatio: unknown }>;
type PercentDraft = Extract<DraftMeasure, { percentOfTotal: unknown }>;
type SourceMeasureDraft = Exclude<DraftMeasure, RatioDraft | PercentDraft>;
const isSourceMeasure = (measure: DraftMeasure): measure is SourceMeasureDraft =>
  !("weightedRatio" in measure) && !("percentOfTotal" in measure);
const months = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"];

function initialDefinition(dataset: Dataset): CuratedDatasetDraft {
  return {
    label: dataset.label,
    grain: dataset.grain,
    fields: [],
    measures: dataset.measures.filter((measure) => measure.suggested).map((measure) => ({
      measureId: measure.id, label: measureLabel(measure), unit: measure.unit,
    })),
    inputs: [],
  };
}

function RatioEditor({ measure, fields, onChange, onRemove }: {
  measure: RatioDraft;
  fields: Dataset["fields"];
  onChange: (changes: Partial<RatioDraft>) => void;
  onRemove: () => void;
}) {
  const { weightedRatio, label, unit, format, decimalScale } = measure;
  return <div className="shared-option">
    <div className="connection-fields">
      <label>Weighted ratio label
        <input required maxLength={120} value={label} onChange={({ target }) => onChange({ label: target.value })} />
      </label>
      {([
        ["Numerator field", "numeratorFieldId"], ["Denominator field", "denominatorFieldId"],
      ] as const).map(([name, key]) => (
        <label key={key}>{name}
          <select required value={weightedRatio[key]} onChange={({ target }) =>
            onChange({ weightedRatio: { ...weightedRatio, [key]: target.value } })}>
            <option value="">Choose a field</option>
            {weightedRatio[key] && !fields.some(({ id }) => id === weightedRatio[key]) &&
              <option value={weightedRatio[key]} disabled>Unavailable field</option>}
            {fields.map(({ id, label }) => <option key={id} value={id}>{label}</option>)}
          </select>
        </label>
      ))}
      <label>Result format
        <select value={format} onChange={({ target }) => {
          const next = target.value === "rate" ? "rate" : "percentage";
          onChange({ format: next, unit: next === "percentage" ? "%" : "" });
        }}>
          <option value="percentage">Percentage</option>
          <option value="rate">Rate</option>
        </select>
      </label>
      {format === "rate" && <label>Rate unit
        <input required maxLength={120} value={unit} onChange={({ target }) => onChange({ unit: target.value })} />
      </label>}
      <label>Quotient decimal places
        <input required type="number" min={0} max={30} value={Number.isNaN(decimalScale) ? "" : decimalScale}
          onChange={({ target }) => onChange({ decimalScale: target.valueAsNumber })} />
      </label>
    </div>
    <p>Only rows with both values count. A zero denominator returns NULL. Ties round away from zero.</p>
    <button type="button" onClick={onRemove}>Remove weighted ratio</button>
  </div>;
}

function PercentEditor({ measure, bases, onChange, onRemove }: {
  measure: PercentDraft;
  bases: readonly SourceMeasureDraft[];
  onChange: (changes: Partial<PercentDraft>) => void;
  onRemove: () => void;
}) {
  const { percentOfTotal, label, decimalScale } = measure;
  const availableBase = bases.some(({ measureId }) => measureId === percentOfTotal.baseMeasureId);
  return <div className="shared-option">
    <div className="connection-fields">
      <label>Percent-of-total label
        <input required maxLength={120} value={label} onChange={({ target }) => onChange({ label: target.value })} />
      </label>
      <label>Base measure
        <select required value={availableBase ? percentOfTotal.baseMeasureId : ""} onChange={({ target }) =>
          onChange({ percentOfTotal: { ...percentOfTotal, baseMeasureId: target.value } })}>
          <option value="">Choose a shared sum or row count</option>
          {bases.map(({ measureId, label }) => <option key={measureId} value={measureId}>{label}</option>)}
        </select>
      </label>
      <label>Denominator group
        <select value={percentOfTotal.denominator} onChange={({ target }) => {
          const denominator = target.value;
          if (denominator === "grandTotal" || denominator === "rowTotal" || denominator === "columnTotal") {
            onChange({ percentOfTotal: { ...percentOfTotal, denominator } });
          }
        }}>
          <option value="grandTotal">Filtered grand total</option>
          <option value="rowTotal">Same row total</option>
          <option value="columnTotal">Same column total</option>
        </select>
      </label>
      <label>Quotient decimal places
        <input required type="number" min={0} max={30} value={Number.isNaN(decimalScale) ? "" : decimalScale}
          onChange={({ target }) => onChange({ decimalScale: target.valueAsNumber })} />
      </label>
    </div>
    <button type="button" onClick={onRemove}>Remove percent of total</button>
  </div>;
}

function SharedDefinitionForm({ dataset, initial, connection, engine, onPublished }: {
  dataset: Dataset;
  initial?: CuratedDatasetRecord;
  connection: ConnectionApi;
  engine: ConnectionProfile["engine"];
  onPublished: () => void;
}) {
  const [record, setRecord] = useState(initial);
  const [draft, setDraft] = useState(() => initial?.definition ?? initialDefinition(dataset));
  const [publishing, setPublishing] = useState(false);
  const [feedback, setFeedback] = useState<{ message: string; error?: boolean }>();
  const mysql = engine === "mysql";
  const sourceFields = dataset.fields.filter(({ dateBucket }) => !dateBucket);
  const fields = new Map(sourceFields.map((field) => [field.id, field]));
  const availableMeasures = new Map(dataset.measures.map((measure) => [measure.id, measure]));
  const additiveMeasures = draft.measures.filter(isSourceMeasure).filter(({ measureId }) => {
    const aggregation = availableMeasures.get(measureId)?.aggregation;
    return aggregation === "rowCount" || aggregation === "sum";
  });
  const numericFields = sourceFields.filter(({ valueType }) => valueType === "integer" || valueType === "decimal");
  const dateBuckets: NonNullable<CuratedDatasetDraft["dateBuckets"]> =
    draft.dateBuckets ?? { calendar: "gregorian", timeZone: "UTC" };
  const hasDateBuckets = dataset.fields.some(({ dateBucket }) => dateBucket);
  const hasTimestampBuckets = dataset.fields.some(({ dateBucket }) =>
    mysql ? dateBucket?.sourceType === "timestamp" : dateBucket?.sourceType === "timestamptz");

  function update(changes: Partial<CuratedDatasetDraft>) {
    setDraft((current) => ({ ...current, ...changes }));
    setFeedback(undefined);
  }

  function updateMeasure(id: string, changes: Partial<SourceMeasureDraft>) {
    update({ measures: draft.measures.map((measure) => measure.measureId === id && isSourceMeasure(measure)
      ? { ...measure, ...changes } : measure) });
  }

  function removeMeasure(id: string) {
    update({ measures: draft.measures.filter(({ measureId }) => measureId !== id) });
  }

  async function publish(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (publishing) return;
    setPublishing(true);
    setFeedback(undefined);
    try {
      const next = await connection.publishDefinition(dataset.id, draft, record?.revision);
      setRecord(next);
      setFeedback({ message: "Shared definition published." });
      onPublished();
    } catch (error) {
      setFeedback({ message: error instanceof Error ? error.message : "Could not publish the definition.", error: true });
    } finally {
      setPublishing(false);
    }
  }

  return (
    <form className="connection-form shared-definition" aria-label="Shared dataset definition" onSubmit={(event) => void publish(event)}>
      <fieldset disabled={publishing}>
        <div className="connection-fields">
          <label>Dataset label
            <input required maxLength={120} value={draft.label} onChange={({ target }) => update({ label: target.value })} />
          </label>
          <label>Row grain
            <input required maxLength={240} value={draft.grain} onChange={({ target }) => update({ grain: target.value })} />
          </label>
        </div>
        <JoinedFieldsSetup sourceId={dataset.id} engine={engine} grain={draft.grain} paths={draft.joinPaths ?? []} connection={connection}
          onChange={(joinPaths) => update({ joinPaths })} />
        {hasDateBuckets && <details>
          <summary>Date buckets</summary>
          <div className="connection-fields">
            {hasTimestampBuckets && <label>Reporting time zone
              <input required maxLength={64} value={dateBuckets.timeZone} placeholder="America/New_York"
                onChange={({ target }) => update({ dateBuckets: { ...dateBuckets, timeZone: target.value } })} />
            </label>}
            <label>Fiscal year starts in
              <select value={dateBuckets.fiscalYearStartMonth ?? ""} onChange={({ target }) =>
                update({ dateBuckets: { ...dateBuckets, fiscalYearStartMonth: target.value ? Number(target.value) : undefined } })}>
                <option value="">Calendar periods only</option>
                {months.map((month, index) => <option key={month} value={index + 1}>{month}</option>)}
              </select>
            </label>
          </div>
          <p>Calendar buckets use the Gregorian calendar. {mysql
            ? "The reporting time zone applies to timestamp columns."
            : "The reporting time zone applies to timestamps with time zone."}</p>
        </details>}
        <details>
          <summary>Field labels</summary>
          <div className="connection-fields">
            {sourceFields.map(({ id, label }) => (
              <label key={id}>{label}
                <input aria-label={`Label for ${label}`} placeholder={label} maxLength={120}
                  value={draft.fields.find(({ fieldId }) => fieldId === id)?.label ?? ""}
                  onChange={({ target }) => update({
                    fields: [
                      ...draft.fields.filter(({ fieldId }) => fieldId !== id),
                      ...(target.value ? [{ fieldId: id, label: target.value }] : []),
                    ],
                  })} />
              </label>
            ))}
          </div>
          {draft.fields.filter(({ fieldId }) => !fields.has(fieldId)).map(({ fieldId, label }) => (
            <button key={fieldId} type="button" onClick={() => update({
              fields: draft.fields.filter((item) => item.fieldId !== fieldId),
            })}>Remove unavailable field {label}</button>
          ))}
        </details>
        <details>
          <summary>Shared measures</summary>
          {dataset.measures.map((measure) => {
            const { id, unit, aggregation } = measure;
            const selected = draft.measures.find((item): item is SourceMeasureDraft =>
              item.measureId === id && isSourceMeasure(item));
            const name = measureLabel(measure);
            const numeric = aggregation !== "rowCount" && aggregation !== "distinctCount";
            const inferred = "currencyFieldId" in measure && measure.currencyFieldId
              ? fields.get(measure.currencyFieldId)?.label : undefined;
            const requiresPolicy = "requiresCurrencyPolicy" in measure && measure.requiresCurrencyPolicy;
            return <div key={id} className="shared-option">
              <label className="checkbox-label">
                <input type="checkbox" checked={!!selected} onChange={({ target }) => update({
                  measures: target.checked ? [...draft.measures, { measureId: id, label: name, unit }]
                    : draft.measures.filter(({ measureId }) => measureId !== id),
                })} />{name}
              </label>
              {selected && <div className="connection-fields">
                <label>Label for {name}
                  <input required maxLength={120} value={selected.label} onChange={({ target }) => updateMeasure(id, { label: target.value })} />
                </label>
                <label>Unit for {name}
                  <input required maxLength={120} value={selected.unit} onChange={({ target }) => updateMeasure(id, { unit: target.value })} />
                </label>
                {numeric && <>
                  <label>Currency field for {name}
                    <select value={selected.currencyFieldId ?? ""} onChange={({ target }) => updateMeasure(id, {
                      currencyFieldId: target.value || undefined, normalizedCurrency: undefined,
                    })}>
                      <option value="">{inferred ? `Use ${inferred}` : "Use source defaults"}</option>
                      {sourceFields.filter(({ valueType }) => valueType === "text").map(({ id: fieldId, label }) =>
                        <option value={fieldId} key={fieldId}>{label}</option>)}
                    </select>
                  </label>
                  <label>Approved normalized currency for {name}
                    <input maxLength={3} pattern="[A-Z]{3}" placeholder="USD"
                      value={selected.normalizedCurrency ?? ""} onChange={({ target }) => updateMeasure(id, {
                        normalizedCurrency: target.value.toUpperCase() || undefined, currencyFieldId: undefined,
                      })} />
                  </label>
                  {requiresPolicy && !selected.currencyFieldId && !selected.normalizedCurrency &&
                    <p className="status">Choose a currency field or confirm the source values are already normalized.</p>}
                </>}
              </div>}
            </div>;
          })}
          {draft.measures.map((measure) => {
            const id = measure.measureId;
            if ("percentOfTotal" in measure) {
              return <PercentEditor key={id} measure={measure} bases={additiveMeasures} onRemove={() => removeMeasure(id)}
                onChange={(changes) => update({ measures: draft.measures.map((item) =>
                  item.measureId === id ? { ...measure, ...changes } : item) })} />;
            }
            if ("weightedRatio" in measure) {
              return <RatioEditor key={id} measure={measure} fields={numericFields} onRemove={() => removeMeasure(id)}
                onChange={(changes) => update({ measures: draft.measures.map((item) =>
                  item.measureId === id ? { ...measure, ...changes } : item) })} />;
            }
            return availableMeasures.has(id) ? null :
              <button key={id} type="button" onClick={() => removeMeasure(id)}>Remove unavailable measure {measure.label}</button>;
          })}
          {mysql && numericFields.length > 0 && <button type="button" onClick={() => update({ measures: [...draft.measures, {
            measureId: `ratio.${crypto.randomUUID()}`, label: "", unit: "%", format: "percentage", decimalScale: 4,
            weightedRatio: {
              numeratorFieldId: "", denominatorFieldId: "", eligibleRows: "pairedNonNull",
              rounding: "halfAwayFromZero", zeroDenominator: "null",
            },
          }] })}>Add weighted ratio</button>}
          {mysql && additiveMeasures.length > 0 && <button type="button" onClick={() => update({ measures: [...draft.measures, {
            measureId: `percent.${crypto.randomUUID()}`, label: "", unit: "%", format: "percentage", decimalScale: 4,
            percentOfTotal: { baseMeasureId: additiveMeasures[0].measureId, denominator: "grandTotal" },
          }] })}>Add percent of total</button>}
        </details>
        <details>
          <summary>Report inputs</summary>
          <label>Add input field
            <select value="" onChange={({ target }) => {
              const field = fields.get(target.value);
              if (field) update({ inputs: [...draft.inputs, { fieldId: field.id, label: field.label, required: true }] });
            }}>
              <option value="" disabled>Choose a field</option>
              {sourceFields.filter(({ id }) => !draft.inputs.some(({ fieldId }) => fieldId === id)).map(({ id, label, valueType }) => (
                <option key={id} value={id}>{label} ({valueType})</option>
              ))}
            </select>
          </label>
          {draft.inputs.map(({ fieldId, label, required, kind }) => (
            <div key={fieldId} className="shared-option">
              <div className="connection-fields">
                <label>Input label for {fields.get(fieldId)?.label ?? "unavailable field"}
                  <input required maxLength={120} value={label} onChange={({ target }) => update({
                    inputs: draft.inputs.map((input) => input.fieldId === fieldId ? { ...input, label: target.value } : input),
                  })} />
                </label>
                {isOrderedType(fields.get(fieldId)?.valueType) && (
                  <label>Input type for {fields.get(fieldId)?.label}
                    <select value={kind ?? "scalar"} onChange={({ target }) => update({
                      inputs: draft.inputs.map((input) => input.fieldId === fieldId
                        ? { ...input, kind: target.value === "range" ? "range" : undefined } : input),
                    })}>
                      <option value="scalar">Single value</option>
                      <option value="range">Range</option>
                    </select>
                  </label>
                )}
              </div>
              <label className="checkbox-label">
                <input type="checkbox" checked={required} onChange={({ target }) => update({
                  inputs: draft.inputs.map((input) => input.fieldId === fieldId ? { ...input, required: target.checked } : input),
                })} />Required
              </label>
              <button type="button" onClick={() => update({
                inputs: draft.inputs.filter((input) => input.fieldId !== fieldId),
              })}>Remove {label}</button>
            </div>
          ))}
        </details>
        <div className="connection-actions">
          <button className="connection-save" type="submit" disabled={draft.measures.length === 0}>
            {publishing ? "Publishing…" : "Publish shared definition"}
          </button>
        </div>
      </fieldset>
      {feedback && <p className={feedback.error ? "report-error" : "status"} role={feedback.error ? "alert" : "status"}>{feedback.message}</p>}
    </form>
  );
}

function SelectedSource({ id, api, connection, engine, onPublished }: {
  id: string;
  api: WorkspaceApi;
  connection: ConnectionApi;
  engine: ConnectionProfile["engine"];
  onPublished: () => void;
}) {
  const [loaded, setLoaded] = useState<{ dataset: Dataset; record?: CuratedDatasetRecord }>();
  const [error, setError] = useState<string>();
  useEffect(() => {
    const controller = new AbortController();
    void Promise.all([api.readDataset(id, controller.signal), connection.readDefinition(id, controller.signal)]).then(
      ([dataset, record]) => { if (!controller.signal.aborted) setLoaded({ dataset, record }); },
      (failure: Error) => { if (!controller.signal.aborted) setError(failure.message); },
    );
    return () => controller.abort();
  }, [api, connection, id]);
  if (error) return <p className="report-error" role="alert">{error}</p>;
  if (!loaded) return <p role="status">Loading source fields…</p>;
  return <>
    <SharedDefinitionForm dataset={loaded.dataset} initial={loaded.record} connection={connection} engine={engine}
      onPublished={onPublished} />
    <JoinPathReview sourceId={id} grain={loaded.record?.definition.grain ?? loaded.dataset.grain} connection={connection} />
  </>;
}

export function SharedDatasetSetup({ api, workspaceId, engine, onPublished }: {
  api: WorkspaceApi;
  workspaceId: string;
  engine: ConnectionProfile["engine"];
  onPublished: () => void;
}) {
  const connection = useMemo(() => api.connectionSetup(workspaceId), [api, workspaceId]);
  const [sources, setSources] = useState<DatasetSummary[]>();
  const [error, setError] = useState<string>();
  const [selected, setSelected] = useState("");
  useEffect(() => {
    const controller = new AbortController();
    void api.listDatasets(controller.signal).then(
      (list) => { if (!controller.signal.aborted) setSources(list.filter(({ kind }) => kind === "discovered")); },
      (failure: Error) => { if (!controller.signal.aborted) setError(failure.message); },
    );
    return () => controller.abort();
  }, [api]);

  if (error) return <p className="report-error" role="alert">{error}</p>;
  if (!sources) return <p role="status">Loading available sources…</p>;
  if (sources.length === 0) return <p className="status">No discovered sources are available to share.</p>;
  return <>
    <label>Source for shared definition
      <select value={selected} onChange={({ target }) => setSelected(target.value)}>
        <option value="">Choose a source</option>
        {sources.map(({ id, label }) => <option key={id} value={id}>{label}</option>)}
      </select>
    </label>
    {selected && <SelectedSource key={selected} id={selected} api={api} connection={connection} engine={engine} onPublished={onPublished} />}
  </>;
}

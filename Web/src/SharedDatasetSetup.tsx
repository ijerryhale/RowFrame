import { useEffect, useMemo, useState, type FormEvent } from "react";
import type { CuratedDatasetDraft, CuratedDatasetRecord, Dataset, DatasetSummary, WorkspaceApi } from "./api/client";
import { measureLabel } from "./reports/measureDisplay";

type ConnectionApi = ReturnType<WorkspaceApi["connectionSetup"]>;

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

function SharedDefinitionForm({ dataset, initial, connection, onPublished }: {
  dataset: Dataset;
  initial?: CuratedDatasetRecord;
  connection: ConnectionApi;
  onPublished: () => void;
}) {
  const [record, setRecord] = useState(initial);
  const [draft, setDraft] = useState(() => initial?.definition ?? initialDefinition(dataset));
  const [publishing, setPublishing] = useState(false);
  const [feedback, setFeedback] = useState<{ message: string; error?: boolean }>();
  const fields = new Map(dataset.fields.map((field) => [field.id, field]));
  const availableMeasures = new Map(dataset.measures.map((measure) => [measure.id, measure]));

  function update(changes: Partial<CuratedDatasetDraft>) {
    setDraft((current) => ({ ...current, ...changes }));
    setFeedback(undefined);
  }

  function updateMeasure(id: string, changes: Partial<CuratedDatasetDraft["measures"][number]>) {
    update({ measures: draft.measures.map((measure) => measure.measureId === id ? { ...measure, ...changes } : measure) });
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
        <details>
          <summary>Field labels</summary>
          <div className="connection-fields">
            {dataset.fields.map(({ id, label }) => (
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
            const selected = draft.measures.find(({ measureId }) => measureId === id);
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
                      {dataset.fields.filter(({ valueType }) => valueType === "text").map(({ id: fieldId, label }) =>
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
          {draft.measures.filter(({ measureId }) => !availableMeasures.has(measureId)).map(({ measureId, label }) => (
            <button key={measureId} type="button" onClick={() => update({
              measures: draft.measures.filter((item) => item.measureId !== measureId),
            })}>Remove unavailable measure {label}</button>
          ))}
        </details>
        <details>
          <summary>Report inputs</summary>
          <label>Add input field
            <select value="" onChange={({ target }) => {
              const field = fields.get(target.value);
              if (field) update({ inputs: [...draft.inputs, { fieldId: field.id, label: field.label, required: true }] });
            }}>
              <option value="" disabled>Choose a field</option>
              {dataset.fields.filter(({ id }) => !draft.inputs.some(({ fieldId }) => fieldId === id)).map(({ id, label, valueType }) => (
                <option key={id} value={id}>{label} ({valueType})</option>
              ))}
            </select>
          </label>
          {draft.inputs.map(({ fieldId, label, required }) => (
            <div key={fieldId} className="shared-option">
              <div className="connection-fields">
                <label>Input label for {fields.get(fieldId)?.label ?? "unavailable field"}
                  <input required maxLength={120} value={label} onChange={({ target }) => update({
                    inputs: draft.inputs.map((input) => input.fieldId === fieldId ? { ...input, label: target.value } : input),
                  })} />
                </label>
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

function SelectedSource({ id, api, connection, onPublished }: {
  id: string;
  api: WorkspaceApi;
  connection: ConnectionApi;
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
  return <SharedDefinitionForm dataset={loaded.dataset} initial={loaded.record} connection={connection} onPublished={onPublished} />;
}

export function SharedDatasetSetup({ api, workspaceId, onPublished }: {
  api: WorkspaceApi;
  workspaceId: string;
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
    {selected && <SelectedSource key={selected} id={selected} api={api} connection={connection} onPublished={onPublished} />}
  </>;
}

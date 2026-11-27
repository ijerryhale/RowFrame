import { useEffect, useState, type FormEvent } from "react";
import { listDatasets, pivotTransport, readDataset, type Dataset, type DatasetSummary } from "../api/client";
import { createPivotRunner } from "./pivotRun";
import { PivotTable } from "./PivotTable";
import type { PivotGridState, ReportDraft } from "./state";

type Placement = "rows" | "columns" | "measures";
type Option = { id: string; label: string };
type Runner = ReturnType<typeof createPivotRunner>;
type Resource<T> = { status: "loading" } | { status: "error"; message: string } | { status: "ready"; value: T };

const placements = [
  { key: "rows", title: "Rows", action: "Add row field" },
  { key: "columns", title: "Columns", action: "Add column field" },
  { key: "measures", title: "Values", action: "Add measure" },
] as const;

function PlacementPicker({ title, action, selected, available, onAdd, onRemove }: {
  title: string;
  action: string;
  selected: readonly Option[];
  available: readonly Option[];
  onAdd: (id: string) => void;
  onRemove: (id: string) => void;
}) {
  return (
    <fieldset className="placement">
      <legend>{title}</legend>
      {selected.length > 0 && (
        <ol className="placement-items">
          {selected.map(({ id, label }) => (
            <li key={id}>
              <span>{label}</span>
              <button type="button" aria-label={`Remove ${label} from ${title}`} onClick={() => onRemove(id)}>×</button>
            </li>
          ))}
        </ol>
      )}
      <select aria-label={action} disabled={available.length === 0} value="" onChange={({ target }) => onAdd(target.value)}>
        <option value="" disabled>{available.length ? action : "No more options"}</option>
        {available.map(({ id, label }) => <option value={id} key={id}>{label}</option>)}
      </select>
    </fieldset>
  );
}

function Results({ state, rowAxis, columnAxis }: { state: PivotGridState; rowAxis: string; columnAxis: string }) {
  switch (state.status) {
    case "idle": return <p className="status">Run the report to see results.</p>;
    case "loading": return <p className="status" role="status">Running pivot…</p>;
    case "cancelled": return <p className="status" role="status">Pivot cancelled.</p>;
    case "ready": return <PivotTable result={state.result} rowAxis={rowAxis} columnAxis={columnAxis} />;
    case "error":
      return (
        <div className="report-error" role="alert">
          <p>{state.message}</p>
          {!!state.details?.length && (
            <ul>
              {state.details.map(({ path, message }, index) => <li key={index}>{message} <code>{path}</code></li>)}
            </ul>
          )}
        </div>
      );
  }
}

function ReportBuilder({ dataset, runner, grid }: { dataset: Dataset; runner: Runner; grid: PivotGridState }) {
  const [draft, setDraft] = useState<ReportDraft & { datasetId: string }>(() => ({
    datasetId: dataset.id,
    rows: [],
    columns: [],
    measures: [],
    filters: [],
    inputs: {},
    display: { memberLabels: "label", measureAxis: "columns", excludeZeros: false },
  }));
  const [validation, setValidation] = useState<string>();
  const fieldOptions = new Map(dataset.fields.map((field) => [field.id, field]));
  const measures = dataset.measures.map(({ id, label, aggregation }) => ({
    id,
    label: aggregation === "sum" ? `Sum of ${label.toLowerCase()}` : label,
  }));
  const measureOptions = new Map(measures.map((measure) => [measure.id, measure]));
  const usedFields = new Set([...draft.rows, ...draft.columns]);
  const rows = draft.rows.map((id) => fieldOptions.get(id)!);
  const columns = draft.columns.map((id) => fieldOptions.get(id)!);
  const selected = { rows, columns, measures: draft.measures.map((id) => measureOptions.get(id)!) };
  const available = {
    rows: dataset.fields.filter((field) => !usedFields.has(field.id) && field.allowedPlacements.includes("rows")),
    columns: dataset.fields.filter((field) => !usedFields.has(field.id) && field.allowedPlacements.includes("columns")),
    measures: measures.filter(({ id }) => !draft.measures.includes(id)),
  };

  function updatePlacement(placement: Placement, ids: readonly string[]) {
    runner.clear();
    setValidation(undefined);
    setDraft({ ...draft, [placement]: ids });
  }

  function run(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (draft.measures.length === 0) {
      setValidation("Add at least one measure to Values before running the pivot.");
      return;
    }
    setValidation(undefined);
    runner.run({
      datasetId: draft.datasetId,
      rows: [...draft.rows],
      columns: [...draft.columns],
      measures: [...draft.measures],
      filters: [],
      inputs: [],
    });
  }

  return (
    <>
      <form className="report-builder" onSubmit={run} aria-labelledby="builder-heading">
        <h3 id="builder-heading">Report builder</h3>
        <div className="placements">
          {placements.map(({ key, title, action }) => (
            <PlacementPicker
              key={key}
              title={title}
              action={action}
              selected={selected[key]}
              available={available[key]}
              onAdd={(id) => updatePlacement(key, [...draft[key], id])}
              onRemove={(id) => updatePlacement(key, draft[key].filter((placed) => placed !== id))}
            />
          ))}
        </div>
        {validation && <p className="report-error" role="alert">{validation}</p>}
        <div className="report-actions">
          <button type="submit" className="run-pivot">Run</button>
          <button type="button" className="cancel-pivot" disabled={grid.status !== "loading"} onClick={runner.cancel}>Cancel</button>
        </div>
      </form>
      <section className="pivot-results" aria-labelledby="results-heading">
        <h3 id="results-heading">Pivot results</h3>
        <Results
          state={grid}
          rowAxis={rows.map(({ label }) => label).join(" / ") || "All rows"}
          columnAxis={columns.map(({ label }) => label).join(" / ") || "All columns"}
        />
      </section>
    </>
  );
}

function SelectedDataset({ id, runner, grid }: { id: string; runner: Runner; grid: PivotGridState }) {
  const [state, setState] = useState<Resource<Dataset>>({ status: "loading" });
  useEffect(() => {
    const controller = new AbortController();
    void readDataset(id, controller.signal).then(
      (value) => {
        if (!controller.signal.aborted) setState({ status: "ready", value });
      },
      (error: Error) => {
        if (!controller.signal.aborted) setState({ status: "error", message: error.message });
      },
    );
    return () => controller.abort();
  }, [id]);

  if (state.status === "loading") return <p role="status">Loading dataset fields…</p>;
  if (state.status === "error") return <p className="report-error" role="alert">{state.message}</p>;
  return <ReportBuilder dataset={state.value} runner={runner} grid={grid} />;
}

export function ReportWorkspace({ csrfToken }: { csrfToken: string }) {
  const [catalog, setCatalog] = useState<Resource<DatasetSummary[]>>({ status: "loading" });
  const [datasetId, setDatasetId] = useState("");
  const [grid, setGrid] = useState<PivotGridState>({ status: "idle" });
  const [runner] = useState(() => createPivotRunner(pivotTransport(csrfToken), setGrid));

  useEffect(() => () => runner.dispose(), [runner]);
  useEffect(() => {
    const controller = new AbortController();
    void listDatasets(controller.signal).then(
      (value) => {
        if (!controller.signal.aborted) setCatalog({ status: "ready", value });
      },
      (error: Error) => {
        if (!controller.signal.aborted) setCatalog({ status: "error", message: error.message });
      },
    );
    return () => controller.abort();
  }, []);

  if (catalog.status === "loading") return <p role="status">Loading datasets…</p>;
  if (catalog.status === "error") return <p className="report-error" role="alert">{catalog.message}</p>;
  if (catalog.value.length === 0) return <p>This account has no dataset access.</p>;
  const selected = catalog.value.find(({ id }) => id === datasetId);

  return (
    <>
      <div className="dataset-picker">
        <label htmlFor="dataset">Dataset</label>
        <select
          id="dataset"
          value={datasetId}
          onChange={({ target }) => {
            runner.clear();
            setDatasetId(target.value);
          }}
        >
          <option value="" disabled>Choose a dataset</option>
          {catalog.value.map(({ id, label }) => <option key={id} value={id}>{label}</option>)}
        </select>
        {selected && <p className="status">{selected.grain}</p>}
      </div>
      {selected && <SelectedDataset key={selected.id} id={selected.id} runner={runner} grid={grid} />}
    </>
  );
}

import { useEffect, useMemo, useRef, useState, type FormEvent } from "react";
import type { Dataset, DatasetSummary, ReportSummary, SavedReport, WorkspaceApi } from "../api/client";
import { createPivotRunner, PivotRequestError } from "./pivotRun";
import { FieldEstimates, type AvailableFieldProfile } from "./FieldEstimates";
import { MemberFilters } from "./MemberFilters";
import { measureLabel } from "./measureDisplay";
import { PivotTable } from "./PivotTable";
import { canRestoreDraft, clearSessionDraft, readSessionDraft, writeSessionDraft, type SessionDraft } from "./sessionDraft";
import { newDraft, pivotDefinition, pivotInputs, restoreDraft, type DraftValue, type PivotGridState, type ReportDraft } from "./state";

type Placement = "rows" | "columns" | "measures";
type Option = { id: string; label: string; suggested?: boolean };
type Runner = ReturnType<typeof createPivotRunner>;
type Resource<T> = { status: "loading" } | { status: "error"; message: string } | { status: "ready"; value: T };
type Editor = SessionDraft & { dirty: boolean; openedId?: string };
type SaveState = { status: "idle" | "saving" | "saved" } | { status: "error"; message: string; details?: PivotRequestError["details"] };
type Recovery = { message: string; dataset?: Dataset };

const placements = [
  { key: "rows", title: "Rows", action: "Add row field" },
  { key: "columns", title: "Columns", action: "Add column field" },
  { key: "measures", title: "Values", action: "Add measure" },
] as const;

function PlacementPicker({ title, action, selected, available, disabled, onAdd, onRemove }: {
  title: string;
  action: string;
  selected: readonly Option[];
  available: readonly Option[];
  disabled: boolean;
  onAdd: (id: string) => void;
  onRemove: (id: string) => void;
}) {
  const renderOption = ({ id, label }: Option) => <option value={id} key={id}>{label}</option>;
  const suggested = available.filter((option) => option.suggested);
  const other = available.filter((option) => !option.suggested);
  return (
    <fieldset className="placement" disabled={disabled}>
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
        {suggested.length > 0 ? <>
          <optgroup label="Suggested">{suggested.map(renderOption)}</optgroup>
          {other.length > 0 && <optgroup label="Other choices">{other.map(renderOption)}</optgroup>}
        </> : available.map(renderOption)}
      </select>
    </fieldset>
  );
}

function ReportError({ message, details }: { message: string; details?: PivotRequestError["details"] }) {
  return (
    <div className="report-error" role="alert">
      <p>{message}</p>
      {!!details?.length && (
        <ul>
          {details.map(({ path, message }, index) => <li key={index}>{message} <code>{path}</code></li>)}
        </ul>
      )}
    </div>
  );
}

function Results({ state, rowAxis, columnAxis, display, measureLabels }: {
  state: PivotGridState;
  rowAxis: string;
  columnAxis: string;
  display: ReportDraft["display"];
  measureLabels: ReadonlyMap<string, { label: string }>;
}) {
  switch (state.status) {
    case "idle": return <p className="status">Run the report to see results.</p>;
    case "loading": return <p className="status" role="status">Running pivot…</p>;
    case "cancelled": return <p className="status" role="status">Pivot cancelled.</p>;
    case "ready": return <PivotTable result={state.result} rowAxis={rowAxis} columnAxis={columnAxis} display={display}
      measureLabels={measureLabels} />;
    case "error": return <ReportError {...state} />;
  }
}

function MemberInput({ datasetId, fieldId, label, required, value, api, onChange }: {
  datasetId: string;
  fieldId: string;
  label: string;
  required: boolean;
  value: string;
  api: WorkspaceApi;
  onChange: (id: string) => void;
}) {
  const [choices, setChoices] = useState<Resource<Awaited<ReturnType<WorkspaceApi["readMembers"]>>>>({ status: "loading" });
  useEffect(() => {
    const controller = new AbortController();
    const signal = AbortSignal.any([controller.signal, api.signal]);
    void api.readMembers(datasetId, fieldId, signal).then(
      (members) => {
        if (!signal.aborted) setChoices({ status: "ready", value: members });
      },
      (error: Error) => {
        if (!signal.aborted) setChoices({ status: "error", message: error.message });
      },
    );
    return () => controller.abort();
  }, [api, datasetId, fieldId]);

  const members = choices.status === "ready" ? choices.value : [];
  const labelCounts = new Map<string, number>();
  for (const member of members) labelCounts.set(member.label, (labelCounts.get(member.label) ?? 0) + 1);

  return (
    <div>
      <label>
        {label}
        <select required={required} value={value} onChange={({ target }) => onChange(target.value)}>
          <option value="">{choices.status === "loading" ? "Loading choices…" : `Choose ${label.toLowerCase()}`}</option>
          {value && !members.some(({ id }) => id === value) && <option value={value}>{value}</option>}
          {members.map(({ id, label }) =>
            <option key={id} value={id}>{(labelCounts.get(label) ?? 0) > 1 ? `${label} (${id})` : label}</option>
          )}
        </select>
      </label>
      {choices.status === "error" && <p className="report-error" role="alert">{choices.message}</p>}
      {choices.status === "ready" && members.length === 0 && <p className="status">No available choices.</p>}
    </div>
  );
}

function DisplaySettings({ display, disabled, onChange }: {
  display: ReportDraft["display"];
  disabled: boolean;
  onChange: (display: ReportDraft["display"]) => void;
}) {
  return (
    <details className="report-display">
      <summary>Display options</summary>
      <fieldset disabled={disabled}>
        <label>
          Member labels
          <select value={display.memberLabels} onChange={(event) => onChange({
            ...display, memberLabels: event.target.value as ReportDraft["display"]["memberLabels"],
          })}>
            <option value="label">Labels</option>
            <option value="id">IDs</option>
            <option value="both">Labels and IDs</option>
          </select>
        </label>
        <label>
          Measures on
          <select value={display.measureAxis} onChange={(event) => onChange({
            ...display, measureAxis: event.target.value as ReportDraft["display"]["measureAxis"],
          })}>
            <option value="columns">Columns</option>
            <option value="rows">Rows</option>
          </select>
        </label>
        <label className="checkbox-label">
          <input type="checkbox" checked={display.excludeZeros} onChange={(event) => onChange({
            ...display, excludeZeros: event.target.checked,
          })} />
          Hide zero values
        </label>
      </fieldset>
    </details>
  );
}

function ReportBuilder({ dataset, api, editor, runner, grid, disabled, onEdit, onRefresh }: {
  dataset: Dataset;
  api: WorkspaceApi;
  editor: Editor;
  runner: Runner;
  grid: PivotGridState;
  disabled: boolean;
  onEdit: (draft: ReportDraft) => void;
  onRefresh: () => void;
}) {
  const { draft, savedId, dirty } = editor;
  const [validation, setValidation] = useState<string>();
  const profileInputs = useMemo(() => {
    if (dataset.inputs.some(({ id, required }) => required && !draft.inputs.some(({ inputId }) => inputId === id))) return undefined;
    try {
      return pivotInputs(draft.inputs);
    } catch {
      return undefined;
    }
  }, [dataset.inputs, draft.inputs]);
  const inputScope = JSON.stringify([dataset.id, dataset.revision, profileInputs]);
  const [estimates, setEstimates] = useState<{ inputScope: string; profile: AvailableFieldProfile }>();
  const profile = estimates?.inputScope === inputScope ? estimates.profile : undefined;
  const profiledFields = new Map(profile?.fields.map((field) => [field.fieldId, field]));
  const rank = (id: string) => profiledFields.get(id)?.sampledDistinctCount ?? Number.MAX_SAFE_INTEGER;
  const isWide = (id: string) => profile && (profiledFields.get(id)?.estimatedColumns ?? 0) > profile.detailColumnLimit;
  const fieldOptions = new Map(dataset.fields.map((field) => [field.id, field]));
  const measures = dataset.measures.map((measure) => ({
    id: measure.id,
    label: measureLabel(measure, dataset.kind === "curated"),
    suggested: measure.suggested,
    blocked: "requiresCurrencyPolicy" in measure && measure.requiresCurrencyPolicy === true,
  }));
  const nativeFields = dataset.measures.some(({ suggested }) => suggested !== undefined);
  const candidateAmounts = new Set(dataset.measures.flatMap((measure) =>
    measure.aggregation === "sum" && measure.suggested ? [measure.fieldId] : [],
  ));
  const measureOptions = new Map(measures.map((measure) => [measure.id, measure]));
  const usedFields = new Set([...draft.rows, ...draft.columns]);
  const rows = draft.rows.map((id) => fieldOptions.get(id) ?? { id, label: id });
  const columns = draft.columns.map((id) => fieldOptions.get(id) ?? { id, label: id });
  const selected = { rows, columns, measures: draft.measures.map((id) => measureOptions.get(id) ?? { id, label: id }) };
  function availableFields(axis: "rows" | "columns"): Option[] {
    return dataset.fields.filter((field) => !usedFields.has(field.id) && field.allowedPlacements.includes(axis))
      .sort((left, right) => rank(left.id) - rank(right.id))
      .map(({ id, label }) => ({
        id,
        label: axis === "columns" && isWide(id) ? `${label} (wide in sample)` : label,
        suggested: nativeFields && !candidateAmounts.has(id),
      }));
  }
  const available = {
    rows: availableFields("rows"),
    columns: availableFields("columns"),
    measures: measures.filter(({ id, blocked }) => !blocked && !draft.measures.includes(id)),
  };

  function updatePlacement(placement: Placement, ids: readonly string[]) {
    runner.clear();
    setValidation(undefined);
    onEdit({ ...draft, [placement]: ids });
  }

  function updateInput(inputId: string, value?: DraftValue) {
    runner.clear();
    setValidation(undefined);
    const inputs = draft.inputs.filter((input) => input.inputId !== inputId);
    if (value) inputs.push({ inputId, value });
    onEdit({ ...draft, inputs });
  }

  function run(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    try {
      const definition = pivotDefinition(draft);
      setValidation(undefined);
      runner.run(definition);
    } catch (error) {
      setValidation(error instanceof Error ? error.message : "Check the report definition.");
    }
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
              disabled={disabled}
              onAdd={(id) => updatePlacement(key, [...draft[key], id])}
              onRemove={(id) => updatePlacement(key, draft[key].filter((placed) => placed !== id))}
            />
          ))}
        </div>
        {dataset.inputs.length > 0 && (
          <fieldset className="dataset-inputs placement" disabled={disabled}>
            <legend>Inputs</legend>
            {dataset.inputs.map(({ id, label, required, memberFieldId, valueType }) => {
              const value = draft.inputs.find(({ inputId }) => inputId === id)?.value;
              if (memberFieldId) return <MemberInput key={id} api={api} datasetId={dataset.id} fieldId={memberFieldId} label={label}
                  required={required} value={value?.type === "member" ? value.memberId ?? "" : ""}
                  onChange={(memberId) => updateInput(id, memberId ? { type: "member", memberId } : undefined)} />;
              if (valueType === "boolean" || valueType === "member") return null;
              return <label key={id}>
                {label}
                <input required={required} type={valueType === "date" ? "date" : "text"}
                  inputMode={valueType === "integer" ? "numeric" : valueType === "decimal" ? "decimal" : undefined}
                  pattern={valueType === "integer" ? "-?[0-9]+" : valueType === "decimal" ? "-?[0-9]+(\\.[0-9]+)?" : undefined}
                  value={value && "text" in value ? value.text : ""}
                  onChange={({ target }) => updateInput(id, target.value ? { type: valueType, text: target.value } : undefined)} />
              </label>;
            })}
          </fieldset>
        )}
        {columns.some(({ id }) => isWide(id)) && (
          <p className="status" role="status">A column field exceeds the column limit in the sample. Filter it or move it to Rows.</p>
        )}
        <FieldEstimates key={`estimates:${inputScope}`} dataset={dataset} inputs={profileInputs} api={api} disabled={disabled}
          onProfile={(profile) => setEstimates(profile ? { inputScope, profile } : undefined)} />
        <MemberFilters key={`filters:${inputScope}`} dataset={dataset} api={api} inputs={profileInputs} filters={draft.filters}
          disabled={disabled} onChange={(filters) => {
            runner.clear();
            setValidation(undefined);
            onEdit({ ...draft, filters });
          }} />
        <DisplaySettings display={draft.display} disabled={disabled} onChange={(display) => {
          if (grid.status === "loading") runner.clear();
          onEdit({ ...draft, display });
        }} />
        {validation && <p className="report-error" role="alert">{validation}</p>}
        <div className="report-actions">
          <button type="submit" className="run-pivot" disabled={disabled}>Run</button>
          {savedId && (
            <button type="button" className="cancel-pivot" disabled={disabled || dirty} onClick={() => {
              setValidation(undefined);
              onRefresh();
            }}>Refresh saved report</button>
          )}
          <button type="button" className="cancel-pivot" disabled={grid.status !== "loading"} onClick={runner.cancel}>Cancel</button>
        </div>
      </form>
      <section className="pivot-results" aria-labelledby="results-heading">
        <h3 id="results-heading">Pivot results</h3>
        <Results
          state={grid}
          rowAxis={rows.map(({ label }) => label).join(" / ") || "All rows"}
          columnAxis={columns.map(({ label }) => label).join(" / ") || "All columns"}
          display={draft.display}
          measureLabels={measureOptions}
        />
      </section>
    </>
  );
}

function SelectedDataset({ id, api, recoveredDataset, ...builder }: Omit<Parameters<typeof ReportBuilder>[0], "dataset" | "api"> & {
  id: string;
  api: WorkspaceApi;
  recoveredDataset?: Dataset;
}) {
  const [state, setState] = useState<Resource<Dataset>>({ status: "loading" });
  useEffect(() => {
    if (recoveredDataset) return;
    const controller = new AbortController();
    const signal = AbortSignal.any([controller.signal, api.signal]);
    void api.readDataset(id, signal).then(
      (value) => {
        if (!signal.aborted) setState({ status: "ready", value });
      },
      (error: Error) => {
        if (!signal.aborted) setState({ status: "error", message: error.message });
      },
    );
    return () => controller.abort();
  }, [api, id, recoveredDataset]);

  if (recoveredDataset) return <ReportBuilder key={builder.editor.openedId} dataset={recoveredDataset} api={api} {...builder} />;
  if (state.status === "loading") return <p role="status">Loading dataset fields…</p>;
  if (state.status === "error") return <p className="report-error" role="alert">{state.message}</p>;
  return <ReportBuilder key={builder.editor.openedId} dataset={state.value} api={api} {...builder} />;
}

export function ReportWorkspace({ api, draftScope, connectionRevision }: {
  api: WorkspaceApi;
  draftScope: string;
  connectionRevision: number;
}) {
  const [catalog, setCatalog] = useState<Resource<DatasetSummary[]>>({ status: "loading" });
  const [reports, setReports] = useState<Resource<ReportSummary[]>>({ status: "loading" });
  const [editor, setEditor] = useState<Editor>();
  const [openingId, setOpeningId] = useState<string>();
  const [openError, setOpenError] = useState<string>();
  const [saveState, setSaveState] = useState<SaveState>({ status: "idle" });
  const [recovery, setRecovery] = useState<Recovery>();
  const openRequest = useRef<AbortController | null>(null);
  const [grid, setGrid] = useState<PivotGridState>({ status: "idle" });
  const [runner] = useState(() => createPivotRunner(api.pivotTransport(), (value) => {
    if (!api.signal.aborted) setGrid(value);
  }));

  useEffect(() => {
    if (connectionRevision === 0) return;
    runner.clear();
    const controller = new AbortController();
    setRecovery(undefined);
    void api.listDatasets(controller.signal).then(
      (value) => { if (!controller.signal.aborted) setCatalog({ status: "ready", value }); },
      (error: Error) => { if (!controller.signal.aborted) setCatalog({ status: "error", message: error.message }); },
    );
    void api.listReports(controller.signal).then(
      (value) => { if (!controller.signal.aborted) setReports({ status: "ready", value }); },
      (error: Error) => { if (!controller.signal.aborted) setReports({ status: "error", message: error.message }); },
    );
    return () => controller.abort();
  }, [api, connectionRevision, runner]);
  useEffect(() => () => {
    runner.dispose();
    openRequest.current?.abort();
  }, [runner]);
  useEffect(() => {
    const controller = new AbortController();
    const signal = AbortSignal.any([controller.signal, api.signal]);
    const pending = readSessionDraft(draftScope);
    const reports = api.listReports(signal);
    void reports.then(
      (value) => {
        if (!signal.aborted) setReports({ status: "ready", value });
      },
      (error: Error) => {
        if (!signal.aborted) setReports({ status: "error", message: error.message });
      },
    );

    async function restorePending(available: DatasetSummary[]) {
      if (!pending) return;
      const { datasetId } = pending.draft;
      const dataset = available.some(({ id }) => id === datasetId) ? await api.readDataset(datasetId, signal) : undefined;
      if (signal.aborted) return;
      if (!dataset || !canRestoreDraft(pending.draft, dataset)) {
        clearSessionDraft();
        setRecovery({ message: "The draft could not be restored because its dataset or fields are unavailable." });
        return;
      }

      const savedId = pending.savedId;
      const availableReports = savedId ? await reports.catch(() => []) : [];
      if (signal.aborted) return;
      const canUpdate = availableReports.some(({ id, datasetId }) => id === savedId && datasetId === dataset.id);
      setEditor({ ...pending, dirty: true, savedId: canUpdate ? savedId : undefined });
      setRecovery({
        dataset,
        message: savedId && !canUpdate ? "Unsaved draft restored as a new report." : "Unsaved draft restored.",
      });
    }

    void api.listDatasets(signal).then(async (value) => {
      if (signal.aborted) return;
      await restorePending(value);
      if (!signal.aborted) setCatalog({ status: "ready", value });
    }).catch((error: Error) => {
      if (!signal.aborted) setCatalog({ status: "error", message: error.message });
    });
    return () => controller.abort();
  }, [api, draftScope]);

  function updateEditor(next?: Editor) {
    if (api.signal.aborted) return;
    writeSessionDraft(draftScope, next?.dirty ? next : undefined);
    setEditor(next);
  }

  function newReport(datasetId?: string) {
    runner.clear();
    setRecovery(undefined);
    setOpenError(undefined);
    setSaveState({ status: "idle" });
    updateEditor(datasetId ? { draft: newDraft(datasetId), name: "", dirty: false } : undefined);
  }

  function applyReport(report: SavedReport, openedId?: string) {
    if (api.signal.aborted) return;
    const { id, name, updatedAt, definition } = report;
    updateEditor({
      draft: restoreDraft(definition),
      name,
      savedId: id,
      dirty: false,
      openedId,
    });
    const summary = { id, name, updatedAt, datasetId: definition.pivot.datasetId };
    setReports((current) => {
      const others = current.status === "ready" ? current.value.filter((entry) => entry.id !== id) : [];
      return {
        status: "ready",
        value: [summary, ...others].sort((left, right) =>
          right.updatedAt.localeCompare(left.updatedAt) || left.id.localeCompare(right.id)),
      };
    });
  }

  async function openReport(reportId: string) {
    runner.clear();
    setOpenError(undefined);
    setSaveState({ status: "idle" });
    setOpeningId(reportId);
    const controller = new AbortController();
    const signal = AbortSignal.any([controller.signal, api.signal]);
    openRequest.current = controller;
    try {
      const report = await api.readReport(reportId, signal);
      if (!signal.aborted) {
        setRecovery(undefined);
        applyReport(report, report.id);
      }
    } catch (error) {
      if (!signal.aborted) setOpenError(error instanceof Error ? error.message : "Could not open the report.");
    } finally {
      if (!signal.aborted) {
        openRequest.current = null;
        setOpeningId(undefined);
      }
    }
  }

  async function save(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (!editor) return;
    setSaveState({ status: "saving" });
    try {
      const report = await api.saveReport({
        name: editor.name,
        definition: { formatVersion: 1, pivot: pivotDefinition(editor.draft), display: editor.draft.display },
      }, editor.savedId);
      if (api.signal.aborted) return;
      applyReport(report, editor.openedId);
      setSaveState({ status: "saved" });
    } catch (error) {
      if (api.signal.aborted) return;
      setSaveState({
        status: "error",
        message: error instanceof Error ? error.message : "Could not save the report.",
        details: error instanceof PivotRequestError ? error.details : undefined,
      });
    }
  }

  if (catalog.status === "loading") return <p role="status">Loading datasets…</p>;
  if (catalog.status === "error") return <p className="report-error" role="alert">{catalog.message}</p>;
  if (catalog.value.length === 0) return <>
    {recovery && <p role="status">{recovery.message}</p>}
    <p>This account has no dataset access.</p>
  </>;
  const selected = catalog.value.find(({ id }) => id === editor?.draft.datasetId);
  const busy = openingId !== undefined || saveState.status === "saving";

  return (
    <>
      {recovery && <p role="status">{recovery.message}</p>}
      <div className="dataset-picker">
        <div className="report-pickers">
          <div>
            <label htmlFor="dataset">Dataset</label>
            <select id="dataset" value={editor?.draft.datasetId ?? ""} disabled={busy}
              aria-describedby={selected ? "dataset-grain" : undefined} onChange={({ target }) => newReport(target.value)}>
              <option value="" disabled>Choose a dataset</option>
              {catalog.value.map(({ id, label }) => <option key={id} value={id}>{label}</option>)}
            </select>
            {selected && <p id="dataset-grain" className="status">{selected.grain}</p>}
          </div>
          <label>
            Saved reports
            <select value={openingId ?? editor?.savedId ?? ""} disabled={busy || reports.status !== "ready"} onChange={({ target }) => {
              if (target.value) void openReport(target.value);
              else newReport(editor?.draft.datasetId);
            }}>
              <option value="">New report</option>
              {reports.status === "ready" && reports.value.map(({ id, name }) => <option key={id} value={id}>{name}</option>)}
            </select>
          </label>
        </div>
        {reports.status === "loading" && <p className="status" role="status">Loading saved reports…</p>}
        {reports.status === "error" && <ReportError message={reports.message} />}
        {openingId && <p className="status" role="status">Opening report…</p>}
        {openError && <ReportError message={openError} />}
      </div>
      {editor && (
        <>
          <form className="save-report" onSubmit={(event) => void save(event)} aria-label="Save report">
            <div className="save-report-fields">
              <label>
                Report name
                <input type="text" required value={editor.name} disabled={busy || grid.status === "loading"} onChange={({ target }) => {
                  updateEditor({ ...editor, name: target.value, dirty: true });
                  setSaveState({ status: "idle" });
                }} />
              </label>
              <div className="report-actions">
                <button className="cancel-pivot" type="submit" disabled={busy || grid.status === "loading" || reports.status === "loading"}>
                  {saveState.status === "saving" ? "Saving…" : "Save report"}
                </button>
              </div>
            </div>
            {saveState.status === "error" && <ReportError {...saveState} />}
            {saveState.status === "saved" && <p className="status" role="status">Report saved.</p>}
            {editor.savedId && editor.dirty && <p className="status">Save changes to enable refresh.</p>}
          </form>
          <SelectedDataset key={`${editor.draft.datasetId}:${connectionRevision}`} id={editor.draft.datasetId} api={api} runner={runner} grid={grid}
            recoveredDataset={recovery?.dataset}
            editor={editor} disabled={busy}
            onEdit={(draft) => {
              updateEditor({ ...editor, draft, dirty: true });
              setSaveState({ status: "idle" });
            }}
            onRefresh={() => {
              if (editor.savedId) runner.refresh(editor.savedId, (report) => applyReport(report, editor.openedId));
            }}
          />
        </>
      )}
    </>
  );
}

//
//  ReportWorkspace.tsx
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import { useEffect, useLayoutEffect, useMemo, useRef, useState, type FormEvent } from "react";
import { ReportAccessError, type Dataset, type DatasetSummary, type ReportRevision, type ReportSummary, type SavedReport, type WorkspaceApi } from "../api/client";
import { DatasetBrowser } from "./DatasetBrowser";
import { FieldArrangement } from "./FieldArrangement";
import { createPivotRunner, PivotRequestError } from "./pivotRun";
import { FieldEstimates, type AvailableFieldProfile } from "./FieldEstimates";
import { InputPanel } from "./InputPanel";
import { measureLabel } from "./measureDisplay";
import type { GridLayout, Rollups } from "./pivotGrid";
import { PivotTable } from "./PivotTable";
import { createRefreshQueue } from "./refreshQueue";
import { ReportInspection } from "./ReportInspection";
import { canRestoreDraft, readSessionDrafts, writeSessionDrafts, type SessionDraft } from "./sessionDraft";
import { inputControlId, selectionControlId } from "./selections";
import {
  defaultReportLayout, matchesPivot, newDraft, pivotDefinition, pivotInputs, reportDefinition, restoreDraft,
  type PivotFailure, type PivotGridState, type ReportDraft, type ReportLayout,
} from "./state";

type Runner = ReturnType<typeof createPivotRunner>;
type Resource<T> = { status: "loading" } | { status: "error"; message: string } | { status: "ready"; value: T };
type Editor = SessionDraft & { dirty: boolean; instance: number; repairIssues?: SavedReport["repairIssues"] };
type OpenReport = { editor: Editor; runner: Runner; grid: PivotGridState; dataset?: Dataset };
type SaveState = { status: "idle" | "saving" | "saved" } | { status: "error"; message: string; details?: PivotRequestError["details"] };
type ReportAction = "rename" | "duplicate" | "delete" | "close";

const actionNames = { rename: "Rename report", duplicate: "Duplicate report", delete: "Delete report", close: "Close report" };
const pivotFailureTitles: Record<PivotFailure["kind"], string> = {
  invalid: "Check the report inputs.",
  access: "Report or result access is unavailable.",
  timeout: "The query timed out.",
  connection: "Disconnected from RowFrame.",
  budget: "The pivot exceeds a query limit.",
  busy: "All query slots are in use.",
  query: "The query failed.",
};
const resultTimeFormat = new Intl.DateTimeFormat(undefined, { dateStyle: "medium", timeStyle: "medium" });

function savedRevision({ savedId, savedUpdatedAt }: Editor): ReportRevision | undefined {
  return savedId && savedUpdatedAt ? { id: savedId, updatedAt: savedUpdatedAt } : undefined;
}

function ReportActionDialog({ action, reportName, dirty, pending, error, onClose, onSubmit }: {
  action: ReportAction;
  reportName: string;
  dirty: boolean;
  pending: boolean;
  error?: string;
  onClose: () => void;
  onSubmit: (name: string) => void;
}) {
  const dialog = useRef<HTMLDialogElement>(null);
  const [name, setName] = useState(() => action === "duplicate" ? Array.from(reportName).slice(0, 115).join("") + " copy" : reportName);
  const deleting = action === "delete";
  const closing = action === "close";
  const confirming = deleting || closing;

  useLayoutEffect(() => {
    const element = dialog.current;
    element?.showModal();
    return () => element?.close();
  }, []);

  return (
    <dialog className="report-action-dialog" ref={dialog} aria-labelledby="report-action-heading"
      aria-describedby={confirming ? "report-action-description" : undefined}
      onCancel={(event) => { event.preventDefault(); if (!pending) onClose(); }}>
      <form onSubmit={(event) => { event.preventDefault(); onSubmit(name); }}>
        <h3 id="report-action-heading">{actionNames[action]}</h3>
        {confirming ? <p id="report-action-description">
          {closing ? `Discard unsaved changes to “${reportName}” and close it?` :
            `Permanently delete “${reportName}”?${dirty ? " Unsaved changes to this report will also be discarded." : ""}`}
        </p> : (
          <label>
            New report name
            <input required autoFocus value={name} disabled={pending} onChange={({ target }) => setName(target.value)} />
          </label>
        )}
        {error && <p className="report-error" role="alert">{error}</p>}
        <div className="report-actions">
          <button type="button" className="cancel-pivot" autoFocus={confirming} disabled={pending} onClick={onClose}>Cancel</button>
          <button type="submit" className={deleting ? "delete-report" : "run-pivot"} disabled={pending}>
            {pending ? "Working…" : actionNames[action]}
          </button>
        </div>
      </form>
    </dialog>
  );
}

function ReportError({ title, message, details, draft }: {
  title?: string; message: string; details?: PivotRequestError["details"]; draft?: ReportDraft;
}) {
  return (
    <div className="report-error" role="alert">
      {title && <p><strong>{title}</strong></p>}
      <p>{message}</p>
      {!!details?.length && (
        <ul>
          {details.map(({ path, message }, index) => {
            const control = draft && selectionControlId(path, draft);
            return <li key={index}>{control ? <a href={`#${control}`} onClick={(event) => {
              const target = document.getElementById(control);
              if (target) {
                event.preventDefault();
                const editable = target instanceof HTMLFieldSetElement ? target.querySelector<HTMLElement>("[aria-invalid='true']:not(:disabled)") : null;
                (editable ?? target).focus();
              }
            }}>{message}</a> : <>{message} <code>{path}</code></>}</li>;
          })}
        </ul>
      )}
    </div>
  );
}

function Results({ state, fields, draft, measureLabels, measureRollups, disabled, onLayoutChange }: {
  state: PivotGridState;
  fields: ReadonlyMap<string, { id: string; label: string }>;
  draft: ReportDraft;
  measureLabels: ReadonlyMap<string, { label: string }>;
  measureRollups: ReadonlyMap<string, Rollups>;
  disabled: boolean;
  onLayoutChange: (settings: ReportLayout) => void;
}) {
  const [collapsed, setCollapsed] = useState<{ rows: ReadonlySet<string>; columns: ReadonlySet<string> }>(
    () => ({ rows: new Set(), columns: new Set() }),
  );
  const settings = draft.layout ?? defaultReportLayout;
  const layout = useMemo<GridLayout>(() => {
    const levels = new Map(settings.levels.map((level) => [level.fieldId, level]));
    return {
      rows: { levels, collapsed: collapsed.rows, showTotal: settings.showColumnTotals },
      columns: { levels, collapsed: collapsed.columns, showTotal: settings.showRowTotals },
      showGrandTotal: settings.showGrandTotal,
    };
  }, [collapsed, settings]);

  function changeLayout(next: GridLayout) {
    if (next.rows.collapsed !== collapsed.rows || next.columns.collapsed !== collapsed.columns) {
      setCollapsed({ rows: next.rows.collapsed, columns: next.columns.collapsed });
    }
    if (next.rows.levels === layout.rows.levels && next.columns.levels === layout.columns.levels &&
        next.rows.showTotal === layout.rows.showTotal && next.columns.showTotal === layout.columns.showTotal &&
        next.showGrandTotal === layout.showGrandTotal) return;
    const levels = (["rows", "columns"] as const).flatMap((axis) => draft[axis].flatMap((fieldId) => {
      const level = next[axis].levels.get(fieldId);
      return level ? [{ ...level, fieldId }] : [];
    }));
    onLayoutChange({
      levels, showRowTotals: next.columns.showTotal, showColumnTotals: next.rows.showTotal, showGrandTotal: next.showGrandTotal,
    });
  }

  const { snapshot } = state;
  const stale = !!snapshot && !matchesPivot(draft, snapshot.definition);
  const axisFields = (ids: readonly string[]) => ids.map((id) => fields.get(id) ?? { id, label: id });

  return <>
    {state.status === "idle" && <p className="status">Run the report to see results.</p>}
    {state.status === "queued" && <p className="status" role="status">Refresh queued.</p>}
    {state.status === "checking" && <p className="status" role="status">Checking access to the previous result…</p>}
    {state.status === "loading" && <p className="status" role="status">
      {state.operation === "refresh" ? "Refreshing saved report…" : "Running pivot…"}
    </p>}
    {state.status === "cancelled" && <p className="status" role="status">Pivot cancelled.</p>}
    {state.status === "error" && <ReportError title={pivotFailureTitles[state.kind]} message={state.message}
      details={state.details} draft={!state.definition || matchesPivot(draft, state.definition) ? draft : undefined} />}
    {snapshot && <>
      <p className="status" role="status">
        Last successful refresh <time dateTime={snapshot.completedAt}>{resultTimeFormat.format(new Date(snapshot.completedAt))}</time>.
        {stale && " Results are out of date. Run the report to apply your changes."}
        {!stale && state.status === "error" && " Showing the previous result."}
      </p>
      <PivotTable result={snapshot.result} rowFields={axisFields(snapshot.definition.rows)} columnFields={axisFields(snapshot.definition.columns)}
        display={draft.display} measureLabels={measureLabels} measureRollups={measureRollups} layout={layout}
        layoutDisabled={disabled || stale} onLayoutChange={changeLayout} />
    </>}
  </>;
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
          Exclude zeros
        </label>
      </fieldset>
    </details>
  );
}

function ReportBuilder({ dataset, api, editor, grid, disabled, saveDetails, onEdit, onRun, onRefresh, onCancel }: {
  dataset: Dataset;
  api: WorkspaceApi;
  editor: Editor;
  grid: PivotGridState;
  disabled: boolean;
  saveDetails?: PivotRequestError["details"];
  onEdit: (draft: ReportDraft) => void;
  onRun: Runner["run"];
  onRefresh: () => void;
  onCancel: () => void;
}) {
  const { draft, savedId, dirty, repairIssues } = editor;
  const [validation, setValidation] = useState<string>();
  const [showRequired, setShowRequired] = useState(false);
  const missingInputs = useMemo(() => dataset.inputs.filter(({ id, required }) => required &&
    !draft.inputs.some(({ inputId }) => inputId === id)), [dataset.inputs, draft.inputs]);
  const profileInputs = useMemo(() => {
    if (missingInputs.length) return undefined;
    try {
      return pivotInputs(draft.inputs);
    } catch {
      return undefined;
    }
  }, [missingInputs, draft.inputs]);
  const errors = new Map<string, string>();
  const currentFailure = grid.status === "error" && (!grid.definition || matchesPivot(draft, grid.definition)) ? grid : undefined;
  const details = [...(currentFailure?.details ?? []), ...(saveDetails ?? [])];
  for (const { path, message } of details) {
    const id = selectionControlId(path, draft);
    if (id) errors.set(id, message);
  }
  if (showRequired || errors.has("report-inputs")) {
    for (const { id } of missingInputs) errors.set(inputControlId(id), "Apply a selection for this required input.");
  }
  const inputScope = JSON.stringify([dataset.id, dataset.revision, profileInputs]);
  const [estimates, setEstimates] = useState<{ inputScope: string; profile: AvailableFieldProfile }>();
  const profile = estimates?.inputScope === inputScope ? estimates.profile : undefined;
  const profiledFields = new Map(profile?.fields.map((field) => [field.fieldId, field]));
  const rank = (id: string) => profiledFields.get(id)?.sampledDistinctCount ?? Number.MAX_SAFE_INTEGER;
  const isWide = (id: string) => !!profile && (profiledFields.get(id)?.estimatedColumns ?? 0) > profile.detailColumnLimit;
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
  const measureRollups = useMemo(() => new Map(dataset.measures.map(({ id, validRollups }) => [id, validRollups])), [dataset.measures]);
  const dimensions = [...dataset.fields].sort((left, right) => rank(left.id) - rank(right.id))
    .map((field) => ({ ...field, suggested: nativeFields && !candidateAmounts.has(field.id) }));

  function run() {
    if (repairIssues) return;
    if (missingInputs.length) {
      setShowRequired(true);
      setValidation("Apply the required report inputs before running.");
      document.getElementById(inputControlId(missingInputs[0].id))?.focus();
      return;
    }
    try {
      const definition = pivotDefinition(draft);
      setValidation(undefined);
      onRun(definition, savedId);
    } catch (error) {
      setValidation(error instanceof Error ? error.message : "Check the report definition.");
    }
  }

  function edit(next: ReportDraft) {
    setValidation(undefined);
    onEdit(next);
  }

  function refresh() {
    setValidation(undefined);
    onRefresh();
  }

  return (
    <>
      {savedId && <ReportInspection dataset={dataset} draft={draft} issues={repairIssues} disabled={disabled}
        onEdit={edit} />}
      <form className="report-builder" noValidate onSubmit={(event) => { event.preventDefault(); run(); }} aria-labelledby="builder-heading">
        <h3 id="builder-heading">Report builder</h3>
        <InputPanel dataset={dataset} api={api} inputs={draft.inputs} disabled={disabled} errors={errors}
          onChange={(inputs) => edit({ ...draft, inputs })} />
        <FieldArrangement dataset={dataset} api={api} inputs={profileInputs} inputScope={inputScope} draft={draft}
          fields={dimensions} measures={measures} isWide={isWide} budget={currentFailure?.budget}
          disabled={disabled} errors={errors} onEdit={edit} />
        {draft.columns.some(isWide) && (
          <p className="status" role="status">The sample preview shows a wide column field. Filter it or move it to Rows.</p>
        )}
        <div className="builder-options">
          <FieldEstimates key={`estimates:${inputScope}`} dataset={dataset} inputs={profileInputs} api={api} disabled={disabled}
            onProfile={(profile) => setEstimates(profile ? { inputScope, profile } : undefined)} />
          <DisplaySettings display={draft.display} disabled={disabled} onChange={(display) => onEdit({ ...draft, display })} />
        </div>
        {validation && <p className="report-error" role="alert">{validation}</p>}
        <div className="report-actions">
          <button type="submit" className="run-pivot" disabled={disabled || !!repairIssues}>Run pivot</button>
          {savedId && (
            <button type="button" className="cancel-pivot" disabled={disabled || dirty || !!repairIssues || grid.status === "queued" ||
              grid.status === "loading"} onClick={refresh}>
              Refresh saved report
            </button>
          )}
          <button type="button" className="cancel-pivot" disabled={grid.status !== "loading" && grid.status !== "queued"}
            onClick={onCancel}>Cancel</button>
          {grid.status === "error" && !currentFailure?.budget && <button type="button" className="cancel-pivot" disabled={disabled || !!repairIssues}
            onClick={grid.operation === "refresh" && savedId && !dirty ? refresh : run}>Retry</button>}
        </div>
      </form>
      <section className="pivot-results" aria-labelledby="results-heading">
        <h3 id="results-heading">Pivot results</h3>
        <Results
          state={grid}
          fields={fieldOptions}
          draft={draft}
          measureLabels={measureOptions}
          measureRollups={measureRollups}
          disabled={disabled}
          onLayoutChange={(layout) => onEdit({ ...draft, layout })}
        />
      </section>
    </>
  );
}

function CatalogFields({ dataset, canRun = false }: { dataset: Dataset; canRun?: boolean }) {
  const columns = [
    ...dataset.fields.flatMap(({ id, joined, label, sourceColumn }) =>
      sourceColumn ? [{ ...sourceColumn, id, label, joined, supported: true }] : []),
    ...(dataset.unsupportedColumns ?? []).map((column) => ({ ...column, id: `unsupported.${column.position}`,
      label: column.name, joined: undefined, supported: false })),
  ].sort((left, right) => Number(!!left.joined) - Number(!!right.joined) || left.position - right.position);
  const fields = <>
    {dataset.description && <p>{dataset.description}</p>}
    <div className="dataset-column-scroll">
      <table className="dataset-columns">
        <thead>
          <tr><th scope="col">Name</th><th scope="col">Database type</th><th scope="col">Nullable in source</th><th scope="col">Description</th></tr>
        </thead>
        <tbody>
          {columns.map((column) => <tr key={column.id}>
            <th scope="row">{column.label}{column.joined
              ? <small>{column.joined.source.schema}.{column.joined.source.name}.{column.name}</small>
              : column.label !== column.name && <small>{column.name}</small>}</th>
            <td>{column.dataType}{!column.supported && <small>Unsupported field type</small>}</td>
            <td>{column.nullable ? "Yes" : "No"}</td>
            <td>{column.description}</td>
          </tr>)}
        </tbody>
      </table>
    </div>
    {!canRun && dataset.kind === "curated" && <>
      {dataset.measures.length > 0 && <>
        <h4>Shared measures</h4>
        <ul>{dataset.measures.map((measure) => <li key={measure.id}>
          {measureLabel(measure, true)} ({measure.unit})
        </li>)}</ul>
      </>}
      {dataset.inputs.length > 0 && <>
        <h4>Report inputs</h4>
        <ul>{dataset.inputs.map((input) => <li key={input.id}>{input.label} ({input.valueType}
          {input.kind === "range" ? " range" : ""}{input.required ? ", required" : ""})</li>)}</ul>
      </>}
    </>}
  </>;
  return canRun ? <details><summary>Source fields</summary>{fields}</details>
    : <section aria-labelledby="catalog-fields-heading">
      <h4 id="catalog-fields-heading">Source fields</h4>
      {fields}
    </section>;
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

  const dataset = recoveredDataset ?? (state.status === "ready" ? state.value : undefined);
  if (!dataset) {
    return state.status === "error" ? <p className="report-error" role="alert">{state.message}</p>
      : <p role="status">Loading dataset fields…</p>;
  }
  if (dataset.metadataOnly) return <CatalogFields dataset={dataset} />;
  return <>
    {dataset.unsupportedColumns !== undefined && <CatalogFields dataset={dataset} canRun />}
    <ReportBuilder key={builder.editor.instance} dataset={dataset} api={api} {...builder} />
  </>;
}

function canRefresh({ editor, grid }: OpenReport) {
  return !!editor.savedId && !editor.dirty && !editor.repairIssues && grid.status !== "loading";
}

function OpenReports({ reports, datasets, unavailableIds, isRefreshable, activeInstance, queued, disabled, onOpen, onRefreshAll, onCancel }: {
  reports: readonly OpenReport[];
  datasets?: readonly DatasetSummary[];
  unavailableIds: ReadonlySet<string>;
  isRefreshable: (report: OpenReport) => boolean;
  activeInstance?: number;
  queued: ReadonlySet<number>;
  disabled: boolean;
  onOpen: (instance: number, opener: HTMLButtonElement) => void;
  onRefreshAll: () => void;
  onCancel: (instance: number) => void;
}) {
  return <nav className="open-reports" aria-labelledby="open-reports-heading">
    <div className="open-reports-header">
      <h3 id="open-reports-heading">Open reports</h3>
      <button type="button" className="cancel-pivot" disabled={disabled || !reports.some((report) =>
        isRefreshable(report) && !queued.has(report.editor.instance))} onClick={onRefreshAll}>Refresh all</button>
    </div>
    <ul>
      {reports.map(({ editor, grid, dataset }) => {
        const { instance, draft, dirty } = editor;
        const name = editor.name.trim() || dataset?.label || datasets?.find(({ id }) => id === draft.datasetId)?.label || "Untitled report";
        const waiting = queued.has(instance);
        const cancellable = waiting || grid.status === "loading";
        const cancelLabel = waiting || (grid.status === "loading" && grid.operation === "refresh") ? "Cancel refresh" : "Cancel run";
        let status;
        if (editor.savedId && unavailableIds.has(editor.savedId)) status = "Source unavailable";
        else if (waiting) status = "Queued";
        else if (grid.status === "checking") status = "Checking access";
        else if (grid.status === "loading") status = grid.operation === "refresh" ? "Refreshing" : "Running";
        else if (grid.status === "ready") status = "Succeeded";
        else if (grid.status === "cancelled") status = "Cancelled";
        else if (grid.status === "error") status = pivotFailureTitles[grid.kind];
        return <li key={instance}>
          <div>
            <button className="cancel-pivot" type="button" aria-current={activeInstance === instance ? "true" : undefined}
              disabled={disabled} onClick={(event) => onOpen(instance, event.currentTarget)}>{name}</button>
            {dirty && <span className="open-report-dirty">Unsaved changes</span>}
          </div>
          <div className="open-report-status">
            <span role="status">{status}
              {grid.snapshot && <> <time dateTime={grid.snapshot.completedAt}
                aria-label={"Last successful refresh " + resultTimeFormat.format(new Date(grid.snapshot.completedAt))}>
                {resultTimeFormat.format(new Date(grid.snapshot.completedAt))}
              </time></>}
            </span>
            {cancellable && <button type="button" className="cancel-pivot" aria-label={cancelLabel + " for " + name}
              onClick={() => onCancel(instance)}>{cancelLabel}</button>}
          </div>
        </li>;
      })}
    </ul>
  </nav>;
}

export function ReportWorkspace({ api, draftScope, connectionRevision }: {
  api: WorkspaceApi;
  draftScope: string;
  connectionRevision: number;
}) {
  const [catalog, setCatalog] = useState<Resource<DatasetSummary[]>>({ status: "loading" });
  const [reports, setReports] = useState<Resource<ReportSummary[]>>({ status: "loading" });
  const [openReports, setOpenReportsState] = useState<readonly OpenReport[]>([]);
  const currentReports = useRef(openReports);
  const editorInstance = useRef(0);
  const [activeInstance, setActiveInstanceState] = useState<number>();
  const currentInstance = useRef<number>(undefined);
  const [browsing, setBrowsing] = useState(true);
  const previousView = useRef<{ browsing: boolean; activeInstance?: number }>({ browsing: true });
  const browserOpener = useRef<HTMLElement | null>(null);
  const searchInput = useRef<HTMLInputElement>(null);
  const reportHeading = useRef<HTMLHeadingElement>(null);
  const [openingId, setOpeningId] = useState<string>();
  const [openError, setOpenError] = useState<string>();
  const [saveState, setSaveState] = useState<SaveState>({ status: "idle" });
  const [action, setAction] = useState<{ kind: ReportAction; pending?: boolean; error?: string }>();
  const [actionMessage, setActionMessage] = useState("");
  const [recoveryMessage, setRecoveryMessage] = useState<string>();
  const openRequest = useRef<AbortController | null>(null);
  const [queued, setQueued] = useState<ReadonlySet<number>>(() => new Set());
  const [queue] = useState(() => createRefreshQueue(refreshOpenReport, setQueued));

  useLayoutEffect(() => {
    const before = previousView.current;
    previousView.current = { browsing, activeInstance };
    if (browsing && !before.browsing) {
      const opener = browserOpener.current;
      opener?.focus();
      if (!opener || document.activeElement !== opener) searchInput.current?.focus();
    } else if (!browsing && (before.browsing || activeInstance !== before.activeInstance)) {
      const report = currentReports.current.find(({ editor }) => editor.instance === activeInstance);
      report?.runner.recheckAccess(report.editor.savedId);
      reportHeading.current?.focus();
    }
  }, [browsing, activeInstance]);

  useEffect(() => {
    function stop() {
      queue.clear();
      for (const { runner } of currentReports.current) runner.dispose();
      openRequest.current?.abort();
    }
    api.signal.addEventListener("abort", stop, { once: true });
    return () => {
      api.signal.removeEventListener("abort", stop);
      stop();
    };
  }, [api, queue]);

  useEffect(() => {
    if (connectionRevision !== 0) {
      queue.clear();
      for (const { runner } of currentReports.current) runner.clear();
      setOpenReports(currentReports.current.map((report) => ({ ...report, dataset: undefined })));
      openRequest.current?.abort();
      openRequest.current = null;
      setOpeningId(undefined);
      setOpenError(undefined);
      setSaveState({ status: "idle" });
      setAction(undefined);
      setActionMessage("");
      setRecoveryMessage(undefined);
      setCatalog({ status: "loading" });
      setReports({ status: "loading" });
    }
    const controller = new AbortController();
    const signal = AbortSignal.any([controller.signal, api.signal]);
    const pending = connectionRevision === 0 ? readSessionDrafts(draftScope) : undefined;
    const reports = api.listReports(signal);
    void reports.then(
      (value) => { if (!signal.aborted) setReports({ status: "ready", value }); },
      (error: Error) => { if (!signal.aborted) setReports({ status: "error", message: error.message }); },
    );

    async function restorePending(available: DatasetSummary[]) {
      if (!pending) return;
      const datasets = new Map<string, Dataset>();
      const restored: OpenReport[] = [];
      let restoredActive: number | undefined;
      let restoredAsNew = false;

      for (const [index, draft] of pending.drafts.entries()) {
        const datasetId = draft.draft.datasetId;
        if (signal.aborted) return;
        if (!available.some(({ id }) => id === datasetId)) continue;
        try {
          const dataset = datasets.get(datasetId) ?? await api.readDataset(datasetId, signal);
          datasets.set(datasetId, dataset);
          if (!canRestoreDraft(draft.draft, dataset)) continue;

          const { savedId, savedUpdatedAt } = draft;
          let savedReport: SavedReport | undefined;
          if (savedId && savedUpdatedAt) {
            try {
              savedReport = await api.readReport(savedId, signal);
            } catch (error) {
              if (!(error instanceof ReportAccessError) || error.code !== "report_not_found") throw error;
            }
          }
          if (signal.aborted) return;
          const canUpdate = savedReport?.definition.pivot.datasetId === datasetId;
          const report = createOpenReport({
            ...draft, dirty: true, savedId: canUpdate ? savedId : undefined,
            savedUpdatedAt: canUpdate ? savedUpdatedAt : undefined, repairIssues: canUpdate ? savedReport?.repairIssues : undefined,
          }, dataset);
          if (index === pending.active) restoredActive = report.editor.instance;
          if (savedId && !canUpdate) restoredAsNew = true;
          restored.push(report);
        } catch (error) {
          if (!(error instanceof ReportAccessError)) throw error;
        }
      }
      if (signal.aborted) return;
      setOpenReports(restored);
      setActiveInstance(restoredActive ?? restored[0]?.editor.instance);
      if (restored.length) setBrowsing(false);
      setRecoveryMessage(
        restored.length > 1 ? "Unsaved drafts restored." :
        restored.length === 1 ? (restoredAsNew ? "Unsaved draft restored as a new report." : "Unsaved draft restored.") :
        "The draft could not be restored because its dataset or fields are unavailable.",
      );
    }

    void api.listDatasets(signal).then(async (value) => {
      if (signal.aborted) return;
      await restorePending(value);
      if (!signal.aborted) setCatalog({ status: "ready", value });
    }).catch((error: Error) => {
      if (!signal.aborted) setCatalog({ status: "error", message: error.message });
    });
    return () => controller.abort();
  }, [api, draftScope, connectionRevision, queue]);

  function setOpenReports(next: readonly OpenReport[]) {
    currentReports.current = next;
    setOpenReportsState(next);
  }

  function updateReport(instance: number, change: (report: OpenReport) => OpenReport) {
    if (api.signal.aborted) return;
    const existing = currentReports.current;
    if (existing.some(({ editor }) => editor.instance === instance)) {
      setOpenReports(existing.map((report) => report.editor.instance === instance ? change(report) : report));
    }
  }

  function persistDrafts() {
    const drafts = currentReports.current.map(({ editor }) => editor).filter(({ dirty }) => dirty);
    writeSessionDrafts(draftScope, drafts, drafts.findIndex(({ instance }) => instance === currentInstance.current));
  }

  function setActiveInstance(instance?: number) {
    currentInstance.current = instance;
    setActiveInstanceState(instance);
    persistDrafts();
  }

  function createOpenReport(draft: Omit<Editor, "instance">, dataset?: Dataset): OpenReport {
    const instance = ++editorInstance.current;
    const runner = createPivotRunner(api.pivotTransport(crypto.randomUUID()), (grid) => {
      updateReport(instance, (report) => ({ ...report, grid }));
    });
    return { editor: { ...draft, instance }, runner, dataset, grid: { status: "idle" } };
  }

  function updateEditor(next: Editor, dataset?: Dataset) {
    if (api.signal.aborted) return;
    if (next.dirty) queue.cancel(next.instance);
    updateReport(next.instance, (report) => ({
      ...report, editor: next, dataset: dataset ?? (report.dataset?.id === next.draft.datasetId ? report.dataset : undefined),
    }));
    persistDrafts();
  }

  function showReport(instance: number, opener?: HTMLElement) {
    if (opener) browserOpener.current = opener;
    if (instance !== currentInstance.current) setSaveState({ status: "idle" });
    setActiveInstance(instance);
    setOpenError(undefined);
    setActionMessage("");
    setBrowsing(false);
  }

  function newReport(datasetId: string, opener?: HTMLElement) {
    const report = createOpenReport({ draft: newDraft(datasetId), name: "", dirty: false });
    setOpenReports([...currentReports.current, report]);
    setRecoveryMessage(undefined);
    showReport(report.editor.instance, opener);
  }

  function openDataset(datasetId: string, opener: HTMLButtonElement) {
    if (editor?.draft.datasetId === datasetId) showReport(editor.instance, opener);
    else newReport(datasetId, opener);
  }

  function rememberReport(report: SavedReport) {
    const { id, name, updatedAt, definition } = report;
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

  function applyReport(report: SavedReport, instance?: number, dataset?: Dataset) {
    const next = {
      draft: restoreDraft(report.definition),
      name: report.name,
      savedId: report.id,
      savedUpdatedAt: report.updatedAt,
      repairIssues: report.repairIssues,
      dirty: false,
    };
    if (instance === undefined) {
      const opened = createOpenReport(next, dataset);
      setOpenReports([...currentReports.current, opened]);
      instance = opened.editor.instance;
    } else {
      updateEditor({ ...next, instance }, dataset);
    }
    rememberReport(report);
    return instance;
  }

  function removeOpenReport(instance: number) {
    const existing = currentReports.current;
    const index = existing.findIndex(({ editor }) => editor.instance === instance);
    if (index < 0) return;
    queue.cancel(instance);
    existing[index].runner.dispose();
    const remaining = existing.filter(({ editor }) => editor.instance !== instance);
    setOpenReports(remaining);
    if (instance === currentInstance.current) {
      setActiveInstance(remaining[Math.min(index, remaining.length - 1)]?.editor.instance);
      if (!remaining.length) setBrowsing(true);
    } else {
      persistDrafts();
    }
  }

  function reportUnavailable(reportId: string, error: ReportAccessError) {
    setReports((current) => {
      if (current.status !== "ready") return current;
      const value = error.code === "dataset_source_inactive"
        ? current.value.map((report) => report.id === reportId ? { ...report, sourceUnavailable: true } : report)
        : current.value.filter(({ id }) => id !== reportId);
      return { status: "ready", value };
    });
    const unavailable = currentReports.current.find(({ editor }) => editor.savedId === reportId);
    if (unavailable) removeOpenReport(unavailable.editor.instance);
    setBrowsing(true);
    setOpenError(error.message);
  }

  function cancelReport(instance: number) {
    const report = currentReports.current.find(({ editor }) => editor.instance === instance);
    if (!report) return;
    if (queue.cancel(instance) || report.grid.status === "loading") report.runner.cancel(report.editor.savedId);
  }

  async function refreshOpenReport(instance: number) {
    if (api.signal.aborted) return;
    const report = currentReports.current.find(({ editor }) => editor.instance === instance);
    if (!report?.editor.savedId || !canRefresh(report)) return;
    await report.runner.refresh(report.editor.savedId, (saved) => {
      if (api.signal.aborted) return;
      const current = currentReports.current.find(({ editor }) => editor.instance === instance);
      if (current?.editor === report.editor) applyReport(saved, instance);
    }, pivotDefinition(report.editor.draft));
  }

  async function openReport(reportId: string, opener: HTMLSelectElement) {
    const existing = currentReports.current.find(({ editor }) => editor.savedId === reportId);
    if (existing?.editor.dirty) {
      showReport(existing.editor.instance, opener);
      return;
    }

    setOpenError(undefined);
    setSaveState({ status: "idle" });
    setActionMessage("");
    setOpeningId(reportId);
    const controller = new AbortController();
    const signal = AbortSignal.any([controller.signal, api.signal]);
    openRequest.current = controller;
    try {
      const report = await api.readReport(reportId, signal);
      const dataset = await api.readDataset(report.definition.pivot.datasetId, signal);
      if (signal.aborted) return;
      const current = existing && currentReports.current.find(({ editor }) => editor.instance === existing.editor.instance);
      const instance = current && (current.editor !== existing?.editor || current.grid.status === "loading") ? current.editor.instance :
        applyReport(report, current?.editor.instance, dataset);
      showReport(instance, opener);
    } catch (error) {
      if (!signal.aborted) {
        if (error instanceof ReportAccessError) reportUnavailable(reportId, error);
        else setOpenError(error instanceof Error ? error.message : "Could not open the report.");
      }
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
    setActionMessage("");
    try {
      const current = savedRevision(editor);
      if (editor.savedId && !current) throw new Error("Reopen the saved report before changing it.");
      const report = await api.saveReport({
        name: editor.name,
        definition: reportDefinition(editor.draft),
      }, current);
      if (api.signal.aborted) return;
      applyReport(report, editor.instance);
      setSaveState({ status: "saved" });
    } catch (error) {
      if (api.signal.aborted) return;
      if (editor.savedId && error instanceof ReportAccessError) {
        reportUnavailable(editor.savedId, error);
        setSaveState({ status: "idle" });
        return;
      }
      setSaveState({
        status: "error",
        message: error instanceof Error ? error.message : "Could not save the report.",
        details: error instanceof PivotRequestError ? error.details : undefined,
      });
    }
  }

  async function performAction(name: string) {
    if (!action || action.pending || !editor) return;
    const kind = action.kind;
    if (kind === "close") {
      removeOpenReport(editor.instance);
      setSaveState({ status: "idle" });
      setAction(undefined);
      return;
    }
    const current = savedRevision(editor);
    if (!current) return;
    setAction({ kind, pending: true });
    setSaveState({ status: "idle" });
    setActionMessage("");
    try {
      if (kind === "delete") {
        await api.deleteReport(current);
        if (api.signal.aborted) return;
        removeOpenReport(editor.instance);
        setReports((list) => list.status === "ready" ? { status: "ready", value: list.value.filter(({ id }) => id !== current.id) } : list);
        setActionMessage("Report deleted.");
      } else {
        const report = kind === "rename" ? await api.renameReport(current, name) : await api.duplicateReport(current, name);
        if (api.signal.aborted) return;
        if (editor.dirty) {
          rememberReport(report);
          if (kind === "rename") updateEditor({ ...editor, name: report.name, savedUpdatedAt: report.updatedAt });
        } else {
          const instance = applyReport(report, kind === "duplicate" ? undefined : editor.instance, openReportEntry?.dataset);
          if (kind === "duplicate") showReport(instance);
        }
        setActionMessage(kind === "rename" ? "Report renamed." : "Report duplicated.");
      }
      setAction(undefined);
    } catch (error) {
      if (api.signal.aborted) return;
      if (error instanceof ReportAccessError) {
        setAction(undefined);
        reportUnavailable(current.id, error);
      } else {
        setAction({ kind, error: error instanceof Error ? error.message : "Could not change the report." });
      }
    }
  }

  const datasets = catalog.status === "ready" ? catalog.value : undefined;
  const hasDatasets = !!datasets?.length;
  const openReportEntry = openReports.find(({ editor }) => editor.instance === activeInstance);
  const editor = openReportEntry?.editor;
  const openedDataset = openReportEntry?.dataset;
  const summaries = reports.status === "ready" ? reports.value : [];
  const unavailableIds = new Set(summaries.filter(({ sourceUnavailable }) => sourceUnavailable).map(({ id }) => id));
  const sourceUnavailable = !!editor?.savedId && unavailableIds.has(editor.savedId);
  const selected = sourceUnavailable ? undefined : openedDataset ?? datasets?.find(({ id }) => id === editor?.draft.datasetId);
  const savedName = summaries.find(({ id }) => id === editor?.savedId)?.name;
  function isRefreshable(report: OpenReport) {
    return reports.status === "ready" && canRefresh(report) && !unavailableIds.has(report.editor.savedId ?? "");
  }
  const busy = openingId !== undefined || saveState.status === "saving" || !!action?.pending;
  const grid: PivotGridState | undefined = openReportEntry && (queued.has(openReportEntry.editor.instance)
    ? { status: "queued", snapshot: openReportEntry.grid.snapshot } : openReportEntry.grid);
  const queryPending = grid?.status === "loading" || grid?.status === "queued";

  return (
    <>
      {recoveryMessage && <p role="status">{recoveryMessage}</p>}
      {actionMessage && <p className="status" role="status">{actionMessage}</p>}
      {!!openReports.length && <OpenReports reports={openReports} datasets={datasets} activeInstance={browsing ? undefined : activeInstance}
        disabled={busy || !!action} queued={queued} unavailableIds={unavailableIds} isRefreshable={isRefreshable}
        onOpen={showReport} onCancel={cancelReport}
        onRefreshAll={() => queue.enqueue(currentReports.current.filter(isRefreshable).map(({ editor }) => editor.instance))} />}
      <section className="dataset-browser" aria-labelledby="datasets-heading" hidden={!browsing}>
        <h3 id="datasets-heading">Datasets</h3>
        {(hasDatasets || (reports.status === "ready" && reports.value.length > 0)) && (
          <div className="report-pickers">
            <label>
              Saved reports
              <select value={openingId ?? ""} disabled={busy || reports.status !== "ready"} onChange={({ currentTarget }) => {
                if (currentTarget.value) void openReport(currentTarget.value, currentTarget);
              }}>
                <option value="">Choose a saved report</option>
                {reports.status === "ready" && reports.value.map(({ id, name, sourceUnavailable }) =>
                  <option key={id} value={id}>{name}{sourceUnavailable ? " (source unavailable)" : ""}</option>)}
              </select>
            </label>
            {editor && selected && <div className="report-actions">
              <button type="button" className="cancel-pivot" disabled={busy} onClick={(event) => showReport(editor.instance, event.currentTarget)}>
                {selected.metadataOnly ? "Return to dataset" : "Resume report"}
              </button>
            </div>}
          </div>
        )}
        {hasDatasets && reports.status === "loading" && <p className="status" role="status">Loading saved reports…</p>}
        {hasDatasets && reports.status === "error" && <ReportError message={reports.message} />}
        {openingId && <p className="status" role="status">Opening report…</p>}
        {openError && <ReportError message={openError} />}
        <DatasetBrowser datasets={datasets} searchRef={searchInput} disabled={busy} onOpen={openDataset} />
        {catalog.status === "loading" && <p className="status" role="status">Loading datasets…</p>}
        {catalog.status === "error" && <ReportError message={catalog.message} />}
      </section>
      {openReportEntry && editor && grid && <section className="report-editor" aria-labelledby="report-heading" hidden={browsing}>
        <h3 id="report-heading" ref={reportHeading} tabIndex={-1}>{selected?.label ?? "Report"}</h3>
        {selected && <p className="status">{selected.grain}</p>}
        <div className="report-actions report-navigation">
          <button type="button" className="cancel-pivot" disabled={busy} onClick={() => setBrowsing(true)}>Browse datasets</button>
          {selected && (editor.dirty || editor.savedId) && <button type="button" className="cancel-pivot" disabled={busy}
            onClick={() => newReport(selected.id)}>New report</button>}
          <button type="button" className="cancel-pivot" disabled={busy} onClick={() => {
            if (editor.dirty) setAction({ kind: "close" });
            else {
              removeOpenReport(editor.instance);
              setSaveState({ status: "idle" });
            }
          }}>{selected?.metadataOnly ? "Close dataset" : "Close report"}</button>
          {!sourceUnavailable && savedRevision(editor) && !editor.repairIssues && (["rename", "duplicate", "delete"] as const).map((kind) => (
            <button key={kind} type="button" className="cancel-pivot" disabled={busy || queryPending}
              onClick={() => setAction({ kind })}>{actionNames[kind]}</button>
          ))}
        </div>
        {action && <ReportActionDialog key={action.kind} action={action.kind} reportName={savedName ?? (editor.name || selected?.label || "Untitled report")}
          dirty={editor.dirty} pending={!!action.pending} error={action.error}
          onClose={() => setAction(undefined)} onSubmit={(name) => void performAction(name)} />}
        {catalog.status === "loading" && <p role="status">Loading datasets…</p>}
        {catalog.status === "error" && <ReportError message={catalog.message} />}
        {sourceUnavailable && <ReportError message="This report’s source is unavailable on the active connection. Restore its original connection to open or refresh it." />}
        {!sourceUnavailable && datasets && !selected && <ReportError message="This report’s dataset is unavailable in this workspace." />}
        {selected && <>
          {!selected.metadataOnly && <form className="save-report" onSubmit={(event) => void save(event)} aria-label="Save report">
            <div className="save-report-fields">
              <label>
                Report name
                <input type="text" required value={editor.name} disabled={busy || grid.status === "loading"} onChange={({ target }) => {
                  updateEditor({ ...editor, name: target.value, dirty: true });
                  setSaveState({ status: "idle" });
                }} />
              </label>
              <div className="report-actions">
                <button className="cancel-pivot" type="submit" disabled={busy || queryPending || reports.status === "loading"}>
                  {saveState.status === "saving" ? "Saving…" : "Save report"}
                </button>
              </div>
            </div>
            {saveState.status === "error" && <ReportError {...saveState} draft={editor.draft} />}
            {saveState.status === "saved" && <p className="status" role="status">Report saved.</p>}
            {editor.savedId && editor.dirty && <p className="status">Save changes to enable refresh.</p>}
          </form>}
          <SelectedDataset key={editor.instance + ":" + editor.draft.datasetId + ":" + connectionRevision}
            id={editor.draft.datasetId} api={api} grid={grid} recoveredDataset={openedDataset}
            editor={editor} disabled={busy} saveDetails={saveState.status === "error" ? saveState.details : undefined}
            onEdit={(draft) => {
              updateEditor({ ...editor, draft, dirty: true });
              setSaveState({ status: "idle" });
            }}
            onRun={(definition, reportId) => {
              queue.cancel(editor.instance);
              openReportEntry.runner.run(definition, reportId);
            }}
            onRefresh={() => queue.enqueue([editor.instance])}
            onCancel={() => cancelReport(editor.instance)}
          />
        </>}
      </section>}
    </>
  );
}

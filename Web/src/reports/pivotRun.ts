//
//  pivotRun.ts
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import type { components } from "../api/v1.generated";
import type { PivotFailure, PivotGridState, PivotOperation, PivotSnapshot } from "./state";

type Schemas = components["schemas"];
type PivotDefinition = Schemas["PivotDefinition"];
type SavedReport = Schemas["SavedReport"];
type ErrorDetails = Schemas["ApiError"]["details"];
type Outcome = PivotFailure | { status: "cancelled" };

export class PivotRequestError extends Error {
  readonly details?: ErrorDetails;
  readonly code?: string;
  readonly budget?: Schemas["PivotBudgetFailure"];

  constructor(message: string, details?: ErrorDetails, code?: string, budget?: Schemas["PivotBudgetFailure"]) {
    super(message);
    this.details = details;
    this.code = code;
    this.budget = budget;
  }
}

export interface PivotTransport {
  start(definition: PivotDefinition): Promise<Schemas["PivotAccepted"]>;
  refresh(reportId: string): Promise<Schemas["ReportRefreshAccepted"]>;
  confirmReport(reportId: string, signal: AbortSignal): Promise<void>;
  read(queryId: string, signal: AbortSignal): Promise<Schemas["PivotQuery"]>;
  cancel(queryId: string): Promise<void>;
}

interface Run {
  operation: PivotOperation;
  reportId?: string;
  definition?: PivotDefinition;
  onReport?: (report: SavedReport) => void;
  poll: AbortController;
  queryId?: string;
  cancelledAt?: number;
}

interface Receipt {
  queryId: string;
  definition: PivotDefinition;
  report?: SavedReport;
}

function failureKind(code?: string): PivotFailure["kind"] {
  switch (code) {
    case "invalid_pivot":
    case "currency_policy_required":
    case "currency_scope_required":
      return "invalid";
    case "report_forbidden":
    case "report_not_found":
    case "dataset_forbidden":
    case "dataset_not_found":
    case "dataset_definition_changed":
    case "dataset_source_changed":
    case "dataset_source_unavailable":
    case "filter_forbidden":
    case "input_forbidden":
    case "profile_changed":
    case "query_not_found":
    case "row_permissions_changed":
      return "access";
    case "query_timeout":
    case "catalog_timeout":
      return "timeout";
    case "result_too_large":
      return "budget";
    case "query_busy":
      return "busy";
    default:
      return "query";
  }
}

function failure(run: Run, error: unknown): PivotFailure {
  return {
    status: "error",
    operation: run.operation,
    kind: error instanceof TypeError ? "connection" : failureKind(error instanceof PivotRequestError ? error.code : undefined),
    message: error instanceof TypeError ? "The connection to RowFrame was interrupted."
      : error instanceof Error ? error.message : "Could not run the pivot.",
    details: error instanceof PivotRequestError ? error.details : undefined,
    ...(error instanceof PivotRequestError && error.budget ? { budget: error.budget } : {}),
    definition: run.definition,
  };
}

export function createPivotRunner(api: PivotTransport, publish: (state: PivotGridState) => void) {
  let active: Run | undefined;
  let grid: PivotGridState = { status: "idle" };
  let generation = 0;
  let starts = Promise.resolve();
  let lastSuccess: PivotSnapshot | undefined;
  let confirmed = false;
  let verification: AbortController | undefined;

  function update(state: PivotGridState) {
    grid = state;
    publish(state);
  }

  function stopVerification() {
    verification?.abort();
    verification = undefined;
  }

  async function verifyPrevious(state: PivotGridState, reportId?: string, unavailable?: PivotFailure) {
    const snapshot = lastSuccess;
    if (!snapshot) return;

    // Job reads recheck the dataset, connection and row permissions used by that result.
    const controller = new AbortController();
    verification = controller;
    try {
      const [previous] = await Promise.all([
        api.read(snapshot.queryId, controller.signal),
        reportId && api.confirmReport(reportId, controller.signal),
      ]);
      if (controller.signal.aborted) return;
      if (previous.status === "completed") {
        confirmed = true;
        update({ ...state, snapshot });
      }
    } catch {
      // An unavailable proof keeps the result hidden.
    } finally {
      if (!controller.signal.aborted) {
        verification = undefined;
        controller.abort();
        if (!confirmed) {
          lastSuccess = undefined;
          if (unavailable) update(unavailable);
        }
      }
    }
  }

  function settle(outcome: Outcome, reportId?: string) {
    stopVerification();
    confirmed = false;
    if (outcome.status === "error" && outcome.kind === "access") lastSuccess = undefined;
    update(outcome);
    void verifyPrevious(outcome, reportId);
  }

  function cancelQuery(queryId: string, run: Run) {
    void api.cancel(queryId).catch((error: unknown) => {
      if (generation !== run.cancelledAt) return;
      const failed = failure(run, error);
      const message = `Could not confirm cancellation. ${failed.message}`;
      settle({ ...failed, message }, run.reportId);
    });
  }

  function discard(explicit = false) {
    generation += 1;
    stopVerification();
    const run = active;
    active = undefined;
    if (!run) return;
    run.poll.abort();
    if (explicit) run.cancelledAt = generation;
    if (run.queryId !== undefined) cancelQuery(run.queryId, run);
  }

  async function poll(run: Run, receipt: Promise<Receipt | undefined>) {
    try {
      const accepted = await receipt;
      if (!accepted) return;
      const { queryId, definition, report } = accepted;
      run.queryId = queryId;
      if (active !== run) {
        cancelQuery(queryId, run);
        return;
      }

      run.definition = definition;
      while (active === run) {
        const query = await api.read(queryId, run.poll.signal);
        if (active !== run) return;
        switch (query.status) {
          case "completed":
            active = undefined;
            stopVerification();
            lastSuccess = { queryId, definition, result: query.result, completedAt: new Date().toISOString() };
            confirmed = true;
            if (report) run.onReport?.(report);
            update({ status: "ready", snapshot: lastSuccess });
            return;
          case "cancelled":
            active = undefined;
            settle({ status: "cancelled" }, run.reportId);
            return;
          case "failed":
            active = undefined;
            settle({
              status: "error", operation: run.operation, kind: failureKind(query.error.code),
              message: query.error.message, details: query.error.details, definition,
              ...(query.error.budget ? { budget: query.error.budget } : {}),
            }, run.reportId);
            return;
        }
        await new Promise<void>((resolve) => setTimeout(resolve, 175));
      }
    } catch (error) {
      if (active !== run) return;
      discard();
      settle(failure(run, error), run.reportId);
    }
  }

  function start(attempt: Omit<Run, "poll">, request: () => Promise<Receipt>) {
    discard();
    const run: Run = { ...attempt, poll: new AbortController() };
    active = run;
    update({ status: "loading", operation: run.operation, snapshot: confirmed ? lastSuccess : undefined });

    // The service supersedes jobs in this scope in POST arrival order. Wait for the
    // previous receipt and keep it available to cancel by ID if needed.
    const receipt = starts.then(() => active === run ? request() : undefined);
    starts = receipt.then(() => undefined, () => undefined);
    return poll(run, receipt);
  }

  return {
    run(definition: PivotDefinition, reportId?: string) {
      start({ operation: "run", definition, reportId }, async () => {
        const { queryId } = await api.start(definition);
        return { queryId, definition };
      });
    },
    refresh(reportId: string, onReport: NonNullable<Run["onReport"]>, definition?: PivotDefinition) {
      return start({ operation: "refresh", reportId, onReport, definition }, async () => {
        const { queryId, report } = await api.refresh(reportId);
        return { queryId, definition: report.definition.pivot, report };
      });
    },
    cancel(reportId?: string) {
      const savedId = active?.reportId ?? reportId;
      discard(true);
      settle({ status: "cancelled" }, savedId);
    },
    recheckAccess(reportId?: string) {
      const cached = grid;
      if (!cached.snapshot) return;
      stopVerification();
      confirmed = false;
      if (cached.status === "ready") {
        update({ status: "checking" });
        void verifyPrevious(cached, reportId, {
          status: "error", operation: reportId ? "refresh" : "run", kind: "access",
          message: "The previous result could not be verified. Run the report again.",
        });
      } else {
        update({ ...cached, snapshot: undefined });
        void verifyPrevious(cached, reportId);
      }
    },
    clear() {
      discard();
      lastSuccess = undefined;
      confirmed = false;
      update({ status: "idle" });
    },
    dispose() {
      discard();
      grid = { status: "idle" };
      lastSuccess = undefined;
      confirmed = false;
    },
  };
}

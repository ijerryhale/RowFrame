import type { components } from "../api/v1.generated";
import type { PivotGridState } from "./state";

type Schemas = components["schemas"];
type PivotDefinition = Schemas["PivotDefinition"];
type Accepted = Schemas["PivotAccepted"] | Schemas["ReportRefreshAccepted"];
type ErrorDetails = Schemas["ApiError"]["details"];

export class PivotRequestError extends Error {
  readonly details?: ErrorDetails;

  constructor(message: string, details?: ErrorDetails) {
    super(message);
    this.details = details;
  }
}

export interface PivotTransport {
  start(definition: PivotDefinition): Promise<Schemas["PivotAccepted"]>;
  refresh(reportId: string): Promise<Schemas["ReportRefreshAccepted"]>;
  read(queryId: string, signal: AbortSignal): Promise<Schemas["PivotQuery"]>;
  cancel(queryId: string): Promise<void>;
}

interface Run {
  poll: AbortController;
  onReport?: (report: Schemas["SavedReport"]) => void;
  queryId?: string;
  cancelledAt?: number;
}

export function createPivotRunner(api: PivotTransport, publish: (state: PivotGridState) => void) {
  let active: Run | undefined;
  let generation = 0;
  let starts = Promise.resolve();

  function cancelQuery(queryId: string, cancelledAt?: number) {
    void api.cancel(queryId).catch((error: unknown) => {
      if (generation === cancelledAt) {
        const detail = error instanceof Error ? error.message : "The request failed.";
        publish({ status: "error", message: `Could not confirm cancellation. ${detail}` });
      }
    });
  }

  function discard(explicit = false) {
    generation += 1;
    const run = active;
    active = undefined;
    if (!run) return;
    run.poll.abort();
    if (explicit) run.cancelledAt = generation;
    if (run.queryId !== undefined) cancelQuery(run.queryId, run.cancelledAt);
  }

  async function poll(run: Run, receipt: Promise<Accepted | undefined>) {
    try {
      const accepted = await receipt;
      if (!accepted) return;
      const { queryId } = accepted;
      run.queryId = queryId;
      if (active !== run) {
        cancelQuery(queryId, run.cancelledAt);
        return;
      }

      if ("report" in accepted) run.onReport?.(accepted.report);
      while (active === run) {
        const query = await api.read(queryId, run.poll.signal);
        if (active !== run) return;
        switch (query.status) {
          case "completed":
            active = undefined;
            publish({ status: "ready", result: query.result });
            return;
          case "cancelled":
            active = undefined;
            publish({ status: "cancelled" });
            return;
          case "failed":
            active = undefined;
            publish({ status: "error", ...query.error });
            return;
        }
        await new Promise<void>((resolve) => setTimeout(resolve, 175));
      }
    } catch (error) {
      if (active !== run) return;
      discard();
      publish({
        status: "error",
        message: error instanceof Error ? error.message : "Could not run the pivot.",
        details: error instanceof PivotRequestError ? error.details : undefined,
      });
    }
  }

  function start(request: () => Promise<Accepted>, onReport?: Run["onReport"]) {
    discard();
    const run: Run = { poll: new AbortController(), onReport };
    active = run;
    publish({ status: "loading" });

    // The service supersedes jobs in POST arrival order. Wait for the
    // previous receipt and keep it available to cancel by ID if needed.
    const receipt = starts.then(() => active === run ? request() : undefined);
    starts = receipt.then(() => undefined, () => undefined);
    void poll(run, receipt);
  }

  return {
    run(definition: PivotDefinition) {
      start(() => api.start(definition));
    },
    refresh(reportId: string, onReport: NonNullable<Run["onReport"]>) {
      start(() => api.refresh(reportId), onReport);
    },
    cancel() {
      if (!active) return;
      discard(true);
      publish({ status: "cancelled" });
    },
    clear() {
      discard();
      publish({ status: "idle" });
    },
    dispose() {
      discard();
    },
  };
}

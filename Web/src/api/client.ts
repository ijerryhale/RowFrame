import createClient from "openapi-fetch";
import { PivotRequestError, type PivotTransport } from "../reports/pivotRun";
import type { components, paths } from "./v1.generated";

export const api = createClient<paths>({ mode: "same-origin" });
export const healthPath = "/api/v1/health";
export type Session = components["schemas"]["SessionStatus"];
export type WorkspaceSummary = components["schemas"]["WorkspaceSummary"];
export type Dataset = components["schemas"]["Dataset"];
export type DatasetSummary = components["schemas"]["DatasetSummary"];
export type SavedReport = components["schemas"]["SavedReport"];
export type ReportSummary = components["schemas"]["ReportList"]["reports"][number];
export type SaveReportRequest = components["schemas"]["SaveReportRequest"];

export async function checkHealth(signal: AbortSignal): Promise<void> {
  const { data, response } = await api.GET(healthPath, { cache: "no-store", signal });
  if (!response.ok) {
    throw new Error(`Health check returned HTTP ${response.status}`);
  }
  if (data?.status !== "ok" || typeof data.service !== "string" || data.service.length === 0) {
    throw new Error("Unexpected health response");
  }
}

export async function readSession(signal: AbortSignal): Promise<Session> {
  const { data } = await api.GET("/api/v1/session", { cache: "no-store", signal });
  if (!data) throw new Error("Could not read the current session.");
  return data;
}

export async function listWorkspaces(signal: AbortSignal): Promise<WorkspaceSummary[]> {
  const { data } = await api.GET("/api/v1/workspaces", { cache: "no-store", signal });
  if (!data) throw new Error("Could not list workspaces.");
  return data.workspaces;
}

export async function listDatasets(signal: AbortSignal): Promise<DatasetSummary[]> {
  const { data, error } = await api.GET("/api/v1/datasets", { signal });
  if (!data) throw new Error(error?.message ?? "Could not read the dataset catalog.");
  return data.datasets;
}

export async function readDataset(datasetId: string, signal: AbortSignal): Promise<Dataset> {
  const { data, error } = await api.GET("/api/v1/datasets/{datasetId}", {
    params: { path: { datasetId } },
    signal,
  });
  if (!data) throw new Error(error?.message ?? "Could not read the dataset.");
  return data;
}

export function pivotTransport(csrfToken: string): PivotTransport {
  const header = { "X-CSRF-Token": csrfToken };
  return {
    async start(body) {
      const { data, error } = await api.POST("/api/v1/pivots", { params: { header }, body });
      if (!data) throw new PivotRequestError(error?.message ?? "Could not start the pivot.", error?.details);
      return data;
    },
    async refresh(reportId) {
      const { data, error } = await api.POST("/api/v1/reports/{reportId}/refresh", {
        params: { path: { reportId }, header },
      });
      if (!data) throw new PivotRequestError(error?.message ?? "Could not refresh the report.", error?.details);
      return data;
    },
    async read(queryId, signal) {
      const { data, error } = await api.GET("/api/v1/pivots/{queryId}", {
        params: { path: { queryId } },
        cache: "no-store",
        signal,
      });
      if (!data) throw new PivotRequestError(error?.message ?? "Could not read the pivot.", error?.details);
      return data;
    },
    async cancel(queryId) {
      const { response, error } = await api.DELETE("/api/v1/pivots/{queryId}", {
        params: { path: { queryId }, header },
      });
      if (!response.ok && !(response.status === 409 && error?.code === "query_finished")) {
        throw new PivotRequestError(error?.message ?? "Could not cancel the pivot.", error?.details);
      }
    },
  };
}

export async function listReports(signal: AbortSignal): Promise<ReportSummary[]> {
  const { data, error } = await api.GET("/api/v1/reports", { cache: "no-store", signal });
  if (!data) throw new Error(error?.message ?? "Could not list saved reports.");
  return data.reports;
}

export async function readReport(reportId: string, signal: AbortSignal): Promise<SavedReport> {
  const { data, error } = await api.GET("/api/v1/reports/{reportId}", {
    params: { path: { reportId } },
    cache: "no-store",
    signal,
  });
  if (!data) throw new Error(error?.message ?? "Could not open the report.");
  return data;
}

export async function saveReport(body: SaveReportRequest, csrfToken: string, reportId?: string): Promise<SavedReport> {
  const header = { "X-CSRF-Token": csrfToken };
  const { data, error } = reportId
    ? await api.PUT("/api/v1/reports/{reportId}", { params: { path: { reportId }, header }, body })
    : await api.POST("/api/v1/reports", { params: { header }, body });
  if (!data) throw new PivotRequestError(error?.message ?? "Could not save the report.", error?.details);
  return data;
}

export async function endSession(csrfToken: string): Promise<void> {
  const { response } = await api.POST("/api/v1/session/sign-out", {
    params: { header: { "X-CSRF-Token": csrfToken } },
  });
  if (!response.ok) throw new Error("Could not sign out.");
}

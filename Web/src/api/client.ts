//
//  client.ts
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import createClient from "openapi-fetch";
import { PivotRequestError, type PivotTransport } from "../reports/pivotRun";
import type { components, paths } from "./v1.generated";

const api = createClient<paths>({ mode: "same-origin" });
export const healthPath = "/api/v1/health";
export type Session = components["schemas"]["SessionStatus"];
export type WorkspaceSummary = components["schemas"]["WorkspaceSummary"];
export type Dataset = components["schemas"]["Dataset"];
export type DatasetSummary = components["schemas"]["DatasetSummary"];
export type SavedReport = components["schemas"]["SavedReport"];
export type ReportSummary = components["schemas"]["ReportList"]["reports"][number];
type SaveReportRequest = components["schemas"]["SaveReportRequest"];
export type ReportRevision = Pick<SavedReport, "id" | "updatedAt">;
export type ConnectionProfile = components["schemas"]["WorkspaceConnectionProfile"];
export type ConnectionSettings = components["schemas"]["ConnectionSettings"];
export type ConnectionProfileRequest = components["schemas"]["ConnectionProfileRequest"];
export type CuratedDatasetDraft = components["schemas"]["CuratedDatasetDraft"];
export type CuratedDatasetRecord = components["schemas"]["CuratedDatasetRecord"];
export type JoinPath = components["schemas"]["JoinPath"];
export type JoinReview = components["schemas"]["JoinReview"];
export type JoinApproval = components["schemas"]["JoinApproval"];
export type JoinApprovalRequest = components["schemas"]["JoinApprovalRequest"];
export type VerifiedJoin = components["schemas"]["VerifiedJoin"];
export type CuratedJoin = components["schemas"]["CuratedJoin"];
export type MySQLCatalogColumn = components["schemas"]["MySQLCatalogColumn"];
export type PivotInput = components["schemas"]["PivotInput"];
export type FieldProfile = components["schemas"]["FieldProfileResponse"];
export type MemberPage = components["schemas"]["MemberPage"];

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

export type WorkspaceApi = ReturnType<typeof createWorkspaceApi>;

export class ReportAccessError extends Error {
  readonly code: string;

  constructor(message: string, code: string) {
    super(message);
    this.code = code;
  }
}

function reportRequestError(error: components["schemas"]["ApiError"] | undefined, fallback: string, checkingSavedDefinition = false) {
  if (!error) return new PivotRequestError(fallback);
  const { code, message, details } = error;
  if (["report_forbidden", "report_not_found", "dataset_forbidden", "dataset_not_found",
    "dataset_source_unavailable", "dataset_source_inactive", "dataset_definition_changed"].includes(code) ||
    (checkingSavedDefinition && (code === "filter_forbidden" || code === "input_forbidden"))) {
    return new ReportAccessError(message, code);
  }
  return new PivotRequestError(message, details, code);
}

export function createWorkspaceApi(
  csrfToken: string, sessionSignal: AbortSignal, onSessionLost: (current?: Session) => void,
) {
  const header = { "X-CSRF-Token": csrfToken };
  const api = createClient<paths>({
    mode: "same-origin",
    headers: header,
    async fetch(request) {
      const signal = AbortSignal.any([request.signal, sessionSignal]);
      const response = await fetch(request, { signal });
      signal.throwIfAborted();
      if (response.status === 401) {
        onSessionLost();
      } else if (response.status === 403 && request.method !== "GET") {
        // Keep the API's 403 for invalid CSRF proof. Check if this editor's cookie has changed.
        const current = await readSession(signal).catch(() => undefined);
        if (current && (current.status === "signedOut" || current.csrfToken !== csrfToken)) onSessionLost(current);
      }
      signal.throwIfAborted();
      return response;
    },
  });

  async function listDatasets(signal: AbortSignal): Promise<DatasetSummary[]> {
    const datasets: DatasetSummary[] = [];
    let cursor: string | undefined;
    do {
      const { data, error } = await api.GET("/api/v1/datasets", { params: { query: { cursor } }, signal });
      if (!data) throw new Error(error?.message ?? "Could not read the dataset catalog.");
      datasets.push(...data.datasets);
      cursor = data.nextCursor;
    } while (cursor);
    return datasets;
  }

  async function readDataset(datasetId: string, signal: AbortSignal): Promise<Dataset> {
    const { data, error } = await api.GET("/api/v1/datasets/{datasetId}", {
      params: { path: { datasetId } },
      signal,
    });
    if (!data) throw reportRequestError(error, "Could not read the dataset.");
    return data;
  }

  async function searchInputMembers(
    datasetId: string, fieldId: string, query: { q: string; cursor?: string; limit: number }, signal: AbortSignal,
  ): Promise<MemberPage> {
    const { data, error } = await api.GET("/api/v1/datasets/{datasetId}/fields/{fieldId}/members", {
      params: { path: { datasetId, fieldId }, query },
      signal,
    });
    if (!data) throw new Error(error?.message ?? "Could not read the input choices.");
    return data;
  }

  async function searchFilterMembers(
    datasetId: string, fieldId: string, body: components["schemas"]["FilterMemberSearch"], signal: AbortSignal,
  ): Promise<MemberPage> {
    const { data, error } = await api.POST("/api/v1/datasets/{datasetId}/fields/{fieldId}/members", {
      params: { path: { datasetId, fieldId }, header }, body, signal,
    });
    if (!data) throw new Error(error?.message ?? "Could not search for members.");
    return data;
  }

  async function profileFields(
    datasetId: string, fieldIds: string[], inputs: PivotInput[], signal: AbortSignal,
  ): Promise<FieldProfile> {
    const { data, error } = await api.POST("/api/v1/datasets/{datasetId}/field-profile", {
      params: { path: { datasetId }, header }, body: { fieldIds, inputs }, signal,
    });
    if (!data) throw new Error(error?.message ?? "Could not estimate the fields.");
    return data;
  }

  function pivotTransport(reportScope: string): PivotTransport {
    const scopedHeader = { ...header, "X-RowFrame-Report-Scope": reportScope };
    return {
      async start(body) {
        const { data, error } = await api.POST("/api/v1/pivots", { params: { header: scopedHeader }, body });
        if (!data) throw new PivotRequestError(error?.message ?? "Could not start the pivot.", error?.details, error?.code, error?.budget);
        return data;
      },
      async refresh(reportId) {
        const { data, error } = await api.POST("/api/v1/reports/{reportId}/refresh", {
          params: { path: { reportId }, header: scopedHeader },
        });
        if (!data) throw new PivotRequestError(error?.message ?? "Could not refresh the report.", error?.details, error?.code, error?.budget);
        return data;
      },
      async confirmReport(reportId, signal) {
        try {
          const report = await readReport(reportId, signal);
          if (report.repairIssues?.length) {
            throw new PivotRequestError("The saved report needs repair.", report.repairIssues, "report_forbidden");
          }
        } catch (error) {
          if (error instanceof ReportAccessError) throw new PivotRequestError(error.message, undefined, error.code);
          throw error;
        }
      },
      async verifyResult(queryId, body, signal) {
        const { response, error } = await api.POST("/api/v1/pivots/{queryId}/verify-result", {
          params: { path: { queryId }, header }, body, signal,
        });
        if (response.status !== 204) {
          throw new PivotRequestError(error?.message ?? "Could not verify the previous result.", error?.details, error?.code);
        }
        const ttl = response.headers.get("X-RowFrame-Result-Proof-TTL-Ms");
        const milliseconds = ttl === null || !/^\d+$/.test(ttl) ? NaN : Number(ttl);
        if (!Number.isSafeInteger(milliseconds) || milliseconds > 1_800_000) {
          throw new PivotRequestError("Could not determine when access to the previous result expires.");
        }
        return milliseconds;
      },
      async read(queryId, signal) {
        const { data, error } = await api.GET("/api/v1/pivots/{queryId}", {
          params: { path: { queryId } },
          cache: "no-store",
          signal,
        });
        if (!data) throw new PivotRequestError(error?.message ?? "Could not read the pivot.", error?.details, error?.code);
        return data;
      },
      async cancel(queryId) {
        const { response, error } = await api.DELETE("/api/v1/pivots/{queryId}", {
          params: { path: { queryId }, header },
        });
        if (!response.ok && !(response.status === 409 && error?.code === "query_finished")) {
          throw new PivotRequestError(error?.message ?? "Could not cancel the pivot.", error?.details, error?.code);
        }
      },
    };
  }

  async function listReports(signal: AbortSignal): Promise<ReportSummary[]> {
    const { data, error } = await api.GET("/api/v1/reports", { cache: "no-store", signal });
    if (!data) throw new Error(error?.message ?? "Could not list saved reports.");
    return data.reports;
  }

  async function readReport(reportId: string, signal: AbortSignal): Promise<SavedReport> {
    const { data, error } = await api.GET("/api/v1/reports/{reportId}", {
      params: { path: { reportId } },
      cache: "no-store",
      signal,
    });
    if (!data) throw reportRequestError(error, "Could not open the report.", true);
    return data;
  }

  function reportTarget({ id, updatedAt }: ReportRevision) {
    return { path: { reportId: id }, header: { ...header, "If-Match": `"${updatedAt}"` } };
  }

  async function saveReport(body: SaveReportRequest, current?: ReportRevision): Promise<SavedReport> {
    const { data, error } = current
      ? await api.PUT("/api/v1/reports/{reportId}", { params: reportTarget(current), body })
      : await api.POST("/api/v1/reports", { params: { header }, body });
    if (!data) throw reportRequestError(error, "Could not save the report.");
    return data;
  }

  async function renameReport(current: ReportRevision, name: string): Promise<SavedReport> {
    const { data, error } = await api.PATCH("/api/v1/reports/{reportId}", { params: reportTarget(current), body: { name } });
    if (!data) throw reportRequestError(error, "Could not rename the report.", true);
    return data;
  }

  async function duplicateReport(current: ReportRevision, name: string): Promise<SavedReport> {
    const { data, error } = await api.POST("/api/v1/reports/{reportId}/duplicate", { params: reportTarget(current), body: { name } });
    if (!data) throw reportRequestError(error, "Could not duplicate the report.", true);
    return data;
  }

  async function deleteReport(current: ReportRevision): Promise<void> {
    const { response, error } = await api.DELETE("/api/v1/reports/{reportId}", { params: reportTarget(current) });
    if (!response.ok) throw reportRequestError(error, "Could not delete the report.", true);
  }

  function connectionSetup(workspaceId: string) {
    const path = { workspaceId };
    return {
      async readDefinition(sourceId: string, signal: AbortSignal) {
        const { data, error } = await api.GET("/api/v1/workspaces/{workspaceId}/dataset-definitions/{sourceId}", {
          params: { path: { workspaceId, sourceId } }, signal,
        });
        if (!data) throw new Error(error?.message ?? "Could not read the shared definition.");
        return data.published;
      },
      async publishDefinition(sourceId: string, definition: CuratedDatasetDraft, expectedRevision?: string) {
        const { data, error } = await api.PUT("/api/v1/workspaces/{workspaceId}/dataset-definitions/{sourceId}", {
          params: { path: { workspaceId, sourceId }, header }, body: { definition, expectedRevision },
        });
        if (!data) throw new Error(error?.message ?? "Could not publish the shared definition.");
        return data;
      },
      async reviewJoins(sourceId: string, signal: AbortSignal) {
        const { data, error } = await api.GET("/api/v1/workspaces/{workspaceId}/dataset-definitions/{sourceId}/join-paths", {
          params: { path: { workspaceId, sourceId } }, signal,
        });
        if (!data) throw new Error(error?.message ?? "Could not read the join review.");
        return data;
      },
      async verifyJoin(sourceId: string, body: JoinPath) {
        const { data, error } = await api.POST("/api/v1/workspaces/{workspaceId}/dataset-definitions/{sourceId}/join-paths/verify", {
          params: { path: { workspaceId, sourceId }, header }, body,
        });
        if (!data) throw new Error(error?.message ?? "Could not verify the join.");
        return data;
      },
      async approveJoin(sourceId: string, body: JoinApprovalRequest) {
        const { data, error } = await api.PUT("/api/v1/workspaces/{workspaceId}/dataset-definitions/{sourceId}/join-paths", {
          params: { path: { workspaceId, sourceId }, header }, body,
        });
        if (!data) throw new Error(error?.message ?? "Could not approve the join.");
        return data;
      },
      async readJoinTarget(target: JoinPath["target"], signal: AbortSignal) {
        const { data, error } = await api.GET("/api/v1/workspaces/{workspaceId}/catalog", {
          params: { path, query: { schema: target.schema, source: target.name, limit: 1 } }, signal,
        });
        if (!data?.sources[0]) throw new Error(error?.message ?? "Could not read the join target.");
        return data.sources[0];
      },
      async readPostgresJoinTarget(sourceId: string, target: JoinPath["target"], signal: AbortSignal) {
        const { data, error } = await api.GET("/api/v1/workspaces/{workspaceId}/dataset-definitions/{sourceId}/join-paths/target", {
          params: { path: { workspaceId, sourceId }, query: { schema: target.schema, source: target.name } }, signal,
        });
        if (!data) throw new Error(error?.message ?? "Could not read the join target.");
        return data.columns;
      },
      async read(signal: AbortSignal): Promise<ConnectionSettings> {
        const { data, error } = await api.GET("/api/v1/workspaces/{workspaceId}/connection", {
          params: { path }, cache: "no-store", signal,
        });
        if (!data) throw new Error(error?.message ?? "Could not load the connection settings.");
        return data;
      },
      async test(body: ConnectionProfileRequest) {
        const { data, error } = await api.POST("/api/v1/workspaces/{workspaceId}/connection/test", {
          params: { path, header }, body,
        });
        if (!data) throw new Error(error?.message ?? "Could not test the connection.");
        return data;
      },
      async save(body: ConnectionProfileRequest): Promise<ConnectionSettings> {
        const { data, error } = await api.PUT("/api/v1/workspaces/{workspaceId}/connection", {
          params: { path, header }, body,
        });
        if (!data) throw new Error(error?.message ?? "Could not save the connection.");
        return data;
      },
    };
  }

  return { signal: sessionSignal, listDatasets, readDataset, searchInputMembers, searchFilterMembers, profileFields, pivotTransport, listReports, readReport,
    saveReport, renameReport, duplicateReport, deleteReport, connectionSetup };
}

export async function endSession(csrfToken: string): Promise<void> {
  const { response } = await api.POST("/api/v1/session/sign-out", {
    params: { header: { "X-CSRF-Token": csrfToken } },
  });
  if (!response.ok && response.status !== 401) throw new Error("Could not sign out.");
}

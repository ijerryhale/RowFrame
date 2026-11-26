import createClient from "openapi-fetch";
import type { components, paths } from "./v1.generated";

export const api = createClient<paths>({ mode: "same-origin" });
export const healthPath = "/api/v1/health";
export type Session = components["schemas"]["SessionStatus"];
export type Dataset = components["schemas"]["Dataset"];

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

export async function readFixtureDataset(signal: AbortSignal): Promise<Dataset | null> {
  const { data: catalog } = await api.GET("/api/v1/datasets", { signal });
  if (!catalog) throw new Error("Could not read the dataset catalog.");
  const [fixture] = catalog.datasets;
  if (!fixture) return null;
  const { data: dataset } = await api.GET("/api/v1/datasets/{datasetId}", {
    params: { path: { datasetId: fixture.id } },
    signal,
  });
  if (!dataset) throw new Error("Could not read the fixture dataset.");
  return dataset;
}

export async function endSession(csrfToken: string): Promise<void> {
  const { response } = await api.POST("/api/v1/session/sign-out", {
    params: { header: { "X-CSRF-Token": csrfToken } },
  });
  if (!response.ok) throw new Error("Could not sign out.");
}

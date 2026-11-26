import createClient from "openapi-fetch";
import type { paths } from "./v1.generated";

export const api = createClient<paths>({ mode: "same-origin" });
export const healthPath = "/api/v1/health";

export async function checkHealth(signal: AbortSignal): Promise<void> {
  const { data, response } = await api.GET(healthPath, { cache: "no-store", signal });
  if (!response.ok) {
    throw new Error(`Health check returned HTTP ${response.status}`);
  }
  if (data?.status !== "ok" || typeof data.service !== "string" || data.service.length === 0) {
    throw new Error("Unexpected health response");
  }
}

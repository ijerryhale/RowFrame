import { StrictMode, useEffect, useState } from "react";
import { createRoot } from "react-dom/client";
import "./styles.css";

const healthPath = "/api/v1/health";

const statusMessages = {
  checking: "Checking API connection…",
  connected: "Connected to the API",
  unavailable: "Could not reach the API. Reload the page to retry.",
};

async function checkHealth(signal: AbortSignal): Promise<void> {
  const response = await fetch(healthPath, { cache: "no-store", mode: "same-origin", signal });
  if (!response.ok) {
    throw new Error(`Health check returned HTTP ${response.status}`);
  }

  const body: unknown = await response.json();
  if (typeof body !== "object" || body === null || !("status" in body) || body.status !== "ok") {
    throw new Error("Unexpected health response");
  }
}

function App() {
  const [status, setStatus] = useState<keyof typeof statusMessages>("checking");

  useEffect(() => {
    const controller = new AbortController();
    void checkHealth(controller.signal).then(
      () => {
        if (!controller.signal.aborted) setStatus("connected");
      },
      () => {
        if (!controller.signal.aborted) setStatus("unavailable");
      },
    );
    return () => controller.abort();
  }, []);

  return (
    <>
      <header className="site-header">
        <span className="wordmark">
          <span className="mark" aria-hidden="true" />
          RowFrame
        </span>
      </header>
      <main>
        <h1>Pivot workspace</h1>
        <section className="service-panel" aria-labelledby="service-heading">
          <div>
            <h2 id="service-heading">Service status</h2>
            <p className="status" data-state={status} role="status">
              {statusMessages[status]}
            </p>
          </div>
          <a href={healthPath}>View API health</a>
        </section>
      </main>
    </>
  );
}

const root = document.getElementById("root");
if (!root) throw new Error("Missing RowFrame root element");

createRoot(root).render(
  <StrictMode>
    <App />
  </StrictMode>,
);

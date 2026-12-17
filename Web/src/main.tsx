//
//  main.tsx
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import { StrictMode, useEffect, useState } from "react";
import { createRoot } from "react-dom/client";
import { checkHealth, healthPath } from "./api/client";
import { Workspace } from "./Workspace";
import "./styles.css";

const statusMessages = {
  checking: "Checking API connection…",
  connected: "Connected to the API",
  unavailable: "Could not reach the API. Reload the page to retry.",
};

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
        <details className="service-status">
          <summary>Service status</summary>
          <div className="service-status-panel">
            <p className="status" data-state={status} role="status">{statusMessages[status]}</p>
            <a href={healthPath}>View API health</a>
          </div>
        </details>
      </header>
      <main>
        <h1 className="workspace-title">Pivot workspace</h1>
        {status === "unavailable" && <p className="report-error" role="alert">{statusMessages.unavailable}</p>}
        <Workspace />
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

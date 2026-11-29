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
      </header>
      <main>
        <h1>Pivot workspace</h1>
        <Workspace />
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

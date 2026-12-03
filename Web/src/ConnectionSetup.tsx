//
//  ConnectionSetup.tsx
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import { useEffect, useMemo, useState, type FormEvent } from "react";
import type { ConnectionProfile, ConnectionSettings, WorkspaceApi } from "./api/client";
import { SharedDatasetSetup } from "./SharedDatasetSetup";

type ConnectionApi = ReturnType<WorkspaceApi["connectionSetup"]>;
type MySQLSettings = Omit<ConnectionSettings, "profile"> & { profile: ConnectionProfile };
type Draft = Omit<ConnectionProfile, "port" | "allowedSchemas" | "allowedViews"> & {
  port: string;
  allowedSchemas: string;
  allowedViews: string;
};

function edit(profile: ConnectionProfile): Draft {
  return {
    ...profile,
    port: String(profile.port),
    allowedSchemas: profile.allowedSchemas.join("\n"),
    allowedViews: profile.allowedViews.map(({ schema, view }) => `${schema}.${view}`).join("\n"),
  };
}

function entries(text: string) {
  return text.split("\n").map((line) => line.trim()).filter(Boolean);
}

function messageFor(error: unknown, fallback: string) {
  return error instanceof Error && !(error instanceof TypeError) ? error.message : fallback;
}

function ConnectionForm({ initial, api, onSaved }: {
  initial: MySQLSettings;
  api: ConnectionApi;
  onSaved: () => void;
}) {
  const [settings, setSettings] = useState(initial);
  const [draft, setDraft] = useState(() => edit(initial.profile));
  const [pending, setPending] = useState<"test" | "save">();
  const [feedback, setFeedback] = useState<{ role: "status" | "alert"; message: string }>();
  const host = draft.host.trim();
  const port = Number(draft.port);
  const selections = settings.selections.filter((entry) => entry.engine === draft.engine && entry.host.toLowerCase() === host.toLowerCase() && entry.port === port);
  const trustRefs = [...new Set(selections.map(({ tlsTrust }) => tlsTrust))];
  const tlsTrust = trustRefs.includes(draft.tlsTrust) ? draft.tlsTrust : trustRefs[0] ?? "";
  const credentialRefs = [...new Set(selections.filter((entry) => entry.tlsTrust === tlsTrust).map(({ secretRef }) => secretRef))];
  const secretRef = credentialRefs.includes(draft.secretRef) ? draft.secretRef : credentialRefs[0] ?? "";

  function update(field: keyof Draft, value: string) {
    setDraft((previous) => ({ ...previous, [field]: value }));
    setFeedback(undefined);
  }

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (pending || !tlsTrust || !secretRef) return;
    const action = (event.nativeEvent as SubmitEvent).submitter?.getAttribute("value") === "save" ? "save" : "test";
    const views = entries(draft.allowedViews).map((line) => line.split("."));
    if (views.some((parts) => parts.length !== 2 || parts.some((part) => !/^[A-Za-z0-9_]{1,64}$/.test(part)))) {
      setFeedback({ role: "alert", message: "Enter each approved view as schema.view." });
      return;
    }
    const profile = {
      ...draft, name: draft.name.trim(), host, port, database: draft.database.trim(), tlsTrust, secretRef,
      allowedSchemas: entries(draft.allowedSchemas),
      allowedViews: views.map(([schema, view]) => ({ schema, view })),
    };

    setFeedback(undefined);
    setPending(action);
    try {
      if (action === "save") {
        const active = await api.save(profile);
        if (active.profile.engine !== "mysql") throw new Error("The workspace connection changed. Reload setup and try again.");
        setSettings({ ...active, profile: active.profile });
        setDraft(edit(active.profile));
        setFeedback({ role: "status", message: "Connection saved and active for this workspace." });
        onSaved();
      } else {
        const result = await api.test(profile);
        setFeedback({ role: "status", message: `Connection test passed over ${result.tlsVersion}.` });
      }
    } catch (error) {
      const fallback = action === "save" ? "Could not save the connection. Try again." : "Could not test the connection. Try again.";
      setFeedback({ role: "alert", message: messageFor(error, fallback) });
    } finally {
      setPending(undefined);
    }
  }

  return (
    <form className="connection-form" onSubmit={(event) => void submit(event)} aria-labelledby="connection-heading">
      <fieldset disabled={pending !== undefined}>
        <div className="connection-fields">
          <label className="connection-wide">
            Connection name
            <input required maxLength={120} value={draft.name} onChange={({ target }) => update("name", target.value)} />
          </label>
          <label>
            Host
            <input required maxLength={253} spellCheck={false} autoCapitalize="none" value={draft.host}
              onChange={({ target }) => update("host", target.value)} />
          </label>
          <label>
            Port
            <input required type="number" min={1} max={65535} step={1} value={draft.port}
              onChange={({ target }) => update("port", target.value)} />
          </label>
          <label className="connection-wide">
            Database
            <input required pattern="[A-Za-z0-9_]{1,64}" spellCheck={false} autoCapitalize="none" value={draft.database}
              onChange={({ target }) => update("database", target.value)} />
          </label>
          <label>
            TLS trust
            <select required value={tlsTrust} onChange={({ target }) => update("tlsTrust", target.value)}>
              {trustRefs.length === 0 && <option value="">No approved TLS trust</option>}
              {trustRefs.map((value) => <option key={value} value={value}>{value}</option>)}
            </select>
          </label>
          <label>
            Credential reference
            <select required value={secretRef} onChange={({ target }) => update("secretRef", target.value)}>
              {credentialRefs.length === 0 && <option value="">No approved credential</option>}
              {credentialRefs.map((value) => <option key={value} value={value}>{value}</option>)}
            </select>
          </label>
          <label>
            Approved schemas
            <textarea rows={3} spellCheck={false} value={draft.allowedSchemas} aria-describedby="approved-schemas-format"
              onChange={({ target }) => update("allowedSchemas", target.value)} />
            <small id="approved-schemas-format">One schema per line.</small>
          </label>
          <label>
            Approved views
            <textarea rows={3} spellCheck={false} value={draft.allowedViews} aria-describedby="approved-views-format"
              onChange={({ target }) => update("allowedViews", target.value)} />
            <small id="approved-views-format">One schema.view per line.</small>
          </label>
        </div>
        <div className="connection-actions">
          <button type="submit" value="test" disabled={!tlsTrust || !secretRef}>Test connection</button>
          <button className="connection-save" type="submit" value="save" disabled={!tlsTrust || !secretRef}>Save connection</button>
        </div>
      </fieldset>
      {host && draft.port && selections.length === 0 &&
        <p className="status" role="status">Use a host and port approved for this workspace. Contact the server operator to add an endpoint.</p>}
      {pending && <p className="status" role="status">{pending === "test" ? "Testing connection…" : "Testing and saving connection…"}</p>}
      {feedback && <p className={feedback.role === "alert" ? "report-error" : "status"} role={feedback.role}>{feedback.message}</p>}
    </form>
  );
}

export function ConnectionSetup({ api, workspaceId, onSaved }: {
  api: WorkspaceApi;
  workspaceId: string;
  onSaved: () => void;
}) {
  const connection = useMemo(() => api.connectionSetup(workspaceId), [api, workspaceId]);
  const [retry, setRetry] = useState(0);
  const [settings, setSettings] = useState<ConnectionSettings>();
  const [error, setError] = useState<string>();
  const [revision, setRevision] = useState(0);
  const [showShared, setShowShared] = useState(false);

  useEffect(() => {
    const controller = new AbortController();
    const signal = AbortSignal.any([controller.signal, api.signal]);
    void connection.read(signal).then(
      (value) => { if (!signal.aborted) setSettings(value); },
      (failure) => { if (!signal.aborted) setError(messageFor(failure, "Could not load the connection settings.")); },
    );
    return () => controller.abort();
  }, [api.signal, connection, retry]);

  return (
    <section className="connection-setup" aria-labelledby="connection-heading">
      <h3 id="connection-heading">Connection setup</h3>
      {error ? <>
        <p className="report-error" role="alert">{error}</p>
        <div className="connection-actions"><button type="button" onClick={() => {
          setError(undefined);
          setRetry((attempt) => attempt + 1);
        }}>Retry</button></div>
      </> : settings?.profile.engine === "mysql"
        ? <ConnectionForm initial={{ ...settings, profile: settings.profile }} api={connection} onSaved={() => {
          setRevision((value) => value + 1);
          onSaved();
        }} />
        : <p className="status" role="status">{settings ? "This workspace uses PostgreSQL." : "Loading connection settings…"}</p>}
      {settings?.profile.engine === "mysql" && <details className="shared-datasets" onToggle={({ currentTarget }) => setShowShared(currentTarget.open)}>
        <summary>Shared dataset definitions</summary>
        {showShared && <SharedDatasetSetup key={revision} api={api} workspaceId={workspaceId} onPublished={onSaved} />}
      </details>}
    </section>
  );
}

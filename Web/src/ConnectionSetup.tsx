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
import type { ConnectionProfile, ConnectionProfileRequest, ConnectionSettings, WorkspaceApi } from "./api/client";
import { SharedDatasetSetup } from "./SharedDatasetSetup";

type ConnectionApi = ReturnType<WorkspaceApi["connectionSetup"]>;
type Engine = ConnectionProfile["engine"];
type Draft = Omit<ConnectionProfile, "port" | "allowedSchemas" | "allowedViews"> & {
  port: string;
  schema: string;
  allowedSchemas: string;
  allowedViews: string;
};

const simpleIdentifier = /^[A-Za-z0-9_]{1,64}$/;
const postgresView = /^("(?:[^"]|"")*"|[A-Za-z0-9_]+)\.("(?:[^"]|"")*"|[A-Za-z0-9_]+)$/;

function displayPostgresIdentifier(name: string) {
  return simpleIdentifier.test(name) ? name : '"' + name.replaceAll('"', '""') + '"';
}

function isPostgresIdentifier(name: string) {
  return name.length > 0 && !name.includes("\0") && new TextEncoder().encode(name).length <= 63;
}

function readPostgresIdentifier(text: string) {
  if (text.startsWith('"') && !/^"(?:[^"]|"")*"$/.test(text)) return undefined;
  const name = text.startsWith('"') ? text.slice(1, -1).replaceAll('""', '"') : text;
  return isPostgresIdentifier(name) ? name : undefined;
}

function edit(profile: ConnectionProfile): Draft {
  const display = profile.engine === "postgresql" ? displayPostgresIdentifier : (name: string) => name;
  return {
    ...profile,
    schema: profile.engine === "postgresql" ? profile.schema : "",
    port: String(profile.port),
    allowedSchemas: profile.allowedSchemas.map(display).join("\n"),
    allowedViews: profile.allowedViews.map(({ schema, view }) => [display(schema), display(view)].join(".")).join("\n"),
  };
}

const engines = { mysql: { label: "MySQL", port: 3306 }, postgresql: { label: "PostgreSQL", port: 5432 } } as const;

function draftForEngine(engine: Engine, settings: ConnectionSettings): Draft {
  if (settings.profile.engine === engine) return edit(settings.profile);
  const available = settings.selections.filter((choice) => choice.engine === engine);
  const endpoint = available.find((choice) => choice.port === engines[engine].port) ?? available[0];
  return {
    engine, name: engines[engine].label, host: endpoint?.host ?? "localhost",
    port: String(endpoint?.port ?? engines[engine].port), database: engine === "postgresql" ? "postgres" : "",
    schema: engine === "postgresql" ? "public" : "", tlsTrust: endpoint?.tlsTrust ?? "",
    secretRef: endpoint?.secretRef ?? "", allowedSchemas: "", allowedViews: "",
  };
}

function entries(text: string) {
  return text.split("\n").map((line) => line.trim()).filter(Boolean);
}

function messageFor(error: unknown, fallback: string) {
  return error instanceof Error && !(error instanceof TypeError) ? error.message : fallback;
}

function ConnectionForm({ settings, api, onSaved }: {
  settings: ConnectionSettings;
  api: ConnectionApi;
  onSaved: (settings: ConnectionSettings) => void;
}) {
  const [draft, setDraft] = useState(() => edit(settings.profile));
  const [pending, setPending] = useState<"test" | "save">();
  const [feedback, setFeedback] = useState<{ role: "status" | "alert"; message: string }>();
  const host = draft.host.trim();
  const port = Number(draft.port);
  const isPostgres = draft.engine === "postgresql";
  const selections = settings.selections.filter((entry) => entry.engine === draft.engine && entry.host.toLowerCase() === host.toLowerCase() && entry.port === port);
  const trustRefs = [...new Set(selections.map(({ tlsTrust }) => tlsTrust))];
  const tlsTrust = trustRefs.includes(draft.tlsTrust) ? draft.tlsTrust : trustRefs[0] ?? "";
  const credentialRefs = [...new Set(selections.filter((entry) => entry.tlsTrust === tlsTrust).map(({ secretRef }) => secretRef))];
  const secretRef = credentialRefs.includes(draft.secretRef) ? draft.secretRef : credentialRefs[0] ?? "";

  function update(field: Exclude<keyof Draft, "engine">, value: string) {
    setDraft((previous) => ({ ...previous, [field]: value }));
    setFeedback(undefined);
  }

  function chooseEngine(engine: Engine) {
    if (engine === draft.engine) return;
    setDraft(draftForEngine(engine, settings));
    setFeedback(undefined);
  }

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (pending || !tlsTrust || !secretRef) return;
    const action = (event.nativeEvent as SubmitEvent).submitter?.getAttribute("value") === "save" ? "save" : "test";
    if (isPostgres && ![draft.database, draft.schema].every(isPostgresIdentifier)) {
      setFeedback({ role: "alert", message: "Enter the database and schema names using up to 63 UTF-8 bytes each." });
      return;
    }
    const schemas = entries(draft.allowedSchemas).map((line) => isPostgres ? readPostgresIdentifier(line) : line);
    if (!schemas.every((schema) => schema !== undefined)) {
      setFeedback({ role: "alert", message: "Enter a valid name for each approved schema." });
      return;
    }
    const views = entries(draft.allowedViews).map((line) => {
      const parts = isPostgres ? postgresView.exec(line)?.slice(1) : line.split(".");
      if (parts?.length !== 2) return undefined;
      const [schema, view] = parts.map((part) => isPostgres ? readPostgresIdentifier(part)
        : simpleIdentifier.test(part) ? part : undefined);
      return schema && view ? { schema, view } : undefined;
    });
    if (!views.every((view) => view !== undefined)) {
      setFeedback({ role: "alert", message: "Enter each approved view as schema.view." });
      return;
    }
    const fields = {
      name: draft.name.trim(), host, port, database: isPostgres ? draft.database : draft.database.trim(), tlsTrust, secretRef,
      allowedSchemas: schemas, allowedViews: views,
    };
    const profile: ConnectionProfileRequest = isPostgres
      ? { ...fields, engine: "postgresql", schema: draft.schema }
      : { ...fields, engine: "mysql" };

    setFeedback(undefined);
    setPending(action);
    try {
      if (action === "save") {
        const active = await api.save(profile);
        setDraft(edit(active.profile));
        setFeedback({ role: "status", message: "Connection saved and active for this workspace." });
        onSaved(active);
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
      <p className="status">Active reporting engine: {engines[settings.profile.engine].label}</p>
      <fieldset disabled={pending !== undefined}>
        <div className="connection-fields">
          <label>
            Engine
            <select value={draft.engine} onChange={({ target }) => chooseEngine(target.value === "postgresql" ? "postgresql" : "mysql")}>
              <option value="mysql">MySQL</option>
              <option value="postgresql">PostgreSQL</option>
            </select>
          </label>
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
          <label className={isPostgres ? undefined : "connection-wide"}>
            Database
            <input required pattern={isPostgres ? undefined : simpleIdentifier.source} spellCheck={false} autoCapitalize="none" value={draft.database}
              onChange={({ target }) => update("database", target.value)} />
          </label>
          {isPostgres && <label>
            Schema
            <input required spellCheck={false} autoCapitalize="none" value={draft.schema}
              onChange={({ target }) => update("schema", target.value)} />
          </label>}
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
            <small id="approved-views-format">
              {isPostgres ? 'One schema.view per line. Quote special names, as in "Sales"."Q4.orders".' : "One schema.view per line."}
            </small>
          </label>
        </div>
        <div className="connection-actions">
          <button type="submit" value="test" disabled={!tlsTrust || !secretRef}>Test connection</button>
          <button className="connection-save" type="submit" value="save" disabled={!tlsTrust || !secretRef}>Save connection</button>
        </div>
      </fieldset>
      {host && draft.port && selections.length === 0 &&
        <p className="status" role="status">Use a host and port approved for {engines[draft.engine].label}. Contact the server operator to add an endpoint.</p>}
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
      </> : settings
        ? <ConnectionForm settings={settings} api={connection} onSaved={(active) => {
          setSettings(active);
          setRevision((value) => value + 1);
          onSaved();
        }} />
        : <p className="status" role="status">Loading connection settings…</p>}
      {settings && <details className="shared-datasets" onToggle={({ currentTarget }) => setShowShared(currentTarget.open)}>
        <summary>Shared dataset definitions</summary>
        {showShared && <SharedDatasetSetup key={revision} api={api} workspaceId={workspaceId}
          engine={settings.profile.engine} onPublished={onSaved} />}
      </details>}
    </section>
  );
}

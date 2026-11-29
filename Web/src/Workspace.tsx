//
//  Workspace.tsx
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import { useCallback, useEffect, useState } from "react";
import { createWorkspaceApi, endSession, listWorkspaces, readSession, type Session, type WorkspaceApi, type WorkspaceSummary } from "./api/client";
import { ConnectionSetup } from "./ConnectionSetup";
import { ReportWorkspace } from "./reports/ReportWorkspace";
import { clearSessionDrafts, sessionDraftScope } from "./reports/sessionDraft";

type SessionState =
  | { status: "loading" | "failed"; resume?: WorkspaceSummary }
  | { status: "ready"; session: Session; resume?: WorkspaceSummary };
type SignedIn = Extract<Session, { status: "signedIn" }>;

const environmentLabels: Record<WorkspaceSummary["environment"], string> = {
  development: "Development",
  test: "Test",
  production: "Production",
};

function signInMessage(error: string | null): string | undefined {
  switch (error) {
    case "workspaceRequired": return "Choose a workspace to sign in.";
    case "unavailable": return "This workspace’s identity provider is unavailable. Try again or choose another workspace.";
    case "cancelled": return "Sign-in was canceled. Select Sign in to try again.";
    case "denied": return "This account doesn’t have access to the selected workspace. Sign in with a different account or choose another workspace.";
    case "failed": return "Sign-in could not be completed. Try again.";
  }
}

function WorkspacePicker({ selected, exclude, disabled, onSwitch }: {
  selected?: string;
  exclude?: string;
  disabled?: boolean;
  onSwitch?: (workspace: string) => void;
}) {
  const [workspaces, setWorkspaces] = useState<WorkspaceSummary[] | "loading" | "failed">("loading");

  useEffect(() => {
    const controller = new AbortController();
    void listWorkspaces(controller.signal).then(
      (available) => {
        if (!controller.signal.aborted) setWorkspaces(available);
      },
      () => {
        if (!controller.signal.aborted) setWorkspaces("failed");
      },
    );
    return () => controller.abort();
  }, []);

  if (workspaces === "loading") return <p role="status">Loading workspaces…</p>;
  if (workspaces === "failed") return <p role="alert">Could not load workspaces. Reload the page to try again.</p>;
  const options = workspaces.filter(({ id }) => id !== exclude);
  if (options.length === 0) return <p>{exclude ? "No other workspaces are configured." : "No workspaces are configured for sign-in."}</p>;
  const selectedWorkspace = options.find(({ id }) => id === selected) ?? options[0];
  return (
    <form className="sign-in-form" action="/auth/sign-in" method="get" onSubmit={(event) => {
      if (!onSwitch) return;
      event.preventDefault();
      const workspace = new FormData(event.currentTarget).get("workspace");
      if (typeof workspace === "string") onSwitch(workspace);
    }}>
      <label htmlFor="sign-in-workspace">Workspace</label>
      <select id="sign-in-workspace" name="workspace" defaultValue={selectedWorkspace.id} disabled={disabled}>
        {options.map(({ id, label, environment }) => (
          <option key={id} value={id}>{label} — {environmentLabels[environment]}</option>
        ))}
      </select>
      <button type="submit" className="sign-in" disabled={disabled}>{onSwitch ? "Continue to sign in" : "Sign in"}</button>
    </form>
  );
}

function SignInWorkspace({ resume }: { resume?: WorkspaceSummary }) {
  const parameters = new URLSearchParams(window.location.search);
  const message = signInMessage(parameters.get("signIn"));
  return (
    <section className="workspace-panel" aria-labelledby="workspace-heading">
      <h2 id="workspace-heading">Sign in to a workspace</h2>
      {resume && <p role="status">Your session ended. Sign in again to continue.</p>}
      {message && <p role="alert">{message}</p>}
      <WorkspacePicker selected={parameters.get("workspace") ?? resume?.id} />
    </section>
  );
}

function ActiveWorkspace({ session, onSessionLost }: {
  session: SignedIn;
  onSessionLost: (token: string, current?: Session) => void;
}) {
  const [connection, setConnection] = useState<{ api: WorkspaceApi; stop: () => void }>();
  const [showConnection, setShowConnection] = useState(false);
  const [connectionRevision, setConnectionRevision] = useState(0);
  const [switching, setSwitching] = useState(false);
  const [leaving, setLeaving] = useState(false);
  const [leaveError, setLeaveError] = useState<string>();
  const { csrfToken, workspace } = session;

  useEffect(() => {
    const controller = new AbortController();
    function lost(current?: Session) {
      if (controller.signal.aborted) return;
      controller.abort();
      onSessionLost(csrfToken, current);
    }
    function recheck() {
      void readSession(controller.signal).then((current) => {
        if (current.status === "signedOut" || current.csrfToken !== csrfToken) lost(current);
      }, () => { /* A failed connection is handled when the next request runs. */ });
    }
    setConnection({ api: createWorkspaceApi(csrfToken, controller.signal, lost), stop: () => controller.abort() });
    window.addEventListener("focus", recheck);
    window.addEventListener("pageshow", recheck);
    return () => {
      controller.abort();
      window.removeEventListener("focus", recheck);
      window.removeEventListener("pageshow", recheck);
    };
  }, [csrfToken, onSessionLost]);

  async function leave(nextWorkspace?: string) {
    if (leaving) return;
    setLeaving(true);
    setLeaveError(undefined);
    try {
      await endSession(csrfToken);
    } catch {
      setLeaveError(nextWorkspace ? "Could not switch workspaces. Try again." : "Could not sign out. Try again.");
      setLeaving(false);
      return;
    }
    connection?.stop();
    if (nextWorkspace) {
      window.location.replace(`/auth/sign-in?${new URLSearchParams({ workspace: nextWorkspace })}`);
    } else {
      clearSessionDrafts();
      window.location.replace("/");
    }
  }

  return (
    <section className="workspace-panel" aria-labelledby="workspace-heading">
      <div className="workspace-header">
        <div>
          <h2 id="workspace-heading">{workspace.label}</h2>
          <p className="status">{environmentLabels[workspace.environment]} · Signed in as {session.user.displayName}</p>
        </div>
        <div className="workspace-actions">
          {session.canManageConnection && (
            <button type="button" disabled={leaving} aria-expanded={showConnection}
              onClick={() => setShowConnection(!showConnection)}>
              {showConnection ? "Back to reports" : "Connection setup"}
            </button>
          )}
          <button type="button" disabled={leaving} aria-expanded={switching} onClick={() => {
            setLeaveError(undefined);
            setSwitching(!switching);
          }}>
            {switching ? "Close workspace picker" : "Switch workspace"}
          </button>
          <button type="button" disabled={leaving} onClick={() => void leave()}>Sign out</button>
        </div>
      </div>
      {switching && <WorkspacePicker exclude={workspace.id} disabled={leaving} onSwitch={(id) => void leave(id)} />}
      {leaving && <p role="status">Ending this session…</p>}
      {leaveError && <p role="alert">{leaveError}</p>}
      {connection && (
        <div inert={leaving}>
          {showConnection && (
            <ConnectionSetup api={connection.api} workspaceId={workspace.id}
              onSaved={() => setConnectionRevision((revision) => revision + 1)} />
          )}
          <div hidden={showConnection}>
            <ReportWorkspace api={connection.api} draftScope={sessionDraftScope(session)} connectionRevision={connectionRevision} />
          </div>
        </div>
      )}
    </section>
  );
}

export function Workspace() {
  const [state, setState] = useState<SessionState>({ status: "loading" });
  useEffect(() => {
    if (state.status !== "loading") return;
    const controller = new AbortController();
    void readSession(controller.signal).then(
      (session) => {
        if (!controller.signal.aborted) setState({ status: "ready", session, resume: state.resume });
      },
      () => {
        if (!controller.signal.aborted) setState({ status: "failed", resume: state.resume });
      },
    );
    return () => controller.abort();
  }, [state]);

  const onSessionLost = useCallback((token: string, current?: Session) => {
    setState((previous) => {
      if (previous.status !== "ready" || previous.session.status !== "signedIn" || previous.session.csrfToken !== token) {
        return previous;
      }
      const resume = previous.session.workspace;
      return current ? { status: "ready", session: current, resume } : { status: "loading", resume };
    });
  }, []);

  if (state.status === "loading") return <p role="status">Checking your session…</p>;
  if (state.status !== "ready") return <p role="alert">Could not check your session. Reload the page to try again.</p>;
  const { session } = state;
  if (session.status === "signedOut") return <SignInWorkspace resume={state.resume} />;
  return <ActiveWorkspace key={session.csrfToken} session={session} onSessionLost={onSessionLost} />;
}

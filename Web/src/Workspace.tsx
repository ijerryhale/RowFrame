import { useEffect, useState, type ReactNode } from "react";
import { endSession, listWorkspaces, readSession, type Session, type WorkspaceSummary } from "./api/client";
import { ReportWorkspace } from "./reports/ReportWorkspace";

type SessionState =
  | { status: "loading" | "failed" }
  | { status: "ready"; session: Session };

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

function SignInWorkspace() {
  const [workspaces, setWorkspaces] = useState<WorkspaceSummary[] | "loading" | "failed">("loading");
  const parameters = new URLSearchParams(window.location.search);
  const message = signInMessage(parameters.get("signIn"));
  const selected = parameters.get("workspace");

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

  let picker: ReactNode;
  if (workspaces === "loading") {
    picker = <p role="status">Loading workspaces…</p>;
  } else if (workspaces === "failed") {
    picker = <p role="alert">Could not load workspaces. Reload the page to try again.</p>;
  } else if (workspaces.length === 0) {
    picker = <p>No workspaces are configured for sign-in.</p>;
  } else {
    const selectedWorkspace = workspaces.find(({ id }) => id === selected) ?? workspaces[0];
    picker = (
      <form className="sign-in-form" action="/auth/sign-in" method="get">
        <label htmlFor="sign-in-workspace">Workspace</label>
        <select id="sign-in-workspace" name="workspace" defaultValue={selectedWorkspace.id}>
          {workspaces.map(({ id, label, environment }) => (
            <option key={id} value={id}>{label} — {environmentLabels[environment]}</option>
          ))}
        </select>
        <button type="submit" className="sign-in">Sign in</button>
      </form>
    );
  }

  return (
    <section className="workspace-panel" aria-labelledby="workspace-heading">
      <h2 id="workspace-heading">Sign in to a workspace</h2>
      {message && <p role="alert">{message}</p>}
      {picker}
    </section>
  );
}

export function Workspace() {
  const [state, setState] = useState<SessionState>({ status: "loading" });
  const [signingOut, setSigningOut] = useState(false);
  const [signOutFailed, setSignOutFailed] = useState(false);

  useEffect(() => {
    const controller = new AbortController();
    void readSession(controller.signal).then(
      (session) => {
        if (!controller.signal.aborted) setState({ status: "ready", session });
      },
      () => {
        if (!controller.signal.aborted) setState({ status: "failed" });
      },
    );
    return () => controller.abort();
  }, []);

  if (state.status === "loading") return <p role="status">Checking your session…</p>;
  if (state.status !== "ready") return <p role="alert">Could not check your session. Reload the page to try again.</p>;

  const { session } = state;
  if (session.status === "signedOut") return <SignInWorkspace />;

  async function signOut(csrfToken: string) {
    setSigningOut(true);
    setSignOutFailed(false);
    try {
      await endSession(csrfToken);
      window.location.replace("/");
    } catch {
      setSignOutFailed(true);
      setSigningOut(false);
    }
  }

  return (
    <section className="workspace-panel" aria-labelledby="workspace-heading">
      <div className="workspace-header">
        <div>
          <h2 id="workspace-heading">{session.workspace.label}</h2>
          <p className="status">{environmentLabels[session.workspace.environment]} · Signed in as {session.user.displayName}</p>
        </div>
        <button type="button" disabled={signingOut} onClick={() => void signOut(session.csrfToken)}>
          {signingOut ? "Signing out…" : "Sign out"}
        </button>
      </div>
      {signOutFailed && <p role="alert">Could not sign out. Try again.</p>}
      <ReportWorkspace csrfToken={session.csrfToken} />
    </section>
  );
}

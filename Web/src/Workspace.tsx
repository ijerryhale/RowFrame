import { useEffect, useState } from "react";
import { endSession, readSession, type Session } from "./api/client";
import { ReportWorkspace } from "./reports/ReportWorkspace";

type SessionState =
  | { status: "loading" | "failed" }
  | { status: "ready"; session: Session };

function signInMessage(): string | undefined {
  switch (new URLSearchParams(window.location.search).get("signIn")) {
    case "unavailable": return "The development identity provider is unavailable. Start it and try again.";
    case "cancelled": return "Sign-in was cancelled.";
    case "failed": return "Sign-in could not be completed. Try again.";
  }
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
  if (session.status === "signedOut") {
    const message = signInMessage();
    return (
      <section className="workspace-panel" aria-labelledby="workspace-heading">
        <h2 id="workspace-heading">Sign in to the fixture workspace</h2>
        {message && <p role="alert">{message}</p>}
        <a className="sign-in" href="/auth/sign-in">Sign in</a>
      </section>
    );
  }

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
          <h2 id="workspace-heading">{session.workspace?.label ?? "Workspace access"}</h2>
          <p className="status">Signed in as {session.user.displayName}</p>
        </div>
        <button type="button" disabled={signingOut} onClick={() => void signOut(session.csrfToken)}>
          {signingOut ? "Signing out…" : "Sign out"}
        </button>
      </div>
      {signOutFailed && <p role="alert">Could not sign out. Try again.</p>}
      {session.workspace ? <ReportWorkspace csrfToken={session.csrfToken} /> : <p>This account has no workspace access.</p>}
    </section>
  );
}

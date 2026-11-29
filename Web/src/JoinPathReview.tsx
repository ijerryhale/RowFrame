//
//  JoinPathReview.tsx
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import { useEffect, useState, type FormEvent } from "react";
import type { JoinApproval, JoinApprovalRequest, JoinPath, JoinReview, VerifiedJoin, WorkspaceApi } from "./api/client";

type ConnectionApi = ReturnType<WorkspaceApi["connectionSetup"]>;
const sourceLabel = ({ schema, name }: JoinPath["target"]) => `${schema}.${name}`;
const emptyPair = { baseColumn: "", targetColumn: "" };

function Evidence({ candidate }: { candidate: VerifiedJoin }) {
  const { evidence, relationship } = candidate;
  const key = evidence.method === "viewScan" ? "View uniqueness check" : `Target unique key ${evidence.targetUniqueKey}`;
  return <p>{relationship === "oneToOne" ? "One to one" : "Many to one"} · {key}
    {evidence.foreignKey && ` · Foreign key ${evidence.foreignKey}`}
    {evidence.baseUniqueKey && ` · Base unique key ${evidence.baseUniqueKey}`}
  </p>;
}

function ManualMapping({ disabled, onVerify }: { disabled: boolean; onVerify: (path: JoinPath) => Promise<void> }) {
  const [path, setPath] = useState<JoinPath>({ target: { schema: "", name: "" }, pairs: [emptyPair] });
  function setColumn(index: number, side: keyof typeof emptyPair, value: string) {
    setPath((current) => ({
      ...current, pairs: current.pairs.map((pair, position) => position === index ? { ...pair, [side]: value } : pair),
    }));
  }

  return <form className="connection-form" aria-label="Verify a mapped join" onSubmit={(event) => {
    event.preventDefault();
    void onVerify(path);
  }}>
    <fieldset disabled={disabled}>
      <legend>Verify a mapped join</legend>
      <div className="connection-fields">
        <label>Target schema
          <input required maxLength={64} value={path.target.schema}
            onChange={({ target }) => setPath({ ...path, target: { ...path.target, schema: target.value } })} />
        </label>
        <label>Target table or view
          <input required maxLength={64} value={path.target.name}
            onChange={({ target }) => setPath({ ...path, target: { ...path.target, name: target.value } })} />
        </label>
      </div>
      {path.pairs.map((pair, index) => <div className="connection-fields shared-option" key={index}>
        <label>Base column
          <input required maxLength={64} value={pair.baseColumn}
            onChange={({ target }) => setColumn(index, "baseColumn", target.value)} />
        </label>
        <label>Target column
          <input required maxLength={64} value={pair.targetColumn}
            onChange={({ target }) => setColumn(index, "targetColumn", target.value)} />
        </label>
        {path.pairs.length > 1 && <button type="button" onClick={() =>
          setPath({ ...path, pairs: path.pairs.filter((_, position) => position !== index) })}>Remove column pair</button>}
      </div>)}
      <div className="connection-actions">
        <button type="button" disabled={path.pairs.length >= 16} onClick={() =>
          setPath({ ...path, pairs: [...path.pairs, emptyPair] })}>Add column pair</button>
        <button type="submit">Verify mapping</button>
      </div>
    </fieldset>
  </form>;
}

function ApprovalEditor({ candidate, saved, grain, disabled, onApprove }: {
  candidate: VerifiedJoin; saved?: JoinApproval; grain: string; disabled: boolean;
  onApprove: (input: JoinApprovalRequest) => Promise<void>;
}) {
  const [baseGrain, setBaseGrain] = useState(saved?.baseGrain ?? grain);
  const [direction, setDirection] = useState<JoinApprovalRequest["direction"] | "">("");
  const [joinType, setJoinType] = useState<JoinApprovalRequest["joinType"] | "">("");
  const [reviewed, setReviewed] = useState<boolean[]>(() => candidate.path.pairs.map(() => false));
  const complete = direction && joinType && reviewed.every(Boolean) && baseGrain.trim();

  function approve(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (!complete || !direction || !joinType) return;
    void onApprove({
      path: candidate.path, direction, joinType, baseGrain: baseGrain.trim(),
      relationship: candidate.relationship, evidenceRevision: candidate.evidenceRevision, expectedRevision: saved?.revision,
    });
  }

  return <form className="connection-form" aria-label="Approve a join" onSubmit={approve}>
    <fieldset disabled={disabled}>
      <legend>Review {sourceLabel(candidate.path.target)}</legend>
      <Evidence candidate={candidate} />
      <div className="connection-fields">
        <label>Base row grain
          <input required maxLength={240} value={baseGrain} onChange={({ target }) => setBaseGrain(target.value)} />
        </label>
        <label>Join direction
          <select required value={direction} onChange={({ target }) => setDirection(target.value ? candidate.direction : "")}>
            <option value="">Choose direction</option>
            <option value={candidate.direction}>{sourceLabel(candidate.base)} → {sourceLabel(candidate.path.target)}</option>
          </select>
        </label>
        <label>Join type
          <select required value={joinType} onChange={({ target }) => setJoinType(target.value as typeof joinType)}>
            <option value="">Choose join type</option>
            <option value="left">Left join (keep unmatched base rows)</option>
            <option value="inner">Inner join (matched rows only)</option>
          </select>
        </label>
      </div>
      <fieldset className="join-column-pairs">
        <legend>Confirm each column pair</legend>
        {candidate.path.pairs.map(({ baseColumn, targetColumn }, index) => (
          <label className="checkbox-label" key={baseColumn}>
            <input type="checkbox" checked={reviewed[index]} onChange={({ target }) =>
              setReviewed((current) => current.map((checked, position) => position === index ? target.checked : checked))} />
            {baseColumn} → {targetColumn}
          </label>
        ))}
      </fieldset>
      <button type="submit" disabled={!complete}>Approve join</button>
    </fieldset>
  </form>;
}

export function JoinPathReview({ sourceId, grain, connection }: { sourceId: string; grain: string; connection: ConnectionApi }) {
  const [open, setOpen] = useState(false);
  const [reload, setReload] = useState(0);
  const [review, setReview] = useState<JoinReview>();
  const [selected, setSelected] = useState<VerifiedJoin>();
  const [working, setWorking] = useState(false);
  const [feedback, setFeedback] = useState<{ message: string; error?: boolean }>();

  useEffect(() => {
    if (!open) return;
    const controller = new AbortController();
    void connection.reviewJoins(sourceId, controller.signal).then(
      (value) => { if (!controller.signal.aborted) setReview(value); },
      (error: Error) => { if (!controller.signal.aborted) setFeedback({ message: error.message, error: true }); },
    );
    return () => controller.abort();
  }, [connection, open, reload, sourceId]);

  async function verify(path: JoinPath) {
    setWorking(true);
    setSelected(undefined);
    setFeedback(undefined);
    try {
      setSelected(await connection.verifyJoin(sourceId, path));
    } catch (error) {
      setFeedback({ message: (error as Error).message, error: true });
    } finally {
      setWorking(false);
    }
  }

  async function approve(input: JoinApprovalRequest) {
    setWorking(true);
    setFeedback(undefined);
    try {
      const approval = await connection.approveJoin(sourceId, input);
      setReview((current) => current && ({
        ...current, approvals: [...current.approvals.filter(({ candidate }) => candidate.id !== approval.candidate.id), approval],
      }));
      setSelected(undefined);
      setFeedback({ message: "Join approved." });
    } catch (error) {
      setFeedback({ message: (error as Error).message, error: true });
    } finally {
      setWorking(false);
    }
  }

  return <details className="join-path-review" onToggle={(event) => {
    if (event.target === event.currentTarget) setOpen(event.currentTarget.open);
  }}>
    <summary>Join paths</summary>
    {review && <>
      <button type="button" disabled={working} onClick={() => {
        setFeedback(undefined);
        setSelected(undefined);
        setReview(undefined);
        setReload((count) => count + 1);
      }}>Recheck evidence</button>
      {review.candidates.filter(({ id }) => !review.approvals.some(({ candidate }) => candidate.id === id)).map((candidate) => (
        <div className="shared-option" key={candidate.id}>
          <strong>{sourceLabel(candidate.path.target)}</strong>
          <Evidence candidate={candidate} />
          <button type="button" disabled={working} onClick={() => {
            setFeedback(undefined);
            setSelected(candidate);
          }}>Review candidate</button>
        </div>
      ))}
      {review.approvals.map(({ candidate, status, joinType, baseGrain }) => (
        <div className="shared-option" key={candidate.id}>
          <strong>{sourceLabel(candidate.path.target)} · {status === "approved" ? "Approved" : "Needs review"}</strong>
          <Evidence candidate={candidate} />
          <p>{baseGrain} · {joinType === "left" ? "Left join" : "Inner join"}</p>
          <button type="button" disabled={working} onClick={() => void verify(candidate.path)}>Review again</button>
        </div>
      ))}
      {review.candidates.length === 0 && review.approvals.length === 0 && <p>No verified foreign-key candidates.</p>}
      {selected && <ApprovalEditor key={selected.evidenceRevision} candidate={selected} grain={grain} disabled={working}
        saved={review.approvals.find(({ candidate }) => candidate.id === selected.id)} onApprove={approve} />}
      <ManualMapping disabled={working} onVerify={verify} />
    </>}
    {!review && !feedback && <p role="status">Checking join evidence…</p>}
    {!review && feedback && <button type="button" onClick={() => {
      setFeedback(undefined);
      setReload((count) => count + 1);
    }}>Retry join review</button>}
    {feedback && <p className={feedback.error ? "report-error" : "status"} role={feedback.error ? "alert" : "status"}>{feedback.message}</p>}
  </details>;
}

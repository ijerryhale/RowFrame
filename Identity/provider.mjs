//
//  provider.mjs
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import { generateKeyPairSync, randomBytes, randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";
import { createServer } from "node:https";
import { pathToFileURL } from "node:url";
import Provider from "oidc-provider";

const fixtureAccounts = new Map([
  ["fixture-admin", "Fixture Development administrator"],
  ["fixture-test-admin", "Fixture Test administrator"],
  ["fixture-analyst", "Fixture analyst"],
  ["fixture-restricted", "Fixture restricted analyst"],
  ["fixture-peer", "Fixture peer analyst"],
  ["fixture-viewer", "Workspace member without dataset access"],
  ["fixture-outsider", "Account outside the workspace"],
]);
function renderInteraction(res, isLogin, environment, accounts) {
  const buttons = isLogin
    ? [...accounts].map(([id, label]) => `<button name="account" value="${id}">${label}</button>`).join("")
    : '<button name="action" value="consent">Continue to RowFrame</button>';
  res.writeHead(200, { "Content-Type": "text/html; charset=utf-8" });
  res.end(`<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>RowFrame development sign-in</title><style>
body { margin: 3rem auto; max-width: 32rem; padding: 0 1rem; font: 1rem/1.5 system-ui; color: #172635; }
button { display: block; margin: .75rem 0; padding: .6rem .9rem; font: inherit; cursor: pointer; }
</style></head><body><main><h1>${isLogin ? "Choose a fixture account" : "Allow RowFrame sign-in"}</h1>
<p>RowFrame fixture sign-in · ${environment}</p>
<form method="post">${buttons}<button name="action" value="cancel">Cancel</button></form></main></body></html>`);
}

async function interact(req, res, uid, { provider, clientId, environment, accounts, appOrigin }) {
  res.setHeader("Cache-Control", "no-store");
  // Preserve the Origin on same-origin form submissions without sending referrers across origins.
  res.setHeader("Referrer-Policy", "same-origin");
  res.setHeader("Content-Security-Policy", `default-src 'none'; style-src 'unsafe-inline'; form-action 'self' ${appOrigin}; frame-ancestors 'none'; base-uri 'none'`);

  if (req.method !== "GET" && (req.method !== "POST" || req.headers.origin !== provider.issuer)) {
    res.writeHead(403).end("Request denied");
    return;
  }

  const details = await provider.interactionDetails(req, res);
  if (details.uid !== uid || details.params.client_id !== clientId) {
    res.writeHead(400).end("Invalid sign-in request");
    return;
  }
  if (req.method === "GET") {
    renderInteraction(res, details.prompt.name === "login", environment, accounts);
    return;
  }

  let body = "";
  for await (const chunk of req.setEncoding("utf8")) {
    body += chunk;
    if (body.length > 1024) throw new Error("Invalid interaction body");
  }
  const form = new URLSearchParams(body);
  const action = form.get("action");
  const account = form.get("account");
  if (action === "cancel") {
    await provider.interactionFinished(req, res, { error: "access_denied" }, { mergeWithLastSubmission: false });
  } else if (details.prompt.name === "login" && accounts.has(account)) {
    await provider.interactionFinished(req, res, { login: { accountId: account } }, { mergeWithLastSubmission: false });
  } else if (details.prompt.name === "consent" && action === "consent" && details.session?.accountId) {
    const grant = details.grantId
      ? await provider.Grant.find(details.grantId)
      : new provider.Grant({ accountId: details.session.accountId, clientId });
    grant.addOIDCScope("openid");
    await provider.interactionFinished(req, res, { consent: { grantId: await grant.save() } });
  } else {
    res.writeHead(400).end("Invalid fixture account or interaction");
  }
}

export function startProvider({ port, clientId, environment, clientSecret, tls, appOrigin, accounts, configure }) {
  const issuer = `https://127.0.0.1:${port}`;
  const { privateKey } = generateKeyPairSync("rsa", { modulusLength: 2048 });
  const signingKey = { ...privateKey.export({ format: "jwk" }), alg: "RS256", use: "sig", kid: randomUUID() };
  const provider = new Provider(issuer, {
    clients: [{
      client_id: clientId,
      client_secret: clientSecret,
      redirect_uris: [appOrigin + "/auth/callback"],
      response_types: ["code"],
      grant_types: ["authorization_code"],
      token_endpoint_auth_method: "client_secret_basic",
      id_token_signed_response_alg: "RS256",
    }],
    scopes: ["openid"],
    features: { devInteractions: { enabled: false } },
    jwks: { keys: [signingKey] },
    pkce: { required: () => true },
    ttl: { Interaction: 300, Session: 3600, Grant: 3600, AuthorizationCode: 120, AccessToken: 300, IdToken: 300 },
    cookies: {
      keys: [randomBytes(32).toString("base64url")],
      // The fixture issuers share a host, so a different port does not isolate their cookies.
      names: {
        session: `${clientId}-session`,
        interaction: `${clientId}-interaction`,
        resume: `${clientId}-resume`,
      },
      long: { secure: true, httpOnly: true, sameSite: "lax" },
      short: { secure: true, httpOnly: true, sameSite: "lax" },
    },
    interactions: { url: (_ctx, interaction) => `/interaction/${interaction.uid}` },
    findAccount: (_ctx, id) => accounts.has(id) ? { accountId: id, claims: () => ({ sub: id }) } : undefined,
  });
  configure?.(provider, privateKey);
  const oidc = provider.callback();
  const interactions = { provider, clientId, environment, accounts, appOrigin };
  return createServer(tls, (req, res) => {
    const interaction = /^\/interaction\/([\w-]+)$/.exec(req.url);
    if (!interaction) {
      oidc(req, res);
      return;
    }
    void interact(req, res, interaction[1], interactions).catch(() => {
      if (!res.headersSent) res.writeHead(400);
      res.end("Sign-in interaction expired or failed. Return to RowFrame to try again.");
    });
  }).listen(port, "127.0.0.1", () => console.log(`${environment} fixture identity provider at ${issuer}`));
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const secretFile = process.env.ROWFRAME_OIDC_SECRET_FILE ?? new URL("../.tls/oidc-client-secret", import.meta.url);
  const clientSecret = readFileSync(secretFile, "utf8").trim();
  if (!/^[0-9a-f]{64}$/.test(clientSecret)) {
    throw new Error("Create the development OIDC client secret using the README instructions.");
  }
  const tls = {
    cert: readFileSync(process.env.ROWFRAME_TLS_CERT ?? new URL("../.tls/localhost.pem", import.meta.url)),
    key: readFileSync(process.env.ROWFRAME_TLS_KEY ?? new URL("../.tls/localhost-key.pem", import.meta.url)),
  };
  const shared = { appOrigin: "https://127.0.0.1:8443", accounts: fixtureAccounts, clientSecret, tls };
  startProvider({ ...shared, port: 8444, clientId: "rowframe-local", environment: "Development" });
  startProvider({ ...shared, port: 8445, clientId: "rowframe-test", environment: "Test" });
}

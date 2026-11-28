import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { createHash } from "node:crypto";
import { once } from "node:events";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { setTimeout as pause } from "node:timers/promises";

export async function until(action, description, timeout = 10_000) {
  const deadline = Date.now() + timeout;
  let cause;
  do {
    try {
      const result = await action();
      if (result) return result;
    } catch (error) {
      cause = error;
    }
    await pause(75);
  } while (Date.now() < deadline);
  throw new Error(description, { cause });
}

async function loopbackPort() {
  const server = createServer().listen(0, "127.0.0.1");
  await once(server, "listening");
  const { port } = server.address();
  await new Promise((resolve, reject) => server.close((error) => error ? reject(error) : resolve()));
  return port;
}

export async function withDesktop(browser, certificate, exercise) {
  assert.equal(process.platform, "darwin", "The automated desktop fixture uses macOS.");
  assert.ok(["safari", "edge"].includes(browser), "Choose safari or edge.");
  let child, socket, profile, evaluate, navigate, pressKey, typeText, clickAt, dragBetween, endSession;
  let launchError;
  function launch(command, args) {
    child = spawn(command, args, { stdio: "ignore" });
    child.once("error", (error) => { launchError = error; });
  }
  async function ready(action, label) {
    try {
      return await until(() => {
        if (launchError || child.exitCode !== null) throw launchError ?? new Error(label + " exited.");
        return action();
      }, label);
    } catch (error) {
      throw launchError ?? error;
    }
  }

  try {
    if (browser === "safari") {
      const port = await loopbackPort();
      const base = "http://127.0.0.1:" + port;
      async function driver(path, method = "GET", body) {
        const response = await fetch(base + path, { method, redirect: "error", signal: AbortSignal.timeout(12_000),
          headers: { "Content-Type": "application/json" }, body: body === undefined ? undefined : JSON.stringify(body) });
        const { value } = await response.json();
        if (!response.ok) throw new Error(value?.message ?? "SafariDriver request failed.");
        return value;
      }
      launch("/usr/bin/safaridriver", ["--port", String(port)]);
      await ready(() => driver("/status"), "SafariDriver did not start.");
      const session = await driver("/session", "POST", { capabilities: { alwaysMatch: { browserName: "Safari" } } });
      const path = "/session/" + session.sessionId;
      console.log("Safari", session.capabilities.browserVersion);
      endSession = () => driver(path, "DELETE");
      navigate = (url) => driver(path + "/url", "POST", { url });
      evaluate = (fn, ...args) => driver(path + "/execute/sync", "POST", {
        script: "return (" + fn.toString() + ").apply(null, arguments)", args,
      });
      const stroke = (value) => [{ type: "keyDown", value }, { type: "keyUp", value }];
      const keys = (actions) => driver(path + "/actions", "POST", { actions: [{ type: "key", id: "keyboard", actions }] });
      pressKey = (key, withOption = false) => {
        const actions = stroke({ Tab: "\uE004", Enter: "\uE006" }[key] ?? key);
        const [optionDown, optionUp] = stroke("\uE00A");
        return keys(withOption ? [optionDown, ...actions, optionUp] : actions);
      };
      typeText = (text) => keys([...text].flatMap(stroke));
      clickAt = (point) => driver(path + "/actions", "POST", { actions: [{ type: "pointer", id: "mouse",
        parameters: { pointerType: "mouse" }, actions: [
          { type: "pointerMove", origin: "viewport", ...point }, { type: "pointerDown", button: 0 }, { type: "pointerUp", button: 0 },
        ] }] });
    } else {
      const app = process.env.ROWFRAME_EDGE_APP ?? "/Applications/Microsoft Edge.app";
      const key = execFileSync("openssl", ["x509", "-in", certificate, "-pubkey", "-noout"]);
      const der = execFileSync("openssl", ["pkey", "-pubin", "-outform", "DER"], { input: key });
      const pin = createHash("sha256").update(der).digest("base64");
      profile = mkdtempSync(join(tmpdir(), "rowframe-edge-"));
      launch(join(app, "Contents/MacOS/Microsoft Edge"), [
        "--headless=new", "--window-size=1400,1000", "--remote-debugging-port=0", "--remote-debugging-address=127.0.0.1",
        "--disable-background-networking", "--no-first-run", "--no-default-browser-check", "--disable-extensions",
        "--disable-component-update", "--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1",
        "--user-data-dir=" + profile, "--ignore-certificate-errors-spki-list=" + pin, "about:blank",
      ]);
      const port = await ready(() => readFileSync(join(profile, "DevToolsActivePort"), "utf8").split("\n")[0],
        "Edge did not open a debugging port.");
      const tabs = await (await fetch("http://127.0.0.1:" + port + "/json/list", { signal: AbortSignal.timeout(5000) })).json();
      const endpoint = new URL(tabs.find(({ type }) => type === "page").webSocketDebuggerUrl);
      assert.equal(endpoint.host, "127.0.0.1:" + port);
      socket = new WebSocket(endpoint);
      await once(socket, "open", { signal: AbortSignal.timeout(5000) });
      let sequence = 0;
      const pending = new Map();
      socket.addEventListener("message", ({ data }) => {
        const message = JSON.parse(data);
        pending.get(message.id)?.(message);
      });
      function send(method, params) {
        return new Promise((resolve, reject) => {
          const id = ++sequence;
          const timer = setTimeout(() => {
            pending.delete(id);
            reject(new Error(method + " timed out."));
          }, 10_000);
          pending.set(id, ({ result, error }) => {
            clearTimeout(timer);
            pending.delete(id);
            if (error) reject(new Error(error.message));
            else resolve(result);
          });
          socket.send(JSON.stringify({ id, method, params }));
        });
      }
      assert.match((await send("Browser.getVersion")).userAgent, /Edg\//);
      const version = execFileSync("/usr/libexec/PlistBuddy", ["-c", "Print CFBundleShortVersionString",
        join(app, "Contents/Info.plist")], { encoding: "utf8" }).trim();
      console.log("Microsoft Edge", version);
      navigate = (url) => send("Page.navigate", { url });
      evaluate = async (fn, ...args) => {
        const result = await send("Runtime.evaluate", {
          expression: "(" + fn.toString() + ").apply(null," + JSON.stringify(args) + ")", returnByValue: true,
        });
        if (result.exceptionDetails) throw new Error(result.exceptionDetails.exception?.description ?? result.exceptionDetails.text);
        return result.result.value;
      };
      pressKey = async (key) => {
        const letter = /^[a-z]$/.test(key) ? key.toUpperCase() : undefined;
        const code = letter ? "Key" + letter : key === " " ? "Space" : key;
        const windowsVirtualKeyCode = letter?.charCodeAt(0) ?? { Tab: 9, Enter: 13, " ": 32 }[key];
        const text = letter || key === " " ? key : key === "Enter" ? "\r" : "";
        await send("Input.dispatchKeyEvent", { type: text ? "keyDown" : "rawKeyDown", key, code, windowsVirtualKeyCode, text });
        await send("Input.dispatchKeyEvent", { type: "keyUp", key, code, windowsVirtualKeyCode });
      };
      typeText = (text) => send("Input.insertText", { text });
      const mouse = (type, point, buttons) => send("Input.dispatchMouseEvent", {
        ...point, type, buttons, button: buttons || type === "mouseReleased" ? "left" : "none", clickCount: 1,
      });
      clickAt = async (point) => {
        await mouse("mouseMoved", point, 0);
        await mouse("mousePressed", point, 1);
        await mouse("mouseReleased", point, 0);
      };
      dragBetween = async (from, to) => {
        await mouse("mouseMoved", from, 0);
        await mouse("mousePressed", from, 1);
        await mouse("mouseMoved", { x: from.x + (to.x < from.x ? -7 : 7), y: from.y }, 1);
        for (const step of [0.12, 0.35, 0.6, 0.85, 1, 1]) {
          await mouse("mouseMoved", { x: Math.round(from.x + (to.x - from.x) * step),
            y: Math.round(from.y + (to.y - from.y) * step) }, 1);
        }
        await mouse("mouseReleased", to, 0);
      };
    }
    console.log("macOS", execFileSync("sw_vers", ["-productVersion"], { encoding: "utf8" }).trim());
    await exercise({ evaluate, navigate, pressKey, typeText, clickAt, dragBetween });
  } finally {
    await endSession?.().catch(() => {});
    socket?.close();
    if (child && child.pid && child.exitCode === null && child.signalCode === null) {
      const exited = once(child, "exit");
      child.kill();
      await Promise.race([exited, pause(1500)]);
    }
    if (profile) rmSync(profile, { recursive: true, force: true });
  }
}

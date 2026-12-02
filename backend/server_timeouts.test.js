const assert = require("node:assert/strict");
const { spawn } = require("node:child_process");
const { once } = require("node:events");
const fs = require("node:fs/promises");
const http = require("node:http");
const https = require("node:https");
const net = require("node:net");
const os = require("node:os");
const path = require("node:path");
const test = require("node:test");
const {
  applyServerTimeouts, CLIENT_IDLE_TIMEOUT_MS, KEEP_ALIVE_TIMEOUT_MS, HEADERS_TIMEOUT_MS,
} = require("./misc/server_timeouts");

const freePort = async () => {
  const server = net.createServer().listen(0, "127.0.0.1");
  await once(server, "listening");
  const { port } = server.address();
  await new Promise((resolve) => server.close(resolve));
  return port;
};

const get = (options) => new Promise((resolve, reject) => {
  const request = http.get(options, (response) => {
    response.resume();
    response.on("end", () => resolve({
      keepAlive: response.headers["keep-alive"], reused: request.reusedSocket,
    }));
  });
  request.on("error", reject);
});

test("idle connections outlive the idle timeout of the app", () => {
  for (const server of [http.createServer(), https.createServer()]) {
    applyServerTimeouts(server);
    assert.ok(server.keepAliveTimeout > CLIENT_IDLE_TIMEOUT_MS);
    assert.equal(server.keepAliveTimeout, KEEP_ALIVE_TIMEOUT_MS);
    assert.equal(server.headersTimeout, HEADERS_TIMEOUT_MS);
    assert.ok(server.headersTimeout <= server.requestTimeout);
  }
});

test("the app's sync idle timeout matches the one the server expects", async () => {
  const source = await fs.readFile(
    path.join(__dirname, "../frontend/lib/backend/failedRequestManager.dart"), "utf8");
  const minutes = /client\.idleTimeout = Duration\(minutes: (\d+)\)/.exec(source);
  assert.ok(minutes, "idleTimeout not found");
  assert.equal(Number(minutes[1]) * 60_000, CLIENT_IDLE_TIMEOUT_MS);
});

test("headersTimeout does not close an idle connection", async (context) => {
  const server = http.createServer({ connectionsCheckingInterval: 50 }, (req, res) => res.end("ok"));
  server.keepAliveTimeout = 5_000;
  server.headersTimeout = 200;
  const agent = new http.Agent({ keepAlive: true, maxSockets: 1 });
  context.after(() => { agent.destroy(); server.close(); });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  const options = { host: "127.0.0.1", port: server.address().port, agent };
  await get(options);
  await new Promise((resolve) => setTimeout(resolve, 800));
  assert.equal((await get(options)).reused, true);
});

test("the started backend announces the long keep-alive", async (context) => {
  // an empty working directory, so that no local .env file is loaded
  const directory = await fs.mkdtemp(path.join(os.tmpdir(), "inspector-timeouts-"));
  const port = await freePort();
  const backend = spawn(process.execPath, [path.join(__dirname, "index.js")], {
    cwd: directory,
    env: { PATH: process.env.PATH, PORT: String(port), isInsecure: "true", IMG_ROOT_PATH: directory, API_KEY: "test-key" },
    stdio: ["ignore", "ignore", "pipe"],
  });
  context.after(async () => {
    backend.kill();
    if (backend.exitCode === null && backend.signalCode === null) await once(backend, "exit");
    await fs.rm(directory, { recursive: true, force: true });
  });
  let errors = "";
  await new Promise((resolve, reject) => {
    backend.stderr.on("data", (chunk) => {
      errors += chunk;
      if (errors.includes(`App running on port ${port}`)) resolve();
    });
    backend.on("exit", () => reject(new Error(errors)));
  });
  const agent = new http.Agent({ keepAlive: true });
  context.after(() => agent.destroy());
  const response = await get({ host: "127.0.0.1", port, path: "/", agent });
  assert.equal(response.keepAlive, `timeout=${KEEP_ALIVE_TIMEOUT_MS / 1000}`);
});

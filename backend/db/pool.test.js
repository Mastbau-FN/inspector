const assert = require("node:assert/strict");
const { once } = require("node:events");
const net = require("node:net");
const test = require("node:test");

const { Pool } = require("pg");
const logger = require("../misc/logger");
const pool = require("./pool").db.pool;

test("a failing idle connection is logged and does not end the process", (context) => {
  const events = [];
  context.mock.method(logger, "logEvent", (...event) => events.push(event));

  // without a listener this throws, as it does in the running process
  assert.doesNotThrow(() => pool.emit(
    "error", Object.assign(new Error("terminating connection"), { code: "57P01" }), {}));

  assert.equal(events.length, 1);
  const [level, scope, event, , fields] = events[0];
  assert.deepEqual([level, scope, event], ["error", "database", "idle-connection-failed"]);
  assert.equal(fields.errorCode, "57P01");
});

// A minimal PostgreSQL server that accepts a login and closes the connection later.
const fakeDatabase = async (context) => {
  const sockets = [];
  const message = (type, body) => {
    const header = Buffer.alloc(5);
    header.write(type);
    header.writeInt32BE(body.length + 4, 1);
    return Buffer.concat([header, body]);
  };
  const ready = message("Z", Buffer.from("I"));
  const server = net.createServer((socket) => {
    sockets.push(socket);
    socket.on("error", () => {});
    socket.once("data", () => {
      socket.write(Buffer.concat([message("R", Buffer.alloc(4)), ready]));
      socket.on("data", (data) => {
        if (data[0] === "Q".charCodeAt(0)) {
          socket.write(Buffer.concat([message("C", Buffer.from("SELECT 0\0")), ready]));
        }
      });
    });
  }).listen(0, "127.0.0.1");
  await once(server, "listening");
  context.after(() => { sockets.forEach((socket) => socket.destroy()); server.close(); });
  return { port: server.address().port, drop: () => sockets.forEach((socket) => socket.destroy()) };
};

test("a database restart drops idle connections and later queries reconnect", async (context) => {
  context.mock.method(logger, "logEvent", () => {});
  const database = await fakeDatabase(context);
  const restarted = new Pool({ host: "127.0.0.1", port: database.port, user: "test", database: "test", password: "test" });
  context.after(() => restarted.end());
  // same listener as the backend's pool
  for (const listener of pool.listeners("error")) restarted.on("error", listener);
  assert.ok(restarted.listenerCount("error") > 0, "the backend's pool has no error listener");

  await restarted.query("SELECT");
  const failed = once(restarted, "remove");
  database.drop();
  await failed;

  await restarted.query("SELECT");
  assert.equal(restarted.totalCount, 1);
});

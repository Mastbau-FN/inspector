const assert = require("node:assert/strict");
const { once } = require("node:events");
const fs = require("node:fs/promises");
const os = require("node:os");
const path = require("node:path");
const test = require("node:test");
const express = require("express");
const multer = require("multer");

// has to be known before the file storage is loaded
process.env.IMG_ROOT_PATH = path.join(os.tmpdir(), "inspector-data-safety-root");
process.env.API_KEY = "test-key";

const logger = require("../misc/logger");
const pool = require("./pool").db.pool;
const queries = require("./queries");
const api = require("../api");
const auth = require("../auth/auth");
const imageFilesystem = require("../images/filesystem");
const imageHashes = require("../images/hash");
const { mstorage } = require("../images/storage");
const { generateFieldParser } = require("../misc/json_helper");
const { withoutClientPaths, safeFolderName } = require("../misc/client_paths");

const quiet = (context) => context.mock.method(logger, "logEvent", () => {});

const mockDatabase = (context, answer = () => undefined) => {
  const calls = [];
  context.mock.method(pool, "asyncQuery", async (sql, parameters) => {
    calls.push({ sql, parameters });
    return (await answer(sql, parameters)) ?? { rows: [], rowCount: 0 };
  });
  return calls;
};

const temporaryDirectory = async (context) => {
  const directory = await fs.mkdtemp(path.join(os.tmpdir(), "inspector-data-safety-"));
  context.after(() => fs.rm(directory, { recursive: true, force: true }));
  return directory;
};

const exists = (file) => fs.access(file).then(() => true, () => false);

const response = () => {
  const res = { headersSent: false };
  res.status = (code) => { res.code = code; return res; };
  res.json = (body) => { res.body = body; res.headersSent = true; return res; };
  return res;
};

test("the first photo of a defect stores only the main image, not its outdated snapshot", async (context) => {
  quiet(context);
  const calls = mockDatabase(context, (sql) => {
    if (/SELECT/.test(sql)) {
      return { rows: [{ PjNr: 1, LinkOrdner: "S:\\project\\defect", Link: "S:\\project\\defect\\no_default_picture_yet" }] };
    }
    return { rows: [], rowCount: 1 };
  });
  const res = response();
  // EREArt 5201 is what was saved when the photo was queued, the entry has been
  // changed to 5203 since.
  await api.fileUpload({
    files: [{}],
    user: { Def_Login_ID: 10 },
    body: { type: "defect", data: { PjNr: 1, E1: 1, E2: 2, E3: 3, EREArt: 5201, LangText: "old", Zusatz_Info: "old" } },
    __pending_set_main_hash: "hash",
    __pending_set_main_link: "S:/project/defect/02_12_2026_22_42_13.jpg",
    __uploaded_images: [],
  }, res);
  const writes = calls.filter(({ sql }) => /UPDATE/.test(sql));
  assert.equal(writes.length, 1);
  assert.doesNotMatch(writes[0].sql, /LangText|Zusatz_Info|KurzText|SET[^;]*"EREArt"\s*=\s*\$/);
  assert.deepEqual(writes[0].parameters.slice(0, 5), [1, 1, 2, 3, "S:/project/defect/02_12_2026_22_42_13.jpg"]);
});

test("a main image never replaces the folder of an entry", async (context) => {
  quiet(context);
  const hash = imageHashes.memorize("/srv/images/project/defect", "", "chosen.jpg");
  const calls = mockDatabase(context, (sql) => /SELECT/.test(sql)
    ? { rows: [{ LinkOrdner: "project/defect", Link: "project/defect/old.jpg" }] }
    : { rows: [], rowCount: 1 });
  const res = response();
  await api.setMainImgByHash({ body: { type: "defect", hash, data: { PjNr: 1, E1: 1, E2: 2, E3: 3 } } }, res, assert.ifError);
  assert.equal(res.code, 200);
  const write = calls.find(({ sql }) => /UPDATE/.test(sql));
  assert.equal(write.parameters[4], "project/defect/chosen.jpg");
  assert.doesNotMatch(write.sql, /LinkOrdner/);
});

test("an unknown hash or missing entry does not hang or write anything", async (context) => {
  quiet(context);
  const calls = mockDatabase(context);
  for (const body of [{}, { hash: "unknown", data: { PjNr: 1 } }, { type: "defect", hash: imageHashes.memorize("/a", "", "b.jpg") }]) {
    const res = response();
    await api.setMainImgByHash({ body }, res, assert.ifError);
    assert.equal(res.code, 200);
  }
  assert.deepEqual(calls, []);
});

test("a photo of an unresolved local entry does not change its parent", async (context) => {
  const calls = mockDatabase(context);
  assert.equal(await queries.setMainImage({ type: "defect", data: { PjNr: 1, E1: 1, E2: 2, E3: -1 } }, "a.jpg"), false);
  assert.equal(await queries.setMainImage({ type: "unknown", data: { PjNr: 1, E1: 1 } }, "a.jpg"), false);
  assert.deepEqual(calls, []);
});

test("updating an inspection keeps texts the app does not know", async (context) => {
  const calls = mockDatabase(context);
  await queries.update({ type: "location", data: { PjNr: 7, langText: null, Eigentuemer: "Owner" } }, 10);
  const part2 = calls.find(({ sql }) => /"LangText"/.test(sql));
  assert.match(part2.sql, /COALESCE\(\$2,"LangText"\)/);
  assert.match(part2.sql, /COALESCE\(\$3,"Zusatz_Info"\)/);
  assert.match(part2.sql, /"EventID" = 1910/);
  assert.deepEqual(part2.parameters.slice(0, 3), [7, null, null]);
});

test("an inspection text sent by the app is stored", async (context) => {
  const calls = mockDatabase(context);
  await queries.update({ type: "location", data: { PjNr: 7, langText: "new text" } }, 10);
  assert.equal(calls.find(({ sql }) => /"LangText"/.test(sql)).parameters[1], "new text");
});

test("client-supplied storage paths are never stored", async (context) => {
  quiet(context);
  const evil = { Link: "/home/node/api/.env", LinkOrdner: "/home/node/api" };
  const ids = { PjNr: 1, E1: 1, E2: 2, E3: 3 };
  const calls = mockDatabase(context, () => ({ rows: [{ E1: 1, firstNonNull: () => "S:/project/x.jpg", Link: "S:/project/x.jpg" }], rowCount: 1 }));
  for (const type of ["category", "checkpoint", "defect", "location"]) {
    await queries.update({ type, data: { ...ids, ...evil } }, 10);
    if (type !== "location") await queries.addNew({ type, data: { ...ids, ...evil } }, "TEST", 10);
  }
  for (const { parameters } of calls) {
    assert.ok(!(parameters ?? []).some((value) => String(value).includes("/home/node")), JSON.stringify(parameters));
  }
  assert.deepEqual(withoutClientPaths({ ...ids, ...evil }), ids);
});

test("paths below the storage root cannot leave it", () => {
  for (const escape of ["S:/../../etc", "S/../../etc", "../etc", "a/../../etc", "S:\\..\\..\\etc"]) {
    assert.throws(() => imageFilesystem.formatpath(escape), { code: "FORBIDDEN_PATH" }, escape);
  }
  assert.equal(imageFilesystem.formatpath("S:\\a\\b"), path.join(process.env.IMG_ROOT_PATH, "S", "a", "b"));
  assert.equal(safeFolderName("12_../../etc"), "12_../__/etc");
  assert.equal(safeFolderName("12_x/../../etc"), "12_x/__/__/etc");
  assert.equal(safeFolderName("12_Weg zum Mast"), "12_Weg zum Mast");
});

const deletion = async (context, { entryFolder, deleted, remaining = [] }) => {
  quiet(context);
  const directory = await temporaryDirectory(context);
  const inspection = path.join(directory, "inspection");
  const folder = entryFolder(directory, inspection);
  await fs.mkdir(folder, { recursive: true });
  const photo = path.join(folder, "photo.jpg");
  await fs.writeFile(photo, "photo");
  const order = [];
  const calls = mockDatabase(context, async (sql) => {
    if (/DELETE/.test(sql)) {
      order.push(await exists(photo));
      return { rows: deleted };
    }
    if (/"found"/.test(sql)) return { rows: remaining };
    if (/"MGAUFTR"/.test(sql)) return { rows: [{ LinkOrdner: folder }] };
    return { rows: [{ LinkOrdner: inspection }] };
  });
  const result = await queries.delete_({ type: "defect", data: { PjNr: 1, E1: 1, E2: 2, E3: 3, LinkOrdner: directory } }, "TEST");
  return { result, photo, order, calls };
};

test("photos are removed only after the database accepted the deletion", async (context) => {
  const { result, photo, order } = await deletion(context, {
    entryFolder: (_, inspection) => path.join(inspection, "defect"), deleted: [{ Index: 5 }],
  });
  assert.equal(result.success, true);
  assert.deepEqual(order, [true]);
  assert.equal(await exists(photo), false);
});

test("a rejected deletion keeps the photos and is not reported as success", async (context) => {
  const { result, photo } = await deletion(context, {
    entryFolder: (_, inspection) => path.join(inspection, "defect"), deleted: [], remaining: [{ found: 1 }],
  });
  assert.equal(result.success, false);
  assert.equal(result.reason, "not_permitted");
  assert.equal(await exists(photo), true);
});

test("repeating a finished deletion succeeds", async (context) => {
  const { result } = await deletion(context, {
    entryFolder: (_, inspection) => path.join(inspection, "defect"), deleted: [],
  });
  assert.equal(result.success, true);
});

test("folders outside of the inspection and the inspection itself are never removed", async (context) => {
  for (const entryFolder of [(directory) => path.join(directory, "elsewhere"), (_, inspection) => inspection]) {
    await context.test(async (inner) => {
      const { result, photo } = await deletion(inner, { entryFolder, deleted: [{ Index: 5 }] });
      assert.equal(result.success, true);
      assert.equal(await exists(photo), true);
    });
  }
});

test("deleting needs resolved ids", async (context) => {
  const calls = mockDatabase(context);
  await assert.rejects(queries.delete_({ type: "defect", data: { PjNr: 1, E1: 1, E2: 2, E3: -1 } }, "TEST"));
  await assert.rejects(queries.delete_({ type: "category", data: { PjNr: 1, E1: -1 } }, "TEST"));
  assert.deepEqual(calls, []);
});

// The statement is executed by SQLite, which shares the semantics needed here.
test("a tree is deleted completely or not at all", async (context) => {
  const { DatabaseSync } = require("node:sqlite");
  const sql = (await fs.readFile("db/sql/delete/delete_tree.sql", "utf8")).replaceAll("::int", "");
  const run = (rows, parameters) => {
    const database = new DatabaseSync(":memory:");
    context.after(() => database.close());
    database.exec('CREATE TABLE "Events" ("PjNr" INT, "E1" INT, "E2" INT, "E3" INT, "EREArt" INT, "Autor" TEXT)');
    const insert = database.prepare('INSERT INTO "Events" VALUES (?, ?, ?, ?, ?, ?)');
    rows.forEach((row) => insert.run(...row));
    const named = Object.fromEntries(parameters.map((value, index) => [`$${index + 1}`, value]));
    database.prepare(sql).all(named);
    return database.prepare('SELECT COUNT(*) AS n FROM "Events"').get().n;
  };
  const tree = (author) => [
    [1, 1, 0, 0, 5100, "ME"], [1, 1, 1, 0, 5200, author], [1, 1, 1, 1, 5201, "OTHER"],
    [1, 2, 0, 0, 5100, "ME"], [2, 1, 0, 0, 5100, "ME"],
    [1, 1, 0, 0, 6000, "OTHER"], // other kinds of events stay untouched
  ];
  assert.equal(run(tree("ME"), [1, 1, 0, 0, "ME"]), 3);
  assert.equal(run(tree("OTHER"), [1, 1, 0, 0, "ME"]), 6);
  assert.equal(run(tree(null), [1, 1, 0, 0, "ME"]), 6);
  assert.equal(run(tree("OTHER"), [1, 1, 1, 1, "ME"]), 5);
});

const uploadServer = async (context) => {
  quiet(context);
  const directory = await temporaryDirectory(context);
  const target = path.join(directory, "defect");
  context.mock.method(queries, "getLink", async () => ({ rootfolder: directory, link: "defect", filename: "existing.jpg" }));
  context.mock.method(queries, "getValidUser", async (user) => {
    if (user?.pass !== "right") throw new Error("user credentials invalid");
    return { KZL: user.name, Def_Login_ID: 10 };
  });
  const app = express();
  app.post("/image/set", auth.api_wall, auth.upload_errors(multer({ storage: mstorage }).any()),
    generateFieldParser(["data", "user"]), auth.login_wall, api.fileUpload);
  app.use((error, req, res, next) => res.status(500).json({ error: "unexpected" }));
  const server = app.listen(0, "127.0.0.1");
  await once(server, "listening");
  context.after(() => new Promise((resolve) => { server.close(resolve); server.closeAllConnections(); }));
  const send = async (fields) => {
    const form = new FormData();
    for (const [key, value] of fields) {
      if (value instanceof Blob) form.append(key, value, "02_12_2026_22_42_13.jpg");
      else form.append(key, value);
    }
    return fetch(`http://127.0.0.1:${server.address().port}/image/set`, {
      method: "POST", headers: { Authorization: "test-key" }, body: form,
    });
  };
  return { send, target };
};

const data = ["data", JSON.stringify({ PjNr: 1, E1: 1, E2: 2, E3: 3, Link: "/etc/x.jpg", LinkOrdner: "/etc" })];
const file = ["1", new Blob(["image-bytes"])];
const login = (pass) => ["user", JSON.stringify({ name: "ME", pass })];

test("uploads with wrong or missing credentials write nothing", async (context) => {
  const { send, target } = await uploadServer(context);
  for (const fields of [[["type", "defect"], data, login("wrong"), file], [["type", "defect"], data, file], [["type", "defect"], data, file, login("right")]]) {
    const result = await send(fields);
    assert.equal(result.status, 403);
    assert.equal(await exists(target), false);
  }
});

test("uploads with valid credentials are stored in the folder of the entry", async (context) => {
  const { send, target } = await uploadServer(context);
  const result = await send([["type", "defect"], data, login("right"), file]);
  assert.equal(result.status, 200);
  assert.equal(await fs.readFile(path.join(target, "02_12_2026_22_42_13.jpg"), "utf8"), "image-bytes");
  for (const call of queries.getLink.mock.calls) {
    assert.equal(call.arguments[0].Link, undefined);
    assert.equal(call.arguments[0].LinkOrdner, undefined);
  }
});

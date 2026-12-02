// details belong into the log, where the request id leads to them
const _hideProblems = true;

const _getImageFromHash_r = "/image/get";
const _uploadImage_r = "/image/set";
const _getDocFromPath_r = "/doc/get";

const _addNew_r = "/set";
const _update_r = "/update";
const _delete_r = "/delete";

const _touchPruefer_r = "/pruefer/touch";
const _loginUsers_r = "/login/users";

const _deleteImageByHash_r = "/deleteImgH"; // issue #39
const _setMainImageByHash_r = "/setMainImgH"; // issue #20

const fs = require("fs");

var http = require("http");
var https = require("https");

const express = require("express");

require("dotenv").config();

//while(true){}

const multer = require("multer");
const upload = multer({
  storage: require("./images/storage").mstorage,
  limits: { fileSize: 200 * 1024 * 1024, files: 200, fields: 50, fieldSize: 10 * 1024 * 1024 },
});

const api = require("./api");
const { decorateReqFromLocalId } = require("./misc/local_id");
const logger = require("./misc/logger");
const { applyServerTimeouts } = require("./misc/server_timeouts");

const identifiers = require('./misc/identifiers').identifiers;

const {generateFieldParser} = require("./misc/json_helper");

const datapointRoutes = [
  { route: `/${identifiers.location}/get`, api: api.getProjects },
  { route: `/${identifiers.category}/get`, api: api.getCategories },
  { route: `/${identifiers.checkpoint}/get`, api: api.getCheckPoints },
  { route: `/${identifiers.defect}/get`, api: api.getCheckPointDefects },
];

const auth = require("./auth/auth");

const app = express();
const port = process.env.PORT || 443;

var cors = require("cors");
app.use(
  cors({
    origin: [/localhost$/, /\.?mastbau-fn\.github\.io$/],
    credentials: true,
    exposedHeaders: ["X-Request-ID"],
  })
);

// Assign the request id before parsing. This also makes malformed JSON and
// multipart/parser failures traceable in the API error handler.
app.use("/", logger.logreq);
app.use(express.json());
app.use(
  express.urlencoded({
    extended: true,
  })
);

app.set("view engine", "ejs");
app.set("views", __dirname + "/views");

app.get("/", (request, response) => {
  response.render("index");
});

//multpart-middleware has to come before login, so the body is already parsed
app.post(
  "/api/secure" + _uploadImage_r,
  auth.api_wall,
  auth.upload_errors(upload.any()),
  generateFieldParser(["data","user"]),//req.body.data/user = JSON.parse(...)
  decorateReqFromLocalId,
  auth.login_wall,
  api.fileUpload
);

const isInsecure = process.env.isInsecure ?? false; //currently unused

/**
 * everything at this path (/api/secure/) is hidden behind an auth-wall currently requiring the correct authentication header (API-Key)
 *
 * its also very important to only expose this api via https since otherwise the auth data wouldn't be encrypted and anyone could steal the credentials
 */

// api-key wall
app.use("/api/secure/", auth.api_wall);

// needs a user to be logged in aka provided via the user param inside the post request
app.use("/api/secure/", auth.login_wall);


app.post("/api/secure/login", api.login);
app.post("/api/secure" + _loginUsers_r, api.getLoginUsers);

app.use("/api/secure/", decorateReqFromLocalId);

datapointRoutes.forEach((datapointRoute) =>
  app.post("/api/secure" + datapointRoute.route, datapointRoute.api)
);

app.post("/api/secure" + _addNew_r, api.addNew);


app.post("/api/secure" + _update_r, api.update);
app.post("/api/secure" + _touchPruefer_r, api.touchPruefer);
app.post("/api/secure" + _delete_r, api.delete_);


app.post("/api/secure" + _deleteImageByHash_r, api.deleteImgByHash);
app.post("/api/secure" + _setMainImageByHash_r, api.setMainImgByHash);

app.post("/api/secure" + _getImageFromHash_r, api.getFileFromHash);
app.get("/api/secure/get/:hash", api.getFileFromHash_get);

app.post("/api/secure" + _getDocFromPath_r, api.getDocFromPath);

// MARK : 404
app.use(function (req, res, next) {
  res.status(404);

  // respond with html page
  if (req.accepts("html")) {
    res.render("404", { url: req.url });
    return;
  }

  // respond with json
  if (req.accepts("json")) {
    res.json({ error: "Not found" });
    return;
  }

  // default to plain-text. send()
  res.type("txt").send("Not found");
});

// MARK : 500

app.use("/api/", function (err, req, res, next) {
  logger.logEvent("error", "backend", "unhandled-api-error", req, {
    ...logger.errorContext(err),
  });
  if (res.headersSent) return next(err);
  res.status(500).send({ error: _hideProblems ? "Something broke!" : err});
});

// // when an error accurs that should be human readable
// app.use(function (err, req, res, next) {
//   res.status(err.status || 500);
//   res.render("500", { error: err });
// });

if (isInsecure) {
  var httpServer = applyServerTimeouts(http.createServer(app));
  httpServer.listen(port, () => {
    console.warn(`App running on port ${port}. THIS IS INSECURE`);
  });
} else {
  const cert_path = process.env.CERT_PATH;
  const key = fs.readFileSync(cert_path + "privkey.pem");
  const cert = fs.readFileSync(cert_path + "cert.pem");
  var httpsServer = applyServerTimeouts(
    https.createServer({ key: key, cert: cert }, app)
  );
  httpsServer.listen(port, () => {
    console.log(`App running on port ${port}.`);
  });
}

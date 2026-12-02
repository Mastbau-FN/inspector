// The app reuses idle connections for 15 s (Dart default) and for up to 5 min
// during a sync (idleTimeout in failedRequestManager.dart). If the server closed
// them earlier (Node default 5 s), a request could be sent into a connection that
// is just being closed: "Connection closed before full header was received".
// The server therefore has to keep idle connections longer than the client.
const CLIENT_IDLE_TIMEOUT_MS = 5 * 60_000;
const KEEP_ALIVE_TIMEOUT_MS = CLIENT_IDLE_TIMEOUT_MS + 10_000;

// Limits how long a started request may take to send its headers. Idle time
// between two requests does not count, so it may be shorter than keepAliveTimeout
// and still protect against clients that never finish their headers.
const HEADERS_TIMEOUT_MS = 60_000;

const applyServerTimeouts = (server) => {
  server.keepAliveTimeout = KEEP_ALIVE_TIMEOUT_MS;
  server.headersTimeout = HEADERS_TIMEOUT_MS;
  return server;
};

module.exports = {
  applyServerTimeouts,
  CLIENT_IDLE_TIMEOUT_MS,
  KEEP_ALIVE_TIMEOUT_MS,
  HEADERS_TIMEOUT_MS,
};

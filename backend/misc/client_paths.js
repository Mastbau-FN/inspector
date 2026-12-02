/**
 * Storage locations are decided by the server. The app never sends them, so a
 * client-supplied Link/LinkOrdner must not reach the database or filesystem.
 */
function withoutClientPaths(data) {
  if (!data || typeof data !== "object" || Array.isArray(data)) return data;
  const { Link, LinkOrdner, ...rest } = data;
  return rest;
}

/// keeps user-entered names from stepping out of their parent folder
const safeFolderName = (name) =>
  String(name)
    .replace(/\0/g, "")
    .split(/[\\/]/)
    .map((segment) => (segment.trim() === ".." ? "__" : segment))
    .join("/");

module.exports = { withoutClientPaths, safeFolderName };

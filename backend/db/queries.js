////const bcrypt = require("bcrypt");
const options = require("../options");

const useNewID = true //&& false;
const _ID_ = useNewID ? 1910 : 6097;

const fs = require("fs");
const fsp = fs.promises;

const path = require("path");

const pool = require("./pool").db.pool;

const imghasher = require("../images/hash");
const imgfiler = require("../images/filesystem");

var assert = require('assert');

const identifiers = require('../misc/identifiers').identifiers;
const logger = require("../misc/logger");
const { withoutClientPaths, safeFolderName } = require("../misc/client_paths");

// MARK: Helpers

//adding .last() for arrays
if (!Array.prototype.last) {
  Array.prototype.last = function () {
    return this[this.length - 1];
  };
}

const _nextID = async () => (await pool.asyncQuery(`SELECT coalesce(max("Index") + 1, 1) AS "Index" FROM "Events";`, null)).rows[0].Index;

const _removeHighestLevel = (data) => {
  let data_copy = { ...data };

  //remove highest event
  if (!(data_copy.E1 > 0)) {
    throw Error("could not get parent, we already are the parent");
  } else if (!(data_copy.E2 > 0)) {
    data_copy.E1 = null;
  } else if (!(data_copy.E3 > 0)) {
    data_copy.E2 = null;
  } else {
    data_copy.E3 = null;
  }
  return data_copy;
}

const _addfoldername = async (data) => {

  //let data_copy = _removeHighestLevel(data);
  data.Link = null;
  //to then get parent folder
  const { rootfolder, link, filename } = await getLink(data);

  //ODO: check if this worked
  data.Link = path.join(rootfolder, link, filename)
  data.LinkOrdner = path.join(rootfolder, link)

  return data;
}

Object.prototype.firstNonNull = (names) => {
  for (const key in names) {
    if (Object.hasOwnProperty.call(this, key) && this[key] != null) {
      return names[key];
    }
  }
}

/**
 *
 * example usage:
 * ```
 * await getQueryString('inspection_locations');
 * ```
 * returns the sql query in `./sql/inspection_locations.sql`
 */
const getQueryString = async (name) => {
  //change path here if folder structure changes
  return (await fsp.readFile(`./db/sql/${name}.sql`)).toString();
};

/**
 *
 * @param {String} file
 * @param {List} params
 * @returns a Promise resolving the data given by sql query name (uses {getQueryString}) with given parameters
 */
const queryFileWithParams = async (file, params, addHashFunction = true, debug = false) => {
  let data;
  try {
    const query = await getQueryString(file);
    data = await pool.asyncQuery(query, params);
  } catch (error) {
    error.backendQueryFile = file;
    error.backendParameterCount = Array.isArray(params) ? params.length : 0;
    throw error;
  }

  if (debug) console.log(data)

  if (addHashFunction) {
    data.rows.hashImagesAndCreateIds = async function () {
      return await hashImagesAndCreateIds(this);
    };
  }
  return data.rows;
};

/**
 *
 * @param {User} user
 * @returns a Promise resolving all user data when the credentials are valid and throwing if not
 */
const getValidUser = async (user) => {
  if(user==null)throw new Error("no user credentials given");
  let userdata = (
    await queryFileWithParams("get/auth_user", [user.name, user.pass])
  )[0];
  if (userdata === undefined) {
    throw new Error("user credentials invalid");
  }
  // Ensure we always have a numeric login id for the user, sourced from Def_Login via KZL.
  // Some DBs return it as `def_login_id` (lowercased), others as `"Def_Login_ID"`, and some
  // schemas may omit it entirely.
  try {
    const defLoginId =
      userdata.Def_Login_ID ??
      userdata.def_login_id ??
      userdata.Login_ID_Pruefer ??
      userdata.login_id_pruefer;

    if (defLoginId == null && userdata.KZL) {
      console.log(
        `getValidUser: Def_Login_ID missing in auth_user result for KZL=${userdata.KZL}; attempting lookup in Def_Login`
      );
      const cols = (
        await pool.asyncQuery(
          `
            SELECT column_name
            FROM information_schema.columns
            WHERE table_schema = 'public'
              AND table_name = 'Def_Login'
              AND column_name IN ('Def_Login_ID','def_login_id');
          `,
          null
        )
      ).rows?.map((r) => r.column_name) ?? [];

      const col = cols.includes("Def_Login_ID")
        ? "Def_Login_ID"
        : (cols.includes("def_login_id") ? "def_login_id" : null);

      console.log(
        `getValidUser: Def_Login columns present: [${cols.join(
          ", "
        )}], using: ${col ?? "none"}`
      );
      if (col) {
        const row = (
          await pool.asyncQuery(
            `SELECT "${col}" AS "Def_Login_ID" FROM "Def_Login" WHERE "KZL" = $1;`,
            [userdata.KZL]
          )
        ).rows?.[0];
        if (row?.Def_Login_ID != null) {
          console.log(
            `getValidUser: resolved Def_Login_ID=${row.Def_Login_ID} for KZL=${userdata.KZL}`
          );
          userdata.Def_Login_ID = row.Def_Login_ID;
        } else {
          console.log(`getValidUser: no Def_Login_ID found for KZL=${userdata.KZL}`);
        }
      } else {
        console.log(
          `getValidUser: Def_Login has no Def_Login_ID/def_login_id column; cannot resolve for KZL=${userdata.KZL}`
        );
      }
    }
  } catch (e) {
    // best-effort; login should still succeed even if the column isn't present
    console.log(`getValidUser: Def_Login_ID lookup failed: ${e}`);
  }
  userdata.PW = undefined; //remove PW hash, not needed actually
  return userdata;
};

/**
 * @returns a Promise resolving to all selectable login users for the pre-login dropdown.
 */
const getLoginUsers = async () =>
  await queryFileWithParams("get/login_users", [], false);

/**
 *
 * @param {User} user
 * @returns a Promise resolving to all the inspection location data for the inspector given by {user.name} (with name beeing the kürzel)
 */
// TODO later: 2000 = inspections, 6097 = auch irgendeine nummer, die als parameter verwendet werden können später
const getInspectionsForUser = (user) =>
  queryFileWithParams("get/inspection_locations", [user.KZL, 2000, _ID_]);

const getDocumentDirectoriesForUser = async (user) => {
  if (!user?.KZL) return [];
  const inspections = await getInspectionsForUser(user);
  if (inspections.length === 0) return [];
  const projectNumbers = [...new Set(inspections.map((inspection) => inspection.PjNr))];
  const childRecords = await queryFileWithParams("get/document_directories", [projectNumbers], false);
  const directories = [];
  for (const record of [...inspections, ...childRecords]) {
    if (!record.LinkOrdner && !record.Link) continue;
    let baseDirectory = record.LinkOrdner;
    if (!baseDirectory) {
      const { rootfolder, link } = await getLink(record, false);
      baseDirectory = path.join(rootfolder, link);
    }
    directories.push(path.join(imgfiler.formatpath(baseDirectory), "Dokus"));
  }
  return [...new Set(directories)];
};

/**
 *
 * @param {Number} pjNr
 * @returns a Promise resolving to all categories that need to be checked for a given project
 */
const getCheckCategoriesForPjNR = (pjNr) =>
  queryFileWithParams("get/check_categories", [pjNr]);

/**
 *
 * @param {Number} pjNr
 * @param {Number} category_index
 * @returns a Promise resolving to all points that need to be checked for a given category_index in a specific project
 */
const getCheckPoints = (pjNr, category_index) =>
  queryFileWithParams("get/check_points", [pjNr, category_index]);

/**
 *
 * @param {Number} pjNr
 * @param {Number} category_index
 * @param {Number} check_point_index
 * @returns a Promise resolving to all defects that were checked the check_point_index-th checkpoint for the category_index-th category in project number pjNr
 */
const getCheckPointDefects = (pjNr, category_index, check_point_index) =>
  queryFileWithParams("get/check_point_defects", [
    pjNr,
    check_point_index,
    category_index,
  ]);

/**
 *
 * @param data consisting of type and data
 * @param KZL das kürzel des monteurs der diesen datenpunkt erstellt 
 * @returns a Promise resolving to the new ID (E1..E3)
 */
const addNew = async (data, KZL, Def_Login_ID) => {
  const folder = "set";
  let ld = withoutClientPaths(data.data);
  let params;
  let queryfile;
  switch (data.type) {
    case identifiers.category:
      queryfile = folder + "/check_categories";
      params = [ld.PjNr, ld.KurzText, ld.LangText, null, null, KZL, new Date()];
      break;
    case identifiers.checkpoint:
      queryfile = folder + "/check_points";
      params = [ld.PjNr, ld.E1, ld.KurzText, ld.LangText, null, null, KZL, new Date()];
      break;
    case identifiers.defect:
      queryfile = folder + "/check_point_defects";
      params = [ld.PjNr, ld.E1, ld.E2, ld.KurzText, ld.LangText ?? "", ld.Zusatz_Info, ld.EREArt ?? 5204, null, null, KZL, new Date()];
      break;

    default:
      console.log(`someone tried to add ${data.type}`);
      return;
  }
  let res = await queryFileWithParams(queryfile, params);
  const newdata = { ...ld, ...(res[0]) }
  try {
    await _addfoldername(newdata);
  } catch (_) {}

  // standardize local_id scheme to match backend responses
  try {
    newdata.local_id = `${newdata.PjNr}-${newdata.E1}-${newdata.E2}-${newdata.E3}`;
  } catch (_) {}

  // keep payload consistent with other endpoints
  delete newdata.Link;
  delete newdata.LinkOrdner;

  return [newdata];
}

/**
 *
 * this does pretty much the same as addNew
 * @param body consisting of type and data
 * @returns  an empty  Promise
 */
const update = async (body, Def_Login_ID) => {
  const folder = "update";
  let ld = body.data;
  let params;
  let queryfile;
  switch (body.type) {
    case identifiers.category:
      //console.log("updating category")
      //console.log(ld.Link);
      queryfile = folder + "/check_categories";
      params = [ld.PjNr, ld.E1, ld.KurzText, ld.LangText, null, null, ld.Zusatz_Info, new Date()]; //Zusatz_Info ist momentan nur in den defects selbst im frontend setzbar (aber wer weiss vllt solls das ja mal geben)
      break;
    case identifiers.checkpoint:
      queryfile = folder + "/check_points";
      params = [ld.PjNr, ld.E1, ld.E2, ld.KurzText, ld.LangText, null, null, ld.Zusatz_Info, new Date()]; //Zusatz_Info ist momentan nur in den defects selbst im frontend setzbar (aber wer weiss vllt solls das ja mal geben)
      break;
    case identifiers.defect:
      queryfile = folder + "/check_point_defects";
      params = [ld.PjNr, ld.E1, ld.E2, ld.E3, ld.KurzText, ld.LangText ?? "", ld.EREArt ?? 5204, null, null, ld.Zusatz_Info, new Date()];
      break;
    case identifiers.location:
      queryfile = folder + "/inspection_location";
      params = [ld.PjNr, ld.Eigentuemer, ld.Bauwerkhoehe, ld.Baujahr, ld.Ansprechpartner, ld.Steigwegtyp, ld.Schluessel, ld.Abschaltungen, ld.Steckdosen, ld.WC, ld.Lagerraeume, ld.Steigschutzschluessel, ld.ASP_required, ld.Steckdosen_description, ld.Schlüssel_description,
      ld.Temperatur,
      ld.Wetter,
      ld.Wind,
      ld.Windrichtung]
      // the app serializes the text as `langText`
      await queryFileWithParams(
        queryfile + "_part2",
        [ld.PjNr, ld.LangText ?? ld.langText ?? null, ld.Zusatz_Info ?? null, new Date()],
        false
      );
      break;
    
    default:
      console.log(`someone tried to update ${body.type}`);
      return;
  }
  let res = await queryFileWithParams(queryfile, params);
  res.success = true;
  return res;
}

/**
 * Stores which photo is the main image of an entry. Deliberately writes nothing
 * else: uploads and main-image requests carry a snapshot of the entry that may be
 * older than what has been saved in the meantime.
 *
 * @param body consisting of type and data, where data identifies the entry by PjNr and E1..E3
 * @param {String} filename name of the photo inside the folder of the entry
 * @returns whether an entry was found
 */
const setMainImage = async ({ type, data }, filename) => {
  // an unresolved local id must not fall back to the parent entry
  const levels = { location: 0, category: 1, checkpoint: 2, defect: 3 }[type];
  if (levels == null || !(data?.PjNr > 0)) return false;
  if (![data.E1, data.E2, data.E3].slice(0, levels).every((level) => level > 0)) return false;
  data = {
    PjNr: data.PjNr,
    E1: levels > 0 ? data.E1 : 0,
    E2: levels > 1 ? data.E2 : 0,
    E3: levels > 2 ? data.E3 : 0,
  };

  const current = (await _magic_query(data, false)).rows[0];
  if (current == null) return false;

  const name = path.basename(convertpath(String(filename ?? "")));
  if (name === "" || name === "." || name === "..") return false;

  // the folder always comes from the database
  let folder = convertpath(current.LinkOrdner ?? "").trim();
  if (folder === "" && current.Link != null) {
    const linkFolder = path.dirname(convertpath(current.Link));
    folder = linkFolder === "." ? "" : linkFolder;
  }
  const res = await pool.asyncQuery(
    `
      UPDATE "Events"
      SET "Link" = $5::varchar, "ErDat" = $6
      WHERE "PjNr" = $1
    ` + __magic_part(data),
    [data.PjNr, data.E1 ?? 0, data.E2 ?? 0, data.E3 ?? 0, path.join(folder, name), new Date()]
  );
  return (res.rowCount ?? 0) > 0;
};

/**
 * Updates MGAUFTR.Login_ID_Pruefer to the currently logged-in user, but only if it differs.
 * This is intentionally separate from other update/add requests.
 *
 * @param {Number} pjNr project number
 * @param {Number} Def_Login_ID current worker's login id
 * @returns {Promise<{updated: boolean}>}
 */
const touchPruefer = async (pjNr, Def_Login_ID) => {
  if (!(pjNr > 0)) throw new Error("pjNr missing/invalid");
  if (!(Def_Login_ID > 0)) throw new Error("Def_Login_ID missing/invalid");
  const oldRow = (
    await pool.asyncQuery(
      `SELECT "Login_ID_Pruefer" FROM "MGAUFTR" WHERE "PjNr" = $1;`,
      [pjNr]
    )
  ).rows?.[0];
  const oldLoginIdPruefer = oldRow?.Login_ID_Pruefer ?? null;

  const rows = await queryFileWithParams(
    "update/update_Pruefer",
    [pjNr, Def_Login_ID],
    false
  );
  const updated = (rows?.length ?? 0) > 0;

  const newLoginIdPruefer = updated
    ? (rows?.[0]?.Login_ID_Pruefer ?? Def_Login_ID)
    : oldLoginIdPruefer;

  return {
    updated,
    old_login_id_pruefer: oldLoginIdPruefer,
    login_id_pruefer: newLoginIdPruefer,
  };
};

/**
 *
 * @param data consisting of type and data where data has to have pjnr and dependent on its type E1-E3
 * @param KZL das kürzel des monteurs der diesen datenpunkt zu löschen versucht (kommt aud req.body.user)
 * @returns an empty  Promise
 */
const delete_ = async (data, KZL) => {
  const ld = withoutClientPaths(data.data);
  const E1 = Number(ld.E1), E2 = Number(ld.E2 ?? 0), E3 = Number(ld.E3 ?? 0);

  /// checks if the given dta fits the type
  assert(
    (data.type == identifiers.category && E1 > 0 && !E2 && !E3)
    || (data.type == identifiers.checkpoint && E1 > 0 && E2 > 0 && !E3)
    || (data.type == identifiers.defect && E1 > 0 && E2 > 0 && E3 > 0)
  );
  const params = [ld.PjNr, E1, E2 || 0, E3 || 0];

  // The folder can only be looked up while the entry still exists, but photos are
  // removed only after the database has accepted the deletion.
  let folder = null;
  try {
    folder = await _deletableFolder({ ...ld, E1, E2: E2 || 0, E3: E3 || 0 });
  } catch (error) {
    logger.logEvent("warn", "sync", "delete-folder-lookup-failed", null, logger.errorContext(error));
  }

  const res = await queryFileWithParams("delete/delete_tree", [...params, KZL]);
  if (res.length === 0) {
    // Repeating a deletion that already happened is fine, an existing entry that
    // was not removed belongs to someone else.
    const remaining = await queryFileWithParams("get/tree_exists", params, false);
    res.success = remaining.length === 0;
    if (!res.success) {
      res.reason = "not_permitted";
      logger.logEvent("warn", "sync", "delete-not-permitted", null, {
        type: data.type, PjNr: ld.PjNr, E1, E2, E3,
      });
    }
    return res;
  }

  if (folder != null) {
    try {
      await fsp.rm(folder, { recursive: true, force: true });
    } catch (error) {
      logger.logEvent("warn", "sync", "delete-folder-failed", null, logger.errorContext(error));
    }
  }
  res.success = true;
  return res;
}

/// The photo folder of an entry, but only when it lies strictly inside the folder
/// of its inspection. Anything else is never removed recursively.
const _deletableFolder = async (data) => {
  const [inspection] = await queryFileWithParams("get/root_folder", [data.PjNr, _ID_], false);
  const inspectionFolder = inspection?.LinkOrdner ||
    (inspection?.Link ? path.dirname(convertpath(inspection.Link)) : null);
  if (!inspectionFolder || inspectionFolder === ".") return null;

  const entry = (await _magic_query(data)).rows[0];
  const entryFolder = entry?.LinkOrdner ||
    (entry?.Link ? path.dirname(convertpath(entry.Link)) : null);
  if (!entryFolder || entryFolder === ".") return null;

  const root = path.resolve(imgfiler.formatpath(inspectionFolder));
  const folder = path.resolve(imgfiler.formatpath(entryFolder));
  const relative = path.relative(root, folder);
  const inside = relative !== "" && relative !== ".." &&
    !relative.startsWith(`..${path.sep}`) && !path.isAbsolute(relative);
  if (!inside) {
    logger.logEvent("warn", "sync", "delete-folder-outside-inspection", null, { PjNr: data.PjNr });
    return null;
  }
  return folder;
};

const convertpath = (winpath) =>
  winpath.split(path.win32.sep).join(path.posix.sep);

const getRootFolder = async (pjNr) => {
  const queryRes = (await queryFileWithParams("get/root_folder", [pjNr, _ID_], false));//funzt
  const _rootdir = queryRes[0].firstNonNull({ Link: 0, LinkOrdner: 0 }) ?? ""
  return path.dirname(
    convertpath(_rootdir)
  );
}


let counter = 0;

// this function is just power pure
const getLink = async (data, andSet = true, recursion_num = 0) => {

  let rootfolder = await getRootFolder(data.PjNr);
  // if(!data.Link==null){
  //   if(!data.Link.toString().startsWIth("S")){
  //     console.log("Linkdata", data)
  //     data.Link = null;
  //   }
  // }
  // if(!data.LinkOrdner==null){
  //   if(!data.LinkOrdner.toString().startsWIth("S")){
  //     console.log("Linkdata", data)
  //     data.LinkOrdner = null;
  //   }
  // }
  let _link =
    data.Link;

  if (_link == null) {
    let qres = (await _magic_query(data)).rows[0];

    const _newFolderName = async (data) => {
      //console.log("data", data)
      const _backup = (await _magic_query(data, false)).rows[0];
      //console.log(_backup)
      //console.log("Index:"+_backup.Index)
      //console.log("Kurztext:"+_backup.Kurztext)
      // if(_backup==undefined){
      //   console.log("mies undefined")
      //   const new_name = counter+"_"+(data.KurzText ?? "TODO_KURZTEXT");
      //   counter++;
      //   return new_name;
      // }else{
      //   
      const new_name = (_backup.Index ?? "TODO_INDEX")+"_"+(_backup.KurzText ?? "TODO_KURZTEXT");
      return safeFolderName(new_name);
     // }
   
     
    }


    // const parent_data = _removeHighestLevel(data); 
    // console.log(recursion_num+1, parent_data);      

    _link = path.join(
      ((qres?.Link ?? qres?.LinkOrdner) == null)                                  //if we dont get a result
        ? path.join(
          //okay, hier fängt der sich bestimmt in unendlicher recursion..   
          await ((async () => {
            try { return (await getLink(_removeHighestLevel(data), true, recursion_num + 1)).link; } catch (e) { console.warn(e); return "NO_LINK"; }
          })())
          , //try the level above
          await _newFolderName(data)
        )
        : "",                                                                    //else were fine
      qres?.Link ?? path.join(qres?.LinkOrdner ?? "", options.no_image_placeholder_name)   //otherwise 
    );
  }

  
  let link = path.dirname(convertpath(_link)); link = rootfolder == link ? "" : link;
  let filename = path.basename(convertpath(_link));

  const res = { rootfolder, link, filename };
  if (andSet) {
    // has to be finished before anything else changes the link of this entry
    try {
      await _magic_setLink(data, res);
    } catch (error) {
      logger.logEvent("warn", "backend", "set-link-failed", null, logger.errorContext(error));
    }
  }

  return res;
};

const _pathFromHashCache = (hash) => {
  const p = imghasher.getPathFromHash(hash);
  const hasPath =
    p != null &&
    p.rootpath != null &&
    p.link != null &&
    p.filename != null &&
    String(p.rootpath).length > 0 &&
    String(p.filename).length > 0;

  if (!hasPath) return null;
  return {
    rootpath: p.rootpath,
    link: p.link,
    filename: p.filename,
  };
};

const _pathFromHashInContext = async (hash, dataContext) => {
  if (dataContext == null || typeof dataContext !== "object") return null;
  try {
    const linkData = await getLink(withoutClientPaths(dataContext), false);
    if (
      linkData == null ||
      !linkData.rootfolder ||
      linkData.link == null
    ) {
      return null;
    }
    const rootpath = linkData.rootfolder;
    const link = linkData.link;
    const names = await imgfiler.getAllImagenamesFrom(rootpath, link);
    for (const name of names) {
      const candidate = imghasher.memorize(rootpath, link, name);
      if (candidate === hash) {
        return { rootpath, link, filename: name };
      }
    }
  } catch (error) {
    if (error.code === "STORAGE_UNAVAILABLE") throw error;
  }
  return null;
};

const deleteImgByHash = async (hash, dataContext = null) => {
  let resolvedVia = "cache";
  let p = _pathFromHashCache(hash);
  if (p == null) {
    resolvedVia = "context";
    p = await _pathFromHashInContext(hash, dataContext);
  }

  if (p == null) {
    return { deleted: false, reason: "hash_not_found", hash };
  }

  const oldpath = imgfiler.formatpath(path.join(p.rootpath, p.link, p.filename));

  try {
    await fsp.rm(oldpath, { force: true });
    return {
      deleted: true,
      path: oldpath,
      hash,
      resolvedVia,
    };
  } catch (error) {
    return {
      deleted: false,
      reason: "delete_failed",
      hash,
      path: oldpath,
      error: error?.message ?? String(error),
    };
  }

  // const newDir = imgfiler.formatpath(path.join(p.rootpath, p.link, './.deleted/'));
  // try {
  //   await fsp.mkdir(newDir)
  // } catch (error) {

  // }
  // const newpath = imgfiler.formatpath(path.join(p.rootpath, p.link, './.deleted/', p.filename));
  // console.log(oldpath, newpath)
  // let ret = await fsp.rename(oldpath, newpath);
  // try {
  //   await fsp.mkdir(newDir)
  // } catch (error) {

  // }
  // return { response: ret }
}


module.exports = {
  getLink,

  getValidUser,
  getLoginUsers,
  getInspectionsForUser,
  getDocumentDirectoriesForUser,
  getCheckCategoriesForPjNR,
  getCheckPoints,
  getCheckPointDefects,

  addNew,
  update,
  setMainImage,
  touchPruefer,
  delete_,

  deleteImgByHash,
};

const hashImagesAndCreateIds = async (tthis) => {
  const inspectionDirectories = new Map();

  for (var thingy of tthis) {
    if (thingy.Link || thingy.LinkOrdner) {
      let rootfolder;
      let link;
      let filename;
      if (thingy.LinkOrdner != null && thingy.LinkOrdner !== "") {
        rootfolder = imgfiler.formatpath(thingy.LinkOrdner);
        link = "";
        filename = thingy.Link != null && thingy.Link !== ""
          ? path.basename(imgfiler.formatpath(thingy.Link))
          : options.no_image_placeholder_name;
      } else {
        ({ rootfolder, link, filename } = await getLink(thingy));
      }

      const baseFolder = thingy.LinkOrdner != null && thingy.LinkOrdner !== ""
        ? imgfiler.formatpath(thingy.LinkOrdner)
        : imgfiler.formatpath(path.join(rootfolder, link));
      let allImageNames;
      let documents;
      try {
        allImageNames = await imgfiler.getAllImagenamesFrom(rootfolder, link);
      } catch (error) {
        // Child folders are created on the first photo upload. A placeholder
        // alone does not mean the folder, or any image in it, exists yet.
        if (error.code !== "STORAGE_UNAVAILABLE" || error.cause?.code !== "ENOENT" ||
            !(thingy.E1 > 0) || filename !== options.no_image_placeholder_name) throw error;
        if (!inspectionDirectories.has(thingy.PjNr)) {
          const [inspection] = await queryFileWithParams("get/root_folder", [thingy.PjNr, _ID_], false);
          const directory = inspection?.LinkOrdner ||
            (inspection?.Link ? path.dirname(imgfiler.formatpath(inspection.Link)) : null);
          inspectionDirectories.set(thingy.PjNr, directory ? path.resolve(imgfiler.formatpath(directory)) : null);
        }
        const directory = inspectionDirectories.get(thingy.PjNr);
        if (!directory) throw error;
        const relative = path.relative(directory, path.resolve(baseFolder));
        if (!relative || relative === ".." || relative.startsWith(`..${path.sep}`) || path.isAbsolute(relative)) throw error;
        await imgfiler.getAllImagenamesFrom(directory, "");
        allImageNames = [];
        documents = { DokusPath: null, DokusPaths: [] };
      }
      let imageNames = allImageNames.filter((v) => v != filename);

      let maincheck = allImageNames;

      Object.assign(thingy, documents ?? await imgfiler.getDocumentsFrom(baseFolder));
      
      // append their hashes to the returned object  
      const images =
        imageNames.map(
          (name) => { try { let x = imghasher.memorize(rootfolder, link, name); if (options.debugImageHashes) console.log(`${name} -> ${x}`); return x; } catch (e) { console.log('failed to memorize something' + e); return "error_ could not fetch this image"; } }
        )
        || ["error_ image hashing failed to-te-totally"];
      // console.log(images)
      // set main image at first index

      if (filename != options.no_image_placeholder_name && filename != "" && maincheck.includes(filename)) {
        thingy.mainhash = imghasher.memorize(rootfolder, link, filename);

        // thingy.mainimage = mainImage;
        // images.unshift(thingy.mainhash);
      }

      //images and thingy.mainimage or hash


      thingy['images'] = images ?? ["error_ couldnt set image hashes"];
      if (options.debugImageHashes) console.log(`imagehashes- ${thingy.KurzText ?? thingy.PjName ?? thingy.LangText ?? thingy.Index} -:`, thingy.images, { filename, mainHash });
    }
    // TO-DO: #306
    // could better be DB index or DB hash something, that doenst change , but is unique for every datenpunkt
    thingy.local_id = `${thingy.PjNr}-${thingy.E1}-${thingy.E2}-${thingy.E3}`
    // no longer needed
    delete thingy.Link;
    //never needed anyways
    delete thingy.LinkOrdner;
  }

  //// //selfdestruction muhhahah
  //// delete data.rows.hashImagesAndCreateIds;

  return tthis;
};



const __magic_part = (data) =>
  (data.E1 > 0
    ? `AND ("Events"."E1" = $2::int)`
    + (data.E2 > 0
      ? `AND ("Events"."E2" = $3::int)`
      + (data.E3 > 0
        ? `AND ("Events"."E3" = $4::int)`
        + `AND ("Events"."EREArt" >= 5201 AND "Events"."EREArt" <= 5204)` //all set -> search a Mangel (5201-5204)

        : `AND ("Events"."EREArt" = 5200)` //E3 not set -> search a PruefPunkt (5200)
      )
      : `AND ("Events"."EREArt" = 5100)` //E2 not set -> search a Category (5100)
    )
    : `AND ("Events"."EventID" = 1910)`//E1 not set -> search for a Location //also see issue #90
  )
  + `AND ($2=$2 AND $3=$3 AND $4=$4)`;

/**
 * 
 * this query is used to update the Link and LinkOrdner, by identifying it via its event levels instead of an index
 * @returns nothing really
 */
const _magic_setLink = (data, { link, filename }) => pool.asyncQuery(
  `
    UPDATE
     "Events"

     SET "Link" = $6::varchar, "LinkOrdner" = $5::varchar

    WHERE (
      "Events"."PjNr" = $1 -- projektnummer
      AND ($6=$6 AND $5=$5) -- so the amount of params match
      -- AND "Link" IS NULL AND "LinkOrdner" IS NULL 
  `
  + __magic_part(data)
  + `);`,

  [data.PjNr, data.E1 ?? 0, data.E2 ?? 0, data.E3 ?? 0, link, path.join(link, filename)]
);

const _magic_query = (data, hasLink = true) => pool.asyncQuery(
  `
    SELECT 
      "Events".*
    FROM 
      "MGAUFTR" INNER JOIN "Events" ON "MGAUFTR"."PjNr" = "Events"."PjNr"

    WHERE (
      ("MGAUFTR"."PjNr" = $1) -- projektnummer
      AND ($4=$4) -- so the amount of params match
  `
  + (hasLink
    ?
    `
        AND ("Events"."Link" IS NOT NULL OR "Events"."LinkOrdner" IS NOT NULL) 
      `
    : ``
  )
  + __magic_part(data) +
  `
    )

    ORDER BY "Events"."EREArt" DESC, "Events"."E1","Events"."E2","Events"."E3" ASC
    LIMIT 1 -- could be removed but im just interested in a sngle link sooo yeah
    ;

  `,
  [data.PjNr, data.E1 ?? 0, data.E2 ?? 0, data.E3 ?? 0]
);

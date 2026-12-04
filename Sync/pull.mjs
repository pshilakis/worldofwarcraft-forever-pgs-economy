import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);

function loadEnvFile(envPath) {
  if (!fs.existsSync(envPath)) return;
  const raw = fs.readFileSync(envPath, "utf8");
  for (const line of raw.split(/\r?\n/)) {
    const trimmed = line.trim();
    if (!trimmed || trimmed.startsWith("#")) continue;
    const eqIdx = trimmed.indexOf("=");
    if (eqIdx <= 0) continue;
    const key = trimmed.slice(0, eqIdx).trim();
    let val = trimmed.slice(eqIdx + 1).trim();
    if ((val.startsWith('"') && val.endsWith('"')) || (val.startsWith("'") && val.endsWith("'"))) {
      val = val.slice(1, -1);
    }
    if (key && process.env[key] === undefined) {
      process.env[key] = val;
    }
  }
}

function loadJsonSafe(filePath, fallback = null) {
  if (!fs.existsSync(filePath)) return fallback;
  return JSON.parse(fs.readFileSync(filePath, "utf8"));
}

function writeAtomic(targetPath, data) {
  fs.mkdirSync(path.dirname(targetPath), { recursive: true });
  const tmpPath = `${targetPath}.tmp`;
  fs.writeFileSync(tmpPath, data, "utf8");
  fs.renameSync(tmpPath, targetPath);
}

function findNewestMtimeMs(rootDir, maxDepth = 6) {
  let newestMs = 0;
  let newestPath = null;
  if (!fs.existsSync(rootDir)) {
    return { newestMs, newestPath };
  }

  const stack = [{ dir: rootDir, depth: 0 }];
  while (stack.length > 0) {
    const { dir, depth } = stack.pop();
    if (depth > maxDepth) continue;

    let entries;
    try {
      entries = fs.readdirSync(dir, { withFileTypes: true });
    } catch {
      continue;
    }

    for (const ent of entries) {
      if (ent.isSymbolicLink()) continue;
      const fullPath = path.join(dir, ent.name);
      if (ent.isDirectory()) {
        stack.push({ dir: fullPath, depth: depth + 1 });
      } else if (ent.isFile()) {
        try {
          const st = fs.statSync(fullPath);
          if (st.mtimeMs > newestMs) {
            newestMs = st.mtimeMs;
            newestPath = fullPath;
          }
        } catch {
          // Skip transient unreadable files
        }
      }
    }
  }
  return { newestMs, newestPath };
}

export function evaluateGuards(config) {
  const lp = config.localPull || {};
  const tocPath = path.resolve(__dirname, lp.addonTocRelative || "../PGS_Economy.toc");
  const wowDir = path.resolve(__dirname, lp.wowFlavorDirRelative || "../../../..");
  const wtfDir = path.join(wowDir, "WTF");
  const executables = Array.isArray(lp.wowExecutables) ? lp.wowExecutables : ["Wow.exe", "WowClassic.exe"];

  const tocExists = fs.existsSync(tocPath);
  const foundExe = executables.find((exe) => fs.existsSync(path.join(wowDir, exe))) || null;
  const wtfExists = fs.existsSync(wtfDir);
  const wowInstalled = tocExists && foundExe !== null && wtfExists;

  const { newestMs, newestPath } = wtfExists ? findNewestMtimeMs(wtfDir) : { newestMs: 0, newestPath: null };
  const ageDays = newestMs > 0 ? (Date.now() - newestMs) / 86400000 : null;
  const maxInactiveDays = Number(lp.pauseAfterInactiveDays ?? 7);
  const pausedByInactivity = maxInactiveDays > 0 && ageDays !== null && ageDays > maxInactiveDays;

  return {
    requireWoWInstalled: lp.requireWoWInstalled !== false,
    wowInstalled,
    tocPath,
    tocExists,
    wowDir,
    foundExe,
    wtfExists,
    newestMtimeIso: newestMs > 0 ? new Date(newestMs).toISOString() : null,
    newestFile: newestPath,
    ageDays,
    maxInactiveDays,
    pausedByInactivity,
  };
}

function parseArgs(argv) {
  return {
    checkGuards: argv.includes("--check-guards"),
    force: argv.includes("--force"),
  };
}

function validateLuaSnapshot(text) {
  return (
    typeof text === "string" &&
    text.startsWith("-- PGS_Economy MarketSnapshot") &&
    text.includes("_G.PGS_Economy_MarketSnapshot")
  );
}

async function downloadPublicReleaseAsset(github, assetName, etag, force) {
  const url = `https://github.com/${github.owner}/${github.repo}/releases/download/${github.releaseTag}/${assetName}`;
  const headers = { "User-Agent": "PGS_Economy-Pull" };
  if (!force && etag) {
    headers["If-None-Match"] = etag;
  }
  const res = await fetch(url, { headers, redirect: "follow" });
  if (res.status === 304) {
    return { notModified: true, etag };
  }
  if (!res.ok) {
    const hint = (res.status === 401 || res.status === 403 || res.status === 404)
      ? " (If your GitHub repository is Private, add a read-only GITHUB_TOKEN to Sync/.env.local, or verify the 'market-data' Release has been published.)"
      : "";
    throw new Error(`HTTP ${res.status} downloading ${url}${hint}`);
  }
  return {
    notModified: false,
    etag: res.headers.get("etag") || null,
    text: await res.text(),
  };
}

async function downloadPrivateReleaseAsset(github, assetName, token, etag, force) {
  const apiHeaders = {
    Accept: "application/vnd.github+json",
    Authorization: `Bearer ${token}`,
    "User-Agent": "PGS_Economy-Pull",
  };
  const releaseUrl = `https://api.github.com/repos/${github.owner}/${github.repo}/releases/tags/${github.releaseTag}`;
  const relRes = await fetch(releaseUrl, { headers: apiHeaders });
  if (!relRes.ok) {
    throw new Error(`HTTP ${relRes.status} querying private release tag '${github.releaseTag}' on ${github.owner}/${github.repo}.`);
  }
  const relJson = await relRes.json();
  const asset = (relJson?.assets || []).find((a) => a.name === assetName);
  if (!asset?.url) {
    throw new Error(`Asset "${assetName}" not found on release "${github.releaseTag}".`);
  }

  const assetHeaders = {
    Accept: "application/octet-stream",
    Authorization: `Bearer ${token}`,
    "User-Agent": "PGS_Economy-Pull",
  };
  if (!force && etag) {
    assetHeaders["If-None-Match"] = etag;
  }
  const assetRes = await fetch(asset.url, { headers: assetHeaders, redirect: "follow" });
  if (assetRes.status === 304) {
    return { notModified: true, etag };
  }
  if (!assetRes.ok) {
    throw new Error(`HTTP ${assetRes.status} downloading private asset "${assetName}".`);
  }
  return {
    notModified: false,
    etag: assetRes.headers.get("etag") || null,
    text: await assetRes.text(),
  };
}

async function main() {
  const opts = parseArgs(process.argv.slice(2));
  loadEnvFile(path.join(__dirname, ".env.local"));
  const config = loadJsonSafe(path.join(__dirname, "config.json"));
  if (!config) {
    throw new Error("Missing Sync/config.json.");
  }

  const g = evaluateGuards(config);

  if (opts.checkGuards) {
    console.log("=== PGS_Economy Local Pull Guards ===");
    console.log(`WoW Folder     : ${g.wowDir}`);
    console.log(`Executable     : ${g.foundExe || "NOT FOUND"}`);
    console.log(`Addon TOC      : ${g.tocExists ? "OK" : "MISSING"} (${g.tocPath})`);
    console.log(`WTF Folder     : ${g.wtfExists ? "OK" : "MISSING"}`);
    console.log(`Last WTF Write : ${g.newestMtimeIso || "none"} (${g.ageDays !== null ? g.ageDays.toFixed(2) + "d ago" : "n/a"})`);
    console.log(`Inactive Limit : ${g.maxInactiveDays}d`);
    const status = (g.requireWoWInstalled && !g.wowInstalled)
      ? "PAUSED (WoW not installed)"
      : (g.pausedByInactivity ? "PAUSED (Inactivity limit exceeded)" : "ACTIVE (Would sync)");
    console.log(`Guard Result   : ${status}`);
    return;
  }

  if (g.requireWoWInstalled && !g.wowInstalled) {
    console.log("Skipped: WoW Forever installation or PGS_Economy.toc not detected.");
    return;
  }
  if (!opts.force && g.pausedByInactivity) {
    console.log(
      `Paused: WoW has been inactive for ${g.ageDays.toFixed(1)} days (limit: ${g.maxInactiveDays}d). Run with --force to override.`
    );
    return;
  }

  const github = config.github || {};
  if (!github.owner || github.owner === "YOUR_GITHUB_USERNAME") {
    throw new Error('Please set "github.owner" to your GitHub username in Sync/config.json first.');
  }

  const lp = config.localPull || {};
  const targetId = lp.targetId || config.defaultTargetId || "us-normal-horde";
  const assetName = `MarketSnapshot-${targetId}.lua`;
  const statePath = path.resolve(__dirname, lp.stateFileRelative || "./state.json");
  const outLuaPath = path.resolve(__dirname, lp.outputLuaRelative || "../Data/MarketSnapshot.lua");
  const prevState = loadJsonSafe(statePath, {});
  const token = process.env.GITHUB_TOKEN;

  const result = token
    ? await downloadPrivateReleaseAsset(github, assetName, token, prevState?.etag, opts.force)
    : await downloadPublicReleaseAsset(github, assetName, prevState?.etag, opts.force);

  if (result.notModified) {
    const nowIso = new Date().toISOString();
    writeAtomic(
      statePath,
      JSON.stringify(
        {
          targetId,
          assetName,
          etag: prevState?.etag || result.etag || null,
          lastPullIso: prevState?.lastPullIso || null,
          lastCheckIso: nowIso,
          lastStatus: "not_modified_304",
          bytes: prevState?.bytes || null,
        },
        null,
        2
      )
    );
    console.log(`Up to date (${assetName}, 304 Not Modified).`);
    return;
  }

  if (!validateLuaSnapshot(result.text)) {
    throw new Error(`Downloaded asset "${assetName}" failed Lua snapshot validation; local file left untouched.`);
  }

  writeAtomic(outLuaPath, result.text);
  const nowIso = new Date().toISOString();
  writeAtomic(
    statePath,
    JSON.stringify(
      {
        targetId,
        assetName,
        etag: result.etag,
        lastPullIso: nowIso,
        lastCheckIso: nowIso,
        lastStatus: "updated",
        bytes: Buffer.byteLength(result.text, "utf8"),
      },
      null,
      2
    )
  );
  console.log(`Updated ${outLuaPath} (${Buffer.byteLength(result.text, "utf8")} bytes). Run /reload in WoW if already logged in.`);
}

const isEntrypoint = process.argv[1] && path.resolve(process.argv[1]) === __filename;
if (isEntrypoint) {
  main().catch((err) => {
    console.error(`[PGS_Economy pull error] ${err.message}`);
    process.exit(1);
  });
}

import { execFileSync } from "node:child_process";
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
    status: argv.includes("--status"),
  };
}

export function parseSnapshotUpdatedAt(text) {
  if (typeof text !== "string") return null;
  const match = text.match(/^\s*updatedAt\s*=\s*(\d+)/m);
  if (!match) return null;
  const ts = Number(match[1]);
  return Number.isFinite(ts) && ts > 0 ? ts : null;
}

function parseSnapshotHeader(text) {
  if (typeof text !== "string") return null;
  const updatedAt = parseSnapshotUpdatedAt(text);
  const itemCountMatch = text.match(/^\s*itemCount\s*=\s*(\d+)/m);
  const houseIdMatch = text.match(/^\s*houseId\s*=\s*(\d+)/m);
  const targetIdMatch = text.match(/^\s*targetId\s*=\s*"([^"]+)"/m);
  return {
    updatedAt,
    updatedIso: updatedAt !== null ? new Date(updatedAt * 1000).toISOString() : null,
    itemCount: itemCountMatch ? Number(itemCountMatch[1]) : null,
    houseId: houseIdMatch ? Number(houseIdMatch[1]) : null,
    targetId: targetIdMatch ? targetIdMatch[1] : null,
  };
}

function computeSnapshotAgeMinutes(updatedAtSec, nowMs = Date.now()) {
  if (!Number.isFinite(updatedAtSec) || updatedAtSec <= 0) return null;
  const ageMinutes = (nowMs - updatedAtSec * 1000) / 60000;
  return Math.max(0, Math.round(ageMinutes * 10) / 10);
}

function readLocalSnapshotInfo(luaPath, nowMs = Date.now()) {
  if (!fs.existsSync(luaPath)) {
    return {
      exists: false,
      bytes: null,
      updatedAt: null,
      updatedIso: null,
      ageMinutes: null,
      itemCount: null,
      houseId: null,
      targetId: null,
      readError: null,
    };
  }
  let fd = null;
  try {
    fd = fs.openSync(luaPath, "r");
    const stat = fs.fstatSync(fd);
    const buf = Buffer.alloc(Math.min(8192, Math.max(stat.size, 0)));
    const bytesRead = buf.length > 0 ? fs.readSync(fd, buf, 0, buf.length, 0) : 0;
    const headerText = buf.subarray(0, bytesRead).toString("utf8");
    const header = parseSnapshotHeader(headerText) || {};
    return {
      exists: true,
      bytes: stat.size,
      updatedAt: header.updatedAt ?? null,
      updatedIso: header.updatedIso ?? null,
      ageMinutes: computeSnapshotAgeMinutes(header.updatedAt ?? null, nowMs),
      itemCount: header.itemCount ?? null,
      houseId: header.houseId ?? null,
      targetId: header.targetId ?? null,
      readError: null,
    };
  } catch (err) {
    return {
      exists: true,
      bytes: null,
      updatedAt: null,
      updatedIso: null,
      ageMinutes: null,
      itemCount: null,
      houseId: null,
      targetId: null,
      readError: err.message,
    };
  } finally {
    if (fd !== null) {
      try {
        fs.closeSync(fd);
      } catch {
        // Ignore file descriptor close error
      }
    }
  }
}

function hasBnetCredentials() {
  return Boolean(
    String(process.env.BNET_CLIENT_ID || "").trim() &&
    String(process.env.BNET_CLIENT_SECRET || "").trim()
  );
}

function loadStateSafe(statePath) {
  if (!fs.existsSync(statePath)) return null;
  try {
    return JSON.parse(fs.readFileSync(statePath, "utf8"));
  } catch (err) {
    return { _parseError: err.message };
  }
}

function savePullState(statePath, fields) {
  writeAtomic(
    statePath,
    JSON.stringify(
      {
        targetId: fields.targetId,
        assetName: fields.assetName,
        etag: fields.etag ?? null,
        lastPullIso: fields.lastPullIso ?? null,
        lastCheckIso: fields.lastCheckIso ?? null,
        lastStatus: fields.lastStatus ?? null,
        bytes: fields.bytes ?? null,
        snapshotUpdatedAt: fields.snapshotUpdatedAt ?? null,
        snapshotUpdatedIso: fields.snapshotUpdatedIso ?? null,
        snapshotAgeMinutes: fields.snapshotAgeMinutes ?? null,
        source: fields.source ?? null,
        lastError: fields.lastError ?? null,
      },
      null,
      2
    )
  );
}

function parseSchtasksIntervalMinutes(intervalText) {
  if (!intervalText) return null;
  const hMatch = intervalText.match(/(\d+)\s*Hour/i);
  const mMatch = intervalText.match(/(\d+)\s*Minute/i);
  if (!hMatch && !mMatch) return null;
  return (hMatch ? Number(hMatch[1]) * 60 : 0) + (mMatch ? Number(mMatch[1]) : 0);
}

function queryScheduledTask(taskName) {
  try {
    const raw = execFileSync("schtasks.exe", ["/Query", "/TN", taskName, "/V", "/FO", "LIST"], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "pipe"],
    });
    const pick = (pattern) => {
      const m = raw.match(pattern);
      return m ? m[1].trim() : null;
    };
    const interval = pick(/^Repeat:\s*Every:\s*(.+)$/im);
    return {
      installed: true,
      taskName,
      status: pick(/^Status:\s*(.+)$/im),
      taskState: pick(/^Scheduled Task State:\s*(.+)$/im),
      interval,
      intervalMinutes: parseSchtasksIntervalMinutes(interval),
      lastRun: pick(/^Last Run Time:\s*(.+)$/im),
      nextRun: pick(/^Next Run Time:\s*(.+)$/im),
      lastResult: pick(/^Last Result:\s*(.+)$/im),
      logonMode: pick(/^Logon Mode:\s*(.+)$/im),
    };
  } catch (err) {
    const stderr = err?.stderr ? String(err.stderr).trim() : "";
    return {
      installed: false,
      taskName,
      error: stderr || err.message,
    };
  }
}

function printStatus(config) {
  const lp = config.localPull || {};
  const statePath = path.resolve(__dirname, lp.stateFileRelative || "./state.json");
  const outLuaPath = path.resolve(__dirname, lp.outputLuaRelative || "../Data/MarketSnapshot.lua");
  const taskName = lp.taskName || "PGS_Economy_MarketPull";
  const configInterval = Math.max(15, Math.floor(Number(lp.taskIntervalMinutes ?? 60)));
  const fallbackStaleMinutes = Number(lp.fallbackStaleMinutes ?? 90);
  const nowMs = Date.now();

  const localSnap = readLocalSnapshotInfo(outLuaPath, nowMs);
  const state = loadStateSafe(statePath);
  const bnetReady = hasBnetCredentials();
  const task = queryScheduledTask(taskName);
  const staleExceeded = !localSnap.exists || localSnap.ageMinutes === null || localSnap.ageMinutes > fallbackStaleMinutes;

  console.log("=== PGS_Economy Market Sync Status ===");
  if (!localSnap.exists) {
    console.log(`Local Snapshot       : MISSING (${outLuaPath})`);
  } else if (localSnap.readError) {
    console.log(`Local Snapshot       : ERROR reading ${outLuaPath} (${localSnap.readError})`);
  } else {
    const ageText = localSnap.ageMinutes !== null ? `${localSnap.ageMinutes}m ago` : "unknown age";
    const tsText = localSnap.updatedAt !== null ? `${localSnap.updatedIso} (${localSnap.updatedAt})` : "unknown";
    console.log(`Local Snapshot       : PRESENT (${outLuaPath})`);
    console.log(
      `  Target / House     : ${localSnap.targetId || "n/a"} (houseId=${localSnap.houseId ?? "n/a"}, items=${localSnap.itemCount ?? "n/a"}, ${localSnap.bytes ?? "n/a"} bytes)`
    );
    console.log(`  Timestamp          : ${tsText}`);
    console.log(`  Snapshot Age       : ${ageText} (stale threshold: ${fallbackStaleMinutes}m${staleExceeded ? " - STALE" : ""})`);
  }

  console.log(`State (state.json)   : ${state ? (state._parseError ? `INVALID (${state._parseError})` : "PRESENT") : "MISSING"} (${statePath})`);
  if (state && !state._parseError) {
    console.log(`  Last Check         : ${state.lastCheckIso || "never"}`);
    console.log(`  Last Pull          : ${state.lastPullIso || "never"}`);
    console.log(`  Last Status        : ${state.lastStatus || "unknown"}`);
    console.log(`  Source             : ${state.source || "unknown"}`);
    console.log(`  Last Error         : ${state.lastError || "none"}`);
  }

  console.log(
    `Direct Fallback Ready: ${bnetReady ? "yes" : "no"} (${
      bnetReady
        ? "BNET_CLIENT_ID & BNET_CLIENT_SECRET present"
        : "missing BNET_CLIENT_ID / BNET_CLIENT_SECRET in Sync/.env.local"
    }; stale trigger > ${fallbackStaleMinutes}m)`
  );

  console.log(`Scheduled Task       : ${taskName}`);
  if (!task.installed) {
    console.log(`  Installed          : no (${task.error})`);
  } else {
    const mismatchNote =
      task.intervalMinutes !== null && task.intervalMinutes !== configInterval
        ? ` -> mismatch! Run Sync\\Install-Schedule.cmd as Admin to switch to ${configInterval}m`
        : "";
    console.log(`  Installed          : yes (${task.status || "unknown"} / ${task.taskState || "unknown"})`);
    console.log(`  Task Interval      : ${task.interval || "unknown"} (config: ${configInterval}m${mismatchNote})`);
    console.log(`  Last Run           : ${task.lastRun || "n/a"}`);
    console.log(`  Next Run           : ${task.nextRun || "n/a"}`);
    console.log(`  Last Result        : ${task.lastResult || "n/a"}`);
  }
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

  if (opts.status) {
    printStatus(config);
    return;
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
  const fallbackStaleMinutes = Number(lp.fallbackStaleMinutes ?? 90);
  const prevState = loadStateSafe(statePath) || {};
  const token = process.env.GITHUB_TOKEN;
  const bnetReady = hasBnetCredentials();
  const effectiveForce = opts.force || !fs.existsSync(outLuaPath);

  let latestState = {
    targetId,
    assetName,
    etag: prevState.etag ?? null,
    lastPullIso: prevState.lastPullIso ?? null,
    lastCheckIso: prevState.lastCheckIso ?? null,
    lastStatus: prevState.lastStatus ?? null,
    bytes: prevState.bytes ?? null,
    snapshotUpdatedAt: prevState.snapshotUpdatedAt ?? null,
    snapshotUpdatedIso: prevState.snapshotUpdatedIso ?? null,
    snapshotAgeMinutes: prevState.snapshotAgeMinutes ?? null,
    source: prevState.source ?? null,
    lastError: prevState.lastError ?? null,
  };

  let githubErr = null;
  try {
    const result = token
      ? await downloadPrivateReleaseAsset(github, assetName, token, prevState?.etag, effectiveForce)
      : await downloadPublicReleaseAsset(github, assetName, prevState?.etag, effectiveForce);

    const nowMs = Date.now();
    const nowIso = new Date(nowMs).toISOString();

    if (result.notModified) {
      const localSnap = readLocalSnapshotInfo(outLuaPath, nowMs);
      latestState = {
        ...latestState,
        etag: prevState?.etag || result.etag || null,
        lastCheckIso: nowIso,
        lastStatus: "not_modified_304",
        bytes: localSnap.bytes ?? prevState?.bytes ?? null,
        snapshotUpdatedAt: localSnap.updatedAt,
        snapshotUpdatedIso: localSnap.updatedIso,
        snapshotAgeMinutes: localSnap.ageMinutes,
        source: prevState?.source || "github_release",
        lastError: null,
      };
      savePullState(statePath, latestState);
      const ageNote = localSnap.ageMinutes !== null ? `, snapshot ${localSnap.ageMinutes}m old` : "";
      console.log(`Up to date (${assetName}, 304 Not Modified${ageNote}).`);
    } else {
      if (!validateLuaSnapshot(result.text)) {
        throw new Error(`Downloaded asset "${assetName}" failed Lua snapshot validation; local file left untouched.`);
      }

      const downloadedUpdatedAt = parseSnapshotUpdatedAt(result.text);
      const existingSnap = readLocalSnapshotInfo(outLuaPath, nowMs);
      // WHY: Prevent routine 15m background checks from overwriting a newer direct Battle.net snapshot
      // with an older GitHub Release while still allowing explicit --force pulls to replace it.
      if (
        !opts.force &&
        existingSnap.exists &&
        existingSnap.updatedAt !== null &&
        downloadedUpdatedAt !== null &&
        downloadedUpdatedAt < existingSnap.updatedAt
      ) {
        latestState = {
          ...latestState,
          etag: result.etag,
          lastCheckIso: nowIso,
          lastStatus: "kept_newer_local",
          bytes: existingSnap.bytes ?? prevState?.bytes ?? null,
          snapshotUpdatedAt: existingSnap.updatedAt,
          snapshotUpdatedIso: existingSnap.updatedIso,
          snapshotAgeMinutes: existingSnap.ageMinutes,
          source: prevState?.source || "local_bnet_direct",
          lastError: null,
        };
        savePullState(statePath, latestState);
        console.log(
          `Kept newer local snapshot (${existingSnap.ageMinutes}m old) instead of older GitHub release.`
        );
      } else {
        writeAtomic(outLuaPath, result.text);
        const bytes = Buffer.byteLength(result.text, "utf8");
        const snapshotAgeMinutes = computeSnapshotAgeMinutes(downloadedUpdatedAt, nowMs);
        const snapshotUpdatedIso = downloadedUpdatedAt !== null ? new Date(downloadedUpdatedAt * 1000).toISOString() : null;
        latestState = {
          ...latestState,
          etag: result.etag,
          lastPullIso: nowIso,
          lastCheckIso: nowIso,
          lastStatus: "updated",
          bytes,
          snapshotUpdatedAt: downloadedUpdatedAt,
          snapshotUpdatedIso,
          snapshotAgeMinutes,
          source: "github_release",
          lastError: null,
        };
        savePullState(statePath, latestState);
        console.log(`Updated ${outLuaPath} (${bytes} bytes). Run /reload in WoW if already logged in.`);
      }
    }
  } catch (err) {
    githubErr = err;
  }

  const checkNowMs = Date.now();
  const currentSnap = readLocalSnapshotInfo(outLuaPath, checkNowMs);
  const localMissing = !currentSnap.exists;
  const isStale = currentSnap.ageMinutes === null || currentSnap.ageMinutes > fallbackStaleMinutes;

  if (githubErr) {
    if (bnetReady && (localMissing || isStale)) {
      console.warn(
        `[PGS_Economy pull] GitHub release check failed (${githubErr.message}); running direct Battle.net fallback...`
      );
    } else {
      savePullState(statePath, {
        ...latestState,
        lastCheckIso: new Date(checkNowMs).toISOString(),
        lastStatus: "github_error",
        bytes: currentSnap.bytes ?? latestState.bytes,
        snapshotUpdatedAt: currentSnap.updatedAt ?? latestState.snapshotUpdatedAt,
        snapshotUpdatedIso: currentSnap.updatedIso ?? latestState.snapshotUpdatedIso,
        snapshotAgeMinutes: currentSnap.ageMinutes ?? latestState.snapshotAgeMinutes,
        lastError: githubErr.message,
      });
      throw githubErr;
    }
  }

  if (localMissing || isStale) {
    if (bnetReady) {
      const reason = localMissing
        ? "missing"
        : currentSnap.ageMinutes === null
          ? "missing updatedAt timestamp"
          : `${currentSnap.ageMinutes}m old > ${fallbackStaleMinutes}m threshold`;
      console.log(`Local snapshot is ${reason}; running direct Battle.net fallback via sync.mjs --write-local...`);
      try {
        execFileSync(process.execPath, [path.join(__dirname, "sync.mjs"), "--write-local"], {
          stdio: "inherit",
        });
        if (!fs.existsSync(outLuaPath)) {
          throw new Error(`Direct Battle.net fallback finished but ${outLuaPath} is still missing.`);
        }
        const freshText = fs.readFileSync(outLuaPath, "utf8");
        if (!validateLuaSnapshot(freshText)) {
          throw new Error(`Direct Battle.net fallback wrote invalid Lua snapshot to ${outLuaPath}.`);
        }
        const freshNowMs = Date.now();
        const freshNowIso = new Date(freshNowMs).toISOString();
        const freshUpdatedAt = parseSnapshotUpdatedAt(freshText);
        const freshUpdatedIso = freshUpdatedAt !== null ? new Date(freshUpdatedAt * 1000).toISOString() : null;
        const freshAgeMinutes = computeSnapshotAgeMinutes(freshUpdatedAt, freshNowMs);
        const freshBytes = Buffer.byteLength(freshText, "utf8");
        savePullState(statePath, {
          ...latestState,
          lastPullIso: freshNowIso,
          lastCheckIso: freshNowIso,
          lastStatus: "updated_local_bnet_direct",
          bytes: freshBytes,
          snapshotUpdatedAt: freshUpdatedAt,
          snapshotUpdatedIso: freshUpdatedIso,
          snapshotAgeMinutes: freshAgeMinutes,
          source: "local_bnet_direct",
          lastError: null,
        });
        console.log(
          `Updated ${outLuaPath} via direct Battle.net fallback (${freshBytes} bytes). Run /reload in WoW if already logged in.`
        );
      } catch (fallbackErr) {
        const failNowMs = Date.now();
        const afterFailSnap = readLocalSnapshotInfo(outLuaPath, failNowMs);
        savePullState(statePath, {
          ...latestState,
          lastCheckIso: new Date(failNowMs).toISOString(),
          lastStatus: "fallback_error",
          bytes: afterFailSnap.bytes ?? latestState.bytes,
          snapshotUpdatedAt: afterFailSnap.updatedAt ?? latestState.snapshotUpdatedAt,
          snapshotUpdatedIso: afterFailSnap.updatedIso ?? latestState.snapshotUpdatedIso,
          snapshotAgeMinutes: afterFailSnap.ageMinutes ?? latestState.snapshotAgeMinutes,
          lastError: fallbackErr.message,
        });
        throw fallbackErr;
      }
    } else {
      const ageDesc = localMissing
        ? "local snapshot missing"
        : currentSnap.ageMinutes === null
          ? "unknown snapshot age"
          : `${currentSnap.ageMinutes}m old (threshold: ${fallbackStaleMinutes}m)`;
      console.log(
        `Note: GitHub release is still stale (${ageDesc}). Direct Blizzard fallback requires BNET_CLIENT_ID and BNET_CLIENT_SECRET in Sync/.env.local (or running GitHub Actions manually).`
      );
    }
  }
}

const isEntrypoint = process.argv[1] && path.resolve(process.argv[1]) === __filename;
if (isEntrypoint) {
  main().catch((err) => {
    console.error(`[PGS_Economy pull error] ${err.message}`);
    process.exit(1);
  });
}

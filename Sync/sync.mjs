import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import zlib from "node:zlib";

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

function loadConfig(configPath) {
  const raw = fs.readFileSync(configPath, "utf8");
  return JSON.parse(raw);
}

function writeAtomic(targetPath, data) {
  fs.mkdirSync(path.dirname(targetPath), { recursive: true });
  const tmpPath = `${targetPath}.tmp`;
  fs.writeFileSync(tmpPath, data);
  fs.renameSync(tmpPath, targetPath);
}

function parseArgs(argv) {
  const opts = {
    listHouses: false,
    selfTest: false,
    writeLocal: false,
    region: null,
    ruleset: null,
    targetId: null,
    historyDir: path.join(__dirname, "history"),
    outDir: path.join(__dirname, "out"),
  };

  for (let i = 0; i < argv.length; i += 1) {
    const a = argv[i];
    if (a === "--list-houses") opts.listHouses = true;
    else if (a === "--self-test") opts.selfTest = true;
    else if (a === "--write-local") opts.writeLocal = true;
    else if (a === "--region" && argv[i + 1]) { opts.region = argv[++i].toLowerCase(); }
    else if (a === "--ruleset" && argv[i + 1]) { opts.ruleset = argv[++i].toLowerCase(); }
    else if (a === "--target" && argv[i + 1]) { opts.targetId = argv[++i]; }
    else if (a === "--history-dir" && argv[i + 1]) { opts.historyDir = path.resolve(argv[++i]); }
    else if (a === "--out-dir" && argv[i + 1]) { opts.outDir = path.resolve(argv[++i]); }
  }
  return opts;
}

async function fetchJson(url, headers = {}, allow404 = false) {
  const res = await fetch(url, { headers });
  if (allow404 && res.status === 404) {
    return null;
  }
  if (!res.ok) {
    const body = await res.text().catch(() => "");
    throw new Error(`HTTP ${res.status} ${res.statusText} from ${url}: ${body.slice(0, 240)}`);
  }
  return res.json();
}

const tokenCache = new Map();

async function getAccessToken(region) {
  if (tokenCache.has(region)) {
    return tokenCache.get(region);
  }
  const clientId = process.env.BNET_CLIENT_ID;
  const clientSecret = process.env.BNET_CLIENT_SECRET;
  if (!clientId || !clientSecret) {
    throw new Error("Missing BNET_CLIENT_ID or BNET_CLIENT_SECRET environment variables.");
  }
  const creds = Buffer.from(`${clientId}:${clientSecret}`, "utf8").toString("base64");
  const tokenUrl = `https://${region}.battle.net/oauth/token`;
  const res = await fetch(tokenUrl, {
    method: "POST",
    headers: {
      Authorization: `Basic ${creds}`,
      "Content-Type": "application/x-www-form-urlencoded",
    },
    body: "grant_type=client_credentials",
  });
  if (!res.ok) {
    const txt = await res.text().catch(() => "");
    throw new Error(`Failed to fetch Battle.net OAuth token (${region}): HTTP ${res.status} ${txt.slice(0, 200)}`);
  }
  const data = await res.json();
  if (!data?.access_token) {
    throw new Error(`Battle.net OAuth response for ${region} did not include access_token.`);
  }
  tokenCache.set(region, data.access_token);
  return data.access_token;
}

function normalizeHouseIndex(indexJson) {
  const rawList = indexJson?.auctions || indexJson?.houses || indexJson?.auction_houses || [];
  const houses = [];
  for (const h of rawList) {
    if (!h) continue;
    let id = Number.isFinite(Number(h.id)) ? Number(h.id) : null;
    const href = h?.key?.href || null;
    if (id === null && typeof href === "string") {
      const m = href.match(/\/auctions\/(\d+)/);
      if (m) id = Number(m[1]);
    }
    if (id !== null) {
      houses.push({
        id,
        name: String(h.name || `House ${id}`),
        href,
      });
    }
  }
  return houses;
}

function matchesAnyKeyword(haystack, keywords) {
  if (!Array.isArray(keywords) || keywords.length === 0) return false;
  return keywords.some((kw) => haystack.includes(String(kw).toLowerCase()));
}

function matchesRulesetCleanly(houseNameLower, targetRuleset, rulesetKeywords) {
  const targetKws = rulesetKeywords?.[targetRuleset] || [];
  if (matchesAnyKeyword(houseNameLower, targetKws)) {
    return { exact: true, conflict: false };
  }
  // Check whether house explicitly names a *different* ruleset (e.g., reject "pvp" when seeking "normal").
  for (const [rsKey, kws] of Object.entries(rulesetKeywords || {})) {
    if (rsKey === targetRuleset) continue;
    if (matchesAnyKeyword(houseNameLower, kws)) {
      return { exact: false, conflict: true };
    }
  }
  return { exact: false, conflict: false };
}

export function resolveTargetHouse(houses, target, config) {
  if (target.houseId !== null && target.houseId !== undefined) {
    const explicit = houses.find((h) => Number(h.id) === Number(target.houseId));
    if (explicit) return explicit;
    return { id: Number(target.houseId), name: `House ${target.houseId}` };
  }

  // WHY: Blizzard's WoW Forever API index labels all five Horde/Alliance/Blackwater ruleset houses
  // identically ("Horde Auction House", etc.), so resolve via the explicit foreverHouseIds table first
  // and verify the ID exists in Blizzard's live returned list before accepting it.
  const mappedHouseId = config.foreverHouseIds?.[target.ruleset]?.[target.faction];
  if (mappedHouseId !== null && mappedHouseId !== undefined) {
    const verified = houses.find((h) => Number(h.id) === Number(mappedHouseId));
    if (verified) {
      return verified;
    }
    const summary = houses.map((h) => `${h.id}="${h.name}"`).join(", ");
    throw new Error(
      `Configured foreverHouseIds["${target.ruleset}"]["${target.faction}"] = ${mappedHouseId} was not found in Blizzard index: [${summary}].`
    );
  }

  const factionKws = config.factionKeywords?.[target.faction] || [target.faction];
  const factionMatches = houses.filter((h) => matchesAnyKeyword(h.name.toLowerCase(), factionKws));

  // Pass 1: Both faction + ruleset keyword match.
  // Special guard: when target.ruleset is "rp" or "pvp", exclude "rp-pvp" houses unless target is "rp-pvp".
  const rpPvpKws = config.rulesetKeywords?.["rp-pvp"] || [];
  const exactMatches = factionMatches.filter((h) => {
    const lower = h.name.toLowerCase();
    if (target.ruleset !== "rp-pvp" && matchesAnyKeyword(lower, rpPvpKws)) {
      return false;
    }
    return matchesRulesetCleanly(lower, target.ruleset, config.rulesetKeywords).exact;
  });

  if (exactMatches.length === 1) {
    return exactMatches[0];
  }

  // Pass 2: Faction matches that do not explicitly conflict with another ruleset (e.g., "Horde Auction House" inside /ruleset/2/).
  const nonConflicting = factionMatches.filter((h) => {
    const lower = h.name.toLowerCase();
    return !matchesRulesetCleanly(lower, target.ruleset, config.rulesetKeywords).conflict;
  });

  if (nonConflicting.length === 1) {
    return nonConflicting[0];
  }

  const summary = houses.map((h) => `${h.id}="${h.name}"`).join(", ");
  throw new Error(
    `Could not uniquely resolve house for target "${target.id}" (${target.region}/${target.ruleset}/${target.faction}). ` +
    `Discovered houses: [${summary}]. Run with --list-houses and set target.houseId explicitly in Sync/config.json if needed.`
  );
}

export function extractListings(auctionsPayload, commoditiesPayload) {
  const byItem = new Map();

  const addListing = (itemID, unitPrice, qty) => {
    if (!Number.isFinite(itemID) || itemID <= 0) return;
    if (!Number.isFinite(unitPrice) || unitPrice <= 0) return;
    if (!Number.isFinite(qty) || qty <= 0) return;
    let list = byItem.get(itemID);
    if (!list) {
      list = [];
      byItem.set(itemID, list);
    }
    list.push({ price: Math.floor(unitPrice), qty: Math.floor(qty) });
  };

  if (Array.isArray(auctionsPayload?.auctions)) {
    for (const entry of auctionsPayload.auctions) {
      const itemID = Number(entry?.item?.id);
      const buyout = Number(entry?.buyout);
      const qty = Math.max(1, Math.floor(Number(entry?.quantity) || 1));
      if (Number.isFinite(buyout) && buyout > 0) {
        const unitPrice = Math.floor(buyout / qty);
        addListing(itemID, unitPrice, qty);
      }
    }
  }

  if (Array.isArray(commoditiesPayload?.auctions)) {
    for (const entry of commoditiesPayload.auctions) {
      const itemID = Number(entry?.item?.id);
      const unitPrice = Number(entry?.unit_price);
      const qty = Math.max(1, Math.floor(Number(entry?.quantity) || 1));
      if (Number.isFinite(unitPrice) && unitPrice > 0) {
        addListing(itemID, unitPrice, qty);
      }
    }
  }

  return byItem;
}

export function computeItemSnapshot(listings, pricingCfg) {
  if (!Array.isArray(listings) || listings.length === 0) {
    return null;
  }

  const sorted = [...listings].sort((a, b) => a.price - b.price);
  let totalQty = 0;
  for (const row of sorted) {
    totalQty += row.qty;
  }
  if (totalQty <= 0) return null;

  const minBuyout = sorted[0].price;
  const trimRatio = Number(pricingCfg?.marketTrimQuantityRatio ?? 0.15);
  const minTrimUnits = Math.max(1, Math.floor(Number(pricingCfg?.minTrimUnits ?? 1)));
  const trimBudget = Math.max(minTrimUnits, Math.ceil(totalQty * trimRatio));

  let countedQty = 0;
  let weightedSum = 0;
  for (const row of sorted) {
    const take = Math.min(row.qty, trimBudget - countedQty);
    if (take <= 0) break;
    weightedSum += row.price * take;
    countedQty += take;
    if (countedQty >= trimBudget) break;
  }

  const market = countedQty > 0 ? Math.round(weightedSum / countedQty) : minBuyout;

  const maxDepthTiers = Math.max(1, Math.floor(Number(pricingCfg?.maxDepthTiers ?? 10)));
  const depth = [];
  for (const row of sorted) {
    const last = depth[depth.length - 1];
    if (last && last.p === row.price) {
      last.q += row.qty;
    } else {
      if (depth.length >= maxDepthTiers) break;
      depth.push({ p: row.price, q: row.qty });
    }
  }

  return {
    market,
    minBuyout,
    volume: totalQty,
    depth,
  };
}

export function updateHistoryAndComputeHistorical(prevHistory, itemStatsMap, nowSec, pricingCfg) {
  const bucketSec = Math.max(1, Math.floor(Number(pricingCfg?.candleIntervalHours ?? 8))) * 3600;
  const bucketTs = Math.floor(nowSec / bucketSec) * bucketSec;
  const retentionSec = Math.max(1, Math.floor(Number(pricingCfg?.historyRetentionDays ?? 30))) * 86400;
  const lookbackSec = Math.max(1, Math.floor(Number(pricingCfg?.historicalLookbackDays ?? 14))) * 86400;
  const cutoffRetention = nowSec - retentionSec;
  const cutoffLookback = nowSec - lookbackSec;

  const nextItems = {};

  // Retain & prune prior items first so temporarily sold-out items keep history until retention expires.
  if (prevHistory && typeof prevHistory.items === "object") {
    for (const [idStr, candles] of Object.entries(prevHistory.items)) {
      if (!Array.isArray(candles)) continue;
      const kept = candles.filter((c) => Number(c?.ts) >= cutoffRetention);
      if (kept.length > 0) {
        nextItems[idStr] = kept.map((c) => ({
          ts: Number(c.ts),
          o: Number(c.o),
          h: Number(c.h),
          l: Number(c.l),
          c: Number(c.c),
          v: Number(c.v),
        }));
      }
    }
  }

  for (const [itemID, stat] of itemStatsMap.entries()) {
    const key = String(itemID);
    const candles = nextItems[key] || [];
    const last = candles[candles.length - 1];

    if (last && last.ts === bucketTs) {
      last.h = Math.max(last.h, stat.market);
      last.l = Math.min(last.l, stat.market);
      last.c = stat.market;
      last.v = Math.max(last.v, stat.volume);
    } else {
      candles.push({
        ts: bucketTs,
        o: stat.market,
        h: stat.market,
        l: stat.market,
        c: stat.market,
        v: stat.volume,
      });
    }
    nextItems[key] = candles;

    const lookbackCandles = candles.filter((c) => c.ts >= cutoffLookback);
    if (lookbackCandles.length > 0) {
      const sumClose = lookbackCandles.reduce((acc, c) => acc + c.c, 0);
      stat.historical = Math.round(sumClose / lookbackCandles.length);
    } else {
      stat.historical = stat.market;
    }
  }

  return {
    schemaVersion: 1,
    updatedAt: nowSec,
    bucketSec,
    items: nextItems,
  };
}

function escapeLuaString(str) {
  return String(str)
    .replace(/\\/g, "\\\\")
    .replace(/"/g, '\\"')
    .replace(/\r/g, "\\r")
    .replace(/\n/g, "\\n");
}

function extractTextValue(val, depth = 0) {
  if (depth > 3 || val === null || val === undefined) return "";
  if (typeof val === "string") return val;
  if (typeof val === "object") {
    if (typeof val.en_US === "string") return val.en_US;
    if (typeof val.en_GB === "string") return val.en_GB;
    if (val.display_string !== undefined) {
      const ds = extractTextValue(val.display_string, depth + 1);
      if (ds) return ds;
    }
    if (val.name !== undefined) {
      const nm = extractTextValue(val.name, depth + 1);
      if (nm) return nm;
    }
  }
  return "";
}

function extractIdFromHref(href, pattern) {
  if (typeof href !== "string") return null;
  const match = href.match(pattern);
  if (!match) return null;
  const id = Number(match[1]);
  return Number.isFinite(id) && id > 0 ? Math.floor(id) : null;
}

function extractItemMaxStack(doc) {
  if (!doc || typeof doc !== "object") return null;
  for (const raw of [doc.max_stack, doc.maxStack, doc.stackable]) {
    const num = Number(raw);
    if (Number.isFinite(num) && num > 0) {
      return Math.floor(num);
    }
  }
  // WHY: Blizzard item search documents omit max_stack and instead expose is_stackable;
  // never use max_count here because max_count tracks Unique limit (0 for most items), not stack size.
  if (doc.is_stackable === false || doc.preview_item?.is_stackable === false) {
    return 1;
  }
  return null;
}

export function parseWritTargetName(itemName) {
  if (typeof itemName !== "string") return null;
  const match = itemName.trim().match(/^Craftsman's Writ(?::|\s*-\s*)\s*(.+)$/i);
  if (!match) return null;
  const target = match[1].trim();
  return target.length > 0 ? target : null;
}

export function parseWritQtyFromText(text) {
  if (typeof text !== "string") return null;
  const match = text.match(/\b(?:requesting|deliver|bring)\s+(\d+)\s+/i);
  if (!match) return null;
  const qty = Number.parseInt(match[1], 10);
  return Number.isSafeInteger(qty) && qty > 0 ? qty : null;
}

export function detectWritTierFromItem(itemObj) {
  if (!itemObj || typeof itemObj !== "object") return null;

  const matchTier = (text) => {
    if (typeof text !== "string" || !text) return null;
    if (/\bArtisan\b/i.test(text)) return "Artisan";
    if (/\bExpert\b/i.test(text)) return "Expert";
    if (/\bJourneyman\b/i.test(text)) return "Journeyman";
    return null;
  };

  const priorityFields = [
    itemObj?.preview_item?.binding?.name,
    itemObj?.preview_item?.description,
    itemObj?.preview_item?.subtext,
    itemObj?.preview_item?.name_description?.display_string,
    itemObj?.preview_item?.requirements?.skill?.display_string,
    itemObj?.preview_item?.requirements?.level?.display_string,
    itemObj?.preview_item?.requirements?.level,
    itemObj?.requirements?.level,
    itemObj?.description,
    itemObj?.subtext,
    itemObj?.name,
  ];

  for (const candidate of priorityFields) {
    const tier = matchTier(extractTextValue(candidate));
    if (tier) return tier;
  }

  try {
    return matchTier(JSON.stringify(itemObj));
  } catch {
    return null;
  }
}

function buildCachedWritMaps(prevIndex) {
  const nameToItem = {};
  if (prevIndex?.nameToItem && typeof prevIndex.nameToItem === "object") {
    for (const [k, v] of Object.entries(prevIndex.nameToItem)) {
      const norm = String(k).trim().toLowerCase();
      const itemID = Number(v?.itemID);
      if (norm && Number.isFinite(itemID) && itemID > 0) {
        const maxStackNum = Number(v?.maxStack);
        const maxStack = Number.isFinite(maxStackNum) && maxStackNum > 0 ? Math.floor(maxStackNum) : null;
        nameToItem[norm] = { itemID: Math.floor(itemID), maxStack };
      }
    }
  }

  const cachedQtyByTarget = new Map();
  if (prevIndex?.nameToQty && typeof prevIndex.nameToQty === "object") {
    for (const [k, qVal] of Object.entries(prevIndex.nameToQty)) {
      const norm = String(k).trim().toLowerCase();
      const qty = Number(qVal);
      if (norm && Number.isInteger(qty) && qty > 0) {
        cachedQtyByTarget.set(norm, qty);
      }
    }
  }
  if (prevIndex?.items && typeof prevIndex.items === "object") {
    for (const entry of Object.values(prevIndex.items)) {
      const tName = typeof entry?.name === "string" ? entry.name.trim().toLowerCase() : "";
      const qty = Number(entry?.qty);
      if (tName && Number.isInteger(qty) && qty > 0 && !cachedQtyByTarget.has(tName)) {
        cachedQtyByTarget.set(tName, qty);
      }
    }
  }

  return { nameToItem, cachedQtyByTarget };
}

async function resolveTargetItemFromBlizzard(region, headers, targetName, normalizedTarget, itemStatsMap) {
  const targetUrl =
    `https://${region}.api.blizzard.com/data/wow/search/item` +
    `?namespace=static-forever-${region}` +
    `&name.en_US=${encodeURIComponent(targetName)}&orderby=id&_pageSize=25&_page=1`;
  const searchJson = await fetchJson(targetUrl, headers, true);
  const results = Array.isArray(searchJson?.results) ? searchJson.results : [];
  const matches = [];

  for (const entry of results) {
    const doc = entry?.data || entry;
    if (!doc || typeof doc !== "object") continue;
    const candName = extractTextValue(doc.name);
    if (!candName || candName.trim().toLowerCase() !== normalizedTarget) continue;
    const candId = Number(doc.id) || extractIdFromHref(entry?.key?.href, /\/item\/(\d+)/);
    if (!Number.isFinite(candId) || candId <= 0) continue;

    matches.push({
      itemID: Math.floor(candId),
      maxStack: extractItemMaxStack(doc),
    });
  }

  if (matches.length === 0) return null;

  matches.sort((a, b) => {
    const aInStats = itemStatsMap instanceof Map && itemStatsMap.has(a.itemID) ? 1 : 0;
    const bInStats = itemStatsMap instanceof Map && itemStatsMap.has(b.itemID) ? 1 : 0;
    if (aInStats !== bInStats) return bInStats - aInStats;
    return a.itemID - b.itemID;
  });

  return matches[0];
}

async function fetchWritQuestQuantities(region, headers) {
  const qtyByTarget = new Map();
  try {
    const questUrl =
      `https://${region}.api.blizzard.com/data/wow/search/quest` +
      `?namespace=static-forever-${region}` +
      `&title.en_US=Craftsman%27s%20Writ&_pageSize=100&_page=1`;
    const questJson = await fetchJson(questUrl, headers, true);
    const results = Array.isArray(questJson?.results) ? questJson.results : [];
    for (const entry of results) {
      const q = entry?.data || entry;
      if (!q || typeof q !== "object") continue;
      const title = extractTextValue(q.title);
      const targetName = parseWritTargetName(title);
      if (!targetName) continue;

      const desc = extractTextValue(q.description);
      const objText = extractTextValue(q.objectives_text);
      const qty = parseWritQtyFromText(desc) ?? parseWritQtyFromText(objText);
      if (qty !== null) {
        const norm = targetName.toLowerCase();
        if (!qtyByTarget.has(norm)) {
          qtyByTarget.set(norm, qty);
        }
      }
    }
  } catch {
    // WHY: Quest search is optional on Forever static namespaces; ignore failures so item indexing stays resilient.
  }
  return qtyByTarget;
}

export async function refreshWritIndexIfNeeded(region, token, prevIndex, itemStatsMap, pricingCfg, nowSec) {
  if (pricingCfg?.writIndexEnabled === false) {
    return prevIndex || null;
  }

  const refreshHoursRaw = Number(pricingCfg?.writIndexRefreshHours ?? 24);
  const refreshSec = Number.isFinite(refreshHoursRaw) && refreshHoursRaw >= 0
    ? refreshHoursRaw * 3600
    : 24 * 3600;
  const prevUpdatedAt = Number(prevIndex?.updatedAt);
  if (
    prevIndex &&
    Number.isFinite(prevUpdatedAt) &&
    nowSec - prevUpdatedAt < refreshSec &&
    prevIndex.items &&
    Object.keys(prevIndex.items).length > 0
  ) {
    return prevIndex;
  }

  // WHY: Never allow static-forever item/quest search errors (403/404/timeout) to break hourly AH pricing sync.
  try {
    const headers = { Authorization: `Bearer ${token}` };
    const maxPages = Math.max(1, Math.floor(Number(pricingCfg?.writMaxSearchPages ?? 15)));
    const discoveredWrits = new Map();

    for (let page = 1; page <= maxPages; page += 1) {
      const writSearchUrl =
        `https://${region}.api.blizzard.com/data/wow/search/item` +
        `?namespace=static-forever-${region}` +
        `&name.en_US=Craftsman%27s%20Writ&orderby=id&_pageSize=100&_page=${page}`;
      const searchJson = await fetchJson(writSearchUrl, headers, true);
      if (searchJson === null) {
        if (page === 1) {
          console.warn(
            `[PGS_Economy writ index] Warning: static-forever-${region} writ item search returned 404; keeping prior index.`
          );
          return prevIndex || null;
        }
        break;
      }

      const results = Array.isArray(searchJson?.results) ? searchJson.results : [];
      if (results.length === 0) break;

      for (const entry of results) {
        const doc = entry?.data || entry;
        if (!doc || typeof doc !== "object") continue;
        const writItemID = Number(doc.id) || extractIdFromHref(entry?.key?.href, /\/item\/(\d+)/);
        if (!Number.isFinite(writItemID) || writItemID <= 0) continue;

        const writName = extractTextValue(doc.name);
        const targetName = parseWritTargetName(writName);
        if (!targetName) continue;

        const id = Math.floor(writItemID);
        if (!discoveredWrits.has(id)) {
          discoveredWrits.set(id, {
            writItemID: id,
            targetName,
            normalizedTarget: targetName.toLowerCase(),
            tier: detectWritTierFromItem(doc),
          });
        }
      }

      const pageCount = Number(searchJson?.pageCount);
      if (Number.isFinite(pageCount) && pageCount > 0 && page >= pageCount) break;
      if (!Number.isFinite(pageCount) && results.length < 100) break;
    }

    if (discoveredWrits.size === 0) {
      if (prevIndex?.items && Object.keys(prevIndex.items).length > 0) {
        console.warn(
          `[PGS_Economy writ index] Warning: no Craftsman's Writ items returned for ${region}; keeping prior index.`
        );
        return prevIndex;
      }
      return {
        schemaVersion: 1,
        region,
        updatedAt: nowSec,
        nameToItem: prevIndex?.nameToItem && typeof prevIndex.nameToItem === "object" ? { ...prevIndex.nameToItem } : {},
        items: {},
      };
    }

    const { nameToItem, cachedQtyByTarget } = buildCachedWritMaps(prevIndex);
    const attemptedTargets = new Set();

    for (const writ of discoveredWrits.values()) {
      if (nameToItem[writ.normalizedTarget] || attemptedTargets.has(writ.normalizedTarget)) {
        continue;
      }
      attemptedTargets.add(writ.normalizedTarget);

      const resolved = await resolveTargetItemFromBlizzard(
        region,
        headers,
        writ.targetName,
        writ.normalizedTarget,
        itemStatsMap
      );
      if (resolved) {
        nameToItem[writ.normalizedTarget] = resolved;
      }
    }

    const questQtyByTarget = await fetchWritQuestQuantities(region, headers);

    const nextWritItems = {};
    for (const writ of discoveredWrits.values()) {
      const resolved = nameToItem[writ.normalizedTarget] || null;
      const resolvedItemID =
        resolved && Number.isFinite(resolved.itemID) && resolved.itemID > 0 ? resolved.itemID : null;

      let qty = questQtyByTarget.get(writ.normalizedTarget) ?? cachedQtyByTarget.get(writ.normalizedTarget) ?? null;
      // WHY: Only default qty to 1 when the resolved target item cannot stack (maxStack === 1),
      // so stackable writs with unconfirmed quest text remain null rather than misstating 1x cost.
      if (qty === null && resolved?.maxStack === 1) {
        qty = 1;
      }

      nextWritItems[String(writ.writItemID)] = {
        itemID: resolvedItemID,
        qty,
        tier: writ.tier ?? null,
        name: writ.targetName,
      };
    }

    console.log(
      `[PGS_Economy writ index] Indexed ${Object.keys(nextWritItems).length} writs for ${region} (${Object.keys(nameToItem).length} target items cached).`
    );

    return {
      schemaVersion: 1,
      region,
      updatedAt: nowSec,
      nameToItem,
      items: nextWritItems,
    };
  } catch (err) {
    console.warn(
      `[PGS_Economy writ index] Warning: failed to refresh static-forever-${region} writ index (${err.message}); keeping prior index.`
    );
    return prevIndex || null;
  }
}

export function serializeSnapshotToLua(meta, itemStatsMap, historyObj, pricingCfg, writIndexObj = null) {
  const sortedIds = [...itemStatsMap.keys()].sort((a, b) => a - b);

  // Select watchlist + top liquid items for order-book depth & candles so Lua load time stays fast.
  const richSet = new Set(
    Array.isArray(pricingCfg?.watchlistItemIDs)
      ? pricingCfg.watchlistItemIDs.map((id) => Number(id)).filter((id) => Number.isFinite(id) && id > 0)
      : []
  );
  const topCount = Math.max(0, Math.floor(Number(pricingCfg?.depthTopLiquidItems ?? 250)));
  const byVolume = [...itemStatsMap.entries()]
    .sort((a, b) => b[1].volume - a[1].volume || a[0] - b[0])
    .slice(0, topCount);
  for (const [itemID] of byVolume) {
    richSet.add(itemID);
  }
  const richIds = [...richSet].filter((id) => itemStatsMap.has(id)).sort((a, b) => a - b);
  const maxCandles = Math.max(1, Math.floor(Number(pricingCfg?.maxCandlesPerItemInLua ?? 42)));

  const lines = [];
  lines.push("-- PGS_Economy MarketSnapshot");
  lines.push("-- Auto-generated from Blizzard WoW Forever Web API. Do not edit by hand.");
  lines.push("_G.PGS_Economy_MarketSnapshot = {");
  lines.push(`  schemaVersion = 1,`);
  lines.push(`  targetId = "${escapeLuaString(meta.targetId)}",`);
  lines.push(`  region = "${escapeLuaString(meta.region)}",`);
  lines.push(`  ruleset = "${escapeLuaString(meta.ruleset)}",`);
  lines.push(`  faction = "${escapeLuaString(meta.faction)}",`);
  lines.push(`  houseId = ${Number(meta.houseId)},`);
  lines.push(`  houseName = "${escapeLuaString(meta.houseName)}",`);
  lines.push(`  updatedAt = ${Math.floor(meta.updatedAt)},`);
  lines.push(`  itemCount = ${sortedIds.length},`);
  lines.push("  items = {");
  for (const itemID of sortedIds) {
    const s = itemStatsMap.get(itemID);
    lines.push(
      `    [${itemID}] = { market = ${s.market}, minBuyout = ${s.minBuyout}, historical = ${s.historical}, volume = ${s.volume} },`
    );
  }
  lines.push("  },");
  lines.push("  depth = {");
  for (const itemID of richIds) {
    const s = itemStatsMap.get(itemID);
    if (!s || !Array.isArray(s.depth) || s.depth.length === 0) continue;
    const tiers = s.depth.map((t) => `{ p = ${t.p}, q = ${t.q} }`).join(", ");
    lines.push(`    [${itemID}] = { ${tiers} },`);
  }
  lines.push("  },");
  lines.push("  candles = {");
  for (const itemID of richIds) {
    const cList = historyObj?.items?.[String(itemID)];
    if (!Array.isArray(cList) || cList.length === 0) continue;
    const tail = cList.slice(-maxCandles);
    const cLua = tail
      .map((c) => `{ ts = ${c.ts}, o = ${c.o}, h = ${c.h}, l = ${c.l}, c = ${c.c}, v = ${c.v} }`)
      .join(", ");
    lines.push(`    [${itemID}] = { ${cLua} },`);
  }
  lines.push("  },");
  lines.push("  writs = {");
  if (writIndexObj && typeof writIndexObj.items === "object" && writIndexObj.items !== null) {
    const writEntries = Object.entries(writIndexObj.items)
      .map(([k, v]) => ({ writID: Number(k), entry: v }))
      .filter((row) => Number.isInteger(row.writID) && row.writID > 0)
      .sort((a, b) => a.writID - b.writID);
    for (const { writID, entry: w } of writEntries) {
      if (!w || typeof w !== "object") continue;
      const itemIDNum = Number(w.itemID);
      const hasValidItemID = w.itemID !== null && w.itemID !== undefined && Number.isFinite(itemIDNum) && itemIDNum > 0;
      const hasValidName = typeof w.name === "string" && w.name.trim().length > 0;
      if (!hasValidItemID && !hasValidName) continue;

      const fields = [];
      if (hasValidItemID) {
        fields.push(`itemID = ${Math.floor(itemIDNum)}`);
      }
      const qtyNum = Number(w.qty);
      if (w.qty !== null && w.qty !== undefined && Number.isFinite(qtyNum) && qtyNum > 0) {
        fields.push(`qty = ${Math.floor(qtyNum)}`);
      }
      if (typeof w.tier === "string" && w.tier.trim().length > 0) {
        fields.push(`tier = "${escapeLuaString(w.tier.trim())}"`);
      }
      if (hasValidName) {
        fields.push(`name = "${escapeLuaString(w.name.trim())}"`);
      }
      if (fields.length > 0) {
        lines.push(`    [${writID}] = { ${fields.join(", ")} },`);
      }
    }
  }
  lines.push("  },");
  lines.push("}");
  lines.push("");

  return lines.join("\n");
}

function loadGzipJson(gzPath) {
  if (!fs.existsSync(gzPath)) return null;
  try {
    const compressed = fs.readFileSync(gzPath);
    const jsonBuf = zlib.gunzipSync(compressed);
    return JSON.parse(jsonBuf.toString("utf8"));
  } catch (err) {
    console.warn(`Warning: ignoring unreadable history file ${gzPath}: ${err.message}`);
    return null;
  }
}

function saveGzipJsonAtomic(gzPath, obj) {
  const jsonBuf = Buffer.from(JSON.stringify(obj), "utf8");
  const gzBuf = zlib.gzipSync(jsonBuf);
  writeAtomic(gzPath, gzBuf);
}

async function fetchHousesForTarget(region, rulesetId, token) {
  const ns = `dynamic-forever-${region}`;
  const indexUrl = `https://${region}.api.blizzard.com/data/wow/ruleset/${rulesetId}/auctions/?namespace=${ns}&locale=en_US`;
  const indexJson = await fetchJson(indexUrl, { Authorization: `Bearer ${token}` });
  return normalizeHouseIndex(indexJson);
}

async function syncTarget(target, config, opts) {
  const region = String(target.region).toLowerCase();
  const ruleset = String(target.ruleset).toLowerCase();
  const faction = String(target.faction).toLowerCase();
  const rulesetId = config.rulesetIds?.[ruleset];
  if (!rulesetId) {
    throw new Error(`Unknown ruleset "${ruleset}" in target "${target.id}".`);
  }

  const token = await getAccessToken(region);
  const houses = await fetchHousesForTarget(region, rulesetId, token);
  const house = resolveTargetHouse(houses, target, config);

  const ns = `dynamic-forever-${region}`;
  const headers = { Authorization: `Bearer ${token}` };
  const auctionsUrl = `https://${region}.api.blizzard.com/data/wow/ruleset/${rulesetId}/auctions/${house.id}?namespace=${ns}&locale=en_US`;
  const commoditiesUrl = `https://${region}.api.blizzard.com/data/wow/ruleset/${rulesetId}/auctions/${house.id}/commodities?namespace=${ns}&locale=en_US`;

  console.log(`[${target.id}] Fetching house ${house.id} (${house.name})...`);
  const [auctionsPayload, commoditiesPayload] = await Promise.all([
    fetchJson(auctionsUrl, headers),
    fetchJson(commoditiesUrl, headers, true),
  ]);

  const listingsMap = extractListings(auctionsPayload, commoditiesPayload);
  const itemStatsMap = new Map();
  for (const [itemID, listings] of listingsMap.entries()) {
    const stat = computeItemSnapshot(listings, config.pricing);
    if (stat) {
      itemStatsMap.set(itemID, stat);
    }
  }

  const nowSec = Math.floor(Date.now() / 1000);
  const historyPath = path.join(opts.historyDir, `history-${target.id}.json.gz`);
  const prevHistory = loadGzipJson(historyPath);
  const nextHistory = updateHistoryAndComputeHistorical(prevHistory, itemStatsMap, nowSec, config.pricing);

  const writIndexPath = path.join(opts.historyDir, `writ-index-${region}.json.gz`);
  const prevWritIndex = loadGzipJson(writIndexPath);
  const nextWritIndex = await refreshWritIndexIfNeeded(
    region,
    token,
    prevWritIndex,
    itemStatsMap,
    config.pricing,
    nowSec
  );

  const luaContent = serializeSnapshotToLua(
    {
      targetId: target.id,
      region,
      ruleset,
      faction,
      houseId: house.id,
      houseName: house.name,
      updatedAt: nowSec,
    },
    itemStatsMap,
    nextHistory,
    config.pricing,
    nextWritIndex
  );

  fs.mkdirSync(opts.outDir, { recursive: true });
  const targetOutLua = path.join(opts.outDir, `MarketSnapshot-${target.id}.lua`);
  const outHistoryGz = path.join(opts.outDir, `history-${target.id}.json.gz`);

  writeAtomic(targetOutLua, luaContent);
  saveGzipJsonAtomic(historyPath, nextHistory);
  saveGzipJsonAtomic(outHistoryGz, nextHistory);
  if (nextWritIndex) {
    const outWritIndexGz = path.join(opts.outDir, `writ-index-${region}.json.gz`);
    saveGzipJsonAtomic(writIndexPath, nextWritIndex);
    saveGzipJsonAtomic(outWritIndexGz, nextWritIndex);
  }

  if (target.id === config.defaultTargetId) {
    writeAtomic(path.join(opts.outDir, "MarketSnapshot.lua"), luaContent);
    if (opts.writeLocal) {
      const localPath = path.resolve(__dirname, config.localPull?.outputLuaRelative || "../Data/MarketSnapshot.lua");
      writeAtomic(localPath, luaContent);
      console.log(`[${target.id}] Updated local WoW snapshot: ${localPath}`);
    }
  }

  console.log(`[${target.id}] Done: ${itemStatsMap.size} unique items priced.`);
}

export function runSelfTest() {
  const pricingCfg = {
    marketTrimQuantityRatio: 0.15,
    minTrimUnits: 1,
    maxDepthTiers: 3,
    depthTopLiquidItems: 10,
    watchlistItemIDs: [5634],
    historyRetentionDays: 30,
    historicalLookbackDays: 14,
    candleIntervalHours: 8,
    maxCandlesPerItemInLua: 42,
  };

  // 1. Standard auction buyout/qty division + commodity unit_price merge
  const merged = extractListings(
    {
      auctions: [
        { id: 1, item: { id: 5634 }, buyout: 4000, quantity: 2 }, // 2000c each
        { id: 2, item: { id: 4340 }, buyout: 5000, quantity: 0 }, // fallback qty=1
        { id: 3, item: { id: 9999 }, buyout: 0, quantity: 1 },    // bid-only -> ignored
      ],
    },
    {
      auctions: [
        { id: 10, item: { id: 5634 }, unit_price: 1000, quantity: 100 },
        { id: 11, item: { id: 5634 }, unit_price: 1200, quantity: 50 },
        { id: 12, item: { id: 5634 }, unit_price: 99999900, quantity: 1 }, // troll outlier
      ],
    }
  );
  assert.equal(merged.has(9999), false, "Bid-only listings without buyout must be ignored");
  assert.equal(merged.get(4340)[0].price, 5000);

  // 2. Outlier-trimmed market & depth ladder
  // Total qty for 5634 = 153 -> ceil(153 * 0.15) = 23 cheapest units (all at 1000c)
  const snap = computeItemSnapshot(merged.get(5634), pricingCfg);
  assert.equal(snap.minBuyout, 1000, "minBuyout must be cheapest listing");
  assert.equal(snap.market, 1000, "market must trim high troll outlier");
  assert.equal(snap.volume, 153);
  assert.equal(snap.depth.length, 3, "depth must respect maxDepthTiers");
  assert.deepEqual(snap.depth, [
    { p: 1000, q: 100 },
    { p: 1200, q: 50 },
    { p: 2000, q: 2 },
  ]);

  // 3. House matching logic (including Blizzard Forever's identical faction house names 110-125)
  const sampleHouses = [
    { id: 110, name: "Alliance Auction House" },
    { id: 111, name: "Alliance Auction House" },
    { id: 112, name: "Alliance Auction House" },
    { id: 113, name: "Horde Auction House" },
    { id: 114, name: "Horde Auction House" },
    { id: 115, name: "Horde Auction House" },
    { id: 116, name: "Blackwater Auction House" },
    { id: 117, name: "Blackwater Auction House" },
    { id: 118, name: "Blackwater Auction House" },
    { id: 119, name: "Alliance Auction House" },
    { id: 120, name: "Horde Auction House" },
    { id: 121, name: "Blackwater Auction House" },
    { id: 123, name: "Alliance Auction House" },
    { id: 124, name: "Horde Auction House" },
    { id: 125, name: "Blackwater Auction House" },
  ];
  const sampleCfg = {
    foreverHouseIds: {
      pvp: { alliance: 110, horde: 113, neutral: 116 },
      normal: { alliance: 111, horde: 114, neutral: 117 },
      hardcore: { alliance: 112, horde: 115, neutral: 118 },
      rp: { alliance: 119, horde: 120, neutral: 121 },
      "rp-pvp": { alliance: 123, horde: 124, neutral: 125 },
    },
    factionKeywords: { horde: ["horde"], alliance: ["alliance"] },
    rulesetKeywords: {
      pvp: ["pvp"],
      normal: ["normal", "pve"],
      rp: ["rp"],
      hardcore: ["hardcore"],
      "rp-pvp": ["rp-pvp", "rppvp"],
    },
  };
  assert.equal(resolveTargetHouse(sampleHouses, { id: "us-normal-horde", region: "us", ruleset: "normal", faction: "horde" }, sampleCfg).id, 114);
  assert.equal(resolveTargetHouse(sampleHouses, { id: "us-pvp-horde", region: "us", ruleset: "pvp", faction: "horde" }, sampleCfg).id, 113);
  assert.equal(resolveTargetHouse(sampleHouses, { id: "us-hardcore-alliance", region: "us", ruleset: "hardcore", faction: "alliance" }, sampleCfg).id, 112);
  assert.equal(resolveTargetHouse(sampleHouses, { id: "us-rppvp-neutral", region: "us", ruleset: "rp-pvp", faction: "neutral" }, sampleCfg).id, 125);

  // 4. 8-hour OHLCV rollup, pruning >30d, and 14-day historical mean
  const t0 = 1700000000;
  const oldTs = t0 - 35 * 86400;
  const recentTs = t0 - 2 * 86400;
  const prevHistory = {
    schemaVersion: 1,
    items: {
      "5634": [
        { ts: oldTs, o: 500, h: 500, l: 500, c: 500, v: 10 }, // should be pruned
        { ts: recentTs, o: 1100, h: 1200, l: 1000, c: 1200, v: 80 },
      ],
    },
  };
  const statsMap = new Map([[5634, { ...snap }]]);
  const nextHist = updateHistoryAndComputeHistorical(prevHistory, statsMap, t0, pricingCfg);
  assert.equal(nextHist.items["5634"].length, 2, "old >30d candle must be pruned");
  assert.equal(statsMap.get(5634).historical, 1100, "historical should average recent 1200 and current 1000");

  // Update inside same 8h bucket
  statsMap.get(5634).market = 1400;
  const sameBucketHist = updateHistoryAndComputeHistorical(nextHist, statsMap, t0 + 3600, pricingCfg);
  const lastCandle = sameBucketHist.items["5634"][1];
  assert.equal(lastCandle.o, 1000);
  assert.equal(lastCandle.h, 1400);
  assert.equal(lastCandle.l, 1000);
  assert.equal(lastCandle.c, 1400);

  // 5. Lua serialization format
  const lua = serializeSnapshotToLua(
    { targetId: "us-normal-horde", region: "us", ruleset: "normal", faction: "horde", houseId: 114, houseName: "Horde Normal Auction House", updatedAt: t0 },
    statsMap,
    sameBucketHist,
    pricingCfg
  );
  assert.ok(lua.startsWith("-- PGS_Economy MarketSnapshot\n"));
  assert.ok(lua.includes("_G.PGS_Economy_MarketSnapshot = {"));
  assert.ok(lua.includes("[5634] = { market = 1400, minBuyout = 1000, historical = 1300, volume = 153 }"));
  assert.ok(lua.includes("  writs = {"));

  // 6. Craftsman's Writ parsing & Lua writs table serialization
  assert.equal(parseWritTargetName("Craftsman's Writ - Lifelike Mechanical Toad"), "Lifelike Mechanical Toad");
  assert.equal(parseWritTargetName("Craftsman's Writ: Thick Armor Kit"), "Thick Armor Kit");
  assert.equal(parseWritTargetName("Blank Craftsman's Writ"), null);
  assert.equal(parseWritTargetName("Craftsman's Writ"), null);

  assert.equal(parseWritQtyFromText("Deliver 1 Lifelike Mechanical Toad to Master Craftsman Omarion."), 1);
  assert.equal(parseWritQtyFromText("The Argent Dawn is requesting 40 Dense Stone."), 40);
  assert.equal(parseWritQtyFromText("Bring 10 Rugged Armor Kits to Light's Hope Chapel."), 10);
  assert.equal(parseWritQtyFromText("Craftsman's Writ requesting 0 items"), null);
  assert.equal(parseWritQtyFromText("No quantity listed"), null);

  assert.equal(detectWritTierFromItem({ description: "Requires Artisan Engineering" }), "Artisan");
  assert.equal(detectWritTierFromItem({ preview_item: { binding: { name: "Expert" } } }), "Expert");
  assert.equal(detectWritTierFromItem({ name: { en_US: "Craftsman's Writ - Journeyman Belt" } }), "Journeyman");
  assert.equal(detectWritTierFromItem({ name: { en_US: "Craftsman's Writ - Thorium Tube" } }), null);

  const sampleWritIndex = {
    schemaVersion: 1,
    region: "us",
    updatedAt: t0,
    nameToItem: {
      "lifelike mechanical toad": { itemID: 15999, maxStack: 1 },
      "dense stone": { itemID: 12365, maxStack: null },
    },
    items: {
      "264136": { itemID: 15999, qty: 1, tier: "Artisan", name: "Lifelike Mechanical Toad" },
      "22600": { itemID: 12365, qty: null, tier: null, name: "Dense Stone" },
      "99999": { itemID: null, qty: null, tier: null, name: "" },
    },
  };
  const luaWithWrits = serializeSnapshotToLua(
    { targetId: "us-normal-horde", region: "us", ruleset: "normal", faction: "horde", houseId: 114, houseName: "Horde Normal Auction House", updatedAt: t0 },
    statsMap,
    sameBucketHist,
    pricingCfg,
    sampleWritIndex
  );
  assert.ok(
    luaWithWrits.includes('    [264136] = { itemID = 15999, qty = 1, tier = "Artisan", name = "Lifelike Mechanical Toad" },')
  );
  assert.ok(luaWithWrits.includes('    [22600] = { itemID = 12365, name = "Dense Stone" },'));
  assert.ok(!luaWithWrits.includes("[99999]"), "Invalid writ entry without itemID or name must be skipped");
  assert.ok(
    luaWithWrits.indexOf("  candles = {") < luaWithWrits.indexOf("  writs = {"),
    "writs table must appear after candles table"
  );
  assert.ok(
    luaWithWrits.indexOf("[22600]") < luaWithWrits.indexOf("[264136]"),
    "writs table must be sorted by writ item ID"
  );

  console.log("sync.mjs --self-test PASSED (all 6 checks verified).");
}

async function main() {
  const opts = parseArgs(process.argv.slice(2));
  if (opts.selfTest) {
    runSelfTest();
    return;
  }

  loadEnvFile(path.join(__dirname, ".env.local"));
  const config = loadConfig(path.join(__dirname, "config.json"));

  if (opts.listHouses) {
    const region = opts.region || "us";
    const ruleset = opts.ruleset || "normal";
    const rulesetId = config.rulesetIds?.[ruleset];
    if (!rulesetId) {
      throw new Error(`Unknown ruleset "${ruleset}".`);
    }
    const token = await getAccessToken(region);
    const houses = await fetchHousesForTarget(region, rulesetId, token);
    console.log(`Discovered ${houses.length} houses for ${region}/${ruleset} (rulesetId=${rulesetId}):`);
    for (const h of houses) {
      console.log(`  id=${h.id}  name="${h.name}"`);
    }
    return;
  }

  const targets = (config.targets || []).filter((t) => {
    if (!t || t.enabled === false) return false;
    if (opts.targetId) return t.id === opts.targetId;
    return true;
  });
  if (targets.length === 0) {
    throw new Error("No enabled targets found in Sync/config.json.");
  }

  for (const target of targets) {
    await syncTarget(target, config, opts);
  }
}

const isEntrypoint = process.argv[1] && path.resolve(process.argv[1]) === __filename;
if (isEntrypoint) {
  main().catch((err) => {
    console.error(`[PGS_Economy sync error] ${err.message}`);
    process.exit(1);
  });
}

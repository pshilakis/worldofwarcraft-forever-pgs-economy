-- ============================================================================
-- PGS_Economy - Services/PriceService.lua
-- Single Responsibility: Pluggable MarketProvider registry (LiveScan,
-- LocalFeed, TSM, Auctionator), freshest-feed arbitration, Secret-Value safe
-- item metadata lookup, and Vendor-vs-AH appraisal math.
-- ============================================================================

local addonName, addonTable = ...
PGS_Economy = addonTable or PGS_Economy or {}

local Economy = PGS_Economy
local Config = Economy.Config

local PriceService = {}
Economy.PriceService = PriceService

local providers = {}
local providersInitialized = false
local writQuestFrame = nil

local WRIT_TITLE_PATTERNS = {
    "^Craftsman's Writ:%s*(.+)$",
    "^Craftsman's Writ%s*%-%s*(.+)$",
}
local WRIT_QUEST_QTY_PATTERNS = {
    "requesting%s+(%d+)",
    "deliver%s+(%d+)",
    "bring%s+(%d+)",
}
local WRIT_REP_PCT_SCALE = 100

local function IsAddonLoadedSafe(name)
    if type(C_AddOns) == "table" and type(C_AddOns.IsAddOnLoaded) == "function" then
        local ok, loaded = pcall(C_AddOns.IsAddOnLoaded, name)
        -- WHY: Guard IsAddOnLoaded output with IsSecret before truthiness check in WoW 16001.
        if ok and not Economy:IsSecret(loaded) and loaded == true then
            return true
        end
        return false
    end
    if type(IsAddOnLoaded) == "function" then
        local ok, loaded = pcall(IsAddOnLoaded, name)
        if ok and not Economy:IsSecret(loaded) and loaded == true then
            return true
        end
    end
    return false
end

-- ============================================================================
-- 1. Pluggable MarketProvider Registry (OCP / DIP)
-- ============================================================================
function PriceService:RegisterProvider(provider)
    if type(provider) ~= "table"
        or type(provider.id) ~= "string"
        or type(provider.name) ~= "string"
        or type(provider.priority) ~= "number"
        or type(provider.IsAvailable) ~= "function"
        or type(provider.GetItemPrice) ~= "function"
    then
        error("[PGS_Economy.PriceService] Invalid provider registration contract.", 2)
    end

    for i = 1, #providers do
        if providers[i].id == provider.id then
            providers[i] = provider
            table.sort(providers, function(a, b) return a.priority < b.priority end)
            return
        end
    end

    providers[#providers + 1] = provider
    table.sort(providers, function(a, b) return a.priority < b.priority end)
end

-- ============================================================================
-- 2. Built-in Providers (LiveScan <-> LocalFeed -> TSM -> Auctionator)
-- ============================================================================
local function GetSafeMarketSnapshot()
    local snap = _G.PGS_Economy_MarketSnapshot
    -- WHY: Guard _G.PGS_Economy_MarketSnapshot with IsSecret before type() or field inspection in WoW 16001.
    if Economy:IsSecret(snap) or type(snap) ~= "table" then
        return nil, nil
    end
    return snap, Economy:SafeNumber(snap.updatedAt, nil)
end

local function GetSafeLiveScan()
    local db = _G.PGS_EconomyDB
    -- WHY: Guard PGS_EconomyDB, liveScan, and liveScan.items with IsSecret before type() or table lookup in WoW 16001.
    if Economy:IsSecret(db) or type(db) ~= "table" then
        return nil, nil, nil
    end
    local live = db.liveScan
    if Economy:IsSecret(live) or type(live) ~= "table" then
        return nil, nil, nil
    end
    local items = live.items
    if Economy:IsSecret(items) or type(items) ~= "table" then
        return nil, nil, nil
    end
    local updatedAt = Economy:SafeNumber(live.updatedAt, nil)
    if not updatedAt or updatedAt <= 0 then
        return nil, nil, nil
    end
    local itemCount = Economy:SafeNumber(live.itemCount, nil)
    if itemCount ~= nil then
        if itemCount <= 0 then
            return nil, nil, nil
        end
    elseif next(items) == nil then
        return nil, nil, nil
    end
    return live, updatedAt, items
end

local function SafeNonEmptyString(val)
    local safe = Economy:SafeString(val, nil)
    if safe and safe ~= "" then
        return safe
    end
    return nil
end

local function GetSafeWritCache()
    local db = _G.PGS_EconomyDB
    -- WHY: Guard PGS_EconomyDB and db.writCache with IsSecret before type() or table lookup in WoW 16001.
    if Economy:IsSecret(db) or type(db) ~= "table" then
        return nil
    end
    local cache = db.writCache
    if Economy:IsSecret(cache) or type(cache) ~= "table" then
        return nil
    end
    return cache
end

local function GetLocalFeedHistorical(safeID)
    local snap = GetSafeMarketSnapshot()
    if not snap or Economy:IsSecret(snap.items) or type(snap.items) ~= "table" then
        return nil
    end
    local rec = snap.items[safeID]
    -- WHY: Guard snapshot item record with IsSecret before reading historical price in WoW 16001.
    if Economy:IsSecret(rec) or type(rec) ~= "table" then
        return nil
    end
    local historical = Economy:SafeNumber(rec.historical, nil)
    if historical and historical > 0 then
        return historical
    end
    return nil
end

local function CreateLiveScanProvider()
    return {
        id = "LiveScan",
        name = "LiveScan",
        priority = 15,
        IsAvailable = function()
            local live = GetSafeLiveScan()
            return live ~= nil
        end,
        GetItemPrice = function(_, itemID)
            local _, liveTs, items = GetSafeLiveScan()
            if not items then
                return nil
            end
            local rec = items[itemID]
            -- WHY: Guard liveScan item record and packed m/b/v fields with IsSecret/SafeNumber before math or comparison in WoW 16001.
            if Economy:IsSecret(rec) or type(rec) ~= "table" then
                return nil
            end
            local market = Economy:SafeNumber(rec.m, nil)
            local minBuyout = Economy:SafeNumber(rec.b, nil)
            if (not market or market <= 0) and (not minBuyout or minBuyout <= 0) then
                return nil
            end
            return {
                market     = (market and market > 0) and market or minBuyout,
                minBuyout  = (minBuyout and minBuyout > 0) and minBuyout or market,
                historical = GetLocalFeedHistorical(itemID),
                volume     = Economy:SafeNumber(rec.v, 0) or 0,
                updatedAt  = liveTs,
            }
        end,
    }
end

local function CreateLocalFeedProvider()
    return {
        id = "LocalFeed",
        name = "LocalFeed",
        priority = 10,
        IsAvailable = function()
            local snap = GetSafeMarketSnapshot()
            return snap ~= nil and not Economy:IsSecret(snap.items) and type(snap.items) == "table"
        end,
        GetItemPrice = function(_, itemID)
            local snap, snapTs = GetSafeMarketSnapshot()
            if not snap or Economy:IsSecret(snap.items) or type(snap.items) ~= "table" then
                return nil
            end
            local rec = snap.items[itemID]
            if Economy:IsSecret(rec) or type(rec) ~= "table" then
                return nil
            end
            local market = Economy:SafeNumber(rec.market, nil)
            local minBuyout = Economy:SafeNumber(rec.minBuyout, nil)
            local historical = Economy:SafeNumber(rec.historical, nil)
            if (not market or market <= 0) and (not minBuyout or minBuyout <= 0) then
                return nil
            end
            return {
                market     = (market and market > 0) and market or minBuyout,
                minBuyout  = (minBuyout and minBuyout > 0) and minBuyout or market,
                historical = (historical and historical > 0) and historical or nil,
                updatedAt  = snapTs,
            }
        end,
        GetMarketDepth = function(_, itemID)
            local snap = GetSafeMarketSnapshot()
            if snap and not Economy:IsSecret(snap.depth) and type(snap.depth) == "table" then
                return snap.depth[itemID]
            end
            return nil
        end,
        GetCandles = function(_, itemID, bucket)
            local snap = GetSafeMarketSnapshot()
            if snap and not Economy:IsSecret(snap.candles) and type(snap.candles) == "table" then
                local itemCandles = snap.candles[itemID]
                if not Economy:IsSecret(itemCandles) and type(itemCandles) == "table" then
                    return bucket and itemCandles[bucket] or itemCandles
                end
            end
            return nil
        end,
    }
end

local function SafeQueryTSMPrice(sourceKey, itemString)
    local tsm = _G.TSM_API
    if type(tsm) ~= "table" or type(tsm.GetCustomPriceValue) ~= "function" then
        return nil
    end
    -- WHY: TSM_API functions explicitly error if invoked with colon `:` syntax; always use dot syntax inside pcall.
    local ok, copper = pcall(tsm.GetCustomPriceValue, sourceKey, itemString)
    if not ok then
        return nil
    end
    -- WHY: Guard returned TSM price with IsSecret BEFORE checking > 0 in WoW 16001 contexts.
    local safeCopper = Economy:SafeNumber(copper, nil)
    if safeCopper and safeCopper > 0 then
        return math.floor(safeCopper)
    end
    return nil
end

local function ResolveTSMItemString(itemID, itemLink)
    local tsm = _G.TSM_API
    if type(tsm) == "table" and type(tsm.ToItemString) == "function" then
        local arg = itemLink or ("i:" .. tostring(itemID))
        local ok, converted = pcall(tsm.ToItemString, arg)
        -- WHY: Guard converted TSM item string with IsSecret before checking non-empty string.
        local safeConverted = ok and Economy:SafeString(converted, nil) or nil
        if safeConverted and safeConverted ~= "" then
            return safeConverted
        end
    end
    return "i:" .. tostring(itemID)
end

local function CreateTSMProvider()
    local valCfg = Config.Valuation
    return {
        id = "TSM",
        name = "TSM",
        priority = 20,
        IsAvailable = function()
            return type(_G.TSM_API) == "table" and type(_G.TSM_API.GetCustomPriceValue) == "function"
        end,
        GetItemPrice = function(_, itemID, itemLink)
            if not itemID then
                return nil
            end
            local itemString = ResolveTSMItemString(itemID, itemLink)
            local market = SafeQueryTSMPrice(valCfg.TSMPrimarySource, itemString)
            local minBuyout = SafeQueryTSMPrice(valCfg.TSMSecondarySource, itemString)
            local historical = SafeQueryTSMPrice(valCfg.TSMHistoricalSource, itemString)
            if not market and not minBuyout and not historical then
                return nil
            end
            return {
                market     = market or minBuyout or historical,
                minBuyout  = minBuyout or market,
                historical = historical,
                updatedAt  = nil,
            }
        end,
    }
end

local function CreateAuctionatorProvider()
    local valCfg = Config.Valuation
    return {
        id = "Auctionator",
        name = "Auctionator",
        priority = 30,
        IsAvailable = function()
            return type(_G.Auctionator) == "table"
                and type(_G.Auctionator.API) == "table"
                and type(_G.Auctionator.API.v1) == "table"
                and type(_G.Auctionator.API.v1.GetAuctionPriceByItemID) == "function"
        end,
        GetItemPrice = function(_, itemID)
            if not itemID then
                return nil
            end
            local ok, copper = pcall(_G.Auctionator.API.v1.GetAuctionPriceByItemID, valCfg.AuctionatorCallerID, itemID)
            if not ok then
                return nil
            end
            -- WHY: Guard Auctionator API return value with IsSecret before numeric > 0 check.
            local safeCopper = Economy:SafeNumber(copper, nil)
            if safeCopper and safeCopper > 0 then
                local rounded = math.floor(safeCopper)
                return {
                    market     = rounded,
                    minBuyout  = rounded,
                    historical = nil,
                    updatedAt  = nil,
                }
            end
            return nil
        end,
    }
end

function PriceService:Init()
    if providersInitialized then
        return
    end
    providersInitialized = true
    self:RegisterProvider(CreateLiveScanProvider())
    self:RegisterProvider(CreateLocalFeedProvider())
    self:RegisterProvider(CreateTSMProvider())
    self:RegisterProvider(CreateAuctionatorProvider())

    if not writQuestFrame and type(CreateFrame) == "function" then
        writQuestFrame = CreateFrame("Frame")
        if _G.PGS and _G.PGS.UIKit and type(_G.PGS.UIKit.MarkOwned) == "function" then
            _G.PGS.UIKit:MarkOwned(writQuestFrame)
        end
        writQuestFrame.isPGS = true
        writQuestFrame:RegisterEvent("QUEST_DETAIL")
        writQuestFrame:SetScript("OnEvent", function(_, event)
            if event == "QUEST_DETAIL" then
                PriceService:HandleQuestDetail()
            end
        end)
    end
end

-- ============================================================================
-- 3. Public Provider Queries, Freshest-Feed Arbitration & Tier 2 Passthroughs
-- ============================================================================
function PriceService:IsLiveScanFresherThanLocalFeed()
    local live, liveTs = GetSafeLiveScan()
    if not live or not liveTs then
        return false
    end
    local _, snapTs = GetSafeMarketSnapshot()
    if not snapTs or snapTs <= 0 then
        return true
    end
    return liveTs > snapTs
end

local function GetOrderedProviders()
    if not PriceService:IsLiveScanFresherThanLocalFeed() then
        return providers
    end
    local liveProvider = nil
    local ordered = {}
    for i = 1, #providers do
        if providers[i].id == "LiveScan" then
            liveProvider = providers[i]
        end
    end
    if liveProvider then
        ordered[#ordered + 1] = liveProvider
    end
    for i = 1, #providers do
        if providers[i].id ~= "LiveScan" then
            ordered[#ordered + 1] = providers[i]
        end
    end
    return ordered
end

local function BuildLiveScanStatus(liveTs)
    local age = Economy:FormatRelativeAge(liveTs)
    local live, _, items = GetSafeLiveScan()
    local count = 0
    local isPartial = false
    if live then
        local rawCount = Economy:SafeNumber(live.itemCount, nil)
        if rawCount and rawCount >= 0 then
            count = math.floor(rawCount)
        elseif items then
            for _ in pairs(items) do
                count = count + 1
            end
        end
        -- WHY: Guard liveScan.isPartial with IsSecret before boolean equality in WoW 16001.
        if not Economy:IsSecret(live.isPartial) and live.isPartial == true then
            isPartial = true
        end
    end

    local detail
    if isPartial then
        detail = "Live AH browse active (" .. tostring(count) .. " live items + LocalFeed, updated " .. age .. ")"
    else
        detail = "Live AH scan active (" .. tostring(count) .. " items, updated " .. age .. ")"
    end

    return {
        id        = "LiveScan",
        label     = "LiveScan",
        hasAHFeed = true,
        detail    = detail,
        colorKey  = "StatusOnline",
    }
end

function PriceService:GetProviderStatus()
    if self:IsLiveScanFresherThanLocalFeed() then
        local _, liveTs = GetSafeLiveScan()
        return BuildLiveScanStatus(liveTs)
    end

    for i = 1, #providers do
        local p = providers[i]
        local okAvail, available = pcall(p.IsAvailable, p)
        if okAvail and not Economy:IsSecret(available) and available == true then
            if p.id == "LocalFeed" then
                local _, snapTs = GetSafeMarketSnapshot()
                local age = snapTs and Economy:FormatRelativeAge(snapTs) or "unknown"
                return {
                    id        = "LocalFeed",
                    label     = "LocalFeed",
                    hasAHFeed = true,
                    detail    = "LocalFeed snapshot active (updated " .. age .. ")",
                    colorKey  = "StatusOnline",
                }
            elseif p.id == "LiveScan" then
                local _, liveTs = GetSafeLiveScan()
                return BuildLiveScanStatus(liveTs)
            elseif p.id == "TSM" then
                if IsAddonLoadedSafe(Config.Valuation.TSMAppHelperAddonName) then
                    return {
                        id        = "TSM",
                        label     = "TSM Live",
                        hasAHFeed = true,
                        detail    = "TSM Live (AppHelper synced — hourly Forever prices active)",
                        colorKey  = "StatusOnline",
                    }
                end
                return {
                    id        = "TSM",
                    label     = "TSM (No AppHelper)",
                    hasAHFeed = true,
                    detail    = "TSM loaded without TradeSkillMaster_AppHelper — run TSM Desktop App for automatic Forever prices, or scan at AH.",
                    colorKey  = "StatusWarn",
                }
            elseif p.id == "Auctionator" then
                return {
                    id        = "Auctionator",
                    label     = "Auctionator",
                    hasAHFeed = true,
                    detail    = "Auctionator scan cache active",
                    colorKey  = "StatusOnline",
                }
            end
        end
    end

    return {
        id        = "VendorOnly",
        label     = "Vendor Only",
        hasAHFeed = false,
        detail    = "No AH feed loaded — scan at the Auction House or install TSM Desktop App (AppHelper) / Auctionator for market prices.",
        colorKey  = "StatusOffline",
    }
end

function PriceService:GetLatestScanTimestamp()
    local _, snapTs = GetSafeMarketSnapshot()
    local _, liveTs = GetSafeLiveScan()
    if liveTs and snapTs then
        return math.max(liveTs, snapTs)
    end
    return liveTs or snapTs
end

function PriceService:GetRawPrice(itemID, itemLink)
    local safeID = Economy:SafeNumber(itemID, nil)
    if not safeID or safeID <= 0 then
        return nil
    end

    local ordered = GetOrderedProviders()
    for i = 1, #ordered do
        local p = ordered[i]
        local okAvail, available = pcall(p.IsAvailable, p)
        if okAvail and not Economy:IsSecret(available) and available == true then
            local okPrice, priceData = pcall(p.GetItemPrice, p, safeID, itemLink)
            if okPrice and not Economy:IsSecret(priceData) and type(priceData) == "table" then
                local mkt = Economy:SafeNumber(priceData.market, nil)
                local minB = Economy:SafeNumber(priceData.minBuyout, nil)
                if (mkt and mkt > 0) or (minB and minB > 0) then
                    return {
                        market     = mkt,
                        minBuyout  = minB,
                        historical = Economy:SafeNumber(priceData.historical, nil),
                        sourceId   = p.id,
                        sourceName = p.name,
                        updatedAt  = Economy:SafeNumber(priceData.updatedAt, nil),
                    }
                end
            end
        end
    end
    return nil
end

function PriceService:GetMarketDepth(itemID)
    local safeID = Economy:SafeNumber(itemID, nil)
    if not safeID then
        return nil
    end
    for i = 1, #providers do
        local p = providers[i]
        if type(p.GetMarketDepth) == "function" then
            local okAvail, available = pcall(p.IsAvailable, p)
            if okAvail and not Economy:IsSecret(available) and available == true then
                local okD, depth = pcall(p.GetMarketDepth, p, safeID)
                if okD and not Economy:IsSecret(depth) and depth ~= nil then
                    return depth
                end
            end
        end
    end
    return nil
end

local function MergeLiveCandlePoint(rawCandles, liveMarket, liveVol, liveTs)
    if Economy:IsSecret(rawCandles) or type(rawCandles) ~= "table" or #rawCandles == 0 then
        return rawCandles
    end
    local mkt = Economy:SafeNumber(liveMarket, nil)
    if not mkt or mkt <= 0 or not liveTs or liveTs <= 0 then
        return rawCandles
    end

    local intervalSec = (Config.AHScan and Config.AHScan.NativeCandleIntervalSec)
        or (Config.Chart.NativeIntervalHours * (Config.Inventory.SecondsPerHour or 3600))
    local bucketTs = math.floor(liveTs / intervalSec) * intervalSec
    local vol = Economy:SafeNumber(liveVol, 0) or 0

    local copy = {}
    for i = 1, #rawCandles do
        local bar = rawCandles[i]
        -- WHY: Copy each candle entry shallowly so _G.PGS_Economy_MarketSnapshot.candles is never mutated in place.
        if not Economy:IsSecret(bar) and type(bar) == "table" then
            local ts = Economy:SafeNumber(bar.ts, nil)
            local o = Economy:SafeNumber(bar.o, nil)
            local h = Economy:SafeNumber(bar.h, nil)
            local l = Economy:SafeNumber(bar.l, nil)
            local c = Economy:SafeNumber(bar.c, nil)
            if ts and o and h and l and c then
                copy[#copy + 1] = {
                    ts = ts,
                    o  = o,
                    h  = h,
                    l  = l,
                    c  = c,
                    v  = Economy:SafeNumber(bar.v, 0) or 0,
                }
            end
        end
    end

    if #copy == 0 then
        return rawCandles
    end

    local last = copy[#copy]
    if last.ts == bucketTs then
        last.h = math.max(last.h, mkt)
        last.l = math.min(last.l, mkt)
        last.c = mkt
        last.v = math.max(last.v, vol)
    elseif bucketTs > last.ts then
        copy[#copy + 1] = {
            ts = bucketTs,
            o  = mkt,
            h  = mkt,
            l  = mkt,
            c  = mkt,
            v  = vol,
        }
    end
    return copy
end

function PriceService:GetCandles(itemID, bucket)
    local safeID = Economy:SafeNumber(itemID, nil)
    if not safeID then
        return nil
    end
    local rawCandles = nil
    for i = 1, #providers do
        local p = providers[i]
        if type(p.GetCandles) == "function" then
            local okAvail, available = pcall(p.IsAvailable, p)
            if okAvail and not Economy:IsSecret(available) and available == true then
                local okC, candles = pcall(p.GetCandles, p, safeID, bucket)
                if okC and not Economy:IsSecret(candles) and candles ~= nil then
                    rawCandles = candles
                    break
                end
            end
        end
    end

    if not bucket
        and not Economy:IsSecret(rawCandles)
        and type(rawCandles) == "table"
        and #rawCandles > 0
        and self:IsLiveScanFresherThanLocalFeed()
    then
        local _, liveTs, liveItems = GetSafeLiveScan()
        if liveItems and liveTs then
            local liveRec = liveItems[safeID]
            -- WHY: Guard liveScan item record and market price with IsSecret/SafeNumber before merging into candle copy.
            if not Economy:IsSecret(liveRec) and type(liveRec) == "table" then
                local mkt = Economy:SafeNumber(liveRec.m, nil)
                if mkt and mkt > 0 then
                    return MergeLiveCandlePoint(rawCandles, mkt, liveRec.v, liveTs)
                end
            end
        end
    end

    return rawCandles
end

function PriceService:GetTrackedCandleItemIDs()
    local snap = _G.PGS_Economy_MarketSnapshot
    -- WHY: Guard snapshot root and candles subtable with IsSecret before type() or pairs() in WoW 16001.
    if Economy:IsSecret(snap) or type(snap) ~= "table" then
        return {}
    end
    local candlesTbl = snap.candles
    if Economy:IsSecret(candlesTbl) or type(candlesTbl) ~= "table" then
        return {}
    end

    local itemsTbl = snap.items
    local hasItemsTbl = not Economy:IsSecret(itemsTbl) and type(itemsTbl) == "table"
    local ids = {}
    local volumesById = {}

    for k, v in pairs(candlesTbl) do
        -- WHY: Guard candle map keys and bucket arrays with IsSecret/SafeNumber before #v length or indexing.
        local id = Economy:SafeNumber(k, nil)
        if id and id > 0 and not Economy:IsSecret(v) and type(v) == "table" and #v > 0 then
            local volume = 0
            if hasItemsTbl then
                local itemRec = itemsTbl[id]
                -- WHY: Guard item snapshot record and volume field with IsSecret before numeric sorting.
                if not Economy:IsSecret(itemRec) and type(itemRec) == "table" then
                    volume = Economy:SafeNumber(itemRec.volume, 0) or 0
                end
            end
            ids[#ids + 1] = id
            volumesById[id] = volume
        end
    end

    table.sort(ids, function(a, b)
        local va = volumesById[a] or 0
        local vb = volumesById[b] or 0
        if va ~= vb then
            return va > vb
        end
        return a < b
    end)

    return ids
end

function PriceService:GetSnapshotItemSummary(itemID)
    -- WHY: Guard itemID with SafeNumber/IsSecret before numeric comparison or snapshot table indexing.
    local safeID = Economy:SafeNumber(itemID, nil)
    if not safeID or safeID <= 0 then
        return nil
    end

    local snap = GetSafeMarketSnapshot()
    local snapRec = nil
    local snapMarket, snapMinBuyout, snapHist, snapVol = nil, nil, nil, 0
    if snap and not Economy:IsSecret(snap.items) and type(snap.items) == "table" then
        local rec = snap.items[safeID]
        -- WHY: Guard snapshot item record with IsSecret before field inspection in WoW 16001.
        if not Economy:IsSecret(rec) and type(rec) == "table" then
            snapRec = rec
            snapMarket = Economy:SafeNumber(rec.market, nil)
            snapMinBuyout = Economy:SafeNumber(rec.minBuyout, nil)
            snapHist = Economy:SafeNumber(rec.historical, nil)
            snapVol = Economy:SafeNumber(rec.volume, 0) or 0
        end
    end

    local rawCandleCount = 0
    if snap and not Economy:IsSecret(snap.candles) and type(snap.candles) == "table" then
        local itemCandles = snap.candles[safeID]
        -- WHY: Guard snapshot candles subtable and item candle array with IsSecret before #itemCandles length.
        if not Economy:IsSecret(itemCandles) and type(itemCandles) == "table" then
            rawCandleCount = #itemCandles
        end
    end

    local _, _, liveItems = GetSafeLiveScan()
    local liveRec = nil
    local liveMarket, liveMinBuyout, liveVol = nil, nil, 0
    if liveItems then
        local lrec = liveItems[safeID]
        -- WHY: Guard liveScan item record with IsSecret before reading packed m/b/v fields in WoW 16001.
        if not Economy:IsSecret(lrec) and type(lrec) == "table" then
            local lm = Economy:SafeNumber(lrec.m, nil)
            local lb = Economy:SafeNumber(lrec.b, nil)
            if (lm and lm > 0) or (lb and lb > 0) then
                liveRec = lrec
                liveMarket = (lm and lm > 0) and lm or lb
                liveMinBuyout = (lb and lb > 0) and lb or lm
                liveVol = Economy:SafeNumber(lrec.v, 0) or 0
            end
        end
    end

    if self:IsLiveScanFresherThanLocalFeed() and liveRec then
        local effCandles = (rawCandleCount > 0 and liveMarket and liveMarket > 0)
            and self:GetCandles(safeID)
            or nil
        local candleCount = (type(effCandles) == "table") and #effCandles or rawCandleCount
        return {
            itemID      = safeID,
            market      = liveMarket,
            minBuyout   = liveMinBuyout,
            historical  = (snapHist and snapHist > 0) and snapHist or nil,
            volume      = liveVol,
            candleCount = candleCount,
            hasCandles  = candleCount > 0,
        }
    end

    if snapRec and ((snapMarket and snapMarket > 0) or (snapMinBuyout and snapMinBuyout > 0)) then
        return {
            itemID      = safeID,
            market      = (snapMarket and snapMarket > 0) and snapMarket or snapMinBuyout,
            minBuyout   = (snapMinBuyout and snapMinBuyout > 0) and snapMinBuyout or snapMarket,
            historical  = (snapHist and snapHist > 0) and snapHist or nil,
            volume      = snapVol,
            candleCount = rawCandleCount,
            hasCandles  = rawCandleCount > 0,
        }
    end

    if liveRec then
        return {
            itemID      = safeID,
            market      = liveMarket,
            minBuyout   = liveMinBuyout,
            historical  = (snapHist and snapHist > 0) and snapHist or nil,
            volume      = liveVol,
            candleCount = rawCandleCount,
            hasCandles  = rawCandleCount > 0,
        }
    end

    return nil
end

function PriceService:RollupCandles(candles, intervalSeconds)
    -- WHY: Guard candles input array with IsSecret before type() or #candles length checks in WoW 16001.
    if Economy:IsSecret(candles) or type(candles) ~= "table" then
        return {}
    end

    local normalized = {}
    for i = 1, #candles do
        local raw = candles[i]
        -- WHY: Guard each candle entry and OHLCV field with IsSecret/SafeNumber before math or sorting.
        if not Economy:IsSecret(raw) and type(raw) == "table" then
            local ts = Economy:SafeNumber(raw.ts, nil)
            local openVal = Economy:SafeNumber(raw.o, nil)
            local highVal = Economy:SafeNumber(raw.h, nil)
            local lowVal = Economy:SafeNumber(raw.l, nil)
            local closeVal = Economy:SafeNumber(raw.c, nil)
            if ts and openVal and highVal and lowVal and closeVal then
                local volVal = Economy:SafeNumber(raw.v, 0) or 0
                normalized[#normalized + 1] = {
                    ts = ts,
                    o  = openVal,
                    h  = math.max(highVal, openVal, closeVal),
                    l  = math.min(lowVal, openVal, closeVal),
                    c  = closeVal,
                    v  = volVal,
                }
            end
        end
    end

    table.sort(normalized, function(a, b) return a.ts < b.ts end)

    local nativeIntervalSec = Config.Chart.NativeIntervalHours * (Config.Inventory.SecondsPerHour or 3600)
    -- WHY: Guard intervalSeconds with SafeNumber/IsSecret before comparison or bucket division in WoW 16001.
    local safeInterval = Economy:SafeNumber(intervalSeconds, nil)
    if not safeInterval or safeInterval <= nativeIntervalSec then
        return normalized
    end

    local bucketsByTs = {}
    local rolled = {}
    for i = 1, #normalized do
        local bar = normalized[i]
        local bucketTs = math.floor(bar.ts / safeInterval) * safeInterval
        local bucket = bucketsByTs[bucketTs]
        if not bucket then
            bucket = {
                ts = bucketTs,
                o  = bar.o,
                h  = bar.h,
                l  = bar.l,
                c  = bar.c,
                v  = bar.v,
            }
            bucketsByTs[bucketTs] = bucket
            rolled[#rolled + 1] = bucket
        else
            bucket.h = math.max(bucket.h, bar.h)
            bucket.l = math.min(bucket.l, bar.l)
            bucket.c = bar.c
            -- WHY: Take max volume across intra-bucket snapshots instead of summing so persistent AH listings are not double-counted.
            bucket.v = math.max(bucket.v, bar.v)
        end
    end

    table.sort(rolled, function(a, b) return a.ts < b.ts end)
    return rolled
end

function PriceService:ComputeCandleStats(candles, refAvgCopper)
    -- WHY: Guard candles array with IsSecret before type() or #candles checks in WoW 16001.
    if Economy:IsSecret(candles) or type(candles) ~= "table" or #candles == 0 then
        return nil
    end

    local validCount = 0
    local lowMin = nil
    local highMax = nil
    local maxVolume = 1
    local sumClose = 0
    local periodOpen = nil
    local periodClose = nil

    for i = 1, #candles do
        local bar = candles[i]
        -- WHY: Guard each candle entry and OHLCV fields with IsSecret/SafeNumber before bounds arithmetic.
        if not Economy:IsSecret(bar) and type(bar) == "table" then
            local o = Economy:SafeNumber(bar.o, nil)
            local h = Economy:SafeNumber(bar.h, nil)
            local l = Economy:SafeNumber(bar.l, nil)
            local c = Economy:SafeNumber(bar.c, nil)
            local v = Economy:SafeNumber(bar.v, 0) or 0
            if o and h and l and c then
                validCount = validCount + 1
                if periodOpen == nil then
                    periodOpen = o
                end
                periodClose = c
                if lowMin == nil or l < lowMin then
                    lowMin = l
                end
                if highMax == nil or h > highMax then
                    highMax = h
                end
                if v > maxVolume then
                    maxVolume = v
                end
                sumClose = sumClose + c
            end
        end
    end

    if validCount == 0 then
        return nil
    end

    -- WHY: Guard refAvgCopper with SafeNumber/IsSecret before expanding Y-axis bounds in WoW 16001.
    local safeRef = Economy:SafeNumber(refAvgCopper, nil)
    if safeRef and safeRef > 0 then
        lowMin = math.min(lowMin, safeRef)
        highMax = math.max(highMax, safeRef)
    end

    local chartCfg = Config.Chart
    local rawSpan = math.max(
        chartCfg.MinFlatSpanCopper,
        highMax - lowMin,
        highMax * chartCfg.MinFlatSpanRatio
    )
    local yMin = math.max(0, lowMin - rawSpan * chartCfg.YAxisPaddingRatio)
    local yMax = highMax + rawSpan * chartCfg.YAxisPaddingRatio
    local ySpan = math.max(1, yMax - yMin)
    local periodChangePct = (periodOpen and periodOpen > 0)
        and (((periodClose - periodOpen) / periodOpen) * 100)
        or 0
    local avgClose = sumClose / validCount

    return {
        count           = validCount,
        lowMin          = lowMin,
        highMax         = highMax,
        yMin            = yMin,
        yMax            = yMax,
        ySpan           = ySpan,
        maxVolume       = maxVolume,
        periodOpen      = periodOpen,
        periodClose     = periodClose,
        periodChangePct = periodChangePct,
        avgClose        = avgClose,
    }
end

-- ============================================================================
-- 4. Secret-Safe Item Metadata & Valuation Engine
-- ============================================================================
function PriceService:GetItemMetadata(itemID, itemLink)
    local queryArg = Economy:SafeString(itemLink, nil) or Economy:SafeNumber(itemID, nil)
    local name, link, quality, icon, vendorUnit, bindType, maxStack
    local cached = false

    if queryArg ~= nil then
        local getInfoFn = (type(C_Item) == "table" and type(C_Item.GetItemInfo) == "function")
            and C_Item.GetItemInfo
            or GetItemInfo
        if type(getInfoFn) == "function" then
            local okI, rName, rLink, rQual, _, _, _, _, rMaxStack, _, rTex, rSell, _, _, rBind = pcall(getInfoFn, queryArg)
            -- WHY: Guard every GetItemInfo return field with IsSecret before truthiness or numeric math in WoW 16001.
            if okI then
                name = Economy:SafeString(rName, nil)
                link = Economy:SafeString(rLink, nil)
                quality = Economy:SafeNumber(rQual, nil)
                maxStack = Economy:SafeNumber(rMaxStack, 1)
                if not Economy:IsSecret(rTex) and rTex ~= nil then
                    icon = rTex
                end
                vendorUnit = Economy:SafeNumber(rSell, nil)
                bindType = Economy:SafeNumber(rBind, nil)
                if name ~= nil then
                    cached = true
                end
            end
        end

        if not icon then
            local instantFn = (type(C_Item) == "table" and type(C_Item.GetItemInfoInstant) == "function")
                and C_Item.GetItemInfoInstant
                or GetItemInfoInstant
            if type(instantFn) == "function" then
                local okInst, _, _, _, _, instTex = pcall(instantFn, queryArg)
                if okInst and not Economy:IsSecret(instTex) and instTex ~= nil then
                    icon = instTex
                end
            end
        end
    end

    return {
        name       = name,
        link       = link or Economy:SafeString(itemLink, nil),
        quality    = quality,
        icon       = icon,
        vendorUnit = vendorUnit or Config.Valuation.DefaultVendorUnit,
        bindType   = bindType,
        maxStack   = math.max(1, math.floor(maxStack or 1)),
        cached     = cached,
    }
end

function PriceService:EvaluateItem(itemLink, itemID, stackCount, isBound, preloadedVendorUnit)
    local valCfg = Config.Valuation
    local safeItemID = Economy:SafeNumber(itemID, nil)
    if not safeItemID then
        local safeLinkStr = Economy:SafeString(itemLink, nil)
        if safeLinkStr then
            safeItemID = tonumber(safeLinkStr:match("item:(%d+)"))
        end
    end

    local rawCount = Economy:SafeNumber(stackCount, 1) or 1
    local count = math.max(1, math.floor(rawCount))
    local meta = self:GetItemMetadata(safeItemID, itemLink)

    local overrideVendor = Economy:SafeNumber(preloadedVendorUnit, nil)
    local vendorUnit = (overrideVendor and overrideVendor >= 0) and overrideVendor or (meta.vendorUnit or valCfg.DefaultVendorUnit)
    local vendorTotal = vendorUnit * count

    -- WHY: Preserve tri-state bind status (true / false / nil); if secret or nil, treat as unknown and fall back to BoP bindType only.
    local resolvedBound = nil
    if not Economy:IsSecret(isBound) and type(isBound) == "boolean" then
        resolvedBound = isBound
    end
    local bound = (resolvedBound == true) or (resolvedBound == nil and meta.bindType == valCfg.BindOnAcquireType)
    local isPoorQuality = (meta.quality == valCfg.PoorQualityIndex)

    local rawPrice = (not bound and safeItemID) and self:GetRawPrice(safeItemID, meta.link or itemLink) or nil
    local marketUnit = rawPrice and rawPrice.market or nil
    local minBuyoutUnit = rawPrice and rawPrice.minBuyout or nil
    local refPriceUnit = marketUnit or minBuyoutUnit

    local verdict
    local netAHUnit = nil
    local netAHTotal = nil
    local effectiveUnit = vendorUnit
    local effectiveTotal = vendorTotal
    local unitDelta = 0
    local deltaOverVendor = 0
    local maxStack = meta.maxStack or 1

    if bound then
        verdict = "SOULBOUND"
    elseif not refPriceUnit or refPriceUnit <= 0 then
        verdict = "NO_AH_DATA"
    else
        local depositUnit = math.floor(vendorUnit * valCfg.EstimatedDepositMultiplier)
        netAHUnit = math.max(0, math.floor(refPriceUnit * (1 - valCfg.AHCutRate)) - depositUnit)
        netAHTotal = netAHUnit * count
        unitDelta = netAHUnit - vendorUnit
        deltaOverVendor = unitDelta * count
        local fullStackDelta = unitDelta * maxStack

        local minProfit = Economy:GetMinAuctionProfitCopper()
        if deltaOverVendor >= minProfit then
            verdict = "AUCTION"
            effectiveUnit = netAHUnit
            effectiveTotal = netAHTotal
        elseif maxStack > 1 and unitDelta >= (valCfg.MinStackableUnitProfitCopper or 0) and fullStackDelta >= minProfit then
            -- WHY: Stackable commodities (cloth, herbs, dust) hovered at x1 can clear MinAuctionProfitCopper
            -- as a full stack, while still requiring MinStackableUnitProfitCopper per unit so penny items (+47c)
            -- stay recommended for Vendor instead of cluttering bags.
            verdict = "STACK"
            effectiveUnit = netAHUnit
            effectiveTotal = netAHTotal
        else
            verdict = "VENDOR"
        end
    end

    return {
        itemID          = safeItemID,
        itemLink        = meta.link or Economy:SafeString(itemLink, nil),
        name            = meta.name,
        quality         = meta.quality,
        icon            = meta.icon,
        cached          = meta.cached,
        count           = count,
        maxStack        = maxStack,
        isBound         = bound,
        isPoorQuality   = isPoorQuality,
        vendorUnit      = vendorUnit,
        vendorTotal     = vendorTotal,
        marketUnit      = marketUnit,
        minBuyoutUnit   = minBuyoutUnit,
        netAHUnit       = netAHUnit,
        netAHTotal      = netAHTotal,
        effectiveUnit   = effectiveUnit,
        effectiveTotal  = effectiveTotal,
        unitDelta       = unitDelta,
        deltaOverVendor = deltaOverVendor,
        verdict         = verdict,
        sourceName      = rawPrice and rawPrice.sourceName or nil,
        updatedAt       = rawPrice and rawPrice.updatedAt or nil,
    }
end

-- ============================================================================
-- 5. Craftsman's Writ Parsing, Passive Quest Learning & Valuation
-- ============================================================================
local function SafeReadQuestAPIText(fn)
    if type(fn) ~= "function" then
        return nil
    end
    local ok, text = pcall(fn)
    -- WHY: Guard WoW quest text APIs (GetTitleText/GetQuestText/GetObjectiveText) with IsSecret before string ops in WoW 16001.
    if not ok then
        return nil
    end
    return SafeNonEmptyString(text)
end

local function MatchWritQtyInText(rawText, itemQtyPattern, minQty, maxQty)
    if not rawText then
        return nil
    end
    local lowerText = string.lower(rawText)
    for i = 1, #WRIT_QUEST_QTY_PATTERNS do
        local matchStr = lowerText:match(WRIT_QUEST_QTY_PATTERNS[i])
        local qty = matchStr and tonumber(matchStr) or nil
        if qty and qty >= minQty and qty <= maxQty then
            return math.floor(qty)
        end
    end
    local itemMatch = lowerText:match(itemQtyPattern)
    local itemQty = itemMatch and tonumber(itemMatch) or nil
    if itemQty and itemQty >= minQty and itemQty <= maxQty then
        return math.floor(itemQty)
    end
    return nil
end

function PriceService:ParseWritTitle(itemName)
    local safeName = Economy:SafeString(itemName, nil)
    if not safeName or safeName == "" then
        return nil
    end
    local trimmedInput = safeName:match("^%s*(.-)%s*$")
    if not trimmedInput or trimmedInput == "" then
        return nil
    end
    for i = 1, #WRIT_TITLE_PATTERNS do
        local matched = trimmedInput:match(WRIT_TITLE_PATTERNS[i])
        if matched then
            local targetName = matched:match("^%s*(.-)%s*$")
            if targetName and targetName ~= "" then
                return targetName
            end
            return nil
        end
    end
    return nil
end

function PriceService:HandleQuestDetail()
    local safeTitle = SafeReadQuestAPIText(_G.GetTitleText)
    local targetName = self:ParseWritTitle(safeTitle)
    if not targetName then
        return false
    end

    local safeQuestText = SafeReadQuestAPIText(_G.GetQuestText)
    local safeObjective = SafeReadQuestAPIText(_G.GetObjectiveText)
    if not safeQuestText and not safeObjective then
        return false
    end

    local lowerTarget = string.lower(targetName)
    local escapedTarget = lowerTarget:gsub("([%(%)%.%%%+%-%*%?%[%]%^%$])", "%%%1")
    local itemQtyPattern = "(%d+)%s+" .. escapedTarget
    local writCfg = Config.Writs
    local minQty = (writCfg and writCfg.MinLearnedQty) or 1
    local maxQty = (writCfg and writCfg.MaxLearnedQty) or 1000

    local learnedQty = MatchWritQtyInText(safeObjective, itemQtyPattern, minQty, maxQty)
        or MatchWritQtyInText(safeQuestText, itemQtyPattern, minQty, maxQty)
    if not learnedQty then
        return false
    end

    local writCache = GetSafeWritCache()
    if not writCache and type(Economy.GetDB) == "function" then
        local db = Economy:GetDB()
        writCache = (type(db) == "table" and not Economy:IsSecret(db.writCache) and type(db.writCache) == "table")
            and db.writCache
            or nil
    end
    if not writCache then
        return false
    end
    -- WHY: Guard writCache.byName with IsSecret before assigning learned quest quantity in WoW 16001.
    if Economy:IsSecret(writCache.byName) or type(writCache.byName) ~= "table" then
        writCache.byName = {}
    end

    local prevQty = Economy:SafeNumber(writCache.byName[lowerTarget], nil)
    writCache.byName[lowerTarget] = learnedQty
    if prevQty ~= learnedQty then
        Economy:FireCallback("PROVIDERS_UPDATED")
    end
    return true
end

local snapshotNameToID = nil
local snapshotNameCacheTs = nil

local function GetCachedItemNameFast(itemID)
    if type(C_Item) == "table" and type(C_Item.GetItemNameByID) == "function" then
        local ok, rawName = pcall(C_Item.GetItemNameByID, itemID)
        -- WHY: C_Item.GetItemNameByID reads only the local client cache without triggering server item queries; guard with SafeString/IsSecret in WoW 16001.
        if ok then
            return SafeNonEmptyString(rawName)
        end
        return nil
    end
    if type(GetItemInfo) == "function" then
        local ok, rawName = pcall(GetItemInfo, itemID)
        -- WHY: Fallback to GetItemInfo only when C_Item.GetItemNameByID is unavailable; guard with SafeString/IsSecret in WoW 16001.
        if ok then
            return SafeNonEmptyString(rawName)
        end
    end
    return nil
end

local function LookupSnapshotItemIDByName(lowerTarget)
    if type(lowerTarget) ~= "string" or lowerTarget == "" then
        return nil
    end
    local snap, snapTs = GetSafeMarketSnapshot()
    if not snap or Economy:IsSecret(snap.items) or type(snap.items) ~= "table" then
        return nil
    end
    local effectiveTs = snapTs or 0
    if snapshotNameToID == nil or snapshotNameCacheTs ~= effectiveTs then
        local built = {}
        for rawID in pairs(snap.items) do
            -- WHY: Guard snapshot.items key with SafeNumber/IsSecret before numeric checks or item name lookup in WoW 16001.
            local safeID = Economy:SafeNumber(rawID, nil)
            if safeID and safeID > 0 then
                local itemID = math.floor(safeID)
                local itemName = GetCachedItemNameFast(itemID)
                if itemName then
                    built[string.lower(itemName)] = itemID
                end
            end
        end
        snapshotNameToID = built
        snapshotNameCacheTs = effectiveTs
    end
    return snapshotNameToID[lowerTarget]
end

function PriceService:EvaluateWrit(writItemID, writName, writMarketUnit, detectedTier)
    local writCfg = Config.Writs
    if type(writCfg) == "table" and writCfg.Enabled == false then
        return nil
    end

    -- WHY: Guard caller inputs with SafeNumber/SafeString (IsSecret first) before comparisons or table indexing in WoW 16001.
    local rawWritID = Economy:SafeNumber(writItemID, nil)
    local safeWritID = (rawWritID and rawWritID > 0) and math.floor(rawWritID) or nil
    local safeWritName = SafeNonEmptyString(writName)
    local safeWritMarket = Economy:SafeNumber(writMarketUnit, nil)
    local safeTier = SafeNonEmptyString(detectedTier)

    local snap = GetSafeMarketSnapshot()
    local snapRec = nil
    if safeWritID and snap and not Economy:IsSecret(snap.writs) and type(snap.writs) == "table" then
        local rawSnapRec = snap.writs[safeWritID]
        -- WHY: Guard snapshot.writs record with IsSecret before type() or field inspection in WoW 16001.
        if not Economy:IsSecret(rawSnapRec) and type(rawSnapRec) == "table" then
            snapRec = rawSnapRec
        end
    end

    local writCache = GetSafeWritCache()
    local cacheRec = nil
    if safeWritID and writCache then
        local rawCacheRec = writCache[safeWritID]
        -- WHY: Guard PGS_EconomyDB.writCache[writItemID] with IsSecret before type() or field inspection in WoW 16001.
        if not Economy:IsSecret(rawCacheRec) and type(rawCacheRec) == "table" then
            cacheRec = rawCacheRec
        end
    end

    local targetName = (snapRec and SafeNonEmptyString(snapRec.name))
        or (cacheRec and SafeNonEmptyString(cacheRec.name))
        or self:ParseWritTitle(safeWritName)
    if not targetName and not safeWritName and safeWritID then
        local writMeta = self:GetItemMetadata(safeWritID, nil)
        targetName = writMeta and self:ParseWritTitle(writMeta.name) or nil
    end
    if not targetName or targetName == "" then
        return nil
    end

    local lowerTarget = string.lower(targetName)

    -- 4-layer targetItemID resolution:
    -- 1. MarketSnapshot.writs[safeWritID].itemID
    -- 2. PGS_EconomyDB.writCache[safeWritID].itemID
    -- 3. PGS_EconomyDB.writCache.nameToID[lowerTarget]
    -- 4. Lazy reverse index over MarketSnapshot.items (plus Layer 5 GetItemMetadata link-parsing fallback)
    local targetItemID = nil
    if snapRec then
        local sid = Economy:SafeNumber(snapRec.itemID, nil)
        if sid and sid > 0 then
            targetItemID = math.floor(sid)
        end
    end
    if not targetItemID and cacheRec then
        local cid = Economy:SafeNumber(cacheRec.itemID, nil)
        if cid and cid > 0 then
            targetItemID = math.floor(cid)
        end
    end
    if not targetItemID and writCache then
        local nameToID = writCache.nameToID
        -- WHY: Guard PGS_EconomyDB.writCache.nameToID with IsSecret before indexing by lowerTarget in WoW 16001.
        if not Economy:IsSecret(nameToID) and type(nameToID) == "table" then
            local nid = Economy:SafeNumber(nameToID[lowerTarget], nil)
            if nid and nid > 0 then
                targetItemID = math.floor(nid)
            end
        end
    end
    if not targetItemID then
        local snapFoundID = LookupSnapshotItemIDByName(lowerTarget)
        if snapFoundID and snapFoundID > 0 then
            targetItemID = math.floor(snapFoundID)
            if writCache then
                if Economy:IsSecret(writCache.nameToID) or type(writCache.nameToID) ~= "table" then
                    writCache.nameToID = {}
                end
                local nameToID = writCache.nameToID
                if nameToID[lowerTarget] == nil then
                    local maxEntries = math.max(1, math.floor(Config.AHScan.MaxNameCacheEntries))
                    local entryCount = 0
                    for _ in pairs(nameToID) do
                        entryCount = entryCount + 1
                    end
                    if entryCount < maxEntries then
                        nameToID[lowerTarget] = targetItemID
                    end
                end
                if safeWritID then
                    writCache[safeWritID] = {
                        itemID = targetItemID,
                        name   = targetName,
                    }
                end
            end
        end
    end

    local targetMeta = nil
    if targetItemID then
        targetMeta = self:GetItemMetadata(targetItemID, nil)
    else
        targetMeta = self:GetItemMetadata(nil, targetName)
        if targetMeta and not Economy:IsSecret(targetMeta.link) and type(targetMeta.link) == "string" then
            local parsedID = tonumber(targetMeta.link:match("item:(%d+)"))
            if parsedID and parsedID > 0 then
                targetItemID = parsedID
                if safeWritID and writCache then
                    writCache[safeWritID] = {
                        itemID = targetItemID,
                        name   = targetName,
                    }
                end
            end
        end
    end

    local qty = nil
    local qtyKnown = false
    local snapQty = snapRec and Economy:SafeNumber(snapRec.qty, nil) or nil
    if snapQty and snapQty >= 1 then
        qty = math.floor(snapQty)
        qtyKnown = true
    else
        local byName = (writCache and not Economy:IsSecret(writCache.byName) and type(writCache.byName) == "table")
            and writCache.byName
            or nil
        local cachedQty = byName and Economy:SafeNumber(byName[lowerTarget], nil) or nil
        if cachedQty and cachedQty >= 1 then
            qty = math.floor(cachedQty)
            qtyKnown = true
        elseif targetMeta and targetMeta.cached and targetMeta.maxStack == 1 then
            qty = 1
            qtyKnown = true
        end
    end

    local tier = safeTier or (snapRec and SafeNonEmptyString(snapRec.tier)) or nil
    local repByTier = writCfg and writCfg.RepByTier
    local rep = (tier and type(repByTier) == "table") and Economy:SafeNumber(repByTier[tier], nil) or nil

    local turnInMarket = nil
    local turnInMinBuyout = nil
    local turnInHistorical = nil
    local turnInVolume = nil
    local ownedTurnIn = 0

    if targetItemID then
        local safeTargetLink = (targetMeta and targetMeta.cached and type(targetMeta.link) == "string" and targetMeta.link:find("item:%d+"))
            and targetMeta.link
            or nil
        local raw = self:GetRawPrice(targetItemID, safeTargetLink)
        local summary = self:GetSnapshotItemSummary(targetItemID)

        if raw then
            turnInMarket = raw.market
            turnInMinBuyout = raw.minBuyout
            turnInHistorical = raw.historical
        end
        if summary then
            if not turnInMarket then
                turnInMarket = summary.market
            end
            if not turnInMinBuyout then
                turnInMinBuyout = summary.minBuyout
            end
            if not turnInHistorical then
                turnInHistorical = summary.historical
            end
            turnInVolume = summary.volume
        end

        if self:IsLiveScanFresherThanLocalFeed() then
            local _, _, liveItems = GetSafeLiveScan()
            if liveItems then
                local liveRec = liveItems[targetItemID]
                -- WHY: Guard liveScan item record and volume field with IsSecret/SafeNumber before > 0 check in WoW 16001.
                if not Economy:IsSecret(liveRec) and type(liveRec) == "table" then
                    local liveVol = Economy:SafeNumber(liveRec.v, nil)
                    if liveVol and liveVol > 0 then
                        turnInVolume = math.floor(liveVol)
                    end
                end
            end
        end

        if Economy.InventoryService and type(Economy.InventoryService.GetOwnedQuantity) == "function" then
            ownedTurnIn = Economy:SafeNumber(Economy.InventoryService:GetOwnedQuantity(targetItemID), 0) or 0
        end
    end

    local turnInTotal = (turnInMarket and turnInMarket > 0 and qtyKnown and qty)
        and (turnInMarket * qty)
        or nil
    local writCost = (safeWritMarket and safeWritMarket > 0) and safeWritMarket or 0
    local totalCost = turnInTotal and (writCost + turnInTotal) or nil
    local costPer100Rep = (totalCost and rep and rep > 0)
        and math.floor((totalCost * WRIT_REP_PCT_SCALE) / rep)
        or nil

    return {
        writItemID       = safeWritID,
        targetItemID     = targetItemID,
        targetName       = targetName,
        qty              = qty,
        qtyKnown         = qtyKnown,
        tier             = tier,
        rep              = rep,
        ownedTurnIn      = ownedTurnIn,
        turnInMarket     = turnInMarket,
        turnInMinBuyout  = turnInMinBuyout,
        turnInHistorical = turnInHistorical,
        turnInVolume     = turnInVolume,
        turnInTotal      = turnInTotal,
        writCost         = writCost,
        totalCost        = totalCost,
        costPer100Rep    = costPer100Rep,
    }
end

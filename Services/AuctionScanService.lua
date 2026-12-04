-- ============================================================================
-- PGS_Economy - Services/AuctionScanService.lua
-- Single Responsibility: In-game Auction House query (C_AuctionHouse Browse,
-- ReplicateItems, or Classic GetAll), passive browse harvesting, non-blocking
-- batched parsing, and PGS_EconomyDB.liveScan + writCache.nameToID persistence.
-- ============================================================================

local addonName, addonTable = ...
PGS_Economy = addonTable or PGS_Economy or {}

local Economy = PGS_Economy
local Config = Economy.Config

if type(Config) ~= "table" or type(Config.AHScan) ~= "table" or type(Config.Inventory) ~= "table" then
    error("[PGS_Economy.AuctionScanService] Missing required Economy.Config.AHScan or Config.Inventory table.", 2)
end

local AuctionScanService = {
    initialized           = false,
    eventFrame            = nil,
    isAuctionHouseOpen    = false,
    inClosedEvent         = false,
    state                 = "IDLE", -- "IDLE" | "WAITING_LIST" | "PARSING"
    scanToken             = 0,
    lastTriggerAt         = 0,
    lastCooldownStart     = 0,
    progressPct           = 0,
    activeScan            = nil,
    passiveQueryByItem    = nil,
    passivePendingNames   = {},
    passiveRefreshPending = false,
}
Economy.AuctionScanService = AuctionScanService

local cachedNameTableRef = nil
local cachedNameEntryCount = 0
local sessionCachedIDs = {}

-- ============================================================================
-- 1. Safe Engine / Time / Frame Helpers (WoW Forever 16001)
-- ============================================================================
local function GetNowSeconds()
    if type(time) ~= "function" then
        return 0
    end
    local ok, now = pcall(time)
    -- WHY: Guard time() return with SafeNumber/IsSecret before arithmetic in WoW 16001.
    if ok then
        return Economy:SafeNumber(now, 0) or 0
    end
    return 0
end

local function ScheduleTimer(delaySec, fn)
    if type(C_Timer) == "table" and type(C_Timer.After) == "function" then
        C_Timer.After(delaySec, fn)
    else
        fn()
    end
end

local function IsFrameShownSafe(frame)
    if not frame or Economy:IsForbiddenFrame(frame) then
        return false
    end
    if type(frame.IsShown) ~= "function" then
        return false
    end
    local ok, shown = pcall(frame.IsShown, frame)
    -- WHY: Frame:IsShown() can return a Secret boolean or error on forbidden/protected frames in WoW 16001; check IsSecret before equality.
    if ok and not Economy:IsSecret(shown) and shown == true then
        return true
    end
    return false
end

local function ExtractItemIDFromLink(itemLink)
    -- WHY: Guard hyperlink with SafeString/IsSecret before string pattern matching in WoW 16001.
    local safeLink = Economy:SafeString(itemLink, nil)
    if not safeLink or safeLink == "" then
        return nil
    end
    return tonumber(safeLink:match("item:(%d+)"))
end

function AuctionScanService:IsAuctionHouseFrameShown()
    return IsFrameShownSafe(_G.AuctionHouseFrame) or IsFrameShownSafe(_G.AuctionFrame)
end

function AuctionScanService:DetectAHMode()
    if type(C_AuctionHouse) == "table"
        and type(C_AuctionHouse.SendBrowseQuery) == "function"
        and type(C_AuctionHouse.GetBrowseResults) == "function"
        and type(C_AuctionHouse.HasFullBrowseResults) == "function"
        and type(C_AuctionHouse.RequestMoreBrowseResults) == "function"
    then
        return "BROWSE"
    elseif type(C_AuctionHouse) == "table"
        and type(C_AuctionHouse.ReplicateItems) == "function"
        and type(C_AuctionHouse.GetNumReplicateItems) == "function"
        and type(C_AuctionHouse.GetReplicateItemInfo) == "function"
    then
        return "REPLICATE"
    elseif type(QueryAuctionItems) == "function"
        and type(GetNumAuctionItems) == "function"
        and type(GetAuctionItemInfo) == "function"
    then
        return "CLASSIC_GETALL"
    end
    return nil
end

-- ============================================================================
-- 2. Auction Row Parsing & Trimmed Market Valuation
-- ============================================================================
local function ParseReplicateRow(idx)
    local zeroIdx = idx - 1
    local safeLink = nil
    if type(C_AuctionHouse.GetReplicateItemLink) == "function" then
        local okL, rawLink = pcall(C_AuctionHouse.GetReplicateItemLink, zeroIdx)
        if okL then
            -- WHY: Guard C_AuctionHouse.GetReplicateItemLink output with SafeString/IsSecret before parsing itemID.
            safeLink = Economy:SafeString(rawLink, nil)
        end
    end

    local okInfo, _, _, countRaw, _, _, _, _, _, _, buyoutRaw, _, _, _, _, _, _, itemIDRaw =
        pcall(C_AuctionHouse.GetReplicateItemInfo, zeroIdx)
    if not okInfo then
        return nil, nil, nil
    end

    -- WHY: Guard every numeric field returned by GetReplicateItemInfo with SafeNumber/IsSecret before math or table indexing.
    local safeCount = Economy:SafeNumber(countRaw, nil)
    local safeBuyout = Economy:SafeNumber(buyoutRaw, nil)
    local safeItemID = Economy:SafeNumber(itemIDRaw, nil)
    local itemID = (safeItemID and safeItemID > 0) and math.floor(safeItemID) or ExtractItemIDFromLink(safeLink)

    return itemID, safeCount, safeBuyout
end

local function ParseClassicRow(idx)
    local safeLink = nil
    if type(GetAuctionItemLink) == "function" then
        local okL, rawLink = pcall(GetAuctionItemLink, "list", idx)
        if okL then
            -- WHY: Guard GetAuctionItemLink output with SafeString/IsSecret before parsing itemID.
            safeLink = Economy:SafeString(rawLink, nil)
        end
    end

    local okInfo, _, _, countRaw, _, _, _, _, _, _, buyoutRaw, _, _, _, _, _, _, itemIDRaw =
        pcall(GetAuctionItemInfo, "list", idx)
    if not okInfo then
        return nil, nil, nil
    end

    -- WHY: Guard every numeric field returned by GetAuctionItemInfo with SafeNumber/IsSecret before math or table indexing.
    local safeCount = Economy:SafeNumber(countRaw, nil)
    local safeBuyout = Economy:SafeNumber(buyoutRaw, nil)
    local safeItemID = Economy:SafeNumber(itemIDRaw, nil)
    local itemID = (safeItemID and safeItemID > 0) and math.floor(safeItemID) or ExtractItemIDFromLink(safeLink)

    return itemID, safeCount, safeBuyout
end

local function ComputeItemMarketStats(listings, trimRatio, minTrimUnits)
    if type(listings) ~= "table" or #listings == 0 then
        return nil
    end

    table.sort(listings, function(a, b)
        return a.p < b.p
    end)

    local totalQty = 0
    for i = 1, #listings do
        totalQty = totalQty + listings[i].q
    end
    if totalQty <= 0 then
        return nil
    end

    local minBuyout = listings[1].p
    local trimBudget = math.max(minTrimUnits, math.ceil(totalQty * trimRatio))
    local countedQty = 0
    local weightedSum = 0

    for i = 1, #listings do
        local row = listings[i]
        local take = math.min(row.q, trimBudget - countedQty)
        if take <= 0 then
            break
        end
        weightedSum = weightedSum + (row.p * take)
        countedQty = countedQty + take
        if countedQty >= trimBudget then
            break
        end
    end

    local market = (countedQty > 0) and math.floor((weightedSum / countedQty) + 0.5) or minBuyout
    return {
        m = market,
        b = minBuyout,
        v = totalQty,
    }
end

-- ============================================================================
-- 3. Non-Blocking Batch Pipeline & Finalization
-- ============================================================================
function AuctionScanService:AbortScan(reasonMsg)
    self.scanToken = self.scanToken + 1
    self.state = "IDLE"
    self.activeScan = nil
    self.progressPct = 0
    if reasonMsg and reasonMsg ~= "" then
        Economy:Print(reasonMsg)
    end
    Economy:FireCallback("AH_SCAN_STATE_CHANGED", "idle", 0)
end

function AuctionScanService:FinalizeScan(token)
    local scan = self.activeScan
    if token ~= self.scanToken or self.state ~= "PARSING" or not scan then
        return
    end

    local scanCfg = Config.AHScan
    local trimRatio = scanCfg.MarketTrimRatio
    local minTrimUnits = math.max(1, math.floor(scanCfg.MinTrimUnits))
    local maxStored = math.max(1, math.floor(scanCfg.MaxLiveItemsStored))

    local entries = {}
    local entryCount = 0
    for itemID, listings in pairs(scan.byItem) do
        local stats = ComputeItemMarketStats(listings, trimRatio, minTrimUnits)
        if stats then
            entryCount = entryCount + 1
            entries[entryCount] = {
                id    = itemID,
                stats = stats,
            }
        end
    end

    if entryCount > maxStored then
        table.sort(entries, function(a, b)
            if a.stats.v ~= b.stats.v then
                return a.stats.v > b.stats.v
            end
            return a.id < b.id
        end)
    end

    local packed = {}
    local limit = math.min(entryCount, maxStored)
    for i = 1, limit do
        local e = entries[i]
        packed[e.id] = e.stats
    end

    local now = GetNowSeconds()
    local db = Economy:GetDB()
    db.liveScan = {
        updatedAt = now,
        itemCount = limit,
        isPartial = false,
        items     = packed,
    }

    self.lastCooldownStart = now
    self.state = "IDLE"
    self.activeScan = nil
    self.progressPct = 100

    Economy:Print(string.format("Live AH scan complete: %d items updated.", limit))
    Economy:FireCallback("AH_SCAN_STATE_CHANGED", "done", 100, limit)
    Economy:FireCallback("PROVIDERS_UPDATED")
    Economy:FireCallback("INVENTORY_UPDATED")
end

local function ProcessNextBatch(token)
    local self = AuctionScanService
    local scan = self.activeScan
    if token ~= self.scanToken or self.state ~= "PARSING" or not scan then
        return
    end

    local scanCfg = Config.AHScan
    local batchSize = math.max(1, math.floor(scanCfg.BatchSize))
    local maxPasses = math.max(1, math.floor(scanCfg.MaxUnresolvedPasses))
    local isPassOne = (scan.pass == 1)
    local passTotal = isPassOne and scan.total or #scan.unresolved
    local endCursor = math.min(passTotal, scan.cursor + batchSize - 1)
    local parseFn = (scan.mode == "REPLICATE") and ParseReplicateRow or ParseClassicRow

    for c = scan.cursor, endCursor do
        local idx = isPassOne and c or scan.unresolved[c]
        if idx and not scan.resolved[idx] then
            local itemID, count, buyoutPrice = parseFn(idx)
            if not itemID or itemID <= 0 or not count or count <= 0 then
                if scan.pass < maxPasses then
                    local nextList = scan.nextUnresolved
                    nextList[#nextList + 1] = idx
                end
            else
                scan.resolved[idx] = true
                scan.resolvedCount = scan.resolvedCount + 1
                if buyoutPrice and buyoutPrice > 0 then
                    local qty = math.max(1, math.floor(count))
                    local unitBuyout = math.floor(buyoutPrice / qty)
                    if unitBuyout > 0 then
                        local list = scan.byItem[itemID]
                        if not list then
                            list = {}
                            scan.byItem[itemID] = list
                        end
                        list[#list + 1] = {
                            p = unitBuyout,
                            q = qty,
                        }
                    end
                end
            end
        end
    end

    scan.cursor = endCursor + 1
    self.progressPct = math.min(99, math.floor((scan.resolvedCount / math.max(1, scan.total)) * 100))
    Economy:FireCallback("AH_SCAN_STATE_CHANGED", "scanning", self.progressPct)

    if scan.cursor <= passTotal then
        ScheduleTimer(scanCfg.BatchDelaySec, function()
            ProcessNextBatch(token)
        end)
    elseif #scan.nextUnresolved > 0 and scan.pass < maxPasses then
        scan.pass = scan.pass + 1
        scan.unresolved = scan.nextUnresolved
        scan.nextUnresolved = {}
        scan.cursor = 1
        ScheduleTimer(scanCfg.UnresolvedRetryDelaySec, function()
            ProcessNextBatch(token)
        end)
    else
        self:FinalizeScan(token)
    end
end

local function BeginParsing(token)
    local self = AuctionScanService
    local scan = self.activeScan
    if token ~= self.scanToken or self.state ~= "PARSING" or not scan then
        return
    end

    local rawTotal = 0
    if scan.mode == "REPLICATE" then
        local okN, num = pcall(C_AuctionHouse.GetNumReplicateItems)
        -- WHY: Guard GetNumReplicateItems() with SafeNumber/IsSecret before loop bounds in WoW 16001.
        rawTotal = okN and (Economy:SafeNumber(num, 0) or 0) or 0
    else
        local okN, num = pcall(GetNumAuctionItems, "list")
        -- WHY: Guard GetNumAuctionItems("list") with SafeNumber/IsSecret before loop bounds in WoW 16001.
        rawTotal = okN and (Economy:SafeNumber(num, 0) or 0) or 0
    end

    local total = math.floor(rawTotal)
    if total <= 0 then
        self:AbortScan("Auction House scan returned 0 listings.")
        return
    end

    scan.total = total
    scan.pass = 1
    scan.cursor = 1
    scan.resolved = {}
    scan.unresolved = nil
    scan.nextUnresolved = {}
    scan.resolvedCount = 0
    scan.byItem = {}

    ProcessNextBatch(token)
end

local function ScheduleBeginParsing(token)
    local self = AuctionScanService
    if token ~= self.scanToken or self.state ~= "WAITING_LIST" then
        return
    end
    self.state = "PARSING"
    ScheduleTimer(Config.AHScan.InitialParseDelaySec, function()
        BeginParsing(token)
    end)
end

-- ============================================================================
-- 4. Modern C_AuctionHouse Browse Scanner, Name Cache & Passive Capture
-- ============================================================================
local function CountTableKeys(tbl)
    local count = 0
    for _ in pairs(tbl) do
        count = count + 1
    end
    return count
end

local function GetSafeNameToIDCache()
    local db = Economy:GetDB()
    if Economy:IsSecret(db) or type(db) ~= "table" then
        return nil
    end
    local wc = db.writCache
    -- WHY: Guard PGS_EconomyDB.writCache and nameToID with IsSecret before indexing or inserting keys in WoW 16001.
    if Economy:IsSecret(wc) or type(wc) ~= "table" then
        return nil
    end
    if Economy:IsSecret(wc.nameToID) or type(wc.nameToID) ~= "table" then
        wc.nameToID = {}
    end
    if cachedNameTableRef ~= wc.nameToID then
        cachedNameTableRef = wc.nameToID
        cachedNameEntryCount = CountTableKeys(wc.nameToID)
        sessionCachedIDs = {}
    end
    return wc.nameToID
end

local function CacheItemNameMapping(nameToID, rawName, itemID)
    -- WHY: Guard itemName with SafeString/IsSecret before string.lower or table insertion in WoW 16001.
    local safeName = Economy:SafeString(rawName, nil)
    if not safeName or safeName == "" then
        return false
    end
    local safeID = Economy:SafeNumber(itemID, nil)
    if not safeID or safeID <= 0 then
        return false
    end
    safeID = math.floor(safeID)
    if Economy:IsSecret(nameToID) or type(nameToID) ~= "table" then
        return false
    end
    if cachedNameTableRef ~= nameToID then
        cachedNameTableRef = nameToID
        cachedNameEntryCount = CountTableKeys(nameToID)
        sessionCachedIDs = {}
    end

    local lowerName = string.lower(safeName)
    local existing = nameToID[lowerName]
    if existing ~= nil then
        if Economy:IsSecret(existing) or existing ~= safeID then
            nameToID[lowerName] = safeID
        end
        return true
    end

    local maxEntries = math.max(1, math.floor(Config.AHScan.MaxNameCacheEntries))
    if cachedNameEntryCount >= maxEntries then
        return false
    end
    nameToID[lowerName] = safeID
    cachedNameEntryCount = cachedNameEntryCount + 1
    return true
end

local function ResolveItemName(itemKey, itemID)
    if type(C_AuctionHouse) == "table" and type(C_AuctionHouse.GetItemKeyInfo) == "function"
        and not Economy:IsSecret(itemKey) and type(itemKey) == "table"
    then
        local okK, info = pcall(C_AuctionHouse.GetItemKeyInfo, itemKey, true)
        -- WHY: Guard C_AuctionHouse.GetItemKeyInfo result and .itemName with IsSecret/SafeString in WoW 16001.
        if okK and not Economy:IsSecret(info) and type(info) == "table" then
            local kName = Economy:SafeString(info.itemName, nil)
            if kName and kName ~= "" then
                return kName
            end
        end
    end
    if type(C_Item) == "table" and type(C_Item.GetItemNameByID) == "function" then
        local okN, rawName = pcall(C_Item.GetItemNameByID, itemID)
        -- WHY: Guard C_Item.GetItemNameByID return with SafeString/IsSecret before string ops in WoW 16001.
        if okN then
            local iName = Economy:SafeString(rawName, nil)
            if iName and iName ~= "" then
                return iName
            end
        end
    end
    if type(GetItemInfo) == "function" then
        local okG, rawName = pcall(GetItemInfo, itemID)
        -- WHY: Guard GetItemInfo return name with SafeString/IsSecret in WoW 16001.
        if okG then
            local gName = Economy:SafeString(rawName, nil)
            if gName and gName ~= "" then
                return gName
            end
        end
    end
    return nil
end

local function RecordItemKeyName(itemKey, itemID, pendingNames)
    local nameToID = GetSafeNameToIDCache()
    if not nameToID then
        return
    end
    if sessionCachedIDs[itemID] then
        return
    end
    local resolvedName = ResolveItemName(itemKey, itemID)
    if resolvedName then
        CacheItemNameMapping(nameToID, resolvedName, itemID)
        sessionCachedIDs[itemID] = true
        return
    end
    local maxEntries = math.max(1, math.floor(Config.AHScan.MaxNameCacheEntries))
    if type(pendingNames) == "table" and cachedNameEntryCount < maxEntries then
        pendingNames[itemID] = itemKey
    end
end

local function IngestBrowseResults(results, targetMap, pendingNames)
    -- WHY: Guard C_AuctionHouse.GetBrowseResults / AUCTION_HOUSE_BROWSE_RESULTS_ADDED array with IsSecret before type() or #results in WoW 16001.
    if Economy:IsSecret(results) or type(results) ~= "table" then
        return 0
    end
    if type(targetMap) ~= "table" then
        return 0
    end

    local addedUnique = 0
    for i = 1, #results do
        local row = results[i]
        -- WHY: Guard each BrowseResultInfo row and nested itemKey with IsSecret BEFORE truthiness, type(), or field access in WoW 16001.
        if not Economy:IsSecret(row) and type(row) == "table" then
            local itemKey = row.itemKey
            if not Economy:IsSecret(itemKey) and type(itemKey) == "table" then
                local rawItemID = Economy:SafeNumber(itemKey.itemID, nil)
                if rawItemID and rawItemID > 0 then
                    local itemID = math.floor(rawItemID)
                    RecordItemKeyName(itemKey, itemID, pendingNames)

                    local minPrice = Economy:SafeNumber(row.minPrice, nil)
                    local totalQty = Economy:SafeNumber(row.totalQuantity, 0) or 0
                    if minPrice and minPrice > 0 then
                        minPrice = math.floor(minPrice)
                        totalQty = math.max(0, math.floor(totalQty))
                        local existing = targetMap[itemID]
                        if not existing then
                            targetMap[itemID] = {
                                m = minPrice,
                                b = minPrice,
                                v = totalQty,
                            }
                            addedUnique = addedUnique + 1
                        else
                            existing.m = math.min(existing.m, minPrice)
                            existing.b = math.min(existing.b, minPrice)
                            existing.v = existing.v + totalQty
                        end
                    end
                end
            end
        end
    end
    return addedUnique
end

local function IsBrowseComplete()
    if type(C_AuctionHouse) ~= "table" or type(C_AuctionHouse.HasFullBrowseResults) ~= "function" then
        return true
    end
    local ok, hasFull = pcall(C_AuctionHouse.HasFullBrowseResults)
    -- WHY: Guard C_AuctionHouse.HasFullBrowseResults() with IsSecret before boolean check in WoW 16001.
    if ok and not Economy:IsSecret(hasFull) and type(hasFull) == "boolean" then
        return hasFull
    end
    return false
end

local function ArmBrowsePageTimeout(token, expectedPage, expectedAttempt)
    ScheduleTimer(Config.AHScan.BrowsePageTimeoutSec, function()
        local self = AuctionScanService
        local scan = self.activeScan
        if token ~= self.scanToken or not scan or scan.mode ~= "BROWSE" then
            return
        end
        if self.state ~= "WAITING_LIST" and self.state ~= "PARSING" then
            return
        end
        if scan.pages ~= expectedPage or scan.attemptSeq ~= expectedAttempt then
            return
        end
        if (scan.itemCount or 0) > 0 then
            self:FinalizeBrowseScan(token)
        else
            self:AbortScan("Auction House browse scan timed out waiting for server response.")
        end
    end)
end

local function RequestNextBrowsePage(token)
    local self = AuctionScanService
    local scan = self.activeScan
    if token ~= self.scanToken or not scan or scan.mode ~= "BROWSE" then
        return
    end
    if self.state ~= "WAITING_LIST" and self.state ~= "PARSING" then
        return
    end
    if not self:IsAuctionHouseOpen() then
        self:AbortScan("Auction House closed — live scan cancelled.")
        return
    end
    if scan.pages >= Config.AHScan.BrowseMaxPages then
        self:FinalizeBrowseScan(token)
        return
    end

    if type(C_AuctionHouse) == "table" and type(C_AuctionHouse.IsThrottledMessageSystemReady) == "function" then
        local okReady, ready = pcall(C_AuctionHouse.IsThrottledMessageSystemReady)
        -- WHY: Guard C_AuctionHouse.IsThrottledMessageSystemReady() with IsSecret before comparing == false in WoW 16001.
        if okReady and not Economy:IsSecret(ready) and ready == false then
            scan.waitingThrottle = true
            scan.throttleSeq = (scan.throttleSeq or 0) + 1
            local tSeq = scan.throttleSeq
            scan.attemptSeq = (scan.attemptSeq or 0) + 1
            ArmBrowsePageTimeout(token, scan.pages, scan.attemptSeq)
            ScheduleTimer(Config.AHScan.BrowsePageRetryDelaySec, function()
                local curScan = AuctionScanService.activeScan
                if token == AuctionScanService.scanToken and curScan and curScan.waitingThrottle and curScan.throttleSeq == tSeq then
                    curScan.waitingThrottle = false
                    RequestNextBrowsePage(token)
                end
            end)
            return
        end
    end

    scan.waitingThrottle = false
    scan.attemptSeq = (scan.attemptSeq or 0) + 1
    local expectedPage = scan.pages
    local expectedAttempt = scan.attemptSeq
    local okReq = pcall(C_AuctionHouse.RequestMoreBrowseResults)
    if not okReq then
        ArmBrowsePageTimeout(token, expectedPage, expectedAttempt)
        ScheduleTimer(Config.AHScan.BrowsePageRetryDelaySec, function()
            local curScan = AuctionScanService.activeScan
            if token == AuctionScanService.scanToken and curScan and curScan.pages == expectedPage and curScan.attemptSeq == expectedAttempt then
                RequestNextBrowsePage(token)
            end
        end)
        return
    end

    if token == self.scanToken and self.activeScan == scan and scan.pages == expectedPage and (self.state == "WAITING_LIST" or self.state == "PARSING") then
        ArmBrowsePageTimeout(token, expectedPage, expectedAttempt)
    end
end

function AuctionScanService:FinalizeBrowseScan(token)
    local scan = self.activeScan
    if token ~= self.scanToken or not scan or scan.mode ~= "BROWSE" then
        return
    end
    if self.state ~= "PARSING" and self.state ~= "WAITING_LIST" then
        return
    end

    local scanCfg = Config.AHScan
    local maxStored = math.max(1, math.floor(scanCfg.MaxLiveItemsStored))

    local entries = {}
    local entryCount = 0
    for itemID, stats in pairs(scan.byItem) do
        entryCount = entryCount + 1
        entries[entryCount] = {
            id    = itemID,
            stats = stats,
        }
    end

    if entryCount == 0 then
        self:AbortScan("Auction House scan returned 0 listings.")
        return
    end

    if entryCount > maxStored then
        table.sort(entries, function(a, b)
            if a.stats.v ~= b.stats.v then
                return a.stats.v > b.stats.v
            end
            return a.id < b.id
        end)
    end

    local packed = {}
    local limit = math.min(entryCount, maxStored)
    for i = 1, limit do
        local e = entries[i]
        packed[e.id] = {
            m = e.stats.m,
            b = e.stats.b,
            v = e.stats.v,
        }
    end

    if self:IsAuctionHouseOpen() and type(scan.pendingNameItemIDs) == "table" then
        for pendingID, pendingKey in pairs(scan.pendingNameItemIDs) do
            self.passivePendingNames[pendingID] = pendingKey
        end
    end

    local now = GetNowSeconds()
    local db = Economy:GetDB()
    db.liveScan = {
        updatedAt = now,
        itemCount = limit,
        isPartial = false,
        items     = packed,
    }

    self.lastCooldownStart = now
    self.state = "IDLE"
    self.activeScan = nil
    self.progressPct = 100

    Economy:Print(string.format("Live AH scan complete: %d items updated.", limit))
    Economy:FireCallback("AH_SCAN_STATE_CHANGED", "done", 100, limit)
    Economy:FireCallback("PROVIDERS_UPDATED")
    Economy:FireCallback("INVENTORY_UPDATED")
end

local function MergePassiveIntoLiveScan(self, updatesByItem)
    if type(updatesByItem) ~= "table" or next(updatesByItem) == nil then
        return
    end

    local snapTs = 0
    local snap = _G.PGS_Economy_MarketSnapshot
    -- WHY: Guard _G.PGS_Economy_MarketSnapshot and updatedAt with IsSecret/SafeNumber before staleness check in WoW 16001.
    if not Economy:IsSecret(snap) and type(snap) == "table" then
        snapTs = Economy:SafeNumber(snap.updatedAt, 0) or 0
    end

    local now = GetNowSeconds()
    local db = Economy:GetDB()
    local live = db.liveScan
    local isValidLive = false
    local existingTs = 0
    -- WHY: Guard PGS_EconomyDB.liveScan and liveScan.items with IsSecret before inspecting updatedAt or merging passive AH rows in WoW 16001.
    if not Economy:IsSecret(live) and type(live) == "table"
        and not Economy:IsSecret(live.items) and type(live.items) == "table"
    then
        existingTs = Economy:SafeNumber(live.updatedAt, 0) or 0
        if existingTs > 0 then
            isValidLive = true
        end
    end

    -- WHY: If existing liveScan is missing or older than LocalFeed, reset to a fresh partial liveScan
    -- so stale old entries can never override a newer LocalFeed snapshot when updatedAt advances.
    if not isValidLive or existingTs < snapTs then
        live = {
            updatedAt = now,
            itemCount = 0,
            isPartial = true,
            items     = {},
        }
        db.liveScan = live
    end

    local count = Economy:SafeNumber(live.itemCount, nil)
    if count == nil or count < 0 then
        count = CountTableKeys(live.items)
    else
        count = math.floor(count)
    end

    local maxStored = math.max(1, math.floor(Config.AHScan.MaxLiveItemsStored))
    for itemID, stats in pairs(updatesByItem) do
        local prev = live.items[itemID]
        if prev == nil then
            if count < maxStored then
                live.items[itemID] = {
                    m = stats.m,
                    b = stats.b,
                    v = stats.v,
                }
                count = count + 1
            end
        else
            live.items[itemID] = {
                m = stats.m,
                b = stats.b,
                v = stats.v,
            }
        end
    end

    live.updatedAt = now
    live.itemCount = count

    if not self.passiveRefreshPending then
        self.passiveRefreshPending = true
        ScheduleTimer(Config.AHScan.PassiveCaptureThrottleSec, function()
            AuctionScanService.passiveRefreshPending = false
            Economy:FireCallback("PROVIDERS_UPDATED")
            Economy:FireCallback("INVENTORY_UPDATED")
        end)
    end
end

local function HandlePassiveBrowseUpdate(self, rawResults, isIncremental)
    if isIncremental and not Economy:IsSecret(rawResults) and type(rawResults) == "table" and #rawResults > 0 then
        if type(self.passiveQueryByItem) ~= "table" then
            self.passiveQueryByItem = {}
        end
        local deltaMap = {}
        IngestBrowseResults(rawResults, deltaMap, self.passivePendingNames)
        if next(deltaMap) == nil then
            return
        end
        local toUpsert = {}
        for itemID, stats in pairs(deltaMap) do
            local qEntry = self.passiveQueryByItem[itemID]
            if not qEntry then
                qEntry = {
                    m = stats.m,
                    b = stats.b,
                    v = stats.v,
                }
                self.passiveQueryByItem[itemID] = qEntry
            else
                qEntry.m = math.min(qEntry.m, stats.m)
                qEntry.b = math.min(qEntry.b, stats.b)
                qEntry.v = qEntry.v + stats.v
            end
            toUpsert[itemID] = qEntry
        end
        MergePassiveIntoLiveScan(self, toUpsert)
        return
    end

    if type(C_AuctionHouse) ~= "table" or type(C_AuctionHouse.GetBrowseResults) ~= "function" then
        return
    end
    local okR, fullResults = pcall(C_AuctionHouse.GetBrowseResults)
    if not okR then
        return
    end
    local freshQueryMap = {}
    IngestBrowseResults(fullResults, freshQueryMap, self.passivePendingNames)
    self.passiveQueryByItem = freshQueryMap
    if next(freshQueryMap) == nil then
        return
    end
    MergePassiveIntoLiveScan(self, freshQueryMap)
end

local function HandleBrowseResultsUpdated(self)
    local scan = self.activeScan
    if scan and scan.mode == "BROWSE" and (self.state == "WAITING_LIST" or self.state == "PARSING") then
        local okR, results = pcall(C_AuctionHouse.GetBrowseResults)
        self.state = "PARSING"
        scan.waitingThrottle = false
        scan.byItem = {}
        scan.itemCount = 0
        if okR then
            scan.itemCount = IngestBrowseResults(results, scan.byItem, scan.pendingNameItemIDs)
        end
        scan.pages = 1
        Economy:FireCallback("AH_SCAN_STATE_CHANGED", "scanning", 0, scan.itemCount)

        if IsBrowseComplete() or scan.pages >= Config.AHScan.BrowseMaxPages then
            self:FinalizeBrowseScan(scan.token)
        else
            RequestNextBrowsePage(scan.token)
        end
        return
    end

    if self.state == "IDLE" and self:IsAuctionHouseOpen() then
        HandlePassiveBrowseUpdate(self, nil, false)
    end
end

local function HandleBrowseResultsAdded(self, addedBrowseResults)
    local scan = self.activeScan
    if scan and scan.mode == "BROWSE" and (self.state == "WAITING_LIST" or self.state == "PARSING") then
        self.state = "PARSING"
        scan.waitingThrottle = false
        -- WHY: Guard AUCTION_HOUSE_BROWSE_RESULTS_ADDED arg1 with IsSecret before type() or #table length in WoW 16001.
        if not Economy:IsSecret(addedBrowseResults) and type(addedBrowseResults) == "table" and #addedBrowseResults > 0 then
            local newlyAdded = IngestBrowseResults(addedBrowseResults, scan.byItem, scan.pendingNameItemIDs)
            scan.itemCount = scan.itemCount + newlyAdded
        elseif type(C_AuctionHouse) == "table" and type(C_AuctionHouse.GetBrowseResults) == "function" then
            local okR, fullResults = pcall(C_AuctionHouse.GetBrowseResults)
            scan.byItem = {}
            scan.itemCount = 0
            if okR then
                scan.itemCount = IngestBrowseResults(fullResults, scan.byItem, scan.pendingNameItemIDs)
            end
        end
        scan.pages = scan.pages + 1
        Economy:FireCallback("AH_SCAN_STATE_CHANGED", "scanning", 0, scan.itemCount)

        if IsBrowseComplete() or scan.pages >= Config.AHScan.BrowseMaxPages then
            self:FinalizeBrowseScan(scan.token)
        else
            RequestNextBrowsePage(scan.token)
        end
        return
    end

    if self.state == "IDLE" and self:IsAuctionHouseOpen() then
        HandlePassiveBrowseUpdate(self, addedBrowseResults, true)
    end
end

local function HandleItemKeyItemInfoReceived(self, rawItemID)
    -- WHY: Guard ITEM_KEY_ITEM_INFO_RECEIVED arg1 with SafeNumber/IsSecret before numeric checks or lookup in WoW 16001.
    local safeID = Economy:SafeNumber(rawItemID, nil)
    if not safeID or safeID <= 0 then
        return
    end
    local itemID = math.floor(safeID)

    local itemKey = nil
    local scan = self.activeScan
    if scan and type(scan.pendingNameItemIDs) == "table" and scan.pendingNameItemIDs[itemID] ~= nil then
        itemKey = scan.pendingNameItemIDs[itemID]
        scan.pendingNameItemIDs[itemID] = nil
    end
    if self.passivePendingNames[itemID] ~= nil then
        if itemKey == nil then
            itemKey = self.passivePendingNames[itemID]
        end
        self.passivePendingNames[itemID] = nil
    end

    local nameToID = GetSafeNameToIDCache()
    if not nameToID then
        return
    end
    local resolvedName = ResolveItemName(itemKey, itemID)
    if resolvedName then
        CacheItemNameMapping(nameToID, resolvedName, itemID)
        sessionCachedIDs[itemID] = true
    end
end

-- ============================================================================
-- 5. Public API
-- ============================================================================
function AuctionScanService:IsBrowseMode()
    return self:DetectAHMode() == "BROWSE"
end

function AuctionScanService:GetScannedItemCount()
    if not self:IsScanning() or not self.activeScan or self.activeScan.mode ~= "BROWSE" then
        return 0
    end
    local count = Economy:SafeNumber(self.activeScan.itemCount, 0) or 0
    return math.max(0, math.floor(count))
end

function AuctionScanService:IsAuctionHouseOpen()
    if self.inClosedEvent then
        return false
    end
    return self.isAuctionHouseOpen == true or self:IsAuctionHouseFrameShown()
end

function AuctionScanService:IsScanning()
    return self.state == "WAITING_LIST" or self.state == "PARSING"
end

function AuctionScanService:GetScanProgress()
    return self.progressPct or 0
end

function AuctionScanService:GetLastScanTimestamp()
    local db = (type(_G.PGS_EconomyDB) == "table" and not Economy:IsSecret(_G.PGS_EconomyDB)) and _G.PGS_EconomyDB or nil
    if not db then
        return nil
    end
    local live = db.liveScan
    -- WHY: Guard PGS_EconomyDB.liveScan with IsSecret before inspecting updatedAt in WoW 16001.
    if Economy:IsSecret(live) or type(live) ~= "table" then
        return nil
    end
    return Economy:SafeNumber(live.updatedAt, nil)
end

function AuctionScanService:GetCooldownRemaining()
    if self.lastCooldownStart <= 0 then
        return 0
    end
    local cooldownSec = self:IsBrowseMode() and Config.AHScan.BrowseCooldownSeconds or Config.AHScan.CooldownSeconds
    local now = GetNowSeconds()
    local rem = (self.lastCooldownStart + cooldownSec) - now
    if rem <= 0 then
        return 0
    end
    return math.ceil(rem)
end

function AuctionScanService:StartScan()
    if self:IsScanning() then
        return false, "Auction House scan already in progress."
    end

    if not self:IsAuctionHouseOpen() then
        return false, "Open the Auction House window at an Auctioneer first."
    end

    local mode = self:DetectAHMode()
    if not mode then
        return false, "Auction House scan API is unavailable on this client build."
    end

    local cooldownRem = self:GetCooldownRemaining()
    if cooldownRem > 0 then
        local cooldownSec = (mode == "BROWSE") and Config.AHScan.BrowseCooldownSeconds or Config.AHScan.CooldownSeconds
        if cooldownSec < Config.Inventory.SecondsPerMinute then
            return false, string.format("Please wait %ds before starting another Auction House scan.", cooldownRem)
        end
        local cooldownMins = math.max(1, math.floor(cooldownSec / Config.Inventory.SecondsPerMinute))
        return false, string.format("Blizzard limits full AH scans to once every %dm (%ds left).", cooldownMins, cooldownRem)
    end

    if mode == "CLASSIC_GETALL" and type(CanSendAuctionQuery) == "function" then
        local okQ, _, canGetAll = pcall(CanSendAuctionQuery)
        -- WHY: CanSendAuctionQuery() returns (canQuery, canQueryAll) which can be Secret Values in WoW 16001; check IsSecret before equality.
        if okQ and not Economy:IsSecret(canGetAll) and canGetAll == false then
            return false, "Auction House full scan is still on Blizzard's 15-minute cooldown."
        end
    end

    self.scanToken = self.scanToken + 1
    local token = self.scanToken
    self.state = "WAITING_LIST"
    self.progressPct = 0
    if mode == "BROWSE" then
        self.activeScan = {
            token              = token,
            mode               = mode,
            byItem             = {},
            itemCount          = 0,
            pages              = 0,
            attemptSeq         = 0,
            throttleSeq        = 0,
            waitingThrottle    = false,
            pendingNameItemIDs = {},
        }
    else
        self.activeScan = {
            token = token,
            mode  = mode,
        }
    end

    local okQuery
    if mode == "BROWSE" then
        okQuery = pcall(C_AuctionHouse.SendBrowseQuery, {
            searchString     = "",
            sorts            = {},
            filters          = {},
            itemClassFilters = {},
        })
    elseif mode == "REPLICATE" then
        okQuery = pcall(C_AuctionHouse.ReplicateItems)
    else
        okQuery = pcall(QueryAuctionItems, "", nil, nil, 0, false, nil, true)
    end

    if not okQuery then
        if token == self.scanToken then
            self.scanToken = self.scanToken + 1
            self.state = "IDLE"
            self.activeScan = nil
            self.progressPct = 0
            Economy:FireCallback("AH_SCAN_STATE_CHANGED", "idle", 0)
        end
        return false, "Auction House scan query could not be sent."
    end

    self.lastTriggerAt = GetNowSeconds()

    if token == self.scanToken and self.state == "WAITING_LIST" then
        if mode == "BROWSE" then
            ArmBrowsePageTimeout(token, 0, 0)
            Economy:FireCallback("AH_SCAN_STATE_CHANGED", "scanning", self.progressPct, 0)
        else
            if type(C_Timer) == "table" and type(C_Timer.After) == "function" then
                C_Timer.After(Config.AHScan.WaitEventTimeoutSec, function()
                    if token == AuctionScanService.scanToken and AuctionScanService.state == "WAITING_LIST" then
                        AuctionScanService:AbortScan("Auction House scan timed out waiting for server response (15m Blizzard cooldown may still be active).")
                    end
                end)
            end
            Economy:FireCallback("AH_SCAN_STATE_CHANGED", "scanning", self.progressPct)
        end
    end

    return true
end

-- ============================================================================
-- 6. Event Wiring
-- ============================================================================
function AuctionScanService:Init()
    if self.initialized then
        return
    end
    self.initialized = true

    if self:IsAuctionHouseFrameShown() then
        self.isAuctionHouseOpen = true
    end

    if type(CreateFrame) ~= "function" then
        return
    end

    local frame = CreateFrame("Frame")
    self.eventFrame = frame
    -- WHY: Use pcall on RegisterEvent because WoW 16001 Classic/Modern hybrid builds can differ on Browse vs Replicate vs Classic AH events.
    pcall(frame.RegisterEvent, frame, "AUCTION_HOUSE_SHOW")
    pcall(frame.RegisterEvent, frame, "AUCTION_HOUSE_CLOSED")
    pcall(frame.RegisterEvent, frame, "AUCTION_HOUSE_BROWSE_RESULTS_UPDATED")
    pcall(frame.RegisterEvent, frame, "AUCTION_HOUSE_BROWSE_RESULTS_ADDED")
    pcall(frame.RegisterEvent, frame, "AUCTION_HOUSE_THROTTLED_SYSTEM_READY")
    pcall(frame.RegisterEvent, frame, "ITEM_KEY_ITEM_INFO_RECEIVED")
    pcall(frame.RegisterEvent, frame, "AUCTION_ITEM_LIST_UPDATE")
    pcall(frame.RegisterEvent, frame, "REPLICATE_ITEM_LIST_UPDATE")

    frame:SetScript("OnEvent", function(_, event, arg1)
        if event == "AUCTION_HOUSE_SHOW" then
            self.inClosedEvent = false
            self.isAuctionHouseOpen = true
            Economy:FireCallback("AH_SCAN_STATE_CHANGED", self:IsScanning() and "scanning" or "idle", self.progressPct, self:GetScannedItemCount())
        elseif event == "AUCTION_HOUSE_CLOSED" then
            self.isAuctionHouseOpen = false
            self.inClosedEvent = true
            self.passiveQueryByItem = nil
            self.passivePendingNames = {}
            if self:IsScanning() then
                self:AbortScan("Auction House closed — live scan cancelled.")
            else
                Economy:FireCallback("AH_SCAN_STATE_CHANGED", "idle", 0)
            end
            self.inClosedEvent = false
        elseif event == "AUCTION_HOUSE_BROWSE_RESULTS_UPDATED" then
            HandleBrowseResultsUpdated(self)
        elseif event == "AUCTION_HOUSE_BROWSE_RESULTS_ADDED" then
            HandleBrowseResultsAdded(self, arg1)
        elseif event == "AUCTION_HOUSE_THROTTLED_SYSTEM_READY" then
            local scan = self.activeScan
            if scan and scan.mode == "BROWSE" and scan.waitingThrottle and (self.state == "WAITING_LIST" or self.state == "PARSING") then
                scan.waitingThrottle = false
                RequestNextBrowsePage(scan.token)
            end
        elseif event == "ITEM_KEY_ITEM_INFO_RECEIVED" then
            HandleItemKeyItemInfoReceived(self, arg1)
        elseif event == "REPLICATE_ITEM_LIST_UPDATE" then
            if self.state == "WAITING_LIST" and self.activeScan and self.activeScan.mode == "REPLICATE" then
                ScheduleBeginParsing(self.scanToken)
            end
        elseif event == "AUCTION_ITEM_LIST_UPDATE" then
            if self.state == "WAITING_LIST" and self.activeScan and self.activeScan.mode == "CLASSIC_GETALL" then
                ScheduleBeginParsing(self.scanToken)
            end
        end
    end)
end

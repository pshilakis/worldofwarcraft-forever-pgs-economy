-- ============================================================================
-- PGS_Economy - Services/InventoryService.lua
-- Single Responsibility: WoW 16001 Secret-safe Bag (0-5) and cached Bank (6-14)
-- inventory scanner, liquid gold tracker, and character/account Net Worth
-- snapshot builder.
-- ============================================================================

local addonName, addonTable = ...
PGS_Economy = addonTable or PGS_Economy or {}

local Economy = PGS_Economy
local Config = Economy.Config

local InventoryService = {
    isBankOpen         = false,
    bagScanPending     = false,
    bankScanPending    = false,
    itemRetryPending   = false,
    itemRetryCount     = 0,
    pendingItemReloads = {},
}
Economy.InventoryService = InventoryService

-- ============================================================================
-- 1. Container & Character Metadata Helpers (WoW Forever 16001)
-- ============================================================================
local function GetActiveBagIDs()
    local ids = {}
    for _, bagID in ipairs(Config.Inventory.RegularBagIDs) do
        ids[#ids + 1] = bagID
    end
    if type(Enum) == "table" and type(Enum.BagIndex) == "table" and Enum.BagIndex.ReagentBag ~= nil then
        local reagentID = Economy:SafeNumber(Enum.BagIndex.ReagentBag, nil)
        if reagentID ~= nil then
            local exists = false
            for i = 1, #ids do
                if ids[i] == reagentID then
                    exists = true
                    break
                end
            end
            if not exists then
                ids[#ids + 1] = reagentID
            end
        end
    end
    return ids
end

local function SafeGetNumSlots(bagID)
    local fn = (type(C_Container) == "table" and type(C_Container.GetContainerNumSlots) == "function")
        and C_Container.GetContainerNumSlots
        or GetContainerNumSlots
    if type(fn) ~= "function" then
        return 0
    end
    local ok, num = pcall(fn, bagID)
    -- WHY: Guard GetContainerNumSlots with IsSecret before checking > 0 or looping over slots.
    if ok then
        local safeNum = Economy:SafeNumber(num, 0)
        if safeNum and safeNum > 0 then
            return math.floor(safeNum)
        end
    end
    return 0
end

local function SafeGetContainerItemInfo(bagID, slotID)
    if type(C_Container) == "table" and type(C_Container.GetContainerItemInfo) == "function" then
        local ok, info = pcall(C_Container.GetContainerItemInfo, bagID, slotID)
        -- WHY: Check IsSecret(info) before type/field reads in WoW 16001.
        if ok and not Economy:IsSecret(info) and type(info) == "table" then
            local iconTex = (not Economy:IsSecret(info.iconFileID)) and info.iconFileID or nil
            if iconTex ~= nil then
                local qty = Economy:SafeNumber(info.stackCount, 1) or 1
                local quality = Economy:SafeNumber(info.quality, nil)
                local itemID = Economy:SafeNumber(info.itemID, nil)
                local link = Economy:SafeString(info.hyperlink, nil)
                if not itemID and link then
                    itemID = tonumber(link:match("item:(%d+)"))
                end
                local isBound = nil
                -- WHY: Preserve strict tri-state (true / false / nil) on info.isBound so secret bind status never flips to false.
                if not Economy:IsSecret(info.isBound) and type(info.isBound) == "boolean" then
                    isBound = info.isBound
                end
                if itemID then
                    return true, itemID, math.max(1, math.floor(qty)), isBound, link, quality
                end
            end
        end
        return false, nil, 0, nil, nil, nil
    end

    if type(GetContainerItemInfo) == "function" then
        local ok, tex, qty, _, quality, _, _, link, _, _, itemID = pcall(GetContainerItemInfo, bagID, slotID)
        if ok and not Economy:IsSecret(tex) and tex ~= nil then
            local safeQty = Economy:SafeNumber(qty, 1) or 1
            local safeQuality = Economy:SafeNumber(quality, nil)
            local safeLink = Economy:SafeString(link, nil)
            local safeID = Economy:SafeNumber(itemID, nil)
            if not safeID and safeLink then
                safeID = tonumber(safeLink:match("item:(%d+)"))
            end
            if safeID then
                return true, safeID, math.max(1, math.floor(safeQty)), nil, safeLink, safeQuality
            end
        end
    end
    return false, nil, 0, nil, nil, nil
end

local function BuildAggregateKey(itemID, isBound)
    local bindCode = (isBound == true and "1") or (isBound == false and "0") or "u"
    return tostring(itemID) .. ":" .. bindCode
end

local function ScanContainerList(bagIDs, uncachedOut)
    local items = {}
    for _, bagID in ipairs(bagIDs) do
        local numSlots = SafeGetNumSlots(bagID)
        for slotID = 1, numSlots do
            local hasItem, itemID, qty, isBound, link, quality = SafeGetContainerItemInfo(bagID, slotID)
            if hasItem and itemID then
                local aggKey = BuildAggregateKey(itemID, isBound)
                local rec = items[aggKey]
                if not rec then
                    rec = {
                        itemID  = itemID,
                        count   = 0,
                        isBound = isBound,
                        link    = link,
                        quality = quality,
                    }
                    items[aggKey] = rec
                end
                rec.count = rec.count + qty
                if not rec.link and link then
                    rec.link = link
                end
                if rec.quality == nil and quality ~= nil then
                    rec.quality = quality
                end

                local meta = Economy.PriceService and Economy.PriceService:GetItemMetadata(itemID, link)
                if meta and not meta.cached and uncachedOut then
                    uncachedOut[itemID] = true
                end
            end
        end
    end
    return items
end

local function RequestMissingItemInfo(uncachedSet)
    if type(uncachedSet) ~= "table" then
        return
    end
    local reqFn = type(C_Item) == "table" and C_Item.RequestLoadItemDataByID or nil
    for itemID in pairs(uncachedSet) do
        InventoryService.pendingItemReloads[itemID] = true
        if type(reqFn) == "function" then
            pcall(reqFn, itemID)
        end
    end
end

function InventoryService:EnsureCurrentCharacterRecord()
    local db = Economy:GetDB()
    local charKey, charName, realmName = Economy:GetCharacterKey()
    local rec = db.characters[charKey]
    if type(rec) ~= "table" then
        rec = {
            gold         = 0,
            bags         = {},
            bank         = {},
            lastBagScan  = 0,
            lastBankScan = 0,
        }
        db.characters[charKey] = rec
    end
    rec.name = charName
    rec.realm = realmName

    if type(UnitClass) == "function" then
        local okC, _, classFile = pcall(UnitClass, "player")
        -- WHY: UnitClass can return Secret Values in 16001 restricted contexts; verify non-secret string.
        local safeClass = okC and Economy:SafeString(classFile, nil) or nil
        if safeClass and safeClass ~= "" then
            rec.classFile = safeClass
        end
    end
    if type(UnitFactionGroup) == "function" then
        local okF, faction = pcall(UnitFactionGroup, "player")
        local safeFaction = okF and Economy:SafeString(faction, nil) or nil
        if safeFaction and safeFaction ~= "" then
            rec.faction = safeFaction
        end
    end
    if type(rec.bags) ~= "table" then rec.bags = {} end
    if type(rec.bank) ~= "table" then rec.bank = {} end
    return charKey, rec
end

-- ============================================================================
-- 2. Gold, Bag, and Cached Bank Scanners
-- ============================================================================
function InventoryService:UpdateGold(silent)
    local _, rec = self:EnsureCurrentCharacterRecord()
    if type(GetMoney) ~= "function" then
        return false
    end
    local ok, copper = pcall(GetMoney)
    -- WHY: Guard GetMoney() with IsSecret so a restricted secret return never overwrites cached gold with 0.
    if ok then
        local safeGold = Economy:SafeNumber(copper, nil)
        if safeGold ~= nil and safeGold >= 0 then
            rec.gold = math.floor(safeGold)
            if not silent then
                Economy:FireCallback("INVENTORY_UPDATED")
            end
            return true
        end
    end
    return false
end

function InventoryService:ScanBags(silent)
    local _, rec = self:EnsureCurrentCharacterRecord()
    local uncached = {}
    rec.bags = ScanContainerList(GetActiveBagIDs(), uncached)
    local now = (type(time) == "function") and time() or 0
    rec.lastBagScan = Economy:SafeNumber(now, 0) or 0
    RequestMissingItemInfo(uncached)
    if not silent then
        Economy:FireCallback("INVENTORY_UPDATED")
    end
end

function InventoryService:ScanBank(silent)
    -- WHY: Only scan Bank containers when the bank session is actually open so cached bank items are never wiped in the open world.
    if not self.isBankOpen then
        return false
    end
    local _, rec = self:EnsureCurrentCharacterRecord()
    local uncached = {}
    rec.bank = ScanContainerList(Config.Inventory.BankBagIDs, uncached)
    local now = (type(time) == "function") and time() or 0
    rec.lastBankScan = Economy:SafeNumber(now, 0) or 0
    RequestMissingItemInfo(uncached)
    if not silent then
        Economy:FireCallback("INVENTORY_UPDATED")
    end
    return true
end

function InventoryService:ScanAllAvailable(silent)
    self:UpdateGold(true)
    self:ScanBags(true)
    if self.isBankOpen then
        self:ScanBank(true)
    end
    if not silent then
        Economy:FireCallback("INVENTORY_UPDATED")
    end
end

function InventoryService:ScheduleBagScan()
    if self.bagScanPending then
        return
    end
    self.bagScanPending = true
    if type(C_Timer) == "table" and type(C_Timer.After) == "function" then
        C_Timer.After(Config.Inventory.ScanDebounceSec, function()
            self.bagScanPending = false
            self:ScanBags()
        end)
    else
        self.bagScanPending = false
        self:ScanBags()
    end
end

function InventoryService:ScheduleBankScan()
    if not self.isBankOpen or self.bankScanPending then
        return
    end
    self.bankScanPending = true
    if type(C_Timer) == "table" and type(C_Timer.After) == "function" then
        C_Timer.After(Config.Inventory.ScanDebounceSec, function()
            self.bankScanPending = false
            self:ScanBank()
        end)
    else
        self.bankScanPending = false
        self:ScanBank()
    end
end

-- ============================================================================
-- 3. Net Worth & Actionable Audit Snapshot Builder
-- ============================================================================
local function GetParticipatingCharacters(scope, explicitCharKey)
    local db = Economy:GetDB()
    local activeKey, curRec = InventoryService:EnsureCurrentCharacterRecord()

    if scope ~= "account" then
        local targetKey = explicitCharKey or activeKey
        local targetRec = db.characters[targetKey] or curRec
        return { { key = targetKey, rec = targetRec } }, activeKey
    end

    local list = {}
    local curRealm = curRec.realm
    local curFaction = curRec.faction
    for key, rec in pairs(db.characters) do
        if type(rec) == "table" then
            local realmMatch = (not curRealm) or (rec.realm == curRealm)
            local factionMatch = (not curFaction) or (not rec.faction) or (rec.faction == curFaction)
            if realmMatch and factionMatch then
                list[#list + 1] = { key = key, rec = rec }
            end
        end
    end
    if #list == 0 then
        list[1] = { key = activeKey, rec = curRec }
    end
    table.sort(list, function(a, b) return a.key < b.key end)
    return list, activeKey
end

local function MatchesLocationFilter(entryLoc, selectedLoc)
    if selectedLoc == "both" then
        return true
    end
    return entryLoc == selectedLoc
end

function InventoryService:BuildValuationSnapshot(opts)
    opts = opts or {}
    local db = Economy:GetDB()
    local scope = opts.scope or db.settings.scope
    local locationFilter = opts.location or db.settings.location
    local verdictFilter = opts.filter or db.settings.filter
    local sortBy = opts.sortBy or db.settings.sortBy

    local charList, activeCharKey = GetParticipatingCharacters(scope, opts.charKey)
    local priceSvc = Economy.PriceService

    local totals = {
        liquidGold         = 0,
        bagsValue          = 0,
        bankValue          = 0,
        auctionableValue   = 0,
        vendorClutterValue = 0,
        totalNetWorth      = 0,
    }
    local counts = {
        all      = 0,
        auction  = 0,
        vendor   = 0,
        unpriced = 0,
    }
    local rows = {}
    local latestBankScan = 0

    local function ProcessContainerTable(containerTbl, locKey, charKey, charRec)
        if type(containerTbl) ~= "table" then
            return
        end
        for _, entry in pairs(containerTbl) do
            if type(entry) == "table" and entry.itemID then
                local eval = priceSvc:EvaluateItem(entry.link, entry.itemID, entry.count, entry.isBound)
                local quality = eval.quality ~= nil and eval.quality or entry.quality
                local isPoor = (quality == Config.Valuation.PoorQualityIndex)
                local isNonPoorSoulbound = (eval.verdict == "SOULBOUND") and not isPoor

                -- WHY: Exclude non-grey Soulbound gear/quest items from liquid Net Worth and clutter lists
                -- so equipped/banked BoP items never inflate gold totals or get flagged to vendor.
                if not isNonPoorSoulbound then
                    local itemValue = eval.effectiveTotal or 0
                    if locKey == "bags" then
                        totals.bagsValue = totals.bagsValue + itemValue
                    else
                        totals.bankValue = totals.bankValue + itemValue
                    end

                    -- Classify grey/poor vendorable items into actionable VENDOR clutter rather than UNPRICED.
                    local auditVerdict = eval.verdict
                    if (isPoor or eval.verdict == "SOULBOUND") and eval.vendorTotal > 0 and eval.verdict ~= "AUCTION" and eval.verdict ~= "STACK" then
                        auditVerdict = "VENDOR"
                    end

                    local isAuctionable = (auditVerdict == "AUCTION" or auditVerdict == "STACK")
                    if isAuctionable then
                        totals.auctionableValue = totals.auctionableValue + itemValue
                    elseif auditVerdict == "VENDOR" then
                        totals.vendorClutterValue = totals.vendorClutterValue + (eval.vendorTotal or 0)
                    end

                    if MatchesLocationFilter(locKey, locationFilter) then
                        counts.all = counts.all + 1
                        if isAuctionable then
                            counts.auction = counts.auction + 1
                        elseif auditVerdict == "VENDOR" then
                            counts.vendor = counts.vendor + 1
                        elseif auditVerdict == "NO_AH_DATA" then
                            counts.unpriced = counts.unpriced + 1
                        end

                        local passVerdict = (verdictFilter == "all")
                            or (verdictFilter == "auction" and isAuctionable)
                            or (verdictFilter == "vendor" and auditVerdict == "VENDOR")
                            or (verdictFilter == "unpriced" and auditVerdict == "NO_AH_DATA")

                        if passVerdict then
                            rows[#rows + 1] = {
                                itemID          = eval.itemID,
                                itemLink        = eval.itemLink or entry.link,
                                name            = eval.name or ("Item #" .. tostring(entry.itemID)),
                                quality         = quality,
                                icon            = eval.icon,
                                count           = eval.count,
                                location        = locKey,
                                charKey         = charKey,
                                charName        = charRec.name or charKey,
                                classFile       = charRec.classFile,
                                verdict         = auditVerdict,
                                vendorTotal     = eval.vendorTotal,
                                effectiveTotal  = eval.effectiveTotal,
                                deltaOverVendor = eval.deltaOverVendor,
                                marketUnit      = eval.marketUnit,
                                sourceName      = eval.sourceName,
                            }
                        end
                    end
                end
            end
        end
    end

    for i = 1, #charList do
        local c = charList[i]
        totals.liquidGold = totals.liquidGold + (Economy:SafeNumber(c.rec.gold, 0) or 0)
        local bScan = Economy:SafeNumber(c.rec.lastBankScan, 0) or 0
        if bScan > latestBankScan then
            latestBankScan = bScan
        end
        ProcessContainerTable(c.rec.bags, "bags", c.key, c.rec)
        ProcessContainerTable(c.rec.bank, "bank", c.key, c.rec)
    end

    totals.totalNetWorth = totals.liquidGold + totals.bagsValue + totals.bankValue

    table.sort(rows, function(a, b)
        if sortBy == "profit" then
            if a.deltaOverVendor ~= b.deltaOverVendor then
                return a.deltaOverVendor > b.deltaOverVendor
            end
            if a.effectiveTotal ~= b.effectiveTotal then
                return a.effectiveTotal > b.effectiveTotal
            end
        else
            if a.effectiveTotal ~= b.effectiveTotal then
                return a.effectiveTotal > b.effectiveTotal
            end
            if a.deltaOverVendor ~= b.deltaOverVendor then
                return a.deltaOverVendor > b.deltaOverVendor
            end
        end
        if a.itemID ~= b.itemID then
            return a.itemID < b.itemID
        end
        return (a.location or "") < (b.location or "")
    end)

    return {
        totals        = totals,
        counts        = counts,
        rows          = rows,
        charCount     = #charList,
        bankAgeText   = Economy:FormatRelativeAge(latestBankScan),
        activeCharKey = activeCharKey,
        scope         = scope,
        location      = locationFilter,
        filter        = verdictFilter,
        sortBy        = sortBy,
    }
end

-- ============================================================================
-- 4. Event Wiring
-- ============================================================================
function InventoryService:Init()
    if self.eventFrame then
        return
    end
    self:EnsureCurrentCharacterRecord()

    local frame = CreateFrame("Frame")
    self.eventFrame = frame
    frame:RegisterEvent("PLAYER_ENTERING_WORLD")
    frame:RegisterEvent("PLAYER_MONEY")
    frame:RegisterEvent("BAG_UPDATE_DELAYED")
    frame:RegisterEvent("GET_ITEM_INFO_RECEIVED")
    frame:RegisterEvent("BANKFRAME_OPENED")
    frame:RegisterEvent("BANKFRAME_CLOSED")
    frame:RegisterEvent("PLAYERBANKSLOTS_CHANGED")
    pcall(frame.RegisterEvent, frame, "PLAYERBANKBAGSLOTS_CHANGED")

    frame:SetScript("OnEvent", function(_, event, arg1, arg2)
        if event == "PLAYER_ENTERING_WORLD" then
            self:UpdateGold(true)
            self:ScheduleBagScan()
        elseif event == "PLAYER_MONEY" then
            self:UpdateGold(false)
        elseif event == "BAG_UPDATE_DELAYED" then
            self:ScheduleBagScan()
        elseif event == "BANKFRAME_OPENED" then
            self.isBankOpen = true
            self:ScheduleBankScan()
        elseif event == "BANKFRAME_CLOSED" then
            self.isBankOpen = false
        elseif event == "PLAYERBANKSLOTS_CHANGED" or event == "PLAYERBANKBAGSLOTS_CHANGED" then
            if self.isBankOpen then
                self:ScheduleBankScan()
            end
        elseif event == "GET_ITEM_INFO_RECEIVED" then
            local receivedID = Economy:SafeNumber(arg1, nil)
            local success = (not Economy:IsSecret(arg2)) and (arg2 == true)
            if receivedID and success and self.pendingItemReloads[receivedID] then
                self.pendingItemReloads[receivedID] = nil
                if not self.itemRetryPending and self.itemRetryCount < Config.Inventory.MaxItemInfoRetries then
                    self.itemRetryPending = true
                    self.itemRetryCount = self.itemRetryCount + 1
                    if type(C_Timer) == "table" and type(C_Timer.After) == "function" then
                        C_Timer.After(Config.Inventory.ItemInfoRetryDebounceSec, function()
                            self.itemRetryPending = false
                            Economy:FireCallback("INVENTORY_UPDATED")
                        end)
                    else
                        self.itemRetryPending = false
                        Economy:FireCallback("INVENTORY_UPDATED")
                    end
                end
            end
        end
    end)

    self:UpdateGold(true)
    self:ScanBags(true)
end

function InventoryService:GetOwnedQuantity(itemID)
    local safeID = Economy:SafeNumber(itemID, nil)
    if not safeID or safeID <= 0 then
        return 0
    end
    local _, rec = self:EnsureCurrentCharacterRecord()
    local total = 0
    local function SumContainer(tbl)
        if type(tbl) ~= "table" then
            return
        end
        for _, entry in pairs(tbl) do
            -- WHY: Guard entry.itemID and entry.count with SafeNumber before numeric equality/addition in WoW 16001.
            if type(entry) == "table" and Economy:SafeNumber(entry.itemID, nil) == safeID then
                local c = Economy:SafeNumber(entry.count, 0) or 0
                if c > 0 then
                    total = total + c
                end
            end
        end
    end
    SumContainer(rec.bags)
    SumContainer(rec.bank)
    return total
end

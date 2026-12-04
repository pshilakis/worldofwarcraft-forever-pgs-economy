-- ============================================================================
-- PGS_Economy - Services/PriceService.lua
-- Single Responsibility: Pluggable MarketProvider registry (LocalFeed, TSM,
-- Auctionator), Secret-Value safe item metadata lookup, and Vendor-vs-AH
-- appraisal math. Tier 2 hooks (GetMarketDepth, GetCandles) are exposed for
-- future terminal tabs without modifying consumers.
-- ============================================================================

local addonName, addonTable = ...
PGS_Economy = addonTable or PGS_Economy or {}

local Economy = PGS_Economy
local Config = Economy.Config

local PriceService = {}
Economy.PriceService = PriceService

local providers = {}
local providersInitialized = false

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
-- 2. Built-in Providers (LocalFeed -> TSM -> Auctionator)
-- ============================================================================
local function CreateLocalFeedProvider()
    return {
        id = "LocalFeed",
        name = "LocalFeed",
        priority = 10,
        IsAvailable = function()
            local snap = _G.PGS_Economy_MarketSnapshot
            return type(snap) == "table" and type(snap.items) == "table"
        end,
        GetItemPrice = function(_, itemID)
            local snap = _G.PGS_Economy_MarketSnapshot
            if type(snap) ~= "table" or type(snap.items) ~= "table" then
                return nil
            end
            local rec = snap.items[itemID]
            if type(rec) ~= "table" then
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
                updatedAt  = Economy:SafeNumber(snap.updatedAt, nil),
            }
        end,
        GetMarketDepth = function(_, itemID)
            local snap = _G.PGS_Economy_MarketSnapshot
            if type(snap) == "table" and type(snap.depth) == "table" then
                return snap.depth[itemID]
            end
            return nil
        end,
        GetCandles = function(_, itemID, bucket)
            local snap = _G.PGS_Economy_MarketSnapshot
            if type(snap) == "table" and type(snap.candles) == "table" then
                local itemCandles = snap.candles[itemID]
                if type(itemCandles) == "table" then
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
    self:RegisterProvider(CreateLocalFeedProvider())
    self:RegisterProvider(CreateTSMProvider())
    self:RegisterProvider(CreateAuctionatorProvider())
end

-- ============================================================================
-- 3. Public Provider Queries & Tier 2 Passthroughs
-- ============================================================================
function PriceService:GetProviderStatus()
    for i = 1, #providers do
        local p = providers[i]
        local okAvail, available = pcall(p.IsAvailable, p)
        if okAvail and not Economy:IsSecret(available) and available == true then
            if p.id == "LocalFeed" then
                local snap = _G.PGS_Economy_MarketSnapshot
                local age = (type(snap) == "table") and Economy:FormatRelativeAge(snap.updatedAt) or "unknown"
                return {
                    id        = "LocalFeed",
                    label     = "LocalFeed",
                    hasAHFeed = true,
                    detail    = "LocalFeed snapshot active (updated " .. age .. ")",
                    colorKey  = "StatusOnline",
                }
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
        detail    = "No AH feed loaded — install TSM Desktop App (AppHelper) or Auctionator for market prices.",
        colorKey  = "StatusOffline",
    }
end

function PriceService:GetRawPrice(itemID, itemLink)
    local safeID = Economy:SafeNumber(itemID, nil)
    if not safeID or safeID <= 0 then
        return nil
    end

    for i = 1, #providers do
        local p = providers[i]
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

function PriceService:GetCandles(itemID, bucket)
    local safeID = Economy:SafeNumber(itemID, nil)
    if not safeID then
        return nil
    end
    for i = 1, #providers do
        local p = providers[i]
        if type(p.GetCandles) == "function" then
            local okAvail, available = pcall(p.IsAvailable, p)
            if okAvail and not Economy:IsSecret(available) and available == true then
                local okC, candles = pcall(p.GetCandles, p, safeID, bucket)
                if okC and not Economy:IsSecret(candles) and candles ~= nil then
                    return candles
                end
            end
        end
    end
    return nil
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
        elseif maxStack > 1 and unitDelta > 0 and fullStackDelta >= minProfit then
            -- WHY: Stackable commodities (cloth, herbs, dust) hovered at x1 can net less than MinAuctionProfitCopper
            -- individually while clearing the profit threshold easily when banked/sold as a stack; classify as STACK instead of VENDOR.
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
    }
end

-- ============================================================================
-- PGS_Economy - UI/TooltipAppraisal.lua
-- Single Responsibility: Appends sectioned ECONOMY, WRIT TURN-IN, and
-- Shift-only MARKET DETAILS appraisal blocks to item tooltips safely under
-- WoW Forever 16001 Secret-Value and combat lockdown rules.
-- ============================================================================

local addonName, addonTable = ...
PGS_Economy = addonTable or PGS_Economy or {}

local Economy = PGS_Economy
local Config = Economy.Config

local TooltipAppraisal = {
    initialized = false,
}
Economy.TooltipAppraisal = TooltipAppraisal

local tipState = setmetatable({}, { __mode = "k" })
local isModifierRefreshing = false
local DIVIDER_KEYS = { "econDividerTex", "writDividerTex", "detailsDividerTex" }

local function GetState(tip)
    -- WHY: Check Economy:IsSecret(tip) BEFORE truthiness or using tip as a weak table key in WoW 16001.
    if Economy:IsSecret(tip) or not tip then
        return nil
    end
    local st = tipState[tip]
    if not st then
        st = {}
        tipState[tip] = st
    end
    return st
end

local function IsAllowedTooltip(tip)
    -- WHY: TooltipDataProcessor callbacks in WoW 16001 can pass secret or forbidden tooltip handles in combat/instances;
    -- check Economy:IsSecret(tip) BEFORE truthiness, type(), IsForbiddenFrame(), or tip:GetName().
    if Economy:IsSecret(tip) then
        return false
    end
    if not tip or (type(tip) ~= "table" and type(tip) ~= "userdata") or Economy:IsForbiddenFrame(tip) then
        return false
    end
    if type(tip.GetName) ~= "function" then
        return false
    end
    local okN, tipName = pcall(tip.GetName, tip)
    local safeName = nil
    if okN then
        safeName = Economy:SafeString(tipName, nil)
    end
    if not safeName then
        return false
    end
    return Config.Tooltip.AllowedTooltips[safeName] == true
end

local function TooltipAlreadyHasAppraisal(tip)
    if not tip or type(tip.GetName) ~= "function" or type(tip.NumLines) ~= "function" then
        return false
    end
    local okN, tipName = pcall(tip.GetName, tip)
    local safeName = okN and Economy:SafeString(tipName, nil) or nil
    if not safeName then
        return false
    end
    local okNum, numLines = pcall(tip.NumLines, tip)
    -- WHY: Tooltip:NumLines() can return a Secret Value in 16001 combat/instances; guard BEFORE loop bounds.
    local safeLines = okNum and Economy:SafeNumber(numLines, 0) or 0
    if safeLines > Config.Tooltip.MaxScanLines then
        safeLines = Config.Tooltip.MaxScanLines
    end
    local bestLabel = Economy:SafeString(Config.Tooltip.BestOptionLabel, nil)
    local econLabel = Economy:SafeString(Config.Tooltip.EconomySectionLabel, nil)
    local writLabel = Economy:SafeString(Config.Tooltip.WritSectionLabel, nil)
    local totalZeroLabel = Economy:SafeString(Config.Tooltip.TotalZeroOwnedLabel, nil)
    for i = 1, safeLines do
        local leftFS = _G[safeName .. "TextLeft" .. i]
        if leftFS and type(leftFS.GetText) == "function" then
            local okT, text = pcall(leftFS.GetText, leftFS)
            local safeText = okT and Economy:SafeString(text, nil) or nil
            if safeText and (safeText == econLabel or safeText == writLabel or safeText == totalZeroLabel or safeText == bestLabel) then
                return true
            end
        end
    end
    return false
end

local function TrackResizedFontString(st, fs, fontSize)
    -- WHY: Check Economy:IsSecret BEFORE truthiness, comparisons, or table indexing in WoW 16001.
    if Economy:IsSecret(st) or not st or Economy:IsSecret(fs) or not fs then
        return
    end
    local safeSize = Economy:SafeNumber(fontSize, nil)
    if safeSize == nil or safeSize == Config.Tooltip.BodyFontSize then
        return
    end
    local list = st.resizedFontStrings
    if not list then
        list = {}
        st.resizedFontStrings = list
    end
    for i = 1, #list do
        if list[i] == fs then
            return
        end
    end
    list[#list + 1] = fs
end

local function StyleTooltipLineFont(fs, fontSize, st)
    -- WHY: Check Economy:IsSecret(fs) BEFORE truthiness, type(), IsForbiddenFrame(), or SetFont() in WoW 16001.
    if Economy:IsSecret(fs) or not fs or (type(fs) ~= "table" and type(fs) ~= "userdata") or Economy:IsForbiddenFrame(fs) or type(fs.SetFont) ~= "function" then
        return
    end
    local theme = _G.PGS.Config.Theme
    local safeSize = Economy:SafeNumber(fontSize, nil)
    pcall(fs.SetFont, fs, theme.FontPath, safeSize or Config.Tooltip.BodyFontSize, "")
    if fs.SetShadowOffset then
        pcall(fs.SetShadowOffset, fs, 1, -1)
    end
    if fs.SetShadowColor then
        pcall(fs.SetShadowColor, fs, 0, 0, 0, 1)
    end
    TrackResizedFontString(st, fs, safeSize)
end

local function AppendSingleLineStyled(tip, safeTipName, text, r, g, b, fontSize)
    tip:AddLine(text, r, g, b)
    local okNum, numLines = pcall(tip.NumLines, tip)
    -- WHY: Guard NumLines() with SafeNumber before indexing _G tooltip FontStrings in WoW 16001.
    local safeIdx = okNum and Economy:SafeNumber(numLines, nil) or nil
    if safeTipName and safeIdx then
        local leftFS = _G[safeTipName .. "TextLeft" .. safeIdx]
        StyleTooltipLineFont(leftFS, fontSize, GetState(tip))
        return leftFS
    end
    return nil
end

local function AppendDoubleLineStyled(tip, safeTipName, leftText, rightText, lr, lg, lb, rr, rg, rb, fontSize)
    tip:AddDoubleLine(leftText, rightText, lr, lg, lb, rr, rg, rb)
    local okNum, numLines = pcall(tip.NumLines, tip)
    -- WHY: Guard NumLines() with SafeNumber before indexing _G tooltip FontStrings in WoW 16001.
    local safeIdx = okNum and Economy:SafeNumber(numLines, nil) or nil
    if safeTipName and safeIdx then
        local st = GetState(tip)
        local leftFS = _G[safeTipName .. "TextLeft" .. safeIdx]
        local rightFS = _G[safeTipName .. "TextRight" .. safeIdx]
        StyleTooltipLineFont(leftFS, fontSize, st)
        StyleTooltipLineFont(rightFS, fontSize, st)
        return leftFS, rightFS
    end
    return nil, nil
end

local function EnsureDividerTexture(tip, st, key)
    if not tip or not st or type(tip.CreateTexture) ~= "function" then
        return nil
    end
    local tex = st[key]
    if not tex then
        tex = tip:CreateTexture(nil, "ARTWORK")
        -- WHY: Store divider textures inside weak tipState[tip] and mark via UIKit:MarkOwned instead of writing keys onto Blizzard tooltip frames.
        if _G.PGS and _G.PGS.UIKit and _G.PGS.UIKit.MarkOwned then
            _G.PGS.UIKit:MarkOwned(tex)
        else
            tex.isPGS = true
        end
        st[key] = tex
    end
    local divColor = Config.Colors.DividerColor
    if _G.PGS and _G.PGS.UIKit and _G.PGS.UIKit.SetSolidColor then
        _G.PGS.UIKit:SetSolidColor(tex, divColor.r, divColor.g, divColor.b, divColor.a)
    elseif tex.SetColorTexture then
        tex:SetColorTexture(divColor.r, divColor.g, divColor.b, divColor.a)
    end
    local pxH = (_G.PGS and _G.PGS.UIKit and _G.PGS.UIKit.GetPixelSize)
        and _G.PGS.UIKit:GetPixelSize(1, tip)
        or 1
    tex:SetHeight(pxH)
    return tex
end

local function AppendSectionHeader(tip, safeTipName, st, dividerKey, titleText, r, g, b)
    -- Add a compact double-space row so leftFS/rightFS give exact row Y and tooltip text-column X bounds.
    local primary = Config.Colors.TextPrimary
    local spacerLeftFS, spacerRightFS = AppendDoubleLineStyled(
        tip, safeTipName,
        " ", " ",
        primary.r, primary.g, primary.b,
        primary.r, primary.g, primary.b,
        Config.Tooltip.SpacerFontSize
    )
    local tex = EnsureDividerTexture(tip, st, dividerKey)
    if tex and spacerLeftFS and spacerRightFS then
        local insetX = Config.Tooltip.DividerInsetX
        tex:ClearAllPoints()
        -- WHY: Anchor horizontally across Blizzard's spacerLeftFS..spacerRightFS row FontStrings so we never call tip:GetWidth()/GetTop() (which can return Secret numbers in 16001).
        tex:SetPoint("LEFT", spacerLeftFS, "LEFT", insetX, 0)
        tex:SetPoint("RIGHT", spacerRightFS, "RIGHT", -insetX, 0)
        tex:Show()
    elseif tex then
        tex:ClearAllPoints()
        tex:Hide()
    end
    return AppendSingleLineStyled(tip, safeTipName, titleText, r, g, b, Config.Tooltip.SectionFontSize)
end

local function FormatLatestScanText(eval)
    local ts = eval and eval.updatedAt or nil
    local sourceLabel = eval and Economy:SafeString(eval.sourceName, nil) or nil
    local ps = Economy.PriceService
    if not ts and ps and type(ps.GetLatestScanTimestamp) == "function" then
        ts = ps:GetLatestScanTimestamp()
    end
    if (not sourceLabel or sourceLabel == "") and ps and type(ps.GetProviderStatus) == "function" then
        local status = ps:GetProviderStatus()
        if type(status) == "table" then
            sourceLabel = Economy:SafeString(status.label, nil)
        end
    end
    if not sourceLabel or sourceLabel == "" then
        sourceLabel = Config.Tooltip.NoScanSourceText
    end
    local ageText = Economy:FormatRelativeAge(ts)
    return string.format("%s (%s)", ageText, sourceLabel)
end

local function SafeTooltipString(tipCfg, key, defaultVal)
    -- WHY: Guard Config.Tooltip string lookups with SafeString/IsSecret so missing keys during load order cannot error in string.format.
    if type(tipCfg) ~= "table" or key == nil then
        return defaultVal
    end
    return Economy:SafeString(tipCfg[key], nil) or defaultVal
end

local function BuildAppraisalLines(eval, ownedTotal, shiftHeld)
    local tipCfg = Config.Tooltip
    local colors = Config.Colors

    local vendorUnit = Economy:SafeNumber(eval.vendorUnit, 0) or 0
    local vendorTotal = Economy:SafeNumber(eval.vendorTotal, 0) or 0
    local marketUnit = Economy:SafeNumber(eval.marketUnit, nil)

    if eval.verdict == "SOULBOUND" and vendorTotal <= 0 then
        return nil
    end

    local sepHex = SafeTooltipString(tipCfg, "SeparatorHex", "|cff8f99a8")
    local noVendorText = SafeTooltipString(tipCfg, "NoVendorText", "Unsellable")
    local noAuctionText = SafeTooltipString(tipCfg, "NoAuctionText", "No AH data")
    local soulboundText = SafeTooltipString(tipCfg, "SoulboundText", "Soulbound")

    -- Row 1: Vendor (always single-item 1x price)
    local vendorLeft = SafeTooltipString(tipCfg, "VendorLabel", "Vendor:")
    local vendorRight = (vendorUnit > 0)
        and Economy:FormatMoney(vendorUnit)
        or (sepHex .. noVendorText .. "|r")

    -- Row 2: Auction (always single-item 1x price)
    local auctionLeft = SafeTooltipString(tipCfg, "AuctionLabel", "Auction:")
    local auctionRight
    if eval.verdict == "SOULBOUND" then
        auctionRight = sepHex .. soulboundText .. "|r"
    elseif marketUnit and marketUnit > 0 then
        auctionRight = Economy:FormatMoney(marketUnit)
    else
        auctionRight = sepHex .. noAuctionText .. "|r"
    end

    -- Row 3: Total owned inventory value (or 0 owned best-channel hint)
    local totalOwnedFmt = SafeTooltipString(tipCfg, "TotalOwnedLabelFmt", "Total (x%d):")
    local totalZeroLabel = SafeTooltipString(tipCfg, "TotalZeroOwnedLabel", "Total (0 owned):")
    local auctionTag = SafeTooltipString(tipCfg, "TotalAuctionTag", "(AH)")
    local vendorTag = SafeTooltipString(tipCfg, "TotalVendorTag", "(Vendor)")
    local zeroAuctionText = SafeTooltipString(tipCfg, "TotalZeroAuctionText", "-- (AH best)")
    local zeroVendorText = SafeTooltipString(tipCfg, "TotalZeroVendorText", "-- (Vendor best)")
    local zeroNoDataText = SafeTooltipString(tipCfg, "TotalZeroNoDataText", "--")

    local qty = math.max(0, math.floor(Economy:SafeNumber(ownedTotal, 0) or 0))
    local ahWins = (eval.verdict == "AUCTION" or eval.verdict == "STACK") and (marketUnit and marketUnit > 0)

    local totalLeft
    local totalRight
    -- WHY: All Row 3 channel tags ((AH), (Vendor), No AH data, and zero-owned hints) intentionally use
    -- uniform muted grey (Config.Colors.Soulbound) rather than varying by AUCTION/STACK/VENDOR/SOULBOUND verdict.
    local totalColor = colors.Soulbound
    local totalTagHex = Economy:ColorToHex(totalColor)
    if qty > 0 then
        totalLeft = string.format(totalOwnedFmt, qty)
        -- WHY: Economy:FormatMoney wraps each denomination numeral in its own |c...|r span (matching PGS_Bags),
        -- so wrap auctionTag/vendorTag with totalTagHex AFTER FormatMoney(...) so the tag renders in
        -- uniform muted grey while keeping gold/silver/copper numeral colors intact.
        if ahWins then
            totalRight = string.format("%s %s%s|r", Economy:FormatMoney(marketUnit * qty), totalTagHex, auctionTag)
        elseif eval.verdict == "SOULBOUND" or vendorUnit > 0 then
            totalRight = string.format("%s %s%s|r", Economy:FormatMoney(vendorUnit * qty), totalTagHex, vendorTag)
        else
            totalRight = string.format("%s%s|r", totalTagHex, noAuctionText)
        end
    else
        totalLeft = totalZeroLabel
        if ahWins then
            totalRight = string.format("%s%s|r", totalTagHex, zeroAuctionText)
        elseif eval.verdict == "SOULBOUND" or vendorUnit > 0 then
            totalRight = string.format("%s%s|r", totalTagHex, zeroVendorText)
        else
            totalRight = string.format("%s%s|r", totalTagHex, zeroNoDataText)
        end
    end

    local minBuyoutRight = nil
    local afterFeesRight = nil
    local latestScanRight = nil
    if shiftHeld then
        if eval.verdict ~= "SOULBOUND" and marketUnit and marketUnit > 0 then
            minBuyoutRight = Economy:FormatMoney(eval.minBuyoutUnit or marketUnit)
            if eval.netAHUnit then
                afterFeesRight = Economy:FormatMoney(eval.netAHUnit)
            end
        end
        latestScanRight = FormatLatestScanText(eval)
    end

    return {
        vendorLeft      = vendorLeft,
        vendorRight     = vendorRight,
        auctionLeft     = auctionLeft,
        auctionRight    = auctionRight,
        totalLeft       = totalLeft,
        totalRight      = totalRight,
        totalColor      = totalColor,
        minBuyoutRight  = minBuyoutRight,
        afterFeesRight  = afterFeesRight,
        latestScanRight = latestScanRight,
    }
end

local function ResolveSeparatorHex()
    local tipCfg = Config.Tooltip
    local colors = Config.Colors
    if type(tipCfg.SeparatorHex) == "string" then
        return tipCfg.SeparatorHex
    elseif type(colors.SeparatorHex) == "string" then
        return colors.SeparatorHex
    elseif type(colors.SeparatorHex) == "table" then
        return Economy:ColorToHex(colors.SeparatorHex)
    end
    return Economy:ColorToHex(colors.TextMuted)
end

local function DetectWritTierFromTooltip(tip, safeTipName)
    local writsCfg = Config.Writs
    if not tip or not safeTipName or type(writsCfg) ~= "table" or type(writsCfg.RepByTier) ~= "table" then
        return nil
    end
    if type(tip.NumLines) ~= "function" then
        return nil
    end
    local okNum, numLines = pcall(tip.NumLines, tip)
    -- WHY: Tooltip:NumLines() can return a Secret Value in 16001 combat/instances; guard BEFORE loop bounds.
    local safeLines = okNum and Economy:SafeNumber(numLines, 0) or 0
    local maxScan = math.min(5, safeLines, Config.Tooltip.MaxScanLines)
    for i = 2, maxScan do
        local leftFS = _G[safeTipName .. "TextLeft" .. i]
        if leftFS and type(leftFS.GetText) == "function" then
            local okT, text = pcall(leftFS.GetText, leftFS)
            -- WHY: FontString:GetText() can return a Secret String in WoW 16001 combat/instances; guard with SafeString before trimming or table lookup.
            local safeText = okT and Economy:SafeString(text, nil) or nil
            if safeText then
                local trimmed = safeText:match("^%s*(.-)%s*$")
                if trimmed ~= "" then
                    if writsCfg.RepByTier[trimmed] ~= nil then
                        return trimmed
                    end
                    local stripped = trimmed:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""):match("^%s*(.-)%s*$")
                    if stripped ~= "" and writsCfg.RepByTier[stripped] ~= nil then
                        return stripped
                    end
                end
            end
        end
    end
    return nil
end

local function BuildWritLines(writEval, shiftHeld)
    -- WHY: Guard writEval table with IsSecret before type() or field inspection in WoW 16001.
    if Economy:IsSecret(writEval) or type(writEval) ~= "table" then
        return nil
    end

    local tipCfg = Config.Tooltip
    local writsCfg = Config.Writs
    local colors = Config.Colors
    local sepHex = ResolveSeparatorHex()
    local sep = sepHex .. " / |r"

    local targetName = Economy:SafeString(writEval.targetName, nil) or "?"
    local qty = math.max(1, math.floor(Economy:SafeNumber(writEval.qty, 1) or 1))
    local qtyKnown = (not Economy:IsSecret(writEval.qtyKnown)) and (writEval.qtyKnown == true) or false
    local owned = math.max(0, math.floor(Economy:SafeNumber(writEval.ownedTurnIn, 0) or 0))

    local reqRight
    if qtyKnown then
        local ownedHex = (owned >= qty) and Economy:ColorToHex(colors.Auction) or sepHex
        reqRight = string.format("%dx %s %s(%d owned)|r", qty, targetName, ownedHex, owned)
    else
        local amberHex = Economy:ColorToHex(colors.Vendor)
        reqRight = string.format("%s %s%s|r", targetName, amberHex, tipCfg.WritQtyUnknownSuffix)
    end

    local turnInMarket = Economy:SafeNumber(writEval.turnInMarket, nil)
    local turnInTotal = Economy:SafeNumber(writEval.turnInTotal, nil)
    local turnInCostRight
    if not turnInMarket or turnInMarket <= 0 then
        turnInCostRight = sepHex .. tipCfg.NoAuctionText .. "|r"
    elseif not qtyKnown then
        turnInCostRight = Economy:FormatMoney(turnInMarket) .. " " .. sepHex .. tipCfg.WritPerUnitSuffix .. "|r"
    elseif qty > 1 then
        turnInCostRight = Economy:FormatMoney(turnInMarket) .. sep .. Economy:FormatMoney(turnInTotal or (turnInMarket * qty))
    else
        turnInCostRight = Economy:FormatMoney(turnInTotal or turnInMarket)
    end

    local totalCost = Economy:SafeNumber(writEval.totalCost, nil)
    local writCost = Economy:SafeNumber(writEval.writCost, 0) or 0
    local totalRight
    if totalCost ~= nil then
        totalRight = Economy:FormatMoney(totalCost)
    elseif turnInMarket and turnInMarket > 0 and not qtyKnown then
        local writPart = (writCost > 0) and Economy:FormatMoney(writCost) or Economy:FormatMoney(0)
        totalRight = writPart .. " " .. sepHex .. tipCfg.WritAcceptHintText .. "|r"
    else
        totalRight = sepHex .. tipCfg.NoAuctionText .. "|r"
    end

    local rep = Economy:SafeNumber(writEval.rep, nil)
    local costPer100Rep = Economy:SafeNumber(writEval.costPer100Rep, nil)
    local costPerRepRight = nil
    local costPerRepColor = colors.TextMuted
    if rep and rep > 0 then
        if costPer100Rep ~= nil then
            if costPer100Rep <= writsCfg.CheapRepCopperPer100 then
                costPerRepColor = colors.Auction
            elseif costPer100Rep <= writsCfg.MidRepCopperPer100 then
                costPerRepColor = colors.Vendor
            else
                costPerRepColor = colors.TextDanger
            end
            local repHex = Economy:ColorToHex(costPerRepColor)
            -- WHY: Economy:FormatMoney wraps each coin numeral in its own |c...|r span (matching PGS_Bags), so let
            -- FormatMoney render coin numerals in gold/silver/copper while repHex wraps (%d rep) directly.
            costPerRepRight = string.format("%s %s(%d rep)|r", Economy:FormatMoney(costPer100Rep), repHex, rep)
        elseif not qtyKnown then
            costPerRepRight = sepHex .. string.format("-- (%d rep · qty unknown)", rep) .. "|r"
        else
            costPerRepRight = sepHex .. string.format("-- (%d rep)", rep) .. "|r"
        end
    end

    local minAvgRight = nil
    local stockRight = nil
    local stockColor = colors.TextPrimary
    if shiftHeld then
        local rawMin = Economy:SafeNumber(writEval.turnInMinBuyout, nil)
        local rawHist = Economy:SafeNumber(writEval.turnInHistorical, nil)
        local validMin = (rawMin and rawMin > 0) and rawMin or nil
        local validHist = (rawHist and rawHist > 0) and rawHist or nil
        if validMin or validHist then
            local minStr = validMin and Economy:FormatMoney(validMin) or (sepHex .. "--|r")
            local histStr = validHist and Economy:FormatMoney(validHist) or (sepHex .. "--|r")
            minAvgRight = minStr .. sep .. histStr
        end

        local volume = Economy:SafeNumber(writEval.turnInVolume, nil)
        if volume ~= nil then
            stockRight = string.format("%d listed", volume)
            if volume <= writsCfg.LowStockThreshold then
                stockColor = colors.Vendor
            else
                stockColor = colors.TextPrimary
            end
        end
    end

    return {
        reqRight        = reqRight,
        turnInCostRight = turnInCostRight,
        totalRight      = totalRight,
        costPerRepRight = costPerRepRight,
        costPerRepColor = costPerRepColor,
        minAvgRight     = minAvgRight,
        stockRight      = stockRight,
        stockColor      = stockColor,
    }
end

local function SafeReadBagItemContext(bag, slot)
    if type(C_Container) == "table" and type(C_Container.GetContainerItemInfo) == "function" then
        local ok, info = pcall(C_Container.GetContainerItemInfo, bag, slot)
        -- WHY: Guard Secret Table returned by C_Container.GetContainerItemInfo before field reads in WoW 16001.
        if ok and not Economy:IsSecret(info) and type(info) == "table" then
            local count = Economy:SafeNumber(info.stackCount, 1) or 1
            local isBound = nil
            if not Economy:IsSecret(info.isBound) and type(info.isBound) == "boolean" then
                isBound = info.isBound
            end
            return math.max(1, math.floor(count)), isBound
        end
    elseif type(GetContainerItemInfo) == "function" then
        local ok, _, qty = pcall(GetContainerItemInfo, bag, slot)
        if ok then
            local safeQty = Economy:SafeNumber(qty, 1) or 1
            return math.max(1, math.floor(safeQty)), nil
        end
    end
    return 1, nil
end

local function GetLiveOwnedQuantity(itemID, itemLink)
    local safeID = Economy:SafeNumber(itemID, nil)
    local safeLink = Economy:SafeString(itemLink, nil)
    local getCountFn = (type(C_Item) == "table" and type(C_Item.GetItemCount) == "function" and C_Item.GetItemCount)
        or (type(GetItemCount) == "function" and GetItemCount)
        or nil

    local liveCount = 0
    local validID = (safeID and safeID > 0) and safeID or nil
    local queryArg = validID or ((safeLink and safeLink ~= "") and safeLink or nil)
    if getCountFn and queryArg ~= nil then
        local ok, rawCount = pcall(getCountFn, queryArg, true)
        -- WHY: Live GetItemCount(..., true) includes bags, Reagent Bag, and Blizzard's bank count even before
        -- InventoryService scans an unopened bank or debounced bag update; guard rawCount with SafeNumber/IsSecret
        -- BEFORE truthiness or math in WoW 16001.
        if ok then
            liveCount = Economy:SafeNumber(rawCount, 0) or 0
        end
    end

    local invCount = 0
    if validID and Economy.InventoryService and type(Economy.InventoryService.GetOwnedQuantity) == "function" then
        invCount = Economy:SafeNumber(Economy.InventoryService:GetOwnedQuantity(validID), 0) or 0
    end

    return math.max(0, math.floor(math.max(liveCount, invCount)))
end

local function AppendOrRefreshTooltip(tip)
    if not Config.Tooltip.Enabled or not IsAllowedTooltip(tip) then
        return
    end
    if type(tip.GetItem) ~= "function" then
        return
    end

    local okItem, _, rawLink = pcall(tip.GetItem, tip)
    -- WHY: Guard tip:GetItem() hyperlink with IsSecret before string parsing or evaluation.
    local itemLink = okItem and Economy:SafeString(rawLink, nil) or nil
    if not itemLink or itemLink == "" then
        return
    end

    local st = GetState(tip)
    local linkItemID = tonumber(itemLink:match("item:(%d+)"))
    local stackCount = 1
    local isBound = nil

    local hasExplicitContext = (st and st.explicitContext and st.explicitContext.itemID and st.explicitContext.itemID == linkItemID) and true or false
    local hasBagContext = (st and st.bagContext) and true or false
    local hasItemContext = hasExplicitContext or hasBagContext
    if hasExplicitContext then
        stackCount = st.explicitContext.count or 1
        isBound = st.explicitContext.isBound
    elseif hasBagContext then
        stackCount = st.bagContext.count or 1
        isBound = st.bagContext.isBound
    end

    local ownedTotal = GetLiveOwnedQuantity(linkItemID, itemLink)
    if hasItemContext then
        ownedTotal = math.max(ownedTotal, stackCount)
    end
    local evalQty = (ownedTotal > 0) and ownedTotal or stackCount

    local eval = Economy.PriceService and Economy.PriceService:EvaluateItem(itemLink, nil, evalQty, isBound)
    if not eval or not eval.itemID then
        return
    end
    if not linkItemID and eval.itemID then
        ownedTotal = GetLiveOwnedQuantity(eval.itemID, itemLink)
        if hasItemContext then
            ownedTotal = math.max(ownedTotal, stackCount)
        end
    end

    local okN, tipName = pcall(tip.GetName, tip)
    local safeTipName = okN and Economy:SafeString(tipName, nil) or nil

    local shiftHeld = (type(IsShiftKeyDown) == "function" and IsShiftKeyDown()) and true or false
    local lines = BuildAppraisalLines(eval, ownedTotal, shiftHeld)

    local writLines = nil
    local writsCfg = Config.Writs
    if type(writsCfg) == "table" and writsCfg.Enabled
        and Economy.PriceService and type(Economy.PriceService.EvaluateWrit) == "function"
    then
        -- WHY: Detect writ tier from Blizzard's original lines 2..5 BEFORE appending PGS_Economy lines.
        local detectedTier = DetectWritTierFromTooltip(tip, safeTipName)
        local writName = Economy:SafeString(eval.name, nil)
        if not writName and safeTipName then
            local line1 = _G[safeTipName .. "TextLeft1"]
            if line1 and type(line1.GetText) == "function" then
                local ok1, raw1 = pcall(line1.GetText, line1)
                -- WHY: Guard TextLeft1 GetText() with SafeString before reading writ name in WoW 16001.
                writName = ok1 and Economy:SafeString(raw1, nil) or nil
            end
        end
        local writEval = Economy.PriceService:EvaluateWrit(eval.itemID, writName, eval.marketUnit, detectedTier)
        if writEval then
            writLines = BuildWritLines(writEval, shiftHeld)
        end
    end

    -- If already injected for this tooltip pass (e.g., SetBagItem post-hook enriching stack count/bind state), update in place.
    if st and st.injected and st.itemID == eval.itemID then
        local tipCfg = Config.Tooltip
        if lines then
            if st.vendorLeftFS then pcall(st.vendorLeftFS.SetText, st.vendorLeftFS, lines.vendorLeft) end
            if st.vendorRightFS then pcall(st.vendorRightFS.SetText, st.vendorRightFS, lines.vendorRight) end
            if st.auctionLeftFS then pcall(st.auctionLeftFS.SetText, st.auctionLeftFS, lines.auctionLeft) end
            if st.auctionRightFS then pcall(st.auctionRightFS.SetText, st.auctionRightFS, lines.auctionRight) end
            if st.totalLeftFS then pcall(st.totalLeftFS.SetText, st.totalLeftFS, lines.totalLeft) end
            if st.totalRightFS then
                pcall(st.totalRightFS.SetText, st.totalRightFS, lines.totalRight)
                if lines.totalColor and st.totalRightFS.SetTextColor then
                    pcall(st.totalRightFS.SetTextColor, st.totalRightFS, lines.totalColor.r, lines.totalColor.g, lines.totalColor.b)
                end
            end
            if st.minBuyoutRightFS and lines.minBuyoutRight then
                pcall(st.minBuyoutRightFS.SetText, st.minBuyoutRightFS, lines.minBuyoutRight)
            end
            if st.afterFeesRightFS and lines.afterFeesRight then
                pcall(st.afterFeesRightFS.SetText, st.afterFeesRightFS, lines.afterFeesRight)
            end
            if st.latestScanRightFS and lines.latestScanRight then
                pcall(st.latestScanRightFS.SetText, st.latestScanRightFS, lines.latestScanRight)
            end
            if writLines then
                if st.writReqRightFS then pcall(st.writReqRightFS.SetText, st.writReqRightFS, writLines.reqRight) end
                if st.writTurnInRightFS then pcall(st.writTurnInRightFS.SetText, st.writTurnInRightFS, writLines.turnInCostRight) end
                if st.writTotalRightFS then pcall(st.writTotalRightFS.SetText, st.writTotalRightFS, writLines.totalRight) end
                if st.writRepRightFS and writLines.costPerRepRight then
                    pcall(st.writRepRightFS.SetText, st.writRepRightFS, writLines.costPerRepRight)
                    if writLines.costPerRepColor and st.writRepRightFS.SetTextColor then
                        pcall(st.writRepRightFS.SetTextColor, st.writRepRightFS, writLines.costPerRepColor.r, writLines.costPerRepColor.g, writLines.costPerRepColor.b)
                    end
                end
                if st.writMinAvgRightFS and writLines.minAvgRight then
                    pcall(st.writMinAvgRightFS.SetText, st.writMinAvgRightFS, writLines.minAvgRight)
                end
                if st.writStockRightFS and writLines.stockRight then
                    pcall(st.writStockRightFS.SetText, st.writStockRightFS, writLines.stockRight)
                    if writLines.stockColor and st.writStockRightFS.SetTextColor then
                        pcall(st.writStockRightFS.SetTextColor, st.writStockRightFS, writLines.stockColor.r, writLines.stockColor.g, writLines.stockColor.b)
                    end
                end
            end
        else
            if st.auctionRightFS then pcall(st.auctionRightFS.SetText, st.auctionRightFS, tipCfg.SeparatorHex .. tipCfg.SoulboundText .. "|r") end
            if st.totalRightFS then pcall(st.totalRightFS.SetText, st.totalRightFS, tipCfg.SeparatorHex .. tipCfg.NoVendorText .. "|r") end
            if st.minBuyoutRightFS then pcall(st.minBuyoutRightFS.SetText, st.minBuyoutRightFS, tipCfg.SeparatorHex .. tipCfg.NotApplicableText .. "|r") end
            if st.afterFeesRightFS then pcall(st.afterFeesRightFS.SetText, st.afterFeesRightFS, tipCfg.SeparatorHex .. tipCfg.NotApplicableText .. "|r") end
        end
        st.renderedShiftHeld = shiftHeld
        if not (InCombatLockdown and InCombatLockdown()) then
            pcall(tip.Show, tip)
        end
        return
    end

    if not lines or TooltipAlreadyHasAppraisal(tip) then
        return
    end

    local muted = Config.Colors.TextMuted
    local primary = Config.Colors.TextPrimary
    local cyan = _G.PGS.Config.Theme.Accents.Cyan
    local tipCfg = Config.Tooltip

    if st then
        st.injected = true
        st.itemID = eval.itemID
        st.renderedShiftHeld = shiftHeld
        st.vendorLeftFS = nil
        st.vendorRightFS = nil
        st.auctionLeftFS = nil
        st.auctionRightFS = nil
        st.minBuyoutRightFS = nil
        st.afterFeesRightFS = nil
        st.latestScanRightFS = nil
        st.totalLeftFS = nil
        st.totalRightFS = nil
        st.writReqRightFS = nil
        st.writTurnInRightFS = nil
        st.writTotalRightFS = nil
        st.writRepRightFS = nil
        st.writMinAvgRightFS = nil
        st.writStockRightFS = nil
    end

    -- Section 1: ECONOMY
    AppendSectionHeader(tip, safeTipName, st, "econDividerTex", tipCfg.EconomySectionLabel, cyan.r, cyan.g, cyan.b)

    local vLeft, vRight = AppendDoubleLineStyled(
        tip, safeTipName,
        lines.vendorLeft, lines.vendorRight,
        muted.r, muted.g, muted.b,
        primary.r, primary.g, primary.b
    )
    local aLeft, aRight = AppendDoubleLineStyled(
        tip, safeTipName,
        lines.auctionLeft, lines.auctionRight,
        muted.r, muted.g, muted.b,
        primary.r, primary.g, primary.b
    )
    local bLeft, bRight = AppendDoubleLineStyled(
        tip, safeTipName,
        lines.totalLeft, lines.totalRight,
        muted.r, muted.g, muted.b,
        lines.totalColor.r, lines.totalColor.g, lines.totalColor.b
    )

    -- Section 2: WRIT TURN-IN (for recognized Craft/Trade Writs)
    local wReqRight = nil
    local wTurnInRight = nil
    local wTotalRight = nil
    local wRepRight = nil
    if writLines then
        local vendorCol = Config.Colors.Vendor
        AppendSectionHeader(tip, safeTipName, st, "writDividerTex", tipCfg.WritSectionLabel, vendorCol.r, vendorCol.g, vendorCol.b)
        _, wReqRight = AppendDoubleLineStyled(
            tip, safeTipName,
            tipCfg.WritRequiresLabel, writLines.reqRight,
            muted.r, muted.g, muted.b,
            primary.r, primary.g, primary.b
        )
        _, wTurnInRight = AppendDoubleLineStyled(
            tip, safeTipName,
            tipCfg.WritTurnInCostLabel, writLines.turnInCostRight,
            muted.r, muted.g, muted.b,
            primary.r, primary.g, primary.b
        )
        _, wTotalRight = AppendDoubleLineStyled(
            tip, safeTipName,
            tipCfg.WritTotalCostLabel, writLines.totalRight,
            muted.r, muted.g, muted.b,
            primary.r, primary.g, primary.b
        )
        if writLines.costPerRepRight then
            local repCol = writLines.costPerRepColor or muted
            _, wRepRight = AppendDoubleLineStyled(
                tip, safeTipName,
                tipCfg.WritCostPerRepLabel, writLines.costPerRepRight,
                muted.r, muted.g, muted.b,
                repCol.r, repCol.g, repCol.b
            )
        end
    end

    -- Section 3: MARKET DETAILS (Shift-held only)
    local wMinAvgRight = nil
    local wStockRight = nil
    local mRight = nil
    local fRight = nil
    local sRight = nil
    if shiftHeld and lines.latestScanRight then
        AppendSectionHeader(tip, safeTipName, st, "detailsDividerTex", tipCfg.MarketDetailsLabel, muted.r, muted.g, muted.b)
        if writLines and writLines.minAvgRight then
            _, wMinAvgRight = AppendDoubleLineStyled(
                tip, safeTipName,
                tipCfg.WritMinAvgLabel, writLines.minAvgRight,
                muted.r, muted.g, muted.b,
                primary.r, primary.g, primary.b
            )
        end
        if writLines and writLines.stockRight then
            local stockCol = writLines.stockColor or primary
            _, wStockRight = AppendDoubleLineStyled(
                tip, safeTipName,
                tipCfg.WritStockLabel, writLines.stockRight,
                muted.r, muted.g, muted.b,
                stockCol.r, stockCol.g, stockCol.b
            )
        end
        if lines.minBuyoutRight then
            _, mRight = AppendDoubleLineStyled(
                tip, safeTipName,
                tipCfg.MinBuyoutLabel, lines.minBuyoutRight,
                muted.r, muted.g, muted.b,
                muted.r, muted.g, muted.b
            )
        end
        if lines.afterFeesRight then
            _, fRight = AppendDoubleLineStyled(
                tip, safeTipName,
                tipCfg.AfterFeesLabel, lines.afterFeesRight,
                muted.r, muted.g, muted.b,
                muted.r, muted.g, muted.b
            )
        end
        _, sRight = AppendDoubleLineStyled(
            tip, safeTipName,
            tipCfg.LatestScanLabel, lines.latestScanRight,
            muted.r, muted.g, muted.b,
            primary.r, primary.g, primary.b
        )
    end

    if st then
        st.vendorLeftFS = vLeft
        st.vendorRightFS = vRight
        st.auctionLeftFS = aLeft
        st.auctionRightFS = aRight
        st.minBuyoutRightFS = mRight
        st.afterFeesRightFS = fRight
        st.latestScanRightFS = sRight
        st.totalLeftFS = bLeft
        st.totalRightFS = bRight
        st.writReqRightFS = wReqRight
        st.writTurnInRightFS = wTurnInRight
        st.writTotalRightFS = wTotalRight
        st.writRepRightFS = wRepRight
        st.writMinAvgRightFS = wMinAvgRight
        st.writStockRightFS = wStockRight
    end

    -- WHY: Never call tip:Show() from addon code during InCombatLockdown() so GameTooltip sizing is never tainted in combat.
    if not (InCombatLockdown and InCombatLockdown()) then
        pcall(tip.Show, tip)
    end
end

local function ClearLineRefs(tst)
    if Economy:IsSecret(tst) or not tst then
        return
    end
    tst.injected = false
    tst.itemID = nil
    tst.renderedShiftHeld = nil
    tst.bagContext = nil
    tst.vendorLeftFS = nil
    tst.vendorRightFS = nil
    tst.auctionLeftFS = nil
    tst.auctionRightFS = nil
    tst.minBuyoutRightFS = nil
    tst.afterFeesRightFS = nil
    tst.latestScanRightFS = nil
    tst.totalLeftFS = nil
    tst.totalRightFS = nil
    tst.writReqRightFS = nil
    tst.writTurnInRightFS = nil
    tst.writTotalRightFS = nil
    tst.writRepRightFS = nil
    tst.writMinAvgRightFS = nil
    tst.writStockRightFS = nil
    -- WHY: Blizzard reuses pooled GameTooltipTextLeft1..N / TextRight1..N FontStrings across all tooltips
    -- and Quest Log tooltips append lines via raw AddLine() after SetText() fires OnShow, so leaving
    -- 5pt divider spacers (or 10pt section headers) un-restored caused quest objective lines to render in tiny 5pt font.
    local resized = tst.resizedFontStrings
    if not Economy:IsSecret(resized) and type(resized) == "table" then
        local defaultFontObj = _G.GameTooltipText
        local hasDefaultFontObj = (not Economy:IsSecret(defaultFontObj)) and (defaultFontObj ~= nil)
        for i = 1, #resized do
            local fs = resized[i]
            if not Economy:IsSecret(fs) and fs and (type(fs) == "table" or type(fs) == "userdata") and not Economy:IsForbiddenFrame(fs) then
                if hasDefaultFontObj and type(fs.SetFontObject) == "function" then
                    pcall(fs.SetFontObject, fs, defaultFontObj)
                end
                StyleTooltipLineFont(fs, Config.Tooltip.BodyFontSize)
            end
        end
    end
    tst.resizedFontStrings = nil
    for i = 1, #DIVIDER_KEYS do
        local tex = tst[DIVIDER_KEYS[i]]
        if tex then
            if tex.ClearAllPoints then
                tex:ClearAllPoints()
            end
            if tex.Hide then
                tex:Hide()
            end
        end
    end
end

local function HookTooltipLifecycle(tip)
    if not tip then
        return
    end
    local st = GetState(tip)
    if st.hooksInstalled then
        return
    end
    st.hooksInstalled = true

    if tip.HasScript and tip:HasScript("OnTooltipCleared") then
        tip:HookScript("OnTooltipCleared", function(selfTip)
            local tst = GetState(selfTip)
            if tst then
                -- WHY: GameTooltip:SetHyperlink fires OnTooltipCleared internally before building lines,
                -- so explicitContext (set by TerminalWindow row OnEnter) must survive until OnHide or ClearExplicitContext.
                ClearLineRefs(tst)
            end
        end)
    end
    if tip.HasScript and tip:HasScript("OnHide") then
        tip:HookScript("OnHide", function(selfTip)
            local tst = GetState(selfTip)
            if tst then
                ClearLineRefs(tst)
                tst.explicitContext = nil
            end
        end)
    end
end

function TooltipAppraisal:SetExplicitContext(tip, itemID, count, isBound)
    if not tip then
        return
    end
    local st = GetState(tip)
    if st then
        local safeID = Economy:SafeNumber(itemID, nil)
        local safeCount = math.max(1, math.floor(Economy:SafeNumber(count, 1) or 1))
        st.bagContext = nil
        st.explicitContext = safeID and { itemID = safeID, count = safeCount, isBound = isBound } or nil
    end
end

function TooltipAppraisal:ClearExplicitContext(tip)
    if not tip then
        return
    end
    local st = GetState(tip)
    if st then
        st.explicitContext = nil
    end
end

function TooltipAppraisal:RefreshTooltip(tip)
    AppendOrRefreshTooltip(tip)
end

local function RefreshTooltipForShift(tip, shiftHeld)
    if not Config.Tooltip.Enabled or not IsAllowedTooltip(tip) then
        return
    end
    -- WHY: Never call SetBagItem, owner.UpdateTooltip, SetHyperlink, or Show during combat lockdown (16001 taint guard).
    if InCombatLockdown and InCombatLockdown() then
        return
    end
    if type(tip.IsShown) ~= "function" or not tip:IsShown() or type(tip.GetItem) ~= "function" then
        return
    end

    local st = GetState(tip)
    if not st or not st.injected or st.renderedShiftHeld == shiftHeld then
        return
    end

    local okItem, _, rawLink = pcall(tip.GetItem, tip)
    -- WHY: Guard tip:GetItem() hyperlink with IsSecret before string emptiness checks in WoW 16001.
    local itemLink = okItem and Economy:SafeString(rawLink, nil) or nil
    if not itemLink or itemLink == "" then
        return
    end

    if st.bagContext and st.bagContext.bag ~= nil and st.bagContext.slot ~= nil and type(tip.SetBagItem) == "function" then
        -- Snapshot bag/slot before SetBagItem triggers OnTooltipCleared and clears st.bagContext.
        local bag, slot = st.bagContext.bag, st.bagContext.slot
        -- WHY: Call SetBagItem on GameTooltip rather than invoking methods on secure ContainerFrameItemButton slots;
        -- re-invoke GameTooltip_ShowCompareItem when Shift is held so gear comparison tooltips do not blink away on clear.
        pcall(tip.SetBagItem, tip, bag, slot)
        if shiftHeld and tip == _G.GameTooltip and type(_G.GameTooltip_ShowCompareItem) == "function" then
            pcall(_G.GameTooltip_ShowCompareItem, tip)
        end
        return
    end

    if type(tip.GetOwner) == "function" then
        local okOwn, owner = pcall(tip.GetOwner, tip)
        -- WHY: Guard GetOwner() with IsSecret and IsForbiddenFrame before reading UpdateTooltip in WoW 16001.
        if okOwn and owner and not Economy:IsSecret(owner) and not Economy:IsForbiddenFrame(owner)
            and type(owner.UpdateTooltip) == "function"
        then
            pcall(owner.UpdateTooltip, owner)
            return
        end
    end

    if type(tip.SetHyperlink) == "function" then
        pcall(tip.SetHyperlink, tip, itemLink)
        pcall(tip.Show, tip)
    end
end

function TooltipAppraisal:Init()
    if self.initialized then
        return
    end
    self.initialized = true

    HookTooltipLifecycle(_G.GameTooltip)
    HookTooltipLifecycle(_G.ItemRefTooltip)

    if type(CreateFrame) == "function" then
        local modFrame = CreateFrame("Frame")
        if _G.PGS and _G.PGS.UIKit and _G.PGS.UIKit.MarkOwned then
            _G.PGS.UIKit:MarkOwned(modFrame)
        end
        modFrame:RegisterEvent("MODIFIER_STATE_CHANGED")
        modFrame:SetScript("OnEvent", function(_, _, key)
            -- WHY: Check Economy:IsSecret(key) BEFORE string comparison on MODIFIER_STATE_CHANGED args in WoW 16001.
            if Economy:IsSecret(key) or (key ~= "LSHIFT" and key ~= "RSHIFT") then
                return
            end
            if isModifierRefreshing then
                return
            end
            isModifierRefreshing = true
            local shiftHeld = (type(IsShiftKeyDown) == "function" and IsShiftKeyDown()) and true or false
            pcall(RefreshTooltipForShift, _G.GameTooltip, shiftHeld)
            pcall(RefreshTooltipForShift, _G.ItemRefTooltip, shiftHeld)
            isModifierRefreshing = false
        end)
        self.modifierFrame = modFrame
    end

    if _G.GameTooltip and type(_G.GameTooltip.SetBagItem) == "function" then
        hooksecurefunc(_G.GameTooltip, "SetBagItem", function(tip, bag, slot)
            if not IsAllowedTooltip(tip) then
                return
            end
            -- WHY: Check IsSecret on bag and slot hook arguments BEFORE type() or container API calls in WoW 16001.
            local safeBag = Economy:SafeNumber(bag, nil)
            local safeSlot = Economy:SafeNumber(slot, nil)
            if not safeBag or not safeSlot then
                return
            end
            local count, isBound = SafeReadBagItemContext(safeBag, safeSlot)
            local st = GetState(tip)
            if st then
                st.bagContext = { bag = safeBag, slot = safeSlot, count = count, isBound = isBound }
            end
            AppendOrRefreshTooltip(tip)
        end)
    end

    if type(TooltipDataProcessor) == "table"
        and type(TooltipDataProcessor.AddLinePreCall) == "function"
        and type(Enum) == "table"
        and type(Enum.TooltipDataLineType) == "table"
        and Enum.TooltipDataLineType.SellPrice ~= nil
    then
        TooltipDataProcessor.AddLinePreCall(Enum.TooltipDataLineType.SellPrice, function(tooltip)
            -- WHY: 1) Skipping Blizzard's Enum.TooltipDataLineType.SellPrice line cleanly consolidates
            -- vendor pricing into the ECONOMY section without leaving an empty gap.
            -- 2) Never reading/mutating lineData and returning false during InCombatLockdown() avoids
            -- WoW 16001 Secret Value arithmetic / tooltip money-frame taint in combat and lets
            -- Config.Tooltip.HideNativeSellPrice act as a 1-line kill switch.
            if not Config or type(Config.Tooltip) ~= "table" or not Config.Tooltip.Enabled or Config.Tooltip.HideNativeSellPrice ~= true then
                return false
            end
            if InCombatLockdown and InCombatLockdown() then
                return false
            end
            if not IsAllowedTooltip(tooltip) then
                return false
            end
            return true
        end)
    end

    if type(TooltipDataProcessor) == "table"
        and type(TooltipDataProcessor.AddTooltipPostCall) == "function"
        and type(Enum) == "table"
        and type(Enum.TooltipDataType) == "table"
        and Enum.TooltipDataType.Item ~= nil
    then
        TooltipDataProcessor.AddTooltipPostCall(Enum.TooltipDataType.Item, function(tooltip)
            AppendOrRefreshTooltip(tooltip)
        end)
    elseif _G.GameTooltip and _G.GameTooltip.HasScript and _G.GameTooltip:HasScript("OnTooltipSetItem") then
        _G.GameTooltip:HookScript("OnTooltipSetItem", AppendOrRefreshTooltip)
        if _G.ItemRefTooltip and _G.ItemRefTooltip.HasScript and _G.ItemRefTooltip:HasScript("OnTooltipSetItem") then
            _G.ItemRefTooltip:HookScript("OnTooltipSetItem", AppendOrRefreshTooltip)
        end
    end
end

-- ============================================================================
-- PGS_Economy - UI/TooltipAppraisal.lua
-- Single Responsibility: Appends compact AH Market & Vendor-vs-AH Appraisal
-- verdict lines to item tooltips (GameTooltip & ItemRefTooltip) safely under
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

local function GetState(tip)
    if not tip then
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
    if not tip or Economy:IsForbiddenFrame(tip) then
        return false
    end
    if type(tip.GetName) ~= "function" then
        return false
    end
    local okN, tipName = pcall(tip.GetName, tip)
    local safeName = okN and Economy:SafeString(tipName, nil) or nil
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
    local targetLabel = Config.Tooltip.AppraisalLabel
    for i = 1, safeLines do
        local leftFS = _G[safeName .. "TextLeft" .. i]
        if leftFS and type(leftFS.GetText) == "function" then
            local okT, text = pcall(leftFS.GetText, leftFS)
            local safeText = okT and Economy:SafeString(text, nil) or nil
            if safeText == targetLabel then
                return true
            end
        end
    end
    return false
end

local function StyleTooltipLineFont(fs)
    if not fs or type(fs.SetFont) ~= "function" then
        return
    end
    local theme = _G.PGS.Config.Theme
    pcall(fs.SetFont, fs, theme.FontPath, Config.Tooltip.BodyFontSize, "")
    if fs.SetShadowOffset then
        pcall(fs.SetShadowOffset, fs, 1, -1)
    end
    if fs.SetShadowColor then
        pcall(fs.SetShadowColor, fs, 0, 0, 0, 1)
    end
end

local function BuildAppraisalText(eval)
    local colors = Config.Colors
    local count = eval.count or 1

    local marketRight = nil
    if eval.marketUnit and eval.marketUnit > 0 then
        marketRight = Economy:FormatMoney(eval.marketUnit)
        if count > 1 then
            marketRight = marketRight .. " |cff9aa4b2(x" .. tostring(count) .. ":|r " .. Economy:FormatMoney(eval.marketUnit * count) .. "|cff9aa4b2)|r"
        end
        if eval.minBuyoutUnit and eval.minBuyoutUnit > 0 and eval.minBuyoutUnit ~= eval.marketUnit then
            marketRight = marketRight .. "  |cff9aa4b2Min:|r " .. Economy:FormatMoney(eval.minBuyoutUnit)
        end
    end

    local appraisalRight = nil
    local appraisalColor = colors.NoData

    if eval.verdict == "AUCTION" then
        appraisalColor = colors.Auction
        local hex = Economy:ColorToHex(colors.Auction)
        local deltaText = Economy:FormatSignedMoney(eval.deltaOverVendor)
        appraisalRight = string.format("%s[AUCTION]|r %s%s vs vendor|r", hex, hex, deltaText)
    elseif eval.verdict == "STACK" then
        appraisalColor = colors.StackKeep
        local hex = Economy:ColorToHex(colors.StackKeep)
        if count > 1 then
            local deltaText = Economy:FormatSignedMoney(eval.deltaOverVendor)
            appraisalRight = string.format("%s[STACK / AH]|r %s%s vs vendor|r", hex, hex, deltaText)
        else
            local unitDeltaText = Economy:FormatSignedMoney(eval.unitDelta)
            appraisalRight = string.format("%s[STACK / AH]|r %s%s ea (x%d stack)|r", hex, hex, unitDeltaText, eval.maxStack or 1)
        end
    elseif eval.verdict == "VENDOR" then
        appraisalColor = colors.Vendor
        local hex = Economy:ColorToHex(colors.Vendor)
        local vendorText = eval.vendorTotal > 0 and (" (" .. Economy:FormatMoney(eval.vendorTotal) .. ")") or ""
        appraisalRight = string.format("%s[VENDOR IT]|r%s", hex, vendorText)
    elseif eval.verdict == "SOULBOUND" then
        -- Skip noisy lines on unsellable soulbound/quest items with 0 vendor value.
        if (eval.vendorTotal or 0) <= 0 then
            return nil, nil, nil
        end
        appraisalColor = colors.Soulbound
        local hex = Economy:ColorToHex(colors.Soulbound)
        appraisalRight = string.format("%s[SOULBOUND]|r (%s)", hex, Economy:FormatMoney(eval.vendorTotal))
    else
        if eval.isPoorQuality and (eval.vendorTotal or 0) > 0 then
            appraisalColor = colors.Vendor
            local hex = Economy:ColorToHex(colors.Vendor)
            appraisalRight = string.format("%s[VENDOR IT]|r (%s)", hex, Economy:FormatMoney(eval.vendorTotal))
        else
            appraisalColor = colors.NoData
            local hex = Economy:ColorToHex(colors.NoData)
            local vendorSuffix = (eval.vendorTotal or 0) > 0 and (" (Vendor: " .. Economy:FormatMoney(eval.vendorTotal) .. ")") or ""
            appraisalRight = string.format("%s[NO AH DATA]|r%s", hex, vendorSuffix)
        end
    end

    return marketRight, appraisalRight, appraisalColor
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

    if st and st.explicitContext and st.explicitContext.itemID and st.explicitContext.itemID == linkItemID then
        stackCount = st.explicitContext.count or 1
        isBound = st.explicitContext.isBound
    elseif st and st.bagContext then
        stackCount = st.bagContext.count or 1
        isBound = st.bagContext.isBound
    end

    local eval = Economy.PriceService and Economy.PriceService:EvaluateItem(itemLink, nil, stackCount, isBound)
    if not eval or not eval.itemID then
        return
    end

    local marketRight, appraisalRight, appraisalColor = BuildAppraisalText(eval)
    if not appraisalRight then
        return
    end

    -- If already injected for this tooltip pass (e.g., SetBagItem post-hook enriching stack count/bind state), update in place.
    if st and st.injected and st.itemID == eval.itemID then
        if st.marketRightFS then
            if marketRight then
                pcall(st.marketRightFS.SetText, st.marketRightFS, marketRight)
            elseif eval.verdict == "SOULBOUND" then
                pcall(st.marketRightFS.SetText, st.marketRightFS, "|cff8f96a3Soulbound|r")
            end
        end
        if st.appraisalRightFS then
            pcall(st.appraisalRightFS.SetText, st.appraisalRightFS, appraisalRight)
            if not (InCombatLockdown and InCombatLockdown()) then
                pcall(tip.Show, tip)
            end
        end
        return
    end

    if TooltipAlreadyHasAppraisal(tip) then
        return
    end

    local okN, tipName = pcall(tip.GetName, tip)
    local safeTipName = okN and Economy:SafeString(tipName, nil) or nil
    local muted = Config.Colors.TextMuted

    if st then
        st.injected = true
        st.itemID = eval.itemID
        st.marketRightFS = nil
        st.appraisalRightFS = nil
    end

    if marketRight then
        tip:AddDoubleLine(
            Config.Tooltip.MarketLabel,
            marketRight,
            muted.r, muted.g, muted.b,
            1, 1, 1
        )
        local okNum, numLines = pcall(tip.NumLines, tip)
        local safeIdx = okNum and Economy:SafeNumber(numLines, nil) or nil
        if safeTipName and safeIdx then
            local leftFS = _G[safeTipName .. "TextLeft" .. safeIdx]
            local rightFS = _G[safeTipName .. "TextRight" .. safeIdx]
            StyleTooltipLineFont(leftFS)
            StyleTooltipLineFont(rightFS)
            if st then
                st.marketRightFS = rightFS
            end
        end
    end

    tip:AddDoubleLine(
        Config.Tooltip.AppraisalLabel,
        appraisalRight,
        muted.r, muted.g, muted.b,
        appraisalColor.r, appraisalColor.g, appraisalColor.b
    )
    local okNum2, numLines2 = pcall(tip.NumLines, tip)
    local safeIdx2 = okNum2 and Economy:SafeNumber(numLines2, nil) or nil
    if safeTipName and safeIdx2 then
        local leftFS = _G[safeTipName .. "TextLeft" .. safeIdx2]
        local rightFS = _G[safeTipName .. "TextRight" .. safeIdx2]
        StyleTooltipLineFont(leftFS)
        StyleTooltipLineFont(rightFS)
        if st then
            st.appraisalRightFS = rightFS
        end
    end

    -- WHY: Never call tip:Show() from addon code during InCombatLockdown() so GameTooltip sizing is never tainted in combat.
    if not (InCombatLockdown and InCombatLockdown()) then
        pcall(tip.Show, tip)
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
                tst.injected = false
                tst.itemID = nil
                tst.bagContext = nil
                tst.marketRightFS = nil
                tst.appraisalRightFS = nil
            end
        end)
    end
    if tip.HasScript and tip:HasScript("OnHide") then
        tip:HookScript("OnHide", function(selfTip)
            local tst = GetState(selfTip)
            if tst then
                tst.injected = false
                tst.itemID = nil
                tst.bagContext = nil
                tst.explicitContext = nil
                tst.marketRightFS = nil
                tst.appraisalRightFS = nil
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

function TooltipAppraisal:Init()
    if self.initialized then
        return
    end
    self.initialized = true

    HookTooltipLifecycle(_G.GameTooltip)
    HookTooltipLifecycle(_G.ItemRefTooltip)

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

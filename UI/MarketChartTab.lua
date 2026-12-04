-- ============================================================================
-- PGS_Economy - UI/MarketChartTab.lua
-- Single Responsibility: Market Charts terminal tab integrating a searchable
-- My Items / Top Liquid item sidebar, item appraisal KPI header, OHLCV +
-- timeframe bar, sparse-history notice, and CandlestickCanvas viewport.
-- ============================================================================

local addonName, addonTable = ...
PGS_Economy = addonTable or PGS_Economy or {}

local Economy = PGS_Economy
local Config = Economy.Config

local MarketChartTab = {
    initialized       = false,
    container         = nil,
    ui                = nil,
    activeFilter      = nil,
    timeframeKey      = nil,
    searchQuery       = "",
    selectedItemID    = nil,
    scrollOffset      = 0,
    sidebarItems      = {},
    currentCandles    = {},
    currentStats      = nil,
    currentSummary    = nil,
    currentMeta       = nil,
    hoveredCandle     = nil,
    metaCache         = {},
    pendingCacheIDs   = {},
    queriedCacheIDs   = {},
    itemInfoTimerBusy = false,
}
Economy.MarketChartTab = MarketChartTab

local UNKNOWN_ITEM_ICON = "Interface\\Icons\\INV_Misc_QuestionMark"
local unpackFn = _G.unpack or table.unpack

-- ============================================================================
-- 1. PGS.UIKit & Theme Helpers (Aligned with TerminalWindow)
-- ============================================================================
local function GetUIKit()
    return _G.PGS.UIKit
end

local function GetTheme()
    return _G.PGS.Config.Theme
end

local function MarkOwned(obj)
    if obj then
        obj.isPGS = true
        GetUIKit():MarkOwned(obj)
    end
    return obj
end

local function CreateText(parent, fontPath, size, r, g, b, justifyH, layer)
    local uiKit = GetUIKit()
    local theme = GetTheme()
    local fs = uiKit:CreateFontString(parent, size, theme.FontFlags, layer or "OVERLAY")
    MarkOwned(fs)
    uiKit:LockFontString(fs, fontPath or theme.FontPath, size, theme.FontFlags)
    if justifyH and fs.SetJustifyH then
        fs:SetJustifyH(justifyH)
    end
    if r and g and b and fs.SetTextColor then
        fs:SetTextColor(r, g, b, 1)
    end
    if fs.SetWordWrap then
        fs:SetWordWrap(false)
    end
    return fs
end

local function SetPillActiveStyle(btn, isActive)
    local uiKit = GetUIKit()
    local theme = GetTheme()
    local colors = Config.Colors
    btn.isActive = isActive and true or false
    if btn.isActive then
        uiKit:ApplyBackdrop(btn, colors.PillActiveBg, colors.PillActiveBorder, Config.UI.CompactBorderThickness)
        if btn.labelFS then
            btn.labelFS:SetTextColor(theme.Accents.Cyan.r, theme.Accents.Cyan.g, theme.Accents.Cyan.b, 1)
        end
    else
        uiKit:ApplyBackdrop(btn, colors.PillInactiveBg, theme.SlotBorderColor, Config.UI.CompactBorderThickness)
        if btn.labelFS then
            btn.labelFS:SetTextColor(colors.TextMuted.r, colors.TextMuted.g, colors.TextMuted.b, 1)
        end
    end
end

local function CreateStyledButton(parent, width, height, labelText, fontSize, fontPath)
    local uiKit = GetUIKit()
    local theme = GetTheme()
    local colors = Config.Colors
    local btn = CreateFrame("Button", nil, parent)
    MarkOwned(btn)
    btn:SetSize(width, height)
    uiKit:ApplyBackdrop(btn, colors.PillInactiveBg, theme.SlotBorderColor, Config.UI.CompactBorderThickness)

    local fs = CreateText(
        btn,
        fontPath or theme.FontPath,
        fontSize or Config.UI.SmallFontSize,
        colors.TextPrimary.r,
        colors.TextPrimary.g,
        colors.TextPrimary.b,
        "CENTER"
    )
    fs:SetPoint("CENTER", btn, "CENTER", 0, 0)
    fs:SetText(labelText or "")
    btn.labelFS = fs

    btn:SetScript("OnEnter", function(selfBtn)
        if not selfBtn.isActive then
            uiKit:ApplyBackdrop(selfBtn, colors.ButtonHoverBg, theme.Accents.Cyan, Config.UI.CompactBorderThickness)
        end
    end)
    btn:SetScript("OnLeave", function(selfBtn)
        if selfBtn.SetActiveState then
            selfBtn:SetActiveState(selfBtn.isActive == true)
        elseif not selfBtn.isActive then
            uiKit:ApplyBackdrop(selfBtn, colors.PillInactiveBg, theme.SlotBorderColor, Config.UI.CompactBorderThickness)
        end
    end)
    return btn
end

-- ============================================================================
-- 2. Formatting, Price & Metadata Helpers
-- ============================================================================
local function FormatCompactVolume(vol)
    local safeVol = Economy:SafeNumber(vol, nil)
    if not safeVol or safeVol <= 0 then
        return "--"
    end
    if safeVol >= 1000000 then
        return string.format("%.1fm", safeVol / 1000000)
    elseif safeVol >= 1000 then
        return string.format("%.1fk", safeVol / 1000)
    end
    return tostring(math.floor(safeVol + 0.5))
end

local function ComputeSpreadPct(marketCopper, historicalCopper)
    local mkt = Economy:SafeNumber(marketCopper, nil)
    local hist = Economy:SafeNumber(historicalCopper, nil)
    if not mkt or mkt <= 0 or not hist or hist <= 0 then
        return nil
    end
    return ((mkt - hist) / hist) * 100
end

local function FormatSignedPct(pct)
    local colors = Config.Colors
    local safePct = Economy:SafeNumber(pct, nil)
    if safePct == nil then
        return "--", colors.ChartNeutral
    end
    if math.abs(safePct) < 0.05 then
        return "0.0%", colors.ChartNeutral
    end
    if safePct > 0 then
        return string.format("+%.1f%%", safePct), colors.ChartBull
    end
    return string.format("%.1f%%", safePct), colors.ChartBear
end

local function FormatCandleTimestamp(ts)
    local safeTs = Economy:SafeNumber(ts, nil)
    if not safeTs or safeTs <= 0 then
        return "--/-- --:--"
    end
    if type(date) == "function" then
        local ok, formatted = pcall(date, "%m/%d %H:00", safeTs)
        -- WHY: Guard date() output with IsSecret before returning string for FontString display in WoW 16001.
        if ok and not Economy:IsSecret(formatted) and type(formatted) == "string" and formatted ~= "" then
            return formatted
        end
    end
    return "--/-- --:--"
end

local function FormatSparseBannerText(candleCount, tfLabel)
    local fmt = Config.Chart.SparseNoticeFormat
    if type(fmt) ~= "string" or fmt == "" then
        return string.format("%d candles (%s)", candleCount, tfLabel)
    end
    local cleaned = fmt:gsub("%%%%", "")
    local specs = {}
    for spec in cleaned:gmatch("%%[%-%+%#0 ]*[%d%.]*([diuoxXeEfFgGcqs])") do
        specs[#specs + 1] = spec
    end
    local args = {}
    local numIdx = 0
    for _, sp in ipairs(specs) do
        if sp == "s" or sp == "q" then
            args[#args + 1] = tfLabel
        else
            numIdx = numIdx + 1
            if numIdx == 1 then
                args[#args + 1] = candleCount
            else
                args[#args + 1] = Config.Chart.MaxCandles
            end
        end
    end
    local ok, text = pcall(string.format, fmt, unpackFn(args))
    if ok and type(text) == "string" then
        return text
    end
    return string.format("%d candles (%s)", candleCount, tfLabel)
end

local function FormatUntrackedBodyText(itemName, itemID)
    local fmt = Config.Chart.UntrackedBodyFormat
    if type(fmt) ~= "string" or fmt == "" then
        return itemName or ("Item #" .. tostring(itemID or 0))
    end
    local cleaned = fmt:gsub("%%%%", "")
    local specs = {}
    for spec in cleaned:gmatch("%%[%-%+%#0 ]*[%d%.]*([diuoxXeEfFgGcqs])") do
        specs[#specs + 1] = spec
    end
    local args = {}
    local strIdx = 0
    for _, sp in ipairs(specs) do
        if sp == "s" or sp == "q" then
            strIdx = strIdx + 1
            if strIdx == 1 then
                args[#args + 1] = itemName or ("Item #" .. tostring(itemID or 0))
            else
                args[#args + 1] = tostring(itemID or 0)
            end
        else
            args[#args + 1] = itemID or 0
        end
    end
    local ok, text = pcall(string.format, fmt, unpackFn(args))
    if ok and type(text) == "string" then
        return text
    end
    return itemName or ("Item #" .. tostring(itemID or 0))
end

local function ResolveActiveTimeframe(key)
    local list = Config.Chart.Timeframes
    for i = 1, #list do
        if list[i].key == key then
            return list[i]
        end
    end
    return list[1]
end

local function ResolveFilterLabel(filterKey)
    local list = Config.Chart.SidebarFilters
    for i = 1, #list do
        if list[i].key == filterKey then
            return list[i].label
        end
    end
    return list[1].label
end

local function ResolveQualityRGB(quality, itemLink)
    local qr, qg, qb = _G.PGS.ColorUtil:GetItemQualityColor(quality or itemLink)
    -- WHY: Guard ColorUtil RGB returns with SafeNumber before passing to SetTextColor/SetBorderColor in WoW 16001.
    local sr = Economy:SafeNumber(qr, nil)
    local sg = Economy:SafeNumber(qg, nil)
    local sb = Economy:SafeNumber(qb, nil)
    if sr and sg and sb then
        return sr, sg, sb, true
    end
    local fb = Config.Colors.UnknownQuality
    return fb.r, fb.g, fb.b, false
end

function MarketChartTab:GetCachedItemMeta(itemID, itemLink)
    local safeID = Economy:SafeNumber(itemID, nil)
    if not safeID or safeID <= 0 then
        return nil
    end
    local cached = self.metaCache[safeID]
    if cached and cached.cached then
        return cached
    end
    local meta = Economy.PriceService and Economy.PriceService:GetItemMetadata(safeID, itemLink) or nil
    if meta then
        self.metaCache[safeID] = meta
    end
    return meta
end

function MarketChartTab:RequestUncachedItems(candidates)
    if type(candidates) ~= "table" or #candidates == 0 then
        return
    end
    local maxBudget = Config.Chart.MaxUncachedQueriesPass
    local requested = 0
    local reqFn = (type(C_Item) == "table" and type(C_Item.RequestLoadItemDataByID) == "function")
        and C_Item.RequestLoadItemDataByID
        or nil
    local getInfoFn = type(GetItemInfo) == "function" and GetItemInfo or nil

    for i = 1, #candidates do
        if requested >= maxBudget then
            break
        end
        local itemID = Economy:SafeNumber(candidates[i], nil)
        if itemID and itemID > 0 and not self.queriedCacheIDs[itemID] then
            local meta = self.metaCache[itemID]
            if not meta or not meta.cached then
                self.queriedCacheIDs[itemID] = true
                self.pendingCacheIDs[itemID] = true
                requested = requested + 1
                if reqFn then
                    pcall(reqFn, itemID)
                elseif getInfoFn then
                    pcall(getInfoFn, "item:" .. tostring(itemID))
                end
            end
        end
    end
end

-- ============================================================================
-- 3. Sidebar Data Assembly & Filtering
-- ============================================================================
function MarketChartTab:BuildFilterEntries(filterKey)
    local priceSvc = Economy.PriceService
    local invSvc = Economy.InventoryService
    local entries = {}
    local seen = {}

    if filterKey == "mine" then
        if invSvc and type(invSvc.BuildValuationSnapshot) == "function" then
            local snap = invSvc:BuildValuationSnapshot({
                scope    = "character",
                filter   = "all",
                location = "both",
            })
            local rows = snap and snap.rows or {}
            for i = 1, #rows do
                local r = rows[i]
                local itemID = Economy:SafeNumber(r.itemID, nil)
                if itemID and itemID > 0 and not seen[itemID] then
                    seen[itemID] = true
                    local owned = (invSvc.GetOwnedQuantity) and invSvc:GetOwnedQuantity(itemID) or (Economy:SafeNumber(r.count, 0) or 0)
                    local summary = (priceSvc and priceSvc.GetSnapshotItemSummary) and priceSvc:GetSnapshotItemSummary(itemID) or nil
                    local meta = self:GetCachedItemMeta(itemID, r.itemLink)
                    local market = summary and Economy:SafeNumber(summary.market, nil) or Economy:SafeNumber(r.marketUnit, nil)
                    local historical = summary and Economy:SafeNumber(summary.historical, nil) or nil
                    local volume = summary and (Economy:SafeNumber(summary.volume, 0) or 0) or 0
                    local hasCandles = summary and summary.hasCandles == true or false

                    entries[#entries + 1] = {
                        itemID      = itemID,
                        link        = (meta and meta.link) or r.itemLink,
                        name        = (meta and meta.name) or r.name,
                        quality     = (meta and meta.quality ~= nil) and meta.quality or r.quality,
                        icon        = (meta and meta.icon) or r.icon,
                        cached      = (meta and meta.cached) == true,
                        owned       = owned,
                        market      = market,
                        historical  = historical,
                        spreadPct   = ComputeSpreadPct(market, historical),
                        volume      = volume,
                        candleCount = summary and (Economy:SafeNumber(summary.candleCount, 0) or 0) or 0,
                        hasCandles  = hasCandles,
                        totalValue  = (market or 0) * math.max(1, owned),
                    }
                end
            end
        end

        table.sort(entries, function(a, b)
            if a.hasCandles ~= b.hasCandles then
                return a.hasCandles
            end
            if a.totalValue ~= b.totalValue then
                return a.totalValue > b.totalValue
            end
            if a.volume ~= b.volume then
                return a.volume > b.volume
            end
            return a.itemID < b.itemID
        end)
    else
        local trackedIDs = (priceSvc and priceSvc.GetTrackedCandleItemIDs) and priceSvc:GetTrackedCandleItemIDs() or {}
        for i = 1, #trackedIDs do
            local itemID = Economy:SafeNumber(trackedIDs[i], nil)
            if itemID and itemID > 0 and not seen[itemID] then
                seen[itemID] = true
                local summary = (priceSvc.GetSnapshotItemSummary) and priceSvc:GetSnapshotItemSummary(itemID) or nil
                local meta = self:GetCachedItemMeta(itemID, nil)
                local owned = (invSvc and invSvc.GetOwnedQuantity) and invSvc:GetOwnedQuantity(itemID) or 0
                local market = summary and Economy:SafeNumber(summary.market, nil) or nil
                local historical = summary and Economy:SafeNumber(summary.historical, nil) or nil
                local volume = summary and (Economy:SafeNumber(summary.volume, 0) or 0) or 0
                local candleCount = summary and (Economy:SafeNumber(summary.candleCount, 0) or 0) or 0

                entries[#entries + 1] = {
                    itemID      = itemID,
                    link        = meta and meta.link or nil,
                    name        = meta and meta.name or nil,
                    quality     = meta and meta.quality or nil,
                    icon        = meta and meta.icon or nil,
                    cached      = (meta and meta.cached) == true,
                    owned       = owned,
                    market      = market,
                    historical  = historical,
                    spreadPct   = ComputeSpreadPct(market, historical),
                    volume      = volume,
                    candleCount = candleCount,
                    hasCandles  = summary and (summary.hasCandles == true) or (candleCount > 0),
                    totalValue  = market or 0,
                }
            end
        end

        table.sort(entries, function(a, b)
            if a.volume ~= b.volume then
                return a.volume > b.volume
            end
            if a.candleCount ~= b.candleCount then
                return a.candleCount > b.candleCount
            end
            if (a.market or 0) ~= (b.market or 0) then
                return (a.market or 0) > (b.market or 0)
            end
            return a.itemID < b.itemID
        end)
    end

    return entries
end

local function MatchesSearchQuery(entry, lowerQuery)
    if lowerQuery == "" then
        return true
    end
    local nameStr = entry.name and string.lower(entry.name) or ""
    if nameStr ~= "" and string.find(nameStr, lowerQuery, 1, true) then
        return true
    end
    local idStr = tostring(entry.itemID)
    if string.find(idStr, lowerQuery, 1, true) then
        return true
    end
    local labelStr = "item #" .. idStr
    if string.find(labelStr, lowerQuery, 1, true) then
        return true
    end
    return false
end

function MarketChartTab:EnsureSelectionAndFilter()
    local mineKey = Config.Chart.SidebarFilters[1].key
    local liquidKey = Config.Chart.SidebarFilters[2].key

    if not self.activeFilter then
        self.activeFilter = mineKey
    end
    if not self.timeframeKey then
        self.timeframeKey = Config.Chart.Timeframes[1].key
    end

    local entries = self:BuildFilterEntries(self.activeFilter)
    if self.selectedItemID == nil and self.activeFilter == mineKey and #entries == 0 and self.searchQuery == "" then
        self.activeFilter = liquidKey
        entries = self:BuildFilterEntries(self.activeFilter)
    end

    local lowerQuery = string.lower(self.searchQuery or "")
    local filtered = {}
    for i = 1, #entries do
        if MatchesSearchQuery(entries[i], lowerQuery) then
            filtered[#filtered + 1] = entries[i]
        end
    end

    self.sidebarItems = filtered
    self.totalUnfilteredCount = #entries

    if self.selectedItemID == nil and #filtered > 0 then
        self.selectedItemID = filtered[1].itemID
    end
end

function MarketChartTab:ScrollSelectedIntoView()
    local targetID = self.selectedItemID
    if not targetID then
        return
    end
    local visible = Config.Chart.SidebarVisibleRows
    for idx = 1, #self.sidebarItems do
        if self.sidebarItems[idx].itemID == targetID then
            if idx <= self.scrollOffset then
                self.scrollOffset = idx - 1
            elseif idx > self.scrollOffset + visible then
                self.scrollOffset = idx - visible
            end
            local maxOffset = math.max(0, #self.sidebarItems - visible)
            self.scrollOffset = math.max(0, math.min(maxOffset, self.scrollOffset))
            return
        end
    end
end

-- ============================================================================
-- 4. UI Builders: Left Sidebar & Right Chart Workspace
-- ============================================================================
local function ShowSidebarTooltip(selfRow)
    local data = selfRow.rowData
    if not data or not data.itemID or not _G.GameTooltip or Economy:IsForbiddenFrame(_G.GameTooltip) then
        return
    end
    local linkOrId = data.link or ("item:" .. tostring(data.itemID))
    if Economy.TooltipAppraisal and Economy.TooltipAppraisal.SetExplicitContext then
        local ctxCount = (data.owned and data.owned > 0) and data.owned or 1
        Economy.TooltipAppraisal:SetExplicitContext(_G.GameTooltip, data.itemID, ctxCount, false)
    end
    _G.GameTooltip:SetOwner(selfRow, "ANCHOR_RIGHT")
    pcall(_G.GameTooltip.SetHyperlink, _G.GameTooltip, linkOrId)
    pcall(_G.GameTooltip.Show, _G.GameTooltip)
    if Economy.TooltipAppraisal and Economy.TooltipAppraisal.RefreshTooltip then
        Economy.TooltipAppraisal:RefreshTooltip(_G.GameTooltip)
    end
end

local function CreateSidebarRow(parent, rowWidth, rowHeight, index)
    local uiKit = GetUIKit()
    local theme = GetTheme()
    local colors = Config.Colors
    local chartCfg = Config.Chart

    local row = CreateFrame("Button", nil, parent)
    MarkOwned(row)
    row:SetSize(rowWidth, rowHeight)

    local bg = row:CreateTexture(nil, "BACKGROUND")
    MarkOwned(bg)
    bg:SetAllPoints(row)
    local baseBg = (index % 2 == 0) and colors.RowAltBg or colors.SidebarBg
    uiKit:SetSolidColor(bg, baseBg.r, baseBg.g, baseBg.b, baseBg.a)
    row.bgTex = bg
    row.baseBg = baseBg

    local accentBar = row:CreateTexture(nil, "OVERLAY")
    MarkOwned(accentBar)
    accentBar:SetWidth(uiKit:GetPixelSize(2, row))
    accentBar:SetPoint("TOPLEFT", row, "TOPLEFT", 0, 0)
    accentBar:SetPoint("BOTTOMLEFT", row, "BOTTOMLEFT", 0, 0)
    uiKit:SetSolidColor(accentBar, theme.Accents.Cyan.r, theme.Accents.Cyan.g, theme.Accents.Cyan.b, 1)
    accentBar:Hide()
    row.accentBar = accentBar

    local iconHolder = CreateFrame("Frame", nil, row)
    MarkOwned(iconHolder)
    iconHolder:SetSize(chartCfg.SidebarIconSize, chartCfg.SidebarIconSize)
    iconHolder:SetPoint("LEFT", row, "LEFT", 6, 0)
    uiKit:ApplyBackdrop(iconHolder, theme.SlotBgColor, theme.SlotBorderColor, Config.UI.CompactBorderThickness)
    row.iconHolder = iconHolder

    local iconTex = iconHolder:CreateTexture(nil, "ARTWORK")
    MarkOwned(iconTex)
    uiKit:AnchorInsideBorder(iconTex, iconHolder, Config.UI.CompactBorderThickness)
    uiKit:CropIcon(iconTex, nil, iconHolder)
    row.iconTex = iconTex

    local priceFS = CreateText(
        row, theme.ValueFontPath, chartCfg.SidebarNameFontSize,
        colors.TextPrimary.r, colors.TextPrimary.g, colors.TextPrimary.b, "RIGHT"
    )
    priceFS:SetPoint("TOPRIGHT", row, "TOPRIGHT", -4, -5)
    priceFS:SetWidth(72)
    row.priceFS = priceFS

    local pctFS = CreateText(
        row, theme.ValueFontPath, chartCfg.SidebarSubFontSize,
        colors.ChartNeutral.r, colors.ChartNeutral.g, colors.ChartNeutral.b, "RIGHT"
    )
    pctFS:SetPoint("BOTTOMRIGHT", row, "BOTTOMRIGHT", -4, 5)
    pctFS:SetWidth(58)
    row.pctFS = pctFS

    local nameFS = CreateText(
        row, theme.FontPath, chartCfg.SidebarNameFontSize,
        colors.TextPrimary.r, colors.TextPrimary.g, colors.TextPrimary.b, "LEFT"
    )
    nameFS:SetPoint("TOPLEFT", iconHolder, "TOPRIGHT", 6, 1)
    nameFS:SetPoint("RIGHT", priceFS, "LEFT", -4, 0)
    row.nameFS = nameFS

    local subFS = CreateText(
        row, theme.FontPath, chartCfg.SidebarSubFontSize,
        colors.TextMuted.r, colors.TextMuted.g, colors.TextMuted.b, "LEFT"
    )
    subFS:SetPoint("BOTTOMLEFT", iconHolder, "BOTTOMRIGHT", 6, -1)
    subFS:SetPoint("RIGHT", pctFS, "LEFT", -4, 0)
    row.subFS = subFS

    -- WHY: Expose Blizzard's standard owner.UpdateTooltip contract so Shift press/release refreshes tooltip lines on Frame 0.
    row.UpdateTooltip = ShowSidebarTooltip

    row:SetScript("OnEnter", function(selfRow)
        if not selfRow.isSelected then
            local hover = colors.RowHoverBg
            uiKit:SetSolidColor(selfRow.bgTex, hover.r, hover.g, hover.b, hover.a)
        end
        ShowSidebarTooltip(selfRow)
    end)
    row:SetScript("OnLeave", function(selfRow)
        local bgColor = selfRow.isSelected and colors.SidebarSelectedBg or selfRow.baseBg
        uiKit:SetSolidColor(selfRow.bgTex, bgColor.r, bgColor.g, bgColor.b, bgColor.a)
        if Economy.TooltipAppraisal and Economy.TooltipAppraisal.ClearExplicitContext and _G.GameTooltip then
            Economy.TooltipAppraisal:ClearExplicitContext(_G.GameTooltip)
        end
        if _G.GameTooltip then
            local okOwn, isOwned = pcall(_G.GameTooltip.IsOwned, _G.GameTooltip, selfRow)
            if okOwn and not Economy:IsSecret(isOwned) and isOwned == true then
                pcall(_G.GameTooltip.Hide, _G.GameTooltip)
            end
        end
    end)
    row:SetScript("OnClick", function(selfRow)
        if selfRow.rowData and selfRow.rowData.itemID then
            MarketChartTab:SelectItem(selfRow.rowData.itemID)
        end
    end)

    row:Hide()
    return row
end

local function BuildSidebar(container, ui)
    local uiKit = GetUIKit()
    local theme = GetTheme()
    local colors = Config.Colors
    local chartCfg = Config.Chart
    local sidePad = Config.UI.Gap

    local sidebar = CreateFrame("Frame", nil, container)
    MarkOwned(sidebar)
    sidebar:SetWidth(chartCfg.SidebarWidth)
    sidebar:SetPoint("TOPLEFT", container, "TOPLEFT", 0, 0)
    sidebar:SetPoint("BOTTOMLEFT", container, "BOTTOMLEFT", 0, 0)
    ui.sidebar = sidebar

    local sideBg = sidebar:CreateTexture(nil, "BACKGROUND")
    MarkOwned(sideBg)
    sideBg:SetAllPoints(sidebar)
    uiKit:SetSolidColor(sideBg, colors.SidebarBg.r, colors.SidebarBg.g, colors.SidebarBg.b, colors.SidebarBg.a)

    local rightDiv = sidebar:CreateTexture(nil, "OVERLAY")
    MarkOwned(rightDiv)
    rightDiv:SetWidth(uiKit:GetPixelSize(1, sidebar))
    rightDiv:SetPoint("TOPRIGHT", sidebar, "TOPRIGHT", 0, 0)
    rightDiv:SetPoint("BOTTOMRIGHT", sidebar, "BOTTOMRIGHT", 0, 0)
    uiKit:SetSolidColor(rightDiv, colors.DividerColor.r, colors.DividerColor.g, colors.DividerColor.b, colors.DividerColor.a)

    -- 1. Search EditBox
    local searchWrap = CreateFrame("Frame", nil, sidebar)
    MarkOwned(searchWrap)
    searchWrap:SetHeight(chartCfg.SearchBoxHeight)
    searchWrap:SetPoint("TOPLEFT", sidebar, "TOPLEFT", sidePad, -sidePad)
    searchWrap:SetPoint("TOPRIGHT", sidebar, "TOPRIGHT", -(sidePad + 1), -sidePad)
    uiKit:ApplyBackdrop(searchWrap, theme.InputBgColor, theme.SlotBorderColor, Config.UI.CompactBorderThickness)
    ui.searchWrap = searchWrap

    local clearBtn = CreateFrame("Button", nil, searchWrap)
    MarkOwned(clearBtn)
    clearBtn:SetSize(16, 16)
    clearBtn:SetPoint("RIGHT", searchWrap, "RIGHT", -4, 0)
    local clearFS = CreateText(clearBtn, theme.FontPath, chartCfg.SidebarNameFontSize, colors.TextMuted.r, colors.TextMuted.g, colors.TextMuted.b, "CENTER")
    clearFS:SetPoint("CENTER", clearBtn, "CENTER", 0, 0)
    clearFS:SetText("x")
    clearBtn:SetScript("OnEnter", function()
        clearFS:SetTextColor(colors.TextPrimary.r, colors.TextPrimary.g, colors.TextPrimary.b, 1)
    end)
    clearBtn:SetScript("OnLeave", function()
        clearFS:SetTextColor(colors.TextMuted.r, colors.TextMuted.g, colors.TextMuted.b, 1)
    end)
    clearBtn:Hide()
    ui.clearSearchBtn = clearBtn

    local searchBox = CreateFrame("EditBox", nil, searchWrap)
    MarkOwned(searchBox)
    searchBox:SetAutoFocus(false)
    searchBox:SetPoint("TOPLEFT", searchWrap, "TOPLEFT", 7, -1)
    searchBox:SetPoint("BOTTOMRIGHT", clearBtn, "BOTTOMLEFT", -2, 1)
    searchBox:SetFont(theme.FontPath, chartCfg.SidebarNameFontSize, theme.FontFlags)
    searchBox:SetShadowOffset(1, -1)
    searchBox:SetShadowColor(0, 0, 0, 1)
    searchBox:SetTextColor(colors.TextPrimary.r, colors.TextPrimary.g, colors.TextPrimary.b, 1)
    ui.searchBox = searchBox

    local placeholderFS = CreateText(searchBox, theme.FontPath, chartCfg.SidebarNameFontSize, colors.TextMuted.r, colors.TextMuted.g, colors.TextMuted.b, "LEFT")
    placeholderFS:SetPoint("LEFT", searchBox, "LEFT", 0, 0)
    placeholderFS:SetPoint("RIGHT", searchBox, "RIGHT", 0, 0)
    placeholderFS:SetText("Search item or ID...")
    ui.searchPlaceholderFS = placeholderFS

    clearBtn:SetScript("OnClick", function()
        searchBox:SetText("")
        searchBox:ClearFocus()
    end)
    searchBox:SetScript("OnEscapePressed", function(selfBox)
        selfBox:ClearFocus()
    end)
    searchBox:SetScript("OnEnterPressed", function(selfBox)
        selfBox:ClearFocus()
    end)
    searchBox:SetScript("OnEditFocusGained", function()
        uiKit:SetBorderColor(searchWrap, colors.PillActiveBorder.r, colors.PillActiveBorder.g, colors.PillActiveBorder.b, colors.PillActiveBorder.a)
    end)
    searchBox:SetScript("OnEditFocusLost", function()
        uiKit:SetBorderColor(searchWrap, theme.SlotBorderColor.r, theme.SlotBorderColor.g, theme.SlotBorderColor.b, 1)
    end)
    searchBox:SetScript("OnTextChanged", function(selfBox)
        local rawText = Economy:SafeString(selfBox:GetText(), "") or ""
        if rawText == "" then
            placeholderFS:Show()
            clearBtn:Hide()
        else
            placeholderFS:Hide()
            clearBtn:Show()
        end
        if selfBox.suppressChange then
            return
        end
        local trimmed = rawText:match("^%s*(.-)%s*$") or ""
        if trimmed ~= MarketChartTab.searchQuery then
            MarketChartTab.searchQuery = trimmed
            MarketChartTab.scrollOffset = 0
            MarketChartTab:RefreshSidebar()
        end
    end)

    -- 2. Filter Pills ("My Items" / "Top Liquid")
    local filterRow = CreateFrame("Frame", nil, sidebar)
    MarkOwned(filterRow)
    filterRow:SetHeight(chartCfg.FilterPillHeight)
    filterRow:SetPoint("TOPLEFT", searchWrap, "BOTTOMLEFT", 0, -6)
    filterRow:SetPoint("TOPRIGHT", searchWrap, "BOTTOMRIGHT", 0, -6)

    local innerSideW = chartCfg.SidebarWidth - (sidePad * 2) - 1
    local pillW = math.floor((innerSideW - Config.UI.SmallGap) / #chartCfg.SidebarFilters)
    ui.filterPills = {}
    for idx, fDef in ipairs(chartCfg.SidebarFilters) do
        local pill = CreateStyledButton(filterRow, pillW, chartCfg.FilterPillHeight, fDef.label, Config.UI.SmallFontSize)
        pill.filterKey = fDef.key
        pill.SetActiveState = function(selfBtn, active)
            SetPillActiveStyle(selfBtn, active)
        end
        if idx == 1 then
            pill:SetPoint("LEFT", filterRow, "LEFT", 0, 0)
        else
            pill:SetPoint("RIGHT", filterRow, "RIGHT", 0, 0)
        end
        pill:SetScript("OnClick", function(selfBtn)
            if MarketChartTab.activeFilter ~= selfBtn.filterKey then
                MarketChartTab.activeFilter = selfBtn.filterKey
                MarketChartTab.scrollOffset = 0
                MarketChartTab:RefreshSidebar()
                if not MarketChartTab.selectedItemID and #MarketChartTab.sidebarItems > 0 then
                    MarketChartTab:SelectItem(MarketChartTab.sidebarItems[1].itemID)
                end
            end
        end)
        ui.filterPills[fDef.key] = pill
    end

    -- 3. Column Header
    local colHdr = CreateFrame("Frame", nil, sidebar)
    MarkOwned(colHdr)
    colHdr:SetHeight(18)
    colHdr:SetPoint("TOPLEFT", filterRow, "BOTTOMLEFT", 0, -8)
    colHdr:SetPoint("TOPRIGHT", filterRow, "BOTTOMRIGHT", 0, -8)

    local colLeftFS = CreateText(colHdr, theme.FontPath, chartCfg.SidebarSubFontSize, colors.TextMuted.r, colors.TextMuted.g, colors.TextMuted.b, "LEFT")
    colLeftFS:SetPoint("LEFT", colHdr, "LEFT", 2, 0)
    colLeftFS:SetWidth(140)
    ui.colLeftFS = colLeftFS

    local colRightFS = CreateText(colHdr, theme.FontPath, chartCfg.SidebarSubFontSize, colors.TextMuted.r, colors.TextMuted.g, colors.TextMuted.b, "RIGHT")
    colRightFS:SetPoint("RIGHT", colHdr, "RIGHT", -2, 0)
    colRightFS:SetText("Mkt · vs 14d")

    local colDiv = sidebar:CreateTexture(nil, "ARTWORK")
    MarkOwned(colDiv)
    colDiv:SetHeight(uiKit:GetPixelSize(1, sidebar))
    colDiv:SetPoint("TOPLEFT", colHdr, "BOTTOMLEFT", 0, -3)
    colDiv:SetPoint("TOPRIGHT", colHdr, "BOTTOMRIGHT", 0, -3)
    uiKit:SetSolidColor(colDiv, colors.DividerColor.r, colors.DividerColor.g, colors.DividerColor.b, colors.DividerColor.a)

    -- 4. Scrollable Row Pool + Track/Thumb Scrollbar
    local listH = chartCfg.SidebarVisibleRows * chartCfg.SidebarRowHeight
    local listHolder = CreateFrame("Frame", nil, sidebar)
    MarkOwned(listHolder)
    listHolder:SetPoint("TOPLEFT", colDiv, "BOTTOMLEFT", 0, -4)
    listHolder:SetPoint("TOPRIGHT", colDiv, "BOTTOMRIGHT", 0, -4)
    listHolder:SetHeight(listH)
    ui.listHolder = listHolder

    local scrollTrackW = 5
    local rowAreaW = innerSideW - scrollTrackW - 4
    ui.sidebarRows = {}
    for i = 1, chartCfg.SidebarVisibleRows do
        local row = CreateSidebarRow(listHolder, rowAreaW, chartCfg.SidebarRowHeight, i)
        row:SetPoint("TOPLEFT", listHolder, "TOPLEFT", 0, -((i - 1) * chartCfg.SidebarRowHeight))
        ui.sidebarRows[i] = row
    end

    local emptySidebarFS = CreateText(listHolder, theme.FontPath, chartCfg.SidebarNameFontSize, colors.TextMuted.r, colors.TextMuted.g, colors.TextMuted.b, "CENTER")
    emptySidebarFS:SetPoint("CENTER", listHolder, "CENTER", -3, 0)
    emptySidebarFS:SetWidth(rowAreaW - 16)
    if emptySidebarFS.SetWordWrap then
        emptySidebarFS:SetWordWrap(true)
    end
    emptySidebarFS:SetText(chartCfg.EmptySidebarMessage)
    emptySidebarFS:Hide()
    ui.emptySidebarFS = emptySidebarFS

    local scrollTrack = CreateFrame("Frame", nil, listHolder)
    MarkOwned(scrollTrack)
    scrollTrack:SetWidth(scrollTrackW)
    scrollTrack:SetPoint("TOPRIGHT", listHolder, "TOPRIGHT", 0, -1)
    scrollTrack:SetPoint("BOTTOMRIGHT", listHolder, "BOTTOMRIGHT", 0, 1)
    local trackTex = scrollTrack:CreateTexture(nil, "BACKGROUND")
    MarkOwned(trackTex)
    trackTex:SetAllPoints(scrollTrack)
    uiKit:SetSolidColor(trackTex, colors.ScrollTrackBg.r, colors.ScrollTrackBg.g, colors.ScrollTrackBg.b, colors.ScrollTrackBg.a)
    ui.scrollTrack = scrollTrack

    local scrollThumb = scrollTrack:CreateTexture(nil, "ARTWORK")
    MarkOwned(scrollThumb)
    scrollThumb:SetWidth(scrollTrackW - 2)
    uiKit:SetSolidColor(scrollThumb, colors.ScrollThumbBg.r, colors.ScrollThumbBg.g, colors.ScrollThumbBg.b, colors.ScrollThumbBg.a)
    ui.scrollThumb = scrollThumb

    listHolder:EnableMouseWheel(true)
    listHolder:SetScript("OnMouseWheel", function(_, delta)
        local totalRows = #MarketChartTab.sidebarItems
        local maxOffset = math.max(0, totalRows - chartCfg.SidebarVisibleRows)
        if delta < 0 then
            MarketChartTab.scrollOffset = math.min(maxOffset, MarketChartTab.scrollOffset + chartCfg.SidebarScrollStepRows)
        else
            MarketChartTab.scrollOffset = math.max(0, MarketChartTab.scrollOffset - chartCfg.SidebarScrollStepRows)
        end
        MarketChartTab:RenderSidebarRows()
    end)

    -- 5. Subtle Sidebar Bottom Status Line
    local sideFootDiv = sidebar:CreateTexture(nil, "ARTWORK")
    MarkOwned(sideFootDiv)
    sideFootDiv:SetHeight(uiKit:GetPixelSize(1, sidebar))
    sideFootDiv:SetPoint("TOPLEFT", listHolder, "BOTTOMLEFT", 0, -6)
    sideFootDiv:SetPoint("TOPRIGHT", listHolder, "BOTTOMRIGHT", 0, -6)
    uiKit:SetSolidColor(sideFootDiv, colors.DividerColor.r, colors.DividerColor.g, colors.DividerColor.b, colors.DividerColor.a)

    local sideFootFS = CreateText(sidebar, theme.FontPath, chartCfg.SidebarSubFontSize, colors.TextMuted.r, colors.TextMuted.g, colors.TextMuted.b, "LEFT")
    sideFootFS:SetPoint("TOPLEFT", sideFootDiv, "BOTTOMLEFT", 2, -6)
    sideFootFS:SetPoint("TOPRIGHT", sideFootDiv, "BOTTOMRIGHT", -2, -6)
    ui.sideFootFS = sideFootFS
end

local function CreateHeaderKpiColumn(parent, width, titleText)
    local theme = GetTheme()
    local colors = Config.Colors
    local chartCfg = Config.Chart

    local col = CreateFrame("Frame", nil, parent)
    MarkOwned(col)
    col:SetSize(width, chartCfg.HeaderHeight - 12)

    local lbl = CreateText(col, theme.FontPath, chartCfg.SidebarSubFontSize, colors.TextMuted.r, colors.TextMuted.g, colors.TextMuted.b, "RIGHT")
    lbl:SetPoint("TOPRIGHT", col, "TOPRIGHT", 0, -4)
    lbl:SetPoint("TOPLEFT", col, "TOPLEFT", 0, -4)
    lbl:SetText(titleText)

    local val = CreateText(col, theme.ValueFontPath, chartCfg.OhlcvFontSize, colors.TextPrimary.r, colors.TextPrimary.g, colors.TextPrimary.b, "RIGHT")
    val:SetPoint("BOTTOMRIGHT", col, "BOTTOMRIGHT", 0, 5)
    val:SetPoint("BOTTOMLEFT", col, "BOTTOMLEFT", 0, 5)
    val:SetText("--")

    col.valFS = val
    return col
end

local function CreateLegendItem(parent, isLine, colorTbl, labelText)
    local uiKit = GetUIKit()
    local theme = GetTheme()
    local colors = Config.Colors
    local chartCfg = Config.Chart

    local holder = CreateFrame("Frame", nil, parent)
    MarkOwned(holder)
    holder:SetHeight(chartCfg.LegendStripHeight)

    local swatch = holder:CreateTexture(nil, "ARTWORK")
    MarkOwned(swatch)
    if isLine then
        uiKit:SetPixelSize(swatch, 12, 2)
    else
        uiKit:SetPixelSize(swatch, 8, 8)
    end
    swatch:SetPoint("LEFT", holder, "LEFT", 0, 0)
    uiKit:SetSolidColor(swatch, colorTbl.r, colorTbl.g, colorTbl.b, colorTbl.a or 1)

    local fs = CreateText(holder, theme.FontPath, chartCfg.AxisFontSize, colors.TextMuted.r, colors.TextMuted.g, colors.TextMuted.b, "LEFT")
    fs:SetPoint("LEFT", swatch, "RIGHT", 5, 0)
    fs:SetText(labelText)

    local textW = Economy:SafeNumber(fs:GetStringWidth(), nil) or 44
    local swW = isLine and 12 or 8
    holder:SetWidth(swW + 5 + math.ceil(textW))
    return holder
end

local function BuildWorkspace(container, ui)
    local uiKit = GetUIKit()
    local theme = GetTheme()
    local colors = Config.Colors
    local chartCfg = Config.Chart
    local pad = Config.UI.Padding

    local workspace = CreateFrame("Frame", nil, container)
    MarkOwned(workspace)
    workspace:SetPoint("TOPLEFT", ui.sidebar, "TOPRIGHT", 0, 0)
    workspace:SetPoint("BOTTOMRIGHT", container, "BOTTOMRIGHT", 0, 0)
    ui.workspace = workspace

    -- 1. Item Summary Header (54px)
    local hdr = CreateFrame("Frame", nil, workspace)
    MarkOwned(hdr)
    hdr:SetHeight(chartCfg.HeaderHeight)
    hdr:SetPoint("TOPLEFT", workspace, "TOPLEFT", pad, -10)
    hdr:SetPoint("TOPRIGHT", workspace, "TOPRIGHT", -pad, -10)
    uiKit:ApplyBackdrop(hdr, theme.SlotBgColor, theme.SlotBorderColor, Config.UI.BorderThickness)
    ui.headerBox = hdr

    -- Right KPI Columns (4 columns on right)
    local kpiDefs = {
        { key = "market",    title = "MARKET" },
        { key = "minBuyout", title = "MIN BUYOUT" },
        { key = "avg14d",    title = "14D AVG" },
        { key = "spread",    title = "VS 14D" },
    }
    local kpiColW = 74
    local kpiGap = 6
    local kpiWrapW = (#kpiDefs * kpiColW) + ((#kpiDefs - 1) * kpiGap)
    local kpiWrap = CreateFrame("Frame", nil, hdr)
    MarkOwned(kpiWrap)
    kpiWrap:SetSize(kpiWrapW, chartCfg.HeaderHeight - 12)
    kpiWrap:SetPoint("RIGHT", hdr, "RIGHT", -10, 0)
    ui.kpiCols = {}
    for i = 1, #kpiDefs do
        local col = CreateHeaderKpiColumn(kpiWrap, kpiColW, kpiDefs[i].title)
        if i == 1 then
            col:SetPoint("LEFT", kpiWrap, "LEFT", 0, 0)
        else
            col:SetPoint("LEFT", ui.kpiCols[kpiDefs[i - 1].key], "RIGHT", kpiGap, 0)
        end
        ui.kpiCols[kpiDefs[i].key] = col
    end

    local hdrKpiDiv = hdr:CreateTexture(nil, "ARTWORK")
    MarkOwned(hdrKpiDiv)
    hdrKpiDiv:SetWidth(uiKit:GetPixelSize(1, hdr))
    hdrKpiDiv:SetPoint("TOP", hdr, "TOP", 0, -8)
    hdrKpiDiv:SetPoint("BOTTOM", hdr, "BOTTOM", 0, 8)
    hdrKpiDiv:SetPoint("RIGHT", kpiWrap, "LEFT", -10, 0)
    uiKit:SetSolidColor(hdrKpiDiv, colors.DividerColor.r, colors.DividerColor.g, colors.DividerColor.b, colors.DividerColor.a)

    -- Left Item Icon (30px inside 2px border) + Name + Badges + Subline
    local hdrIconSize = 30
    local hdrIconHolder = CreateFrame("Frame", nil, hdr)
    MarkOwned(hdrIconHolder)
    hdrIconHolder:SetSize(hdrIconSize, hdrIconSize)
    hdrIconHolder:SetPoint("LEFT", hdr, "LEFT", 10, 0)
    uiKit:ApplyBackdrop(hdrIconHolder, theme.InputBgColor, theme.SlotBorderColor, Config.UI.BorderThickness)
    ui.hdrIconHolder = hdrIconHolder

    local hdrIconTex = hdrIconHolder:CreateTexture(nil, "ARTWORK")
    MarkOwned(hdrIconTex)
    uiKit:AnchorInsideBorder(hdrIconTex, hdrIconHolder, Config.UI.BorderThickness)
    uiKit:CropIcon(hdrIconTex, nil, hdrIconHolder)
    ui.hdrIconTex = hdrIconTex

    local hdrNameFS = CreateText(
        hdr, theme.FontPath, chartCfg.HeaderNameFontSize,
        colors.TextPrimary.r, colors.TextPrimary.g, colors.TextPrimary.b, "LEFT"
    )
    hdrNameFS:SetPoint("TOPLEFT", hdrIconHolder, "TOPRIGHT", 10, 1)
    ui.hdrNameFS = hdrNameFS

    local idBadge = CreateFrame("Frame", nil, hdr)
    MarkOwned(idBadge)
    idBadge:SetSize(56, 16)
    idBadge:SetPoint("LEFT", hdrNameFS, "RIGHT", 6, 0)
    uiKit:ApplyBackdrop(idBadge, theme.InputBgColor, theme.SlotBorderColor, Config.UI.CompactBorderThickness)
    local idBadgeFS = CreateText(idBadge, theme.ValueFontPath, chartCfg.SidebarSubFontSize, colors.TextMuted.r, colors.TextMuted.g, colors.TextMuted.b, "CENTER")
    idBadgeFS:SetPoint("CENTER", idBadge, "CENTER", 0, 0)
    idBadge.labelFS = idBadgeFS
    ui.idBadge = idBadge

    local ownedBadge = CreateFrame("Frame", nil, hdr)
    MarkOwned(ownedBadge)
    ownedBadge:SetSize(64, 16)
    ownedBadge:SetPoint("LEFT", idBadge, "RIGHT", 4, 0)
    uiKit:ApplyBackdrop(ownedBadge, colors.PillActiveBg, colors.PillActiveBorder, Config.UI.CompactBorderThickness)
    local ownedBadgeFS = CreateText(ownedBadge, theme.ValueFontPath, chartCfg.SidebarSubFontSize, theme.Accents.Cyan.r, theme.Accents.Cyan.g, theme.Accents.Cyan.b, "CENTER")
    ownedBadgeFS:SetPoint("CENTER", ownedBadge, "CENTER", 0, 0)
    ownedBadge.labelFS = ownedBadgeFS
    ownedBadge:Hide()
    ui.ownedBadge = ownedBadge

    local hdrSubFS = CreateText(hdr, theme.FontPath, chartCfg.SidebarSubFontSize, colors.TextMuted.r, colors.TextMuted.g, colors.TextMuted.b, "LEFT")
    hdrSubFS:SetPoint("BOTTOMLEFT", hdrIconHolder, "BOTTOMRIGHT", 10, -1)
    hdrSubFS:SetPoint("RIGHT", hdrKpiDiv, "LEFT", -8, 0)
    ui.hdrSubFS = hdrSubFS

    -- 2. OHLCV + Timeframe Strip (28px)
    local ohlcvStrip = CreateFrame("Frame", nil, workspace)
    MarkOwned(ohlcvStrip)
    ohlcvStrip:SetHeight(chartCfg.OhlcvStripHeight)
    ohlcvStrip:SetPoint("TOPLEFT", hdr, "BOTTOMLEFT", 0, -6)
    ohlcvStrip:SetPoint("TOPRIGHT", hdr, "BOTTOMRIGHT", 0, -6)
    uiKit:ApplyBackdrop(ohlcvStrip, theme.InputBgColor, theme.SlotBorderColor, Config.UI.CompactBorderThickness)
    ui.ohlcvStrip = ohlcvStrip

    ui.tfButtons = {}
    local rightTfAnchor = nil
    for idx = #chartCfg.Timeframes, 1, -1 do
        local tfDef = chartCfg.Timeframes[idx]
        local tfBtn = CreateStyledButton(
            ohlcvStrip,
            chartCfg.TimeframeBtnWidth,
            chartCfg.TimeframeBtnHeight,
            tfDef.label,
            chartCfg.AxisFontSize,
            theme.ValueFontPath
        )
        tfBtn.tfKey = tfDef.key
        tfBtn.SetActiveState = function(selfBtn, active)
            SetPillActiveStyle(selfBtn, active)
        end
        if not rightTfAnchor then
            tfBtn:SetPoint("RIGHT", ohlcvStrip, "RIGHT", -6, 0)
        else
            tfBtn:SetPoint("RIGHT", rightTfAnchor, "LEFT", -Config.UI.SmallGap, 0)
        end
        tfBtn:SetScript("OnClick", function(selfBtn)
            if MarketChartTab.timeframeKey ~= selfBtn.tfKey then
                MarketChartTab.timeframeKey = selfBtn.tfKey
                MarketChartTab:RenderWorkspace()
            end
        end)
        ui.tfButtons[tfDef.key] = tfBtn
        rightTfAnchor = tfBtn
    end

    local ohlcvFS = CreateText(
        ohlcvStrip, theme.ValueFontPath, chartCfg.OhlcvFontSize,
        colors.TextPrimary.r, colors.TextPrimary.g, colors.TextPrimary.b, "LEFT"
    )
    ohlcvFS:SetPoint("LEFT", ohlcvStrip, "LEFT", 8, 0)
    ohlcvFS:SetPoint("RIGHT", rightTfAnchor, "LEFT", -8, 0)
    ui.ohlcvFS = ohlcvFS

    -- 3. Legend Strip (22px)
    local legendStrip = CreateFrame("Frame", nil, workspace)
    MarkOwned(legendStrip)
    legendStrip:SetHeight(chartCfg.LegendStripHeight)
    legendStrip:SetPoint("TOPLEFT", ohlcvStrip, "BOTTOMLEFT", 0, -4)
    legendStrip:SetPoint("TOPRIGHT", ohlcvStrip, "BOTTOMRIGHT", 0, -4)
    ui.legendStrip = legendStrip

    local legendItems = {
        CreateLegendItem(legendStrip, false, colors.ChartBull, "Bull"),
        CreateLegendItem(legendStrip, false, colors.ChartBear, "Bear"),
        CreateLegendItem(legendStrip, true, colors.ChartAvgLine, "14d Avg"),
        CreateLegendItem(legendStrip, true, colors.ChartVendorLine, "Vendor Floor"),
    }
    for idx = 1, #legendItems do
        local item = legendItems[idx]
        if idx == 1 then
            item:SetPoint("LEFT", legendStrip, "LEFT", 2, 0)
        else
            item:SetPoint("LEFT", legendItems[idx - 1], "RIGHT", 12, 0)
        end
    end

    local legendStatsFS = CreateText(
        legendStrip, theme.ValueFontPath, chartCfg.AxisFontSize,
        colors.TextMuted.r, colors.TextMuted.g, colors.TextMuted.b, "RIGHT"
    )
    legendStatsFS:SetPoint("RIGHT", legendStrip, "RIGHT", -2, 0)
    legendStatsFS:SetPoint("LEFT", legendItems[#legendItems], "RIGHT", 8, 0)
    ui.legendStatsFS = legendStatsFS

    -- 4. Sparse History Banner (24px, dynamic visibility)
    local sparseBanner = CreateFrame("Frame", nil, workspace)
    MarkOwned(sparseBanner)
    sparseBanner:SetHeight(chartCfg.SparseBannerHeight)
    sparseBanner:SetPoint("TOPLEFT", legendStrip, "BOTTOMLEFT", 0, -4)
    sparseBanner:SetPoint("TOPRIGHT", legendStrip, "BOTTOMRIGHT", 0, -4)
    uiKit:ApplyBackdrop(sparseBanner, colors.ChartBannerBg, colors.ChartBannerBorder, Config.UI.CompactBorderThickness)
    sparseBanner:Hide()
    ui.sparseBanner = sparseBanner

    local sparseFS = CreateText(
        sparseBanner, theme.FontPath, chartCfg.SidebarSubFontSize,
        colors.TextPrimary.r, colors.TextPrimary.g, colors.TextPrimary.b, "LEFT"
    )
    sparseFS:SetPoint("LEFT", sparseBanner, "LEFT", 8, 0)
    sparseFS:SetPoint("RIGHT", sparseBanner, "RIGHT", -8, 0)
    ui.sparseFS = sparseFS

    -- 5. Plot Container + CandlestickCanvas + Untracked Overlay
    local plotHolder = CreateFrame("Frame", nil, workspace)
    MarkOwned(plotHolder)
    plotHolder:SetPoint("TOPLEFT", legendStrip, "BOTTOMLEFT", 0, -4)
    plotHolder:SetPoint("TOPRIGHT", legendStrip, "BOTTOMRIGHT", 0, -4)
    plotHolder:SetPoint("BOTTOMLEFT", workspace, "BOTTOMLEFT", pad, pad)
    plotHolder:SetPoint("BOTTOMRIGHT", workspace, "BOTTOMRIGHT", -pad, pad)
    ui.plotHolder = plotHolder

    local function OnCandleHover(_, candle)
        MarketChartTab.hoveredCandle = candle
        MarketChartTab:RenderOhlcvReadout(candle)
    end

    local canvas = Economy.CandlestickCanvas:Create(plotHolder, OnCandleHover)
    if canvas then
        MarkOwned(canvas)
        local okPts, numPts = pcall(canvas.GetNumPoints, canvas)
        -- WHY: Guard frame GetNumPoints with SafeNumber before checking 0 in WoW 16001 contexts.
        if not okPts or (Economy:SafeNumber(numPts, 0) or 0) == 0 then
            canvas:SetAllPoints(plotHolder)
        end
    end
    ui.canvas = canvas

    local untrackedOverlay = CreateFrame("Frame", nil, plotHolder)
    MarkOwned(untrackedOverlay)
    untrackedOverlay:SetAllPoints(plotHolder)
    untrackedOverlay:SetFrameLevel((canvas and canvas:GetFrameLevel() or plotHolder:GetFrameLevel()) + 10)
    untrackedOverlay:Hide()
    ui.untrackedOverlay = untrackedOverlay

    local untrackedCard = CreateFrame("Frame", nil, untrackedOverlay)
    MarkOwned(untrackedCard)
    untrackedCard:SetSize(390, 168)
    untrackedCard:SetPoint("CENTER", untrackedOverlay, "CENTER", 0, 0)
    uiKit:ApplyBackdrop(untrackedCard, theme.SlotBgColor, theme.SlotBorderColor, Config.UI.BorderThickness)

    local untrackedTitleFS = CreateText(
        untrackedCard, theme.FontPath, chartCfg.HeaderNameFontSize,
        theme.Accents.Cyan.r, theme.Accents.Cyan.g, theme.Accents.Cyan.b, "CENTER"
    )
    untrackedTitleFS:SetPoint("TOPLEFT", untrackedCard, "TOPLEFT", 16, -18)
    untrackedTitleFS:SetPoint("TOPRIGHT", untrackedCard, "TOPRIGHT", -16, -18)
    untrackedTitleFS:SetText(chartCfg.UntrackedTitle)
    ui.untrackedTitleFS = untrackedTitleFS

    local untrackedBodyFS = CreateText(
        untrackedCard, theme.FontPath, chartCfg.SidebarNameFontSize,
        colors.TextMuted.r, colors.TextMuted.g, colors.TextMuted.b, "CENTER"
    )
    untrackedBodyFS:SetPoint("TOPLEFT", untrackedTitleFS, "BOTTOMLEFT", 0, -10)
    untrackedBodyFS:SetPoint("TOPRIGHT", untrackedTitleFS, "BOTTOMRIGHT", 0, -10)
    if untrackedBodyFS.SetWordWrap then
        untrackedBodyFS:SetWordWrap(true)
    end
    ui.untrackedBodyFS = untrackedBodyFS

    local untrackedDiv = untrackedCard:CreateTexture(nil, "ARTWORK")
    MarkOwned(untrackedDiv)
    untrackedDiv:SetHeight(uiKit:GetPixelSize(1, untrackedCard))
    untrackedDiv:SetPoint("BOTTOMLEFT", untrackedCard, "BOTTOMLEFT", 18, 44)
    untrackedDiv:SetPoint("BOTTOMRIGHT", untrackedCard, "BOTTOMRIGHT", -18, 44)
    uiKit:SetSolidColor(untrackedDiv, colors.DividerColor.r, colors.DividerColor.g, colors.DividerColor.b, colors.DividerColor.a)

    local untrackedSummaryFS = CreateText(
        untrackedCard, theme.ValueFontPath, chartCfg.OhlcvFontSize,
        colors.TextPrimary.r, colors.TextPrimary.g, colors.TextPrimary.b, "CENTER"
    )
    untrackedSummaryFS:SetPoint("BOTTOMLEFT", untrackedCard, "BOTTOMLEFT", 14, 16)
    untrackedSummaryFS:SetPoint("BOTTOMRIGHT", untrackedCard, "BOTTOMRIGHT", -14, 16)
    ui.untrackedSummaryFS = untrackedSummaryFS
end

-- ============================================================================
-- 5. Rendering: Sidebar & Right Workspace
-- ============================================================================
function MarketChartTab:RenderSidebarRows()
    local ui = self.ui
    if not ui then
        return
    end
    local uiKit = GetUIKit()
    local theme = GetTheme()
    local colors = Config.Colors
    local chartCfg = Config.Chart

    local items = self.sidebarItems or {}
    local totalRows = #items
    local visibleRows = chartCfg.SidebarVisibleRows
    local maxOffset = math.max(0, totalRows - visibleRows)
    if self.scrollOffset > maxOffset then
        self.scrollOffset = maxOffset
    end

    if totalRows == 0 then
        ui.emptySidebarFS:Show()
    else
        ui.emptySidebarFS:Hide()
    end

    local uncachedVisible = {}
    for i = 1, visibleRows do
        local rowFrame = ui.sidebarRows[i]
        local data = items[self.scrollOffset + i]
        if data then
            rowFrame.rowData = data
            local isSel = (data.itemID == self.selectedItemID)
            rowFrame.isSelected = isSel

            if isSel then
                uiKit:SetSolidColor(rowFrame.bgTex, colors.SidebarSelectedBg.r, colors.SidebarSelectedBg.g, colors.SidebarSelectedBg.b, colors.SidebarSelectedBg.a)
                rowFrame.accentBar:Show()
            else
                uiKit:SetSolidColor(rowFrame.bgTex, rowFrame.baseBg.r, rowFrame.baseBg.g, rowFrame.baseBg.b, rowFrame.baseBg.a)
                rowFrame.accentBar:Hide()
            end

            rowFrame.iconTex:SetTexture(data.icon or UNKNOWN_ITEM_ICON)
            local qr, qg, qb, hasQual = ResolveQualityRGB(data.quality, data.link)
            if hasQual then
                uiKit:SetBorderColor(rowFrame.iconHolder, qr, qg, qb, 1)
                rowFrame.nameFS:SetTextColor(qr, qg, qb, 1)
            else
                uiKit:SetBorderColor(rowFrame.iconHolder, theme.SlotBorderColor.r, theme.SlotBorderColor.g, theme.SlotBorderColor.b, 1)
                rowFrame.nameFS:SetTextColor(qr, qg, qb, 1)
            end

            rowFrame.nameFS:SetText(data.name or ("Item #" .. tostring(data.itemID)))

            local volText = FormatCompactVolume(data.volume)
            if data.owned and data.owned > 0 then
                rowFrame.subFS:SetText(string.format("%d owned · Vol %s", data.owned, volText))
            else
                rowFrame.subFS:SetText(string.format("Top Liquid · Vol %s", volText))
            end

            if data.market and data.market > 0 then
                rowFrame.priceFS:SetText(Economy:FormatMoney(data.market, true))
            else
                rowFrame.priceFS:SetText(Economy:ColorToHex(colors.TextMuted) .. "--|r")
            end

            local pctText, pctColor = FormatSignedPct(data.spreadPct)
            rowFrame.pctFS:SetText(pctText)
            rowFrame.pctFS:SetTextColor(pctColor.r, pctColor.g, pctColor.b, 1)

            if not data.cached then
                uncachedVisible[#uncachedVisible + 1] = data.itemID
            end

            rowFrame:Show()
        else
            rowFrame.rowData = nil
            rowFrame.isSelected = false
            rowFrame.accentBar:Hide()
            rowFrame:Hide()
        end
    end

    if self.selectedItemID then
        local selMeta = self:GetCachedItemMeta(self.selectedItemID, nil)
        if not selMeta or not selMeta.cached then
            table.insert(uncachedVisible, 1, self.selectedItemID)
        end
    end
    for i = 1, math.min(#items, chartCfg.MaxUncachedQueriesPass * 2) do
        if not items[i].cached then
            uncachedVisible[#uncachedVisible + 1] = items[i].itemID
        end
    end
    self:RequestUncachedItems(uncachedVisible)

    -- Update Scrollbar Thumb
    local track = ui.scrollTrack
    local thumb = ui.scrollThumb
    local okH, trackH = pcall(track.GetHeight, track)
    -- WHY: Guard frame GetHeight() with SafeNumber before scrollbar thumb arithmetic in WoW 16001.
    local rawTrackH = okH and Economy:SafeNumber(trackH, nil) or nil
    local safeTrackH = (rawTrackH and rawTrackH > 0) and rawTrackH or (visibleRows * chartCfg.SidebarRowHeight)
    if totalRows <= visibleRows then
        thumb:Hide()
    else
        local minThumb = Config.UI.ScrollbarMinThumbPx
        local thumbH = math.max(minThumb, math.floor((visibleRows / totalRows) * safeTrackH))
        local availSlide = math.max(1, safeTrackH - thumbH)
        local ratio = (maxOffset > 0) and (self.scrollOffset / maxOffset) or 0
        local thumbTop = -math.floor(ratio * availSlide)
        thumb:ClearAllPoints()
        thumb:SetPoint("TOP", track, "TOP", 0, thumbTop)
        thumb:SetHeight(thumbH)
        thumb:Show()
    end
end

function MarketChartTab:RefreshSidebar()
    local ui = self.ui
    if not ui then
        return
    end
    self:EnsureSelectionAndFilter()

    for key, pill in pairs(ui.filterPills) do
        SetPillActiveStyle(pill, key == self.activeFilter)
    end

    local filterLabel = ResolveFilterLabel(self.activeFilter)
    ui.colLeftFS:SetText(string.format("%s (%d)", filterLabel, #self.sidebarItems))

    local latestTs = Economy.PriceService and Economy.PriceService.GetLatestScanTimestamp and Economy.PriceService:GetLatestScanTimestamp() or nil
    ui.sideFootFS:SetText("Snapshot: " .. Economy:FormatRelativeAge(latestTs))

    self:RenderSidebarRows()
end

function MarketChartTab:RenderOhlcvReadout(candle)
    local ui = self.ui
    if not ui then
        return
    end
    local colors = Config.Colors
    local mutedHex = Economy:ColorToHex(colors.TextMuted)
    local c = candle or (self.currentCandles and self.currentCandles[#self.currentCandles]) or nil
    if not c then
        ui.ohlcvFS:SetText(mutedHex .. "No OHLCV candle bars recorded for this item yet.|r")
        return
    end

    local oVal = Economy:SafeNumber(c.o, 0) or 0
    local hVal = Economy:SafeNumber(c.h, 0) or 0
    local lVal = Economy:SafeNumber(c.l, 0) or 0
    local cVal = Economy:SafeNumber(c.c, 0) or 0
    local vVal = Economy:SafeNumber(c.v, 0) or 0

    local chgPct = (oVal > 0) and (((cVal - oVal) / oVal) * 100) or nil
    local chgText, chgColor = FormatSignedPct(chgPct)
    local chgHex = Economy:ColorToHex(chgColor)

    local tsText = FormatCandleTimestamp(c.ts)
    ui.ohlcvFS:SetText(string.format(
        "%s  ·  %sO|r %s  %sH|r %s  %sL|r %s  %sC|r %s  ·  %sVol|r %s  ·  %s%s|r",
        tsText,
        mutedHex, Economy:FormatMoney(oVal, true),
        mutedHex, Economy:FormatMoney(hVal, true),
        mutedHex, Economy:FormatMoney(lVal, true),
        mutedHex, Economy:FormatMoney(cVal, true),
        mutedHex, FormatCompactVolume(vVal),
        chgHex, chgText
    ))
end

function MarketChartTab:RenderWorkspace()
    local ui = self.ui
    if not ui then
        return
    end
    local uiKit = GetUIKit()
    local theme = GetTheme()
    local colors = Config.Colors
    local chartCfg = Config.Chart
    local priceSvc = Economy.PriceService
    local invSvc = Economy.InventoryService

    local itemID = Economy:SafeNumber(self.selectedItemID, nil)
    local tf = ResolveActiveTimeframe(self.timeframeKey)
    for key, btn in pairs(ui.tfButtons) do
        SetPillActiveStyle(btn, key == tf.key)
    end

    if not itemID or itemID <= 0 then
        self.currentCandles = {}
        self.currentStats = nil
        self.hoveredCandle = nil
        ui.hdrIconTex:SetTexture(UNKNOWN_ITEM_ICON)
        uiKit:SetBorderColor(ui.hdrIconHolder, theme.SlotBorderColor.r, theme.SlotBorderColor.g, theme.SlotBorderColor.b, 1)
        ui.hdrNameFS:SetText("No Item Selected")
        ui.hdrNameFS:SetTextColor(colors.TextMuted.r, colors.TextMuted.g, colors.TextMuted.b, 1)
        ui.hdrNameFS:SetWidth(140)
        ui.idBadge:Hide()
        ui.ownedBadge:Hide()
        ui.hdrSubFS:SetText("Select an item from the sidebar to inspect price history.")
        ui.kpiCols.market.valFS:SetText("--")
        ui.kpiCols.minBuyout.valFS:SetText("--")
        ui.kpiCols.avg14d.valFS:SetText("--")
        ui.kpiCols.spread.valFS:SetText("--")
        ui.kpiCols.spread.valFS:SetTextColor(colors.ChartNeutral.r, colors.ChartNeutral.g, colors.ChartNeutral.b, 1)
        ui.legendStatsFS:SetText(string.format("0 candles (%s)", tf.label))
        ui.sparseBanner:Hide()
        ui.plotHolder:ClearAllPoints()
        ui.plotHolder:SetPoint("TOPLEFT", ui.legendStrip, "BOTTOMLEFT", 0, -4)
        ui.plotHolder:SetPoint("TOPRIGHT", ui.legendStrip, "BOTTOMRIGHT", 0, -4)
        ui.plotHolder:SetPoint("BOTTOMLEFT", ui.workspace, "BOTTOMLEFT", Config.UI.Padding, Config.UI.Padding)
        ui.plotHolder:SetPoint("BOTTOMRIGHT", ui.workspace, "BOTTOMRIGHT", -Config.UI.Padding, Config.UI.Padding)
        if ui.canvas and ui.canvas.Clear then
            ui.canvas:Clear()
        end
        ui.untrackedBodyFS:SetText("Choose an item from the sidebar or click any item in Net Worth.")
        ui.untrackedSummaryFS:SetText("Market --  ·  Min Buyout --  ·  14d Avg --")
        ui.untrackedOverlay:Show()
        self:RenderOhlcvReadout(nil)
        return
    end

    local meta = self:GetCachedItemMeta(itemID, nil)
    if not meta or not meta.cached then
        self:RequestUncachedItems({ itemID })
    end

    local summary = (priceSvc and priceSvc.GetSnapshotItemSummary) and priceSvc:GetSnapshotItemSummary(itemID) or nil
    local rawPrice = (not summary and priceSvc and priceSvc.GetRawPrice) and priceSvc:GetRawPrice(itemID, meta and meta.link or nil) or nil
    local owned = (invSvc and invSvc.GetOwnedQuantity) and invSvc:GetOwnedQuantity(itemID) or 0

    local market = (summary and Economy:SafeNumber(summary.market, nil)) or (rawPrice and Economy:SafeNumber(rawPrice.market, nil))
    local minBuyout = (summary and Economy:SafeNumber(summary.minBuyout, nil)) or (rawPrice and Economy:SafeNumber(rawPrice.minBuyout, nil))
    local historical = (summary and Economy:SafeNumber(summary.historical, nil)) or (rawPrice and Economy:SafeNumber(rawPrice.historical, nil))
    local volume = summary and (Economy:SafeNumber(summary.volume, 0) or 0) or 0
    local vendorUnit = meta and Economy:SafeNumber(meta.vendorUnit, 0) or 0

    -- Header Icon & Title + Badges
    ui.hdrIconTex:SetTexture((meta and meta.icon) or UNKNOWN_ITEM_ICON)
    local qr, qg, qb, hasQual = ResolveQualityRGB(meta and meta.quality or nil, meta and meta.link or nil)
    if hasQual then
        uiKit:SetBorderColor(ui.hdrIconHolder, qr, qg, qb, 1)
        ui.hdrNameFS:SetTextColor(qr, qg, qb, 1)
    else
        uiKit:SetBorderColor(ui.hdrIconHolder, theme.SlotBorderColor.r, theme.SlotBorderColor.g, theme.SlotBorderColor.b, 1)
        ui.hdrNameFS:SetTextColor(qr, qg, qb, 1)
    end

    local itemName = (meta and meta.name) or ("Item #" .. tostring(itemID))
    ui.hdrNameFS:SetWidth(600)
    ui.hdrNameFS:SetText(itemName)

    ui.idBadge.labelFS:SetText("ID " .. tostring(itemID))
    local idTextW = Economy:SafeNumber(ui.idBadge.labelFS:GetStringWidth(), nil) or 44
    local idBadgeW = math.max(50, math.ceil(idTextW) + 12)
    ui.idBadge:SetWidth(idBadgeW)
    ui.idBadge:Show()

    local badgesReserveW = idBadgeW + 10
    if owned > 0 then
        ui.ownedBadge.labelFS:SetText(string.format("%d owned", owned))
        local ownedTextW = Economy:SafeNumber(ui.ownedBadge.labelFS:GetStringWidth(), nil) or 48
        local ownedBadgeW = math.max(54, math.ceil(ownedTextW) + 12)
        ui.ownedBadge:SetWidth(ownedBadgeW)
        ui.ownedBadge:Show()
        badgesReserveW = badgesReserveW + ownedBadgeW + 6
    else
        ui.ownedBadge:Hide()
    end

    local hdrMaxNameW = math.max(80, 250 - badgesReserveW)
    local rawNameW = Economy:SafeNumber(ui.hdrNameFS:GetStringWidth(), nil) or hdrMaxNameW
    ui.hdrNameFS:SetWidth(math.min(hdrMaxNameW, math.ceil(rawNameW) + 2))

    local vendorText = (vendorUnit > 0) and Economy:FormatMoney(vendorUnit, true) or Config.Tooltip.NoVendorText
    ui.hdrSubFS:SetText(string.format("Vendor: %s  ·  24h Vol: %s", vendorText, FormatCompactVolume(volume)))

    -- Right KPI Columns
    ui.kpiCols.market.valFS:SetText(market and Economy:FormatMoney(market, true) or "--")
    ui.kpiCols.market.valFS:SetTextColor(
        market and colors.TextPrimary.r or colors.TextMuted.r,
        market and colors.TextPrimary.g or colors.TextMuted.g,
        market and colors.TextPrimary.b or colors.TextMuted.b,
        1
    )
    ui.kpiCols.minBuyout.valFS:SetText(minBuyout and Economy:FormatMoney(minBuyout, true) or "--")
    ui.kpiCols.minBuyout.valFS:SetTextColor(
        minBuyout and colors.TextPrimary.r or colors.TextMuted.r,
        minBuyout and colors.TextPrimary.g or colors.TextMuted.g,
        minBuyout and colors.TextPrimary.b or colors.TextMuted.b,
        1
    )
    ui.kpiCols.avg14d.valFS:SetText(historical and Economy:FormatMoney(historical, true) or "--")
    ui.kpiCols.avg14d.valFS:SetTextColor(colors.TextMuted.r, colors.TextMuted.g, colors.TextMuted.b, 1)

    local spreadText, spreadColor = FormatSignedPct(ComputeSpreadPct(market, historical))
    ui.kpiCols.spread.valFS:SetText(spreadText)
    ui.kpiCols.spread.valFS:SetTextColor(spreadColor.r, spreadColor.g, spreadColor.b, 1)

    -- Rollup Candles & Stats
    local rawCandles = (priceSvc and priceSvc.GetCandles) and priceSvc:GetCandles(itemID) or nil
    local candles = {}
    if type(rawCandles) == "table" and not Economy:IsSecret(rawCandles) and #rawCandles > 0 then
        local rolled = (priceSvc.RollupCandles) and priceSvc:RollupCandles(rawCandles, tf.intervalSec) or rawCandles
        if type(rolled) == "table" and #rolled > 0 then
            local total = #rolled
            local startIdx = math.max(1, total - chartCfg.MaxCandles + 1)
            for i = startIdx, total do
                candles[#candles + 1] = rolled[i]
            end
        end
    end

    local stats = (#candles > 0 and priceSvc and priceSvc.ComputeCandleStats)
        and priceSvc:ComputeCandleStats(candles, historical)
        or nil
    local candleCount = (stats and Economy:SafeNumber(stats.count, nil)) or #candles
    self.currentCandles = candles
    self.currentStats = stats
    self.hoveredCandle = nil

    -- Legend Strip Right Stats
    if candleCount > 0 then
        local deltaPct = stats and stats.periodChangePct or nil
        local dText, dColor = FormatSignedPct(deltaPct)
        local dHex = Economy:ColorToHex(dColor)
        ui.legendStatsFS:SetText(string.format("%d candles (%s) · Window Δ %s%s|r", candleCount, tf.label, dHex, dText))
    else
        ui.legendStatsFS:SetText(string.format("0 candles (%s)", tf.label))
    end

    -- Sparse Banner & Plot Anchor Shift
    local isSparse = (candleCount >= 1 and candleCount <= chartCfg.SparseCandleThreshold)
    ui.plotHolder:ClearAllPoints()
    if isSparse then
        ui.sparseFS:SetText(FormatSparseBannerText(candleCount, tf.label))
        ui.sparseBanner:Show()
        ui.plotHolder:SetPoint("TOPLEFT", ui.sparseBanner, "BOTTOMLEFT", 0, -4)
        ui.plotHolder:SetPoint("TOPRIGHT", ui.sparseBanner, "BOTTOMRIGHT", 0, -4)
    else
        ui.sparseBanner:Hide()
        ui.plotHolder:SetPoint("TOPLEFT", ui.legendStrip, "BOTTOMLEFT", 0, -4)
        ui.plotHolder:SetPoint("TOPRIGHT", ui.legendStrip, "BOTTOMRIGHT", 0, -4)
    end
    ui.plotHolder:SetPoint("BOTTOMLEFT", ui.workspace, "BOTTOMLEFT", Config.UI.Padding, Config.UI.Padding)
    ui.plotHolder:SetPoint("BOTTOMRIGHT", ui.workspace, "BOTTOMRIGHT", -Config.UI.Padding, Config.UI.Padding)

    -- Render Canvas or Untracked Overlay
    if candleCount > 0 then
        ui.untrackedOverlay:Hide()
        if ui.canvas then
            ui.canvas:SetData(candles, {
                timeframe     = tf.key,
                historicalAvg = historical,
                vendorUnit    = (vendorUnit > 0) and vendorUnit or nil,
            })
        end
    else
        if ui.canvas and ui.canvas.Clear then
            ui.canvas:Clear()
        end
        ui.untrackedBodyFS:SetText(FormatUntrackedBodyText(itemName, itemID))
        local mktStr = market and Economy:FormatMoney(market, true) or "--"
        local minStr = minBuyout and Economy:FormatMoney(minBuyout, true) or "--"
        local avgStr = historical and Economy:FormatMoney(historical, true) or "--"
        local mutedHex = Economy:ColorToHex(colors.TextMuted)
        ui.untrackedSummaryFS:SetText(string.format(
            "%sMarket|r %s   ·   %sMin Buyout|r %s   ·   %s14d Avg|r %s",
            mutedHex, mktStr,
            mutedHex, minStr,
            mutedHex, avgStr
        ))
        ui.untrackedOverlay:Show()
    end

    self:RenderOhlcvReadout(nil)
end

-- ============================================================================
-- 6. Tab Lifecycle & Public API
-- ============================================================================
local function BuildChartsTab(container)
    if type(Config.Chart) ~= "table" then
        error("[PGS_Economy.MarketChartTab] Missing required Economy.Config.Chart table.", 2)
    end
    MarketChartTab.container = container
    local ui = {}
    MarketChartTab.ui = ui

    BuildSidebar(container, ui)
    BuildWorkspace(container, ui)
end

local function RefreshChartsTab(container)
    if container and container ~= MarketChartTab.container then
        MarketChartTab.container = container
    end
    MarketChartTab:Refresh()
end

function MarketChartTab:Refresh()
    if not self.ui then
        return
    end
    self:RefreshSidebar()
    self:RenderWorkspace()
end

function MarketChartTab:SelectItem(itemID)
    local safeID = Economy:SafeNumber(itemID, nil)
    if not safeID or safeID <= 0 then
        return
    end
    self.selectedItemID = safeID
    self:RenderSidebarRows()
    self:RenderWorkspace()
end

function MarketChartTab:OpenForItem(itemID)
    local safeID = Economy:SafeNumber(itemID, nil)
    if not safeID or safeID <= 0 then
        return
    end
    self.selectedItemID = safeID
    self.searchQuery = ""
    if self.ui and self.ui.searchBox then
        self.ui.searchBox.suppressChange = true
        self.ui.searchBox:SetText("")
        self.ui.searchBox.suppressChange = false
    end

    local ownedQty = (Economy.InventoryService and Economy.InventoryService.GetOwnedQuantity)
        and Economy.InventoryService:GetOwnedQuantity(safeID)
        or 0
    if ownedQty <= 0 then
        self.activeFilter = Config.Chart.SidebarFilters[2].key
    else
        self.activeFilter = Config.Chart.SidebarFilters[1].key
    end

    -- WHY: Guard TerminalWindow:Show() and SelectTab() out of combat so opening a chart in combat defers cleanly until PLAYER_REGEN_ENABLED.
    Economy:RunOutOfCombat("open_market_chart_item", function()
        local tw = Economy.TerminalWindow
        if not tw then
            return
        end
        if not (tw.frame and tw.frame:IsShown()) then
            tw:Show()
        end
        self:EnsureSelectionAndFilter()
        self:ScrollSelectedIntoView()
        tw:SelectTab(Config.Chart.TabId)
    end)
end

function MarketChartTab:ScheduleItemInfoRefresh()
    if self.itemInfoTimerBusy then
        return
    end
    self.itemInfoTimerBusy = true
    local function RunRefresh()
        self.itemInfoTimerBusy = false
        local tw = Economy.TerminalWindow
        if tw and tw.frame and tw.frame:IsShown() and tw.activeTabId == Config.Chart.TabId then
            self:Refresh()
        end
    end
    if type(C_Timer) == "table" and type(C_Timer.After) == "function" then
        C_Timer.After(Config.Chart.ItemInfoDebounceSec, RunRefresh)
    else
        RunRefresh()
    end
end

function MarketChartTab:OnThemeFontUpdated()
    if not self.ui then
        return
    end
    local curTheme = GetTheme()
    if self.ui.searchBox and self.ui.searchBox.SetFont then
        self.ui.searchBox:SetFont(curTheme.FontPath, Config.Chart.SidebarNameFontSize, curTheme.FontFlags)
    end
    if self.ui.canvas and type(self.ui.canvas.OnThemeFontUpdated) == "function" then
        self.ui.canvas:OnThemeFontUpdated()
    end
end

function MarketChartTab:Init()
    if self.initialized then
        return
    end
    if type(Config.Chart) ~= "table" then
        error("[PGS_Economy.MarketChartTab] Missing required Economy.Config.Chart table.", 2)
    end
    self.initialized = true
    self.activeFilter = Config.Chart.SidebarFilters[1].key
    self.timeframeKey = Config.Chart.Timeframes[1].key

    if Economy.TerminalWindow and Economy.TerminalWindow.RegisterTab then
        Economy.TerminalWindow:RegisterTab(
            Config.Chart.TabId,
            Config.Chart.TabLabel,
            BuildChartsTab,
            RefreshChartsTab
        )
    end

    if type(CreateFrame) == "function" then
        local eventFrame = CreateFrame("Frame")
        MarkOwned(eventFrame)
        eventFrame:RegisterEvent("GET_ITEM_INFO_RECEIVED")
        eventFrame:SetScript("OnEvent", function(_, event, arg1, arg2)
            if event ~= "GET_ITEM_INFO_RECEIVED" then
                return
            end
            -- WHY: WoW 16001 can deliver Secret Values in GET_ITEM_INFO_RECEIVED args; check SafeNumber and IsSecret BEFORE truthiness or table lookup.
            local receivedID = Economy:SafeNumber(arg1, nil)
            local success = (not Economy:IsSecret(arg2)) and (arg2 == true)
            if not receivedID or not success or not MarketChartTab.pendingCacheIDs[receivedID] then
                return
            end
            MarketChartTab.pendingCacheIDs[receivedID] = nil
            MarketChartTab.metaCache[receivedID] = nil

            local tw = Economy.TerminalWindow
            if not tw or not tw.frame or not tw.frame:IsShown() or tw.activeTabId ~= Config.Chart.TabId then
                return
            end
            MarketChartTab:ScheduleItemInfoRefresh()
        end)
        self.eventFrame = eventFrame
    end

    local function OnExternalDataUpdated()
        local tw = Economy.TerminalWindow
        if tw and tw.frame and tw.frame:IsShown() and tw.activeTabId == Config.Chart.TabId then
            MarketChartTab:Refresh()
        end
    end
    Economy:RegisterCallback("INVENTORY_UPDATED", OnExternalDataUpdated)
    Economy:RegisterCallback("PROVIDERS_UPDATED", OnExternalDataUpdated)
end

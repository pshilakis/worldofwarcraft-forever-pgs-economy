-- ============================================================================
-- PGS_Economy - UI/TerminalWindow.lua
-- Single Responsibility: Expandable Tukui/FFXIV-styled Economy Terminal window
-- powered by PGS.UIKit & PGS.Config.Theme. Ships the Net Worth & Bag/Bank
-- Audit tab in Stage 1 with an OCP tab registry ready for future Goonberg tabs.
-- ============================================================================

local addonName, addonTable = ...
PGS_Economy = addonTable or PGS_Economy or {}

local Economy = PGS_Economy
local Config = Economy.Config

local TerminalWindow = {
    frame         = nil,
    tabs          = {},
    tabButtons    = {},
    activeTabId   = nil,
    scrollOffset  = 0,
    lastSnapshot  = nil,
    initialized   = false,
}
Economy.TerminalWindow = TerminalWindow

-- ============================================================================
-- 1. PGS.UIKit Styled Widget Helpers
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

local function SafeBool(val)
    -- WHY: Guard Economy:IsSecret before testing boolean truthiness or equality so a Secret boolean from WoW 16001 AH/UI APIs never throws.
    if Economy:IsSecret(val) then
        return false
    end
    return val == true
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

local function CreateStyledButton(parent, width, height, labelText, fontSize)
    local uiKit = GetUIKit()
    local theme = GetTheme()
    local btn = CreateFrame("Button", nil, parent)
    MarkOwned(btn)
    btn:SetSize(width, height)
    uiKit:ApplyBackdrop(btn, Config.Colors.PillInactiveBg, theme.SlotBorderColor, Config.UI.CompactBorderThickness)

    local fs = CreateText(btn, theme.FontPath, fontSize or Config.UI.SmallFontSize, Config.Colors.TextPrimary.r, Config.Colors.TextPrimary.g, Config.Colors.TextPrimary.b, "CENTER")
    fs:SetPoint("CENTER", btn, "CENTER", 0, 0)
    fs:SetText(labelText or "")
    btn.labelFS = fs

    btn:SetScript("OnEnter", function(selfBtn)
        if not selfBtn.isActive then
            uiKit:ApplyBackdrop(selfBtn, Config.Colors.ButtonHoverBg, theme.Accents.Cyan, Config.UI.CompactBorderThickness)
        end
    end)
    btn:SetScript("OnLeave", function(selfBtn)
        if selfBtn.SetActiveState then
            selfBtn:SetActiveState(selfBtn.isActive == true)
        elseif not selfBtn.isActive then
            uiKit:ApplyBackdrop(selfBtn, Config.Colors.PillInactiveBg, theme.SlotBorderColor, Config.UI.CompactBorderThickness)
        end
    end)
    return btn
end

local function SetPillActiveStyle(btn, isActive)
    local uiKit = GetUIKit()
    local theme = GetTheme()
    btn.isActive = isActive and true or false
    if btn.isActive then
        uiKit:ApplyBackdrop(btn, Config.Colors.PillActiveBg, Config.Colors.PillActiveBorder, Config.UI.CompactBorderThickness)
        if btn.labelFS then
            btn.labelFS:SetTextColor(theme.Accents.Cyan.r, theme.Accents.Cyan.g, theme.Accents.Cyan.b, 1)
        end
    else
        uiKit:ApplyBackdrop(btn, Config.Colors.PillInactiveBg, theme.SlotBorderColor, Config.UI.CompactBorderThickness)
        if btn.labelFS then
            btn.labelFS:SetTextColor(Config.Colors.TextMuted.r, Config.Colors.TextMuted.g, Config.Colors.TextMuted.b, 1)
        end
    end
end

-- ============================================================================
-- 2. OCP Tab Registry (Ready for Chart / Depth / P&L Tabs)
-- ============================================================================
function TerminalWindow:RegisterTab(id, label, buildFn, refreshFn)
    for i = 1, #self.tabs do
        if self.tabs[i].id == id then
            self.tabs[i] = { id = id, label = label, buildFn = buildFn, refreshFn = refreshFn }
            return
        end
    end
    self.tabs[#self.tabs + 1] = {
        id        = id,
        label     = label,
        buildFn   = buildFn,
        refreshFn = refreshFn,
    }
end

function TerminalWindow:SelectTab(tabId)
    self.activeTabId = tabId
    local theme = GetTheme()
    for _, tabDef in ipairs(self.tabs) do
        local btn = self.tabButtons[tabDef.id]
        local isSel = (tabDef.id == tabId)
        if btn then
            if isSel then
                btn.labelFS:SetTextColor(theme.Accents.Cyan.r, theme.Accents.Cyan.g, theme.Accents.Cyan.b, 1)
                btn.underline:Show()
            else
                btn.labelFS:SetTextColor(Config.Colors.TextMuted.r, Config.Colors.TextMuted.g, Config.Colors.TextMuted.b, 1)
                btn.underline:Hide()
            end
        end
        if tabDef.container then
            if isSel then
                tabDef.container:Show()
            else
                tabDef.container:Hide()
            end
        end
    end
    self:Refresh()
end

-- ============================================================================
-- 3. Position Persistence (Strictly Isolated to PGS_EconomyDB.windowPos)
-- ============================================================================
function TerminalWindow:SaveWindowPosition()
    local win = self.frame
    if not win then
        return
    end
    local okL, left = pcall(win.GetLeft, win)
    local okT, top = pcall(win.GetTop, win)
    local okH, uiH = pcall(UIParent.GetHeight, UIParent)
    -- WHY: Frame geometry getters can return Secret numbers in 16001 combat/restricted states; check IsSecret before math.
    local safeLeft = okL and Economy:SafeNumber(left, nil) or nil
    local safeTop = okT and Economy:SafeNumber(top, nil) or nil
    local safeUiH = okH and Economy:SafeNumber(uiH, nil) or nil
    if safeLeft and safeTop and safeUiH then
        local db = Economy:GetDB()
        db.windowPos = {
            point = "TOPLEFT",
            relPoint = "TOPLEFT",
            x = math.floor(safeLeft + 0.5),
            y = math.floor((safeTop - safeUiH) + 0.5),
        }
    end
end

function TerminalWindow:ApplySavedPosition()
    local win = self.frame
    if not win then
        return
    end
    if InCombatLockdown and InCombatLockdown() then
        Economy:RunOutOfCombat("apply_win_pos", function()
            self:ApplySavedPosition()
        end)
        return
    end
    local db = Economy:GetDB()
    local pos = db.windowPos
    win:ClearAllPoints()
    if type(pos) == "table" and Economy:SafeNumber(pos.x, nil) and Economy:SafeNumber(pos.y, nil) then
        win:SetPoint(pos.point or "TOPLEFT", UIParent, pos.relPoint or "TOPLEFT", pos.x, pos.y)
    else
        win:SetPoint(Config.UI.DefaultPoint, UIParent, Config.UI.DefaultPoint, Config.UI.DefaultX, Config.UI.DefaultY)
    end
    GetUIKit():SnapFrameToPixelGrid(win)
end

-- ============================================================================
-- 4. Net Worth & Item Audit Tab Builder & Refresh
-- ============================================================================
local function CreateKpiCard(parent, width, height, titleText, valueColor)
    local uiKit = GetUIKit()
    local theme = GetTheme()
    local card = CreateFrame("Frame", nil, parent)
    MarkOwned(card)
    card:SetSize(width, height)
    uiKit:ApplyBackdrop(card, theme.SlotBgColor, theme.SlotBorderColor, Config.UI.BorderThickness)

    local lbl = CreateText(card, theme.FontPath, Config.UI.KpiLabelFontSize, Config.Colors.TextMuted.r, Config.Colors.TextMuted.g, Config.Colors.TextMuted.b, "LEFT")
    lbl:SetPoint("TOPLEFT", card, "TOPLEFT", 10, -7)
    lbl:SetPoint("TOPRIGHT", card, "TOPRIGHT", -10, -7)
    lbl:SetText(titleText)

    local val = CreateText(card, theme.ValueFontPath, Config.UI.KpiValueFontSize, valueColor.r, valueColor.g, valueColor.b, "LEFT")
    val:SetPoint("LEFT", card, "LEFT", 10, -2)
    val:SetPoint("RIGHT", card, "RIGHT", -10, -2)

    local sub = CreateText(card, theme.FontPath, Config.UI.SmallFontSize, Config.Colors.TextMuted.r, Config.Colors.TextMuted.g, Config.Colors.TextMuted.b, "LEFT")
    sub:SetPoint("BOTTOMLEFT", card, "BOTTOMLEFT", 10, 6)
    sub:SetPoint("BOTTOMRIGHT", card, "BOTTOMRIGHT", -10, 6)

    card.valueFS = val
    card.subFS = sub
    return card
end

local function CreateWealthSegment(parent, colorTbl)
    local uiKit = GetUIKit()
    local theme = GetTheme()
    local bar = CreateFrame("StatusBar", nil, parent)
    MarkOwned(bar)
    bar:SetStatusBarTexture(theme.FlatTexture)
    bar:SetMinMaxValues(0, 1)
    bar:SetValue(1)
    bar:SetStatusBarColor(colorTbl.r, colorTbl.g, colorTbl.b, colorTbl.a or 1)
    uiKit:SetDesiredBarColor(bar, colorTbl)
    uiKit:ApplyBarStyle(bar)
    return bar
end

local function CreateAuditRow(parent, rowWidth, rowHeight, index)
    local uiKit = GetUIKit()
    local theme = GetTheme()
    local uiCfg = Config.UI
    local cols = uiCfg.Columns

    local row = CreateFrame("Button", nil, parent)
    MarkOwned(row)
    row:SetSize(rowWidth, rowHeight)

    local bg = row:CreateTexture(nil, "BACKGROUND")
    MarkOwned(bg)
    bg:SetAllPoints(row)
    local baseBg = (index % 2 == 0) and Config.Colors.RowAltBg or theme.SlotBgColor
    uiKit:SetSolidColor(bg, baseBg.r, baseBg.g, baseBg.b, baseBg.a)
    row.bgTex = bg
    row.baseBg = baseBg

    -- Icon holder inside 1px quality border
    local iconHolder = CreateFrame("Frame", nil, row)
    MarkOwned(iconHolder)
    iconHolder:SetSize(uiCfg.IconSize, uiCfg.IconSize)
    iconHolder:SetPoint("LEFT", row, "LEFT", cols.ItemOffsetX, 0)
    uiKit:ApplyBackdrop(iconHolder, theme.SlotBgColor, theme.SlotBorderColor, uiCfg.CompactBorderThickness)
    row.iconHolder = iconHolder

    local iconTex = iconHolder:CreateTexture(nil, "ARTWORK")
    MarkOwned(iconTex)
    uiKit:AnchorInsideBorder(iconTex, iconHolder, uiCfg.CompactBorderThickness)
    uiKit:CropIcon(iconTex, nil, iconHolder)
    row.iconTex = iconTex

    local nameStartX = cols.ItemOffsetX + uiCfg.IconSize + 6
    local nameWidth = cols.ItemWidth - nameStartX - 6
    local nameFS = CreateText(row, theme.FontPath, uiCfg.RowFontSize, Config.Colors.TextPrimary.r, Config.Colors.TextPrimary.g, Config.Colors.TextPrimary.b, "LEFT")
    nameFS:SetPoint("LEFT", row, "LEFT", nameStartX, 0)
    nameFS:SetWidth(nameWidth)
    row.nameFS = nameFS

    local x = cols.ItemWidth
    local locFS = CreateText(row, theme.FontPath, uiCfg.SmallFontSize, Config.Colors.TextMuted.r, Config.Colors.TextMuted.g, Config.Colors.TextMuted.b, "LEFT")
    locFS:SetPoint("LEFT", row, "LEFT", x, 0)
    locFS:SetWidth(cols.LocWidth)
    row.locFS = locFS
    x = x + cols.LocWidth

    local qtyFS = CreateText(row, theme.ValueFontPath, uiCfg.RowFontSize, Config.Colors.TextPrimary.r, Config.Colors.TextPrimary.g, Config.Colors.TextPrimary.b, "RIGHT")
    qtyFS:SetPoint("LEFT", row, "LEFT", x, 0)
    qtyFS:SetWidth(cols.QtyWidth)
    row.qtyFS = qtyFS
    x = x + cols.QtyWidth

    local verdictFS = CreateText(row, theme.FontPath, uiCfg.SmallFontSize, Config.Colors.TextPrimary.r, Config.Colors.TextPrimary.g, Config.Colors.TextPrimary.b, "CENTER")
    verdictFS:SetPoint("LEFT", row, "LEFT", x, 0)
    verdictFS:SetWidth(cols.VerdictWidth)
    row.verdictFS = verdictFS
    x = x + cols.VerdictWidth

    local netFS = CreateText(row, theme.ValueFontPath, uiCfg.RowFontSize, Config.Colors.TextPrimary.r, Config.Colors.TextPrimary.g, Config.Colors.TextPrimary.b, "RIGHT")
    netFS:SetPoint("LEFT", row, "LEFT", x, 0)
    netFS:SetWidth(cols.NetValWidth)
    row.netFS = netFS
    x = x + cols.NetValWidth

    local deltaFS = CreateText(row, theme.ValueFontPath, uiCfg.RowFontSize, Config.Colors.TextMuted.r, Config.Colors.TextMuted.g, Config.Colors.TextMuted.b, "RIGHT")
    deltaFS:SetPoint("LEFT", row, "LEFT", x, 0)
    deltaFS:SetWidth(cols.DeltaWidth)
    row.deltaFS = deltaFS

    local function ShowRowTooltip(selfRow)
        if selfRow.rowData and selfRow.rowData.itemLink and _G.GameTooltip then
            if Economy.TooltipAppraisal and Economy.TooltipAppraisal.SetExplicitContext then
                Economy.TooltipAppraisal:SetExplicitContext(_G.GameTooltip, selfRow.rowData.itemID, selfRow.rowData.count, false)
            end
            _G.GameTooltip:SetOwner(selfRow, "ANCHOR_RIGHT")
            pcall(_G.GameTooltip.SetHyperlink, _G.GameTooltip, selfRow.rowData.itemLink)
            _G.GameTooltip:Show()
            if Economy.TooltipAppraisal and Economy.TooltipAppraisal.RefreshTooltip then
                Economy.TooltipAppraisal:RefreshTooltip(_G.GameTooltip)
            end
        end
    end

    -- WHY: Expose Blizzard's standard owner.UpdateTooltip contract so Shift press/release refreshes /econ row tooltips on Frame 0.
    row.UpdateTooltip = ShowRowTooltip

    row:SetScript("OnEnter", function(selfRow)
        local hover = Config.Colors.RowHoverBg
        uiKit:SetSolidColor(selfRow.bgTex, hover.r, hover.g, hover.b, hover.a)
        ShowRowTooltip(selfRow)
    end)
    row:SetScript("OnLeave", function(selfRow)
        local b = selfRow.baseBg
        uiKit:SetSolidColor(selfRow.bgTex, b.r, b.g, b.b, b.a)
        if Economy.TooltipAppraisal and Economy.TooltipAppraisal.ClearExplicitContext and _G.GameTooltip then
            Economy.TooltipAppraisal:ClearExplicitContext(_G.GameTooltip)
        end
        if _G.GameTooltip and _G.GameTooltip:IsOwned(selfRow) then
            _G.GameTooltip:Hide()
        end
    end)
    row:SetScript("OnClick", function(selfRow)
        if not selfRow.rowData then
            return
        end
        if IsShiftKeyDown and IsShiftKeyDown() then
            if selfRow.rowData.itemLink and type(ChatEdit_InsertLink) == "function" then
                pcall(ChatEdit_InsertLink, selfRow.rowData.itemLink)
            end
            return
        end
        if selfRow.rowData.itemID and Economy.MarketChartTab and Economy.MarketChartTab.OpenForItem then
            Economy.MarketChartTab:OpenForItem(selfRow.rowData.itemID)
        end
    end)

    row:Hide()
    return row
end

local function BuildNetWorthTab(container)
    local uiKit = GetUIKit()
    local theme = GetTheme()
    local uiCfg = Config.UI
    local pad = uiCfg.Padding
    local gap = uiCfg.Gap
    local contentW = uiCfg.WindowWidth - (pad * 2)

    local tabState = {
        kpiCards     = {},
        filterPills  = {},
        rows         = {},
    }
    container.netWorthState = tabState

    -- 1. KPI Summary Strip (4 equal cards)
    local cardCount = uiCfg.KpiCount
    local cardGap = gap
    local cardW = uiKit:RoundToPixel((contentW - ((cardCount - 1) * cardGap)) / cardCount, container)
    local kpiDefs = {
        { title = "TOTAL NET WORTH",  color = Config.Colors.TextPrimary },
        { title = "LIQUID GOLD",      color = Config.Colors.LiquidGold },
        { title = "AUCTIONABLE",      color = Config.Colors.Auction },
        { title = "SAFE TO VENDOR",   color = Config.Colors.Vendor },
    }
    for i = 1, cardCount do
        local card = CreateKpiCard(container, cardW, uiCfg.KpiHeight, kpiDefs[i].title, kpiDefs[i].color)
        if i == 1 then
            card:SetPoint("TOPLEFT", container, "TOPLEFT", pad, -gap)
        else
            card:SetPoint("LEFT", tabState.kpiCards[i - 1], "RIGHT", cardGap, 0)
        end
        if i == cardCount then
            card:SetPoint("TOPRIGHT", container, "TOPRIGHT", -pad, -gap)
        end
        tabState.kpiCards[i] = card
    end

    -- 2. Segmented Wealth Breakdown Bar + Inline Legend
    local barWrap = CreateFrame("Frame", nil, container)
    MarkOwned(barWrap)
    barWrap:SetSize(contentW, uiCfg.WealthBarHeight)
    barWrap:SetPoint("TOPLEFT", tabState.kpiCards[1], "BOTTOMLEFT", 0, -gap)
    barWrap:SetPoint("TOPRIGHT", tabState.kpiCards[cardCount], "BOTTOMRIGHT", 0, -gap)
    uiKit:ApplyBackdrop(barWrap, theme.InputBgColor, theme.SlotBorderColor, uiCfg.CompactBorderThickness)
    tabState.barWrap = barWrap

    local barInner = CreateFrame("Frame", nil, barWrap)
    MarkOwned(barInner)
    uiKit:AnchorInsideBorder(barInner, barWrap, uiCfg.CompactBorderThickness)
    tabState.barInner = barInner

    tabState.goldSeg = CreateWealthSegment(barInner, Config.Colors.LiquidGold)
    tabState.bagsSeg = CreateWealthSegment(barInner, Config.Colors.BagsBar)
    tabState.bankSeg = CreateWealthSegment(barInner, Config.Colors.BankBar)

    local legendFS = CreateText(container, theme.FontPath, uiCfg.SmallFontSize, Config.Colors.TextMuted.r, Config.Colors.TextMuted.g, Config.Colors.TextMuted.b, "LEFT")
    legendFS:SetPoint("TOPLEFT", barWrap, "BOTTOMLEFT", 2, -4)
    legendFS:SetPoint("TOPRIGHT", barWrap, "BOTTOMRIGHT", -2, -4)
    legendFS:SetHeight(uiCfg.WealthLegendHeight)
    tabState.legendFS = legendFS

    -- 3. Filter & Sort Toolbar
    local toolbar = CreateFrame("Frame", nil, container)
    MarkOwned(toolbar)
    toolbar:SetHeight(uiCfg.FilterBarHeight)
    toolbar:SetPoint("TOPLEFT", legendFS, "BOTTOMLEFT", -2, -gap)
    toolbar:SetPoint("TOPRIGHT", legendFS, "BOTTOMRIGHT", 2, -gap)

    local prevPill = nil
    for _, fDef in ipairs(uiCfg.FilterDefinitions) do
        local pill = CreateStyledButton(toolbar, 92, uiCfg.FilterPillHeight, fDef.label, uiCfg.SmallFontSize)
        pill.filterKey = fDef.key
        pill.baseLabel = fDef.label
        pill.SetActiveState = function(selfBtn, active)
            SetPillActiveStyle(selfBtn, active)
        end
        if not prevPill then
            pill:SetPoint("LEFT", toolbar, "LEFT", 0, 0)
        else
            pill:SetPoint("LEFT", prevPill, "RIGHT", uiCfg.SmallGap, 0)
        end
        pill:SetScript("OnClick", function(selfBtn)
            local db = Economy:GetDB()
            db.settings.filter = selfBtn.filterKey
            TerminalWindow.scrollOffset = 0
            TerminalWindow:Refresh()
        end)
        tabState.filterPills[fDef.key] = pill
        prevPill = pill
    end

    local sortBtn = CreateStyledButton(toolbar, uiCfg.SortBtnWidth, uiCfg.FilterPillHeight, uiCfg.SortLabels.value, uiCfg.SmallFontSize)
    sortBtn:SetPoint("RIGHT", toolbar, "RIGHT", 0, 0)
    sortBtn:SetScript("OnClick", function()
        local db = Economy:GetDB()
        db.settings.sortBy = (db.settings.sortBy == "value") and "profit" or "value"
        TerminalWindow.scrollOffset = 0
        TerminalWindow:Refresh()
    end)
    tabState.sortBtn = sortBtn

    tabState.locButtons = {}
    local rightAnchor = sortBtn
    for idx = #uiCfg.LocationDefinitions, 1, -1 do
        local lDef = uiCfg.LocationDefinitions[idx]
        local lBtn = CreateStyledButton(toolbar, uiCfg.LocationBtnWidth, uiCfg.FilterPillHeight, lDef.label, uiCfg.SmallFontSize)
        lBtn.locKey = lDef.key
        lBtn.SetActiveState = function(selfBtn, active)
            SetPillActiveStyle(selfBtn, active)
        end
        local gapX = (idx == #uiCfg.LocationDefinitions) and -gap or -uiCfg.SmallGap
        lBtn:SetPoint("RIGHT", rightAnchor, "LEFT", gapX, 0)
        lBtn:SetScript("OnClick", function(selfBtn)
            local db = Economy:GetDB()
            db.settings.location = selfBtn.locKey
            TerminalWindow.scrollOffset = 0
            TerminalWindow:Refresh()
        end)
        tabState.locButtons[lDef.key] = lBtn
        rightAnchor = lBtn
    end

    -- 4. Pooled Scrollable Audit List
    local listFrame = CreateFrame("Frame", nil, container)
    MarkOwned(listFrame)
    listFrame:SetPoint("TOPLEFT", toolbar, "BOTTOMLEFT", 0, -gap)
    listFrame:SetPoint("TOPRIGHT", toolbar, "BOTTOMRIGHT", 0, -gap)
    listFrame:SetHeight(uiCfg.ListHeaderHeight + (uiCfg.VisibleRows * uiCfg.RowHeight) + (uiCfg.BorderThickness * 2))
    uiKit:ApplyBackdrop(listFrame, theme.InputBgColor, theme.SlotBorderColor, uiCfg.BorderThickness)

    local listHdr = CreateFrame("Frame", nil, listFrame)
    MarkOwned(listHdr)
    listHdr:SetPoint("TOPLEFT", listFrame, "TOPLEFT", uiCfg.BorderThickness, -uiCfg.BorderThickness)
    listHdr:SetPoint("TOPRIGHT", listFrame, "TOPRIGHT", -uiCfg.BorderThickness, -uiCfg.BorderThickness)
    listHdr:SetHeight(uiCfg.ListHeaderHeight)
    local hdrBg = listHdr:CreateTexture(nil, "BACKGROUND")
    MarkOwned(hdrBg)
    hdrBg:SetAllPoints(listHdr)
    uiKit:SetSolidColor(hdrBg, theme.HeaderBgColor.r, theme.HeaderBgColor.g, theme.HeaderBgColor.b, theme.HeaderBgColor.a)

    local cols = uiCfg.Columns
    local hdrDefs = {
        { text = "ITEM",      x = cols.ItemOffsetX, w = cols.ItemWidth - cols.ItemOffsetX, align = "LEFT" },
        { text = "LOCATION",  x = cols.ItemWidth, w = cols.LocWidth, align = "LEFT" },
        { text = "QTY",       x = cols.ItemWidth + cols.LocWidth, w = cols.QtyWidth, align = "RIGHT" },
        { text = "VERDICT",   x = cols.ItemWidth + cols.LocWidth + cols.QtyWidth, w = cols.VerdictWidth, align = "CENTER" },
        { text = "NET VALUE", x = cols.ItemWidth + cols.LocWidth + cols.QtyWidth + cols.VerdictWidth, w = cols.NetValWidth, align = "RIGHT" },
        { text = "VS VENDOR", x = cols.ItemWidth + cols.LocWidth + cols.QtyWidth + cols.VerdictWidth + cols.NetValWidth, w = cols.DeltaWidth, align = "RIGHT" },
    }
    for _, hd in ipairs(hdrDefs) do
        local hfs = CreateText(listHdr, theme.FontPath, uiCfg.SmallFontSize, Config.Colors.TextMuted.r, Config.Colors.TextMuted.g, Config.Colors.TextMuted.b, hd.align)
        hfs:SetPoint("LEFT", listHdr, "LEFT", hd.x, 0)
        hfs:SetWidth(hd.w)
        hfs:SetText(hd.text)
    end

    local rowAreaWidth = contentW - (uiCfg.BorderThickness * 2) - uiCfg.ScrollbarWidth - 4
    local rowsClip = CreateFrame("Frame", nil, listFrame)
    MarkOwned(rowsClip)
    rowsClip:SetPoint("TOPLEFT", listHdr, "BOTTOMLEFT", 0, 0)
    rowsClip:SetPoint("BOTTOMRIGHT", listFrame, "BOTTOMRIGHT", -(uiCfg.BorderThickness + uiCfg.ScrollbarWidth + 4), uiCfg.BorderThickness)

    for i = 1, uiCfg.VisibleRows do
        local row = CreateAuditRow(rowsClip, rowAreaWidth, uiCfg.RowHeight, i)
        row:SetPoint("TOPLEFT", rowsClip, "TOPLEFT", 0, -((i - 1) * uiCfg.RowHeight))
        tabState.rows[i] = row
    end

    local emptyFS = CreateText(rowsClip, theme.FontPath, uiCfg.RowFontSize, Config.Colors.TextMuted.r, Config.Colors.TextMuted.g, Config.Colors.TextMuted.b, "CENTER")
    emptyFS:SetPoint("CENTER", rowsClip, "CENTER", 0, 0)
    emptyFS:SetWidth(rowAreaWidth - 40)
    if emptyFS.SetWordWrap then
        emptyFS:SetWordWrap(true)
    end
    emptyFS:SetText(uiCfg.EmptyListMessage)
    emptyFS:Hide()
    tabState.emptyFS = emptyFS

    -- Visual Scrollbar Track & Thumb
    local scrollTrack = CreateFrame("Frame", nil, listFrame)
    MarkOwned(scrollTrack)
    scrollTrack:SetWidth(uiCfg.ScrollbarWidth)
    scrollTrack:SetPoint("TOPRIGHT", listHdr, "BOTTOMRIGHT", -2, -2)
    scrollTrack:SetPoint("BOTTOMRIGHT", listFrame, "BOTTOMRIGHT", -uiCfg.BorderThickness - 2, uiCfg.BorderThickness + 2)
    local trackTex = scrollTrack:CreateTexture(nil, "BACKGROUND")
    MarkOwned(trackTex)
    trackTex:SetAllPoints(scrollTrack)
    uiKit:SetSolidColor(trackTex, Config.Colors.ScrollTrackBg.r, Config.Colors.ScrollTrackBg.g, Config.Colors.ScrollTrackBg.b, Config.Colors.ScrollTrackBg.a)
    tabState.scrollTrack = scrollTrack

    local scrollThumb = scrollTrack:CreateTexture(nil, "ARTWORK")
    MarkOwned(scrollThumb)
    scrollThumb:SetWidth(uiCfg.ScrollbarWidth - 2)
    uiKit:SetSolidColor(scrollThumb, Config.Colors.ScrollThumbBg.r, Config.Colors.ScrollThumbBg.g, Config.Colors.ScrollThumbBg.b, Config.Colors.ScrollThumbBg.a)
    tabState.scrollThumb = scrollThumb

    listFrame:EnableMouseWheel(true)
    listFrame:SetScript("OnMouseWheel", function(_, delta)
        local snap = TerminalWindow.lastSnapshot
        local totalRows = snap and #snap.rows or 0
        local maxOffset = math.max(0, totalRows - uiCfg.VisibleRows)
        if delta < 0 then
            TerminalWindow.scrollOffset = math.min(maxOffset, TerminalWindow.scrollOffset + uiCfg.ScrollStepRows)
        else
            TerminalWindow.scrollOffset = math.max(0, TerminalWindow.scrollOffset - uiCfg.ScrollStepRows)
        end
        TerminalWindow:RenderNetWorthRows(container)
    end)
end

local function RefreshNetWorthTab(container)
    local tabState = container and container.netWorthState
    if not tabState then
        return
    end
    local snap = Economy.InventoryService:BuildValuationSnapshot()
    TerminalWindow.lastSnapshot = snap
    local t = snap.totals
    local counts = snap.counts
    local uiCfg = Config.UI

    -- 1. KPI Cards
    local totalNet = t.totalNetWorth or 0
    local scopeDesc = (snap.scope == "account")
        and string.format("%d chars · Bank: %s", snap.charCount, snap.bankAgeText)
        or string.format("Bank cache: %s", snap.bankAgeText)

    tabState.kpiCards[1].valueFS:SetText(Economy:FormatMoney(totalNet, false))
    tabState.kpiCards[1].subFS:SetText(scopeDesc)

    local goldPct = (totalNet > 0) and math.floor(((t.liquidGold / totalNet) * 100) + 0.5) or 0
    tabState.kpiCards[2].valueFS:SetText(Economy:FormatMoney(t.liquidGold, false))
    tabState.kpiCards[2].subFS:SetText(string.format("%d%% of total net worth", goldPct))

    tabState.kpiCards[3].valueFS:SetText(Economy:FormatMoney(t.auctionableValue, false))
    tabState.kpiCards[3].subFS:SetText(string.format("%d items worth listing", counts.auction))

    tabState.kpiCards[4].valueFS:SetText(Economy:FormatMoney(t.vendorClutterValue, false))
    tabState.kpiCards[4].subFS:SetText(string.format("%d clutter / grey items", counts.vendor))

    -- 2. Segmented Wealth Bar
    local okW, barInnerW = pcall(tabState.barInner.GetWidth, tabState.barInner)
    local rawBarW = okW and Economy:SafeNumber(barInnerW, nil) or nil
    local safeBarW = (rawBarW and rawBarW > 0) and rawBarW or (uiCfg.WindowWidth - (uiCfg.Padding * 2) - 2)
    local prevAnchor = nil
    local segments = {
        { bar = tabState.goldSeg, val = t.liquidGold or 0 },
        { bar = tabState.bagsSeg, val = t.bagsValue or 0 },
        { bar = tabState.bankSeg, val = t.bankValue or 0 },
    }
    local remainingW = safeBarW
    for idx = 1, #segments do
        local seg = segments[idx]
        local w = 0
        if totalNet > 0 and seg.val > 0 then
            w = math.floor((seg.val / totalNet) * safeBarW + 0.5)
            w = math.max(2, math.min(remainingW, w))
        end
        if w > 0 and remainingW > 0 then
            seg.bar:ClearAllPoints()
            if not prevAnchor then
                seg.bar:SetPoint("TOPLEFT", tabState.barInner, "TOPLEFT", 0, 0)
                seg.bar:SetPoint("BOTTOMLEFT", tabState.barInner, "BOTTOMLEFT", 0, 0)
            else
                seg.bar:SetPoint("TOPLEFT", prevAnchor, "TOPRIGHT", 0, 0)
                seg.bar:SetPoint("BOTTOMLEFT", prevAnchor, "BOTTOMRIGHT", 0, 0)
            end
            seg.bar:SetWidth(w)
            seg.bar:Show()
            prevAnchor = seg.bar
            remainingW = remainingW - w
        else
            seg.bar:Hide()
        end
    end

    local goldHex = Economy:ColorToHex(Config.Colors.LiquidGold)
    local bagsHex = Economy:ColorToHex(Config.Colors.BagsBar)
    local bankHex = Economy:ColorToHex(Config.Colors.BankBar)
    tabState.legendFS:SetText(string.format(
        "%sGold|r %s   ·   %sBags|r %s   ·   %sBank|r %s",
        goldHex, Economy:FormatMoney(t.liquidGold, true),
        bagsHex, Economy:FormatMoney(t.bagsValue, true),
        bankHex, Economy:FormatMoney(t.bankValue, true)
    ))

    -- 3. Filter Pills, Location & Sort Buttons
    for _, fDef in ipairs(uiCfg.FilterDefinitions) do
        local pill = tabState.filterPills[fDef.key]
        if pill then
            local c = counts[fDef.key] or 0
            pill.labelFS:SetText(string.format("%s (%d)", pill.baseLabel, c))
            pill:SetWidth(math.max(82, (pill.labelFS:GetStringWidth() or 60) + uiCfg.FilterPillPadX))
            SetPillActiveStyle(pill, snap.filter == fDef.key)
        end
    end
    for locKey, lBtn in pairs(tabState.locButtons) do
        SetPillActiveStyle(lBtn, snap.location == locKey)
    end
    tabState.sortBtn.labelFS:SetText(uiCfg.SortLabels[snap.sortBy] or uiCfg.SortLabels.value)

    TerminalWindow:RenderNetWorthRows(container)
end

function TerminalWindow:RenderNetWorthRows(container)
    local tabState = container and container.netWorthState
    local snap = self.lastSnapshot
    if not tabState or not snap then
        return
    end
    local uiKit = GetUIKit()
    local theme = GetTheme()
    local uiCfg = Config.UI
    local rowsData = snap.rows or {}
    local totalRows = #rowsData
    local maxOffset = math.max(0, totalRows - uiCfg.VisibleRows)
    if self.scrollOffset > maxOffset then
        self.scrollOffset = maxOffset
    end

    if totalRows == 0 then
        tabState.emptyFS:Show()
    else
        tabState.emptyFS:Hide()
    end

    local verdictColors = {
        AUCTION    = Config.Colors.Auction,
        STACK      = Config.Colors.StackKeep,
        VENDOR     = Config.Colors.Vendor,
        NO_AH_DATA = Config.Colors.NoData,
        SOULBOUND  = Config.Colors.Soulbound,
    }

    for i = 1, uiCfg.VisibleRows do
        local rowFrame = tabState.rows[i]
        local data = rowsData[self.scrollOffset + i]
        if data then
            rowFrame.rowData = data
            rowFrame.iconTex:SetTexture(data.icon or "Interface\\Icons\\INV_Misc_QuestionMark")

            local qr, qg, qb = _G.PGS.ColorUtil:GetItemQualityColor(data.quality or data.itemLink)
            if qr and qg and qb then
                uiKit:SetBorderColor(rowFrame.iconHolder, qr, qg, qb, 1)
                rowFrame.nameFS:SetTextColor(qr, qg, qb, 1)
            else
                local fallbackQ = Config.Colors.UnknownQuality
                uiKit:SetBorderColor(rowFrame.iconHolder, theme.SlotBorderColor.r, theme.SlotBorderColor.g, theme.SlotBorderColor.b, 1)
                rowFrame.nameFS:SetTextColor(fallbackQ.r, fallbackQ.g, fallbackQ.b, 1)
            end
            rowFrame.nameFS:SetText(data.name)

            local locLabel = (data.location == "bank") and "Bank" or "Bags"
            if snap.scope == "account" then
                local shortChar = string.sub(data.charName or "", 1, Config.Inventory.DefaultAccountTagLen)
                rowFrame.locFS:SetText(shortChar .. " · " .. locLabel)
            else
                rowFrame.locFS:SetText(locLabel)
            end

            rowFrame.qtyFS:SetText("x" .. tostring(data.count or 1))

            local vColor = verdictColors[data.verdict] or Config.Colors.NoData
            rowFrame.verdictFS:SetTextColor(vColor.r, vColor.g, vColor.b, 1)
            rowFrame.verdictFS:SetText(uiCfg.VerdictLabels[data.verdict] or data.verdict)

            rowFrame.netFS:SetText(Economy:FormatMoney(data.effectiveTotal or 0))

            if data.verdict == "AUCTION" and (data.deltaOverVendor or 0) ~= 0 then
                rowFrame.deltaFS:SetTextColor(Config.Colors.Auction.r, Config.Colors.Auction.g, Config.Colors.Auction.b, 1)
                rowFrame.deltaFS:SetText(Economy:FormatSignedMoney(data.deltaOverVendor))
            elseif data.verdict == "STACK" and (data.deltaOverVendor or 0) ~= 0 then
                rowFrame.deltaFS:SetTextColor(Config.Colors.StackKeep.r, Config.Colors.StackKeep.g, Config.Colors.StackKeep.b, 1)
                rowFrame.deltaFS:SetText(Economy:FormatSignedMoney(data.deltaOverVendor))
            elseif data.verdict == "VENDOR" and data.marketUnit and (data.deltaOverVendor or 0) < 0 then
                rowFrame.deltaFS:SetTextColor(Config.Colors.TextMuted.r, Config.Colors.TextMuted.g, Config.Colors.TextMuted.b, 1)
                rowFrame.deltaFS:SetText(Economy:FormatSignedMoney(data.deltaOverVendor))
            else
                rowFrame.deltaFS:SetTextColor(Config.Colors.TextMuted.r, Config.Colors.TextMuted.g, Config.Colors.TextMuted.b, 1)
                rowFrame.deltaFS:SetText("--")
            end

            rowFrame:Show()
        else
            rowFrame.rowData = nil
            rowFrame:Hide()
        end
    end

    -- Update Scrollbar Thumb
    local track = tabState.scrollTrack
    local thumb = tabState.scrollThumb
    local okH, trackH = pcall(track.GetHeight, track)
    local rawTrackH = okH and Economy:SafeNumber(trackH, nil) or nil
    local safeTrackH = (rawTrackH and rawTrackH > 0) and rawTrackH or (uiCfg.VisibleRows * uiCfg.RowHeight)
    if totalRows <= uiCfg.VisibleRows then
        thumb:Hide()
    else
        local thumbH = math.max(uiCfg.ScrollbarMinThumbPx, math.floor((uiCfg.VisibleRows / totalRows) * safeTrackH))
        local availSlide = math.max(1, safeTrackH - thumbH)
        local ratio = (maxOffset > 0) and (self.scrollOffset / maxOffset) or 0
        local thumbTop = -math.floor(ratio * availSlide)
        thumb:ClearAllPoints()
        thumb:SetPoint("TOP", track, "TOP", 0, thumbTop)
        thumb:SetHeight(thumbH)
        thumb:Show()
    end
end

-- ============================================================================
-- 5. Main Window Shell & Lifecycle
-- ============================================================================
function TerminalWindow:BuildWindow()
    if self.frame then
        return self.frame
    end
    local uiKit = GetUIKit()
    local theme = GetTheme()
    local uiCfg = Config.UI

    local win = CreateFrame("Frame", uiCfg.WindowName, UIParent)
    MarkOwned(win)
    win:SetSize(uiCfg.WindowWidth, uiCfg.WindowHeight)
    win:SetFrameStrata("HIGH")
    win:SetClampedToScreen(true)
    win:SetMovable(true)
    win:EnableMouse(true)
    win:EnableKeyboard(false)
    uiKit:ApplyBackdrop(win, theme.BackdropColor, theme.BorderColor, uiCfg.BorderThickness)
    win:Hide()
    self.frame = win

    -- WHY: Mutating Blizzard's global _G.UISpecialFrames taints CloseSpecialWindows() -> CloseAllWindows()
    -- with [PGS_Economy] on ESC, causing ADDON_ACTION_BLOCKED in ActionBar.lua:210/213 UpdateShownButtons in combat.
    -- Use out-of-combat keyboard handling on this unsecure PGS frame instead.
    win:HookScript("OnShow", function(selfWin)
        -- WHY: EnableKeyboard and SetPropagateKeyboardInput are combat-protected in WoW 16001;
        -- guard with not InCombatLockdown() so keyboard capture never triggers ADDON_ACTION_BLOCKED.
        if not (InCombatLockdown and InCombatLockdown()) then
            selfWin:EnableKeyboard(true)
            if selfWin.SetPropagateKeyboardInput then
                pcall(selfWin.SetPropagateKeyboardInput, selfWin, true)
            end
        end
    end)

    win:HookScript("OnHide", function(selfWin)
        -- WHY: EnableKeyboard is combat-protected in WoW 16001; guard with not InCombatLockdown()
        -- and defer cleanup until PLAYER_REGEN_ENABLED if the frame hides during combat.
        if not (InCombatLockdown and InCombatLockdown()) then
            selfWin:EnableKeyboard(false)
        else
            Economy:RunOutOfCombat("disable_terminal_keyboard", function()
                if selfWin and not SafeBool(selfWin:IsShown()) then
                    selfWin:EnableKeyboard(false)
                end
            end)
        end
    end)

    win:SetScript("OnKeyDown", function(selfWin, key)
        -- WHY: OnKeyDown key arguments can become Secret Values in WoW 16001; check Economy:IsSecret(key)
        -- BEFORE comparing key == "ESCAPE" or branching to avoid Secret Value runtime errors.
        if Economy:IsSecret(key) then
            return
        end
        if key == "ESCAPE" then
            -- WHY: SetPropagateKeyboardInput is combat-protected in WoW 16001; guard with not InCombatLockdown()
            -- before consuming ESC so GameMenu does not open behind the window, while unsecure selfWin:Hide() stays safe.
            if not (InCombatLockdown and InCombatLockdown()) then
                if selfWin.SetPropagateKeyboardInput then
                    pcall(selfWin.SetPropagateKeyboardInput, selfWin, false)
                end
            end
            selfWin:Hide()
        else
            -- WHY: SetPropagateKeyboardInput is combat-protected in WoW 16001; guard with not InCombatLockdown()
            -- while ensuring normal non-ESCAPE keybinds continue passing through uninterrupted.
            if not (InCombatLockdown and InCombatLockdown()) then
                if selfWin.SetPropagateKeyboardInput then
                    pcall(selfWin.SetPropagateKeyboardInput, selfWin, true)
                end
            end
        end
    end)

    -- 1. Header Chrome
    local header = CreateFrame("Frame", nil, win)
    MarkOwned(header)
    header:SetHeight(uiCfg.HeaderHeight)
    header:SetPoint("TOPLEFT", win, "TOPLEFT", uiCfg.BorderThickness, -uiCfg.BorderThickness)
    header:SetPoint("TOPRIGHT", win, "TOPRIGHT", -uiCfg.BorderThickness, -uiCfg.BorderThickness)
    header:EnableMouse(true)
    header:RegisterForDrag("LeftButton")
    local hdrBg = header:CreateTexture(nil, "BACKGROUND")
    MarkOwned(hdrBg)
    hdrBg:SetAllPoints(header)
    uiKit:SetSolidColor(hdrBg, theme.HeaderBgColor.r, theme.HeaderBgColor.g, theme.HeaderBgColor.b, theme.HeaderBgColor.a)

    local hdrDivider = win:CreateTexture(nil, "ARTWORK")
    MarkOwned(hdrDivider)
    hdrDivider:SetHeight(uiKit:GetPixelSize(1, win))
    hdrDivider:SetPoint("TOPLEFT", header, "BOTTOMLEFT", 0, 0)
    hdrDivider:SetPoint("TOPRIGHT", header, "BOTTOMRIGHT", 0, 0)
    uiKit:SetSolidColor(hdrDivider, Config.Colors.DividerColor.r, Config.Colors.DividerColor.g, Config.Colors.DividerColor.b, Config.Colors.DividerColor.a)

    -- CRITICAL: saveKey = nil so PGS_Economy saves ONLY to PGS_EconomyDB.windowPos, never PGS_SavedVars.
    uiKit:AttachSnapDragHandlers(header, win, nil, function()
        TerminalWindow:SaveWindowPosition()
    end)

    local titleFS = CreateText(header, theme.FontPath, uiCfg.TitleFontSize, theme.Accents.Cyan.r, theme.Accents.Cyan.g, theme.Accents.Cyan.b, "LEFT")
    titleFS:SetPoint("LEFT", header, "LEFT", uiCfg.Padding, 0)
    titleFS:SetText(uiCfg.WindowTitle)

    local closeBtn = CreateFrame("Button", nil, header)
    MarkOwned(closeBtn)
    uiKit:SkinCloseButton(closeBtn, header, uiCfg.HeaderCloseOffsetX, uiCfg.HeaderCloseOffsetY, nil, false)
    closeBtn:SetScript("OnClick", function()
        TerminalWindow:Hide()
    end)

    local rescanBtn = CreateStyledButton(header, uiCfg.HeaderRescanWidth, uiCfg.HeaderButtonHeight, uiCfg.RefreshButtonLabel, uiCfg.SmallFontSize)
    rescanBtn:SetPoint("RIGHT", closeBtn, "LEFT", -uiCfg.Gap, 0)
    rescanBtn.refreshSeq = 0
    rescanBtn:SetScript("OnClick", function(selfBtn)
        Economy.InventoryService:ScanAllAvailable(false)
        selfBtn.refreshSeq = selfBtn.refreshSeq + 1
        local seq = selfBtn.refreshSeq
        selfBtn.labelFS:SetText(uiCfg.RefreshDoneLabel)
        if type(C_Timer) == "table" and type(C_Timer.After) == "function" then
            C_Timer.After(uiCfg.RefreshFeedbackSec, function()
                if selfBtn.refreshSeq == seq and selfBtn.labelFS then
                    selfBtn.labelFS:SetText(uiCfg.RefreshButtonLabel)
                end
            end)
        end
    end)
    rescanBtn:HookScript("OnEnter", function(selfBtn)
        if _G.GameTooltip then
            _G.GameTooltip:SetOwner(selfBtn, "ANCHOR_BOTTOM")
            _G.GameTooltip:AddLine("Refresh Inventory", 1, 1, 1)
            _G.GameTooltip:AddLine("Recalculates bags, open bank, and gold. Market prices update automatically on login or /reload.", 0.75, 0.80, 0.88, true)
            _G.GameTooltip:Show()
        end
    end)
    rescanBtn:HookScript("OnLeave", function(selfBtn)
        if _G.GameTooltip and _G.GameTooltip:IsOwned(selfBtn) then
            _G.GameTooltip:Hide()
        end
    end)

    local scanAHBtn = CreateStyledButton(header, uiCfg.HeaderScanAHWidth, uiCfg.HeaderButtonHeight, uiCfg.ScanAHButtonLabel, uiCfg.SmallFontSize)
    scanAHBtn:SetPoint("RIGHT", rescanBtn, "LEFT", -uiCfg.Gap, 0)
    scanAHBtn.scanDoneSeq = 0
    scanAHBtn.flashDone = false
    scanAHBtn.SetActiveState = function()
        TerminalWindow:UpdateScanAHButton()
    end
    scanAHBtn:SetScript("OnClick", function()
        local svc = Economy.AuctionScanService
        if not svc or type(svc.StartScan) ~= "function" then
            return
        end
        local ok, errMsg = svc:StartScan()
        if not ok and errMsg then
            Economy:Print(errMsg)
        end
        TerminalWindow:UpdateScanAHButton()
    end)
    scanAHBtn:HookScript("OnEnter", function(selfBtn)
        if not _G.GameTooltip or Economy:IsForbiddenFrame(_G.GameTooltip) then
            return
        end
        if InCombatLockdown and InCombatLockdown() then
            -- WHY: Never call GameTooltip:Show() from addon code during InCombatLockdown() so GameTooltip sizing is never tainted in combat.
            return
        end
        local svc = Economy.AuctionScanService
        local isOpen = (svc and type(svc.IsAuctionHouseOpen) == "function") and SafeBool(svc:IsAuctionHouseOpen()) or false
        local isScanning = (svc and type(svc.IsScanning) == "function") and SafeBool(svc:IsScanning()) or false
        local isBrowse = (svc and type(svc.IsBrowseMode) == "function") and SafeBool(svc:IsBrowseMode()) or false

        -- WHY: Guard numeric AH scan stats with SafeNumber before comparisons, arithmetic, or string.format in WoW 16001.
        local progress = (svc and type(svc.GetScanProgress) == "function") and Economy:SafeNumber(svc:GetScanProgress(), 0) or 0
        local count = (svc and type(svc.GetScannedItemCount) == "function") and Economy:SafeNumber(svc:GetScannedItemCount(), 0) or 0
        local cdRem = (svc and type(svc.GetCooldownRemaining) == "function") and Economy:SafeNumber(svc:GetCooldownRemaining(), 0) or 0
        local liveTs = nil
        if svc and type(svc.GetLastScanTimestamp) == "function" then
            liveTs = Economy:SafeNumber(svc:GetLastScanTimestamp(), nil)
        end

        local cPrimary = Config.Colors.TextPrimary
        local cMuted = Config.Colors.TextMuted
        local cOnline = Config.Colors.StatusOnline
        local cWarn = Config.Colors.StatusWarn
        local cDanger = Config.Colors.TextDanger

        _G.GameTooltip:SetOwner(selfBtn, "ANCHOR_BOTTOM")
        _G.GameTooltip:AddLine("Live Auction House Scan", cPrimary.r, cPrimary.g, cPrimary.b)
        _G.GameTooltip:AddLine("Scans all current AH buyout prices directly in-game and updates prices immediately with no /reload required.", cMuted.r, cMuted.g, cMuted.b, true)

        if isScanning then
            local wholeCount = math.floor(count)
            if progress > 0 then
                _G.GameTooltip:AddLine(string.format("Status: Scanning AH listings (%d%%)...", progress), cWarn.r, cWarn.g, cWarn.b, true)
            elseif wholeCount > 0 then
                _G.GameTooltip:AddLine(string.format("Status: Scanning AH listings (%d items)...", wholeCount), cWarn.r, cWarn.g, cWarn.b, true)
            else
                _G.GameTooltip:AddLine("Status: Waiting for Auction House response...", cWarn.r, cWarn.g, cWarn.b, true)
            end
        elseif cdRem > 0 then
            if isBrowse then
                _G.GameTooltip:AddLine(string.format("Cooldown: %ds remaining.", cdRem), cWarn.r, cWarn.g, cWarn.b, true)
            else
                local mins = math.floor(cdRem / Config.Inventory.SecondsPerMinute)
                local secs = cdRem % Config.Inventory.SecondsPerMinute
                _G.GameTooltip:AddLine(string.format("Cooldown: %dm %ds remaining (Blizzard 15m full-scan limit).", mins, secs), cWarn.r, cWarn.g, cWarn.b, true)
            end
        elseif isOpen then
            _G.GameTooltip:AddLine("Status: Auction House open — click to run full scan.", cOnline.r, cOnline.g, cOnline.b, true)
        else
            _G.GameTooltip:AddLine("Status: Open the Auction House window at an Auctioneer first.", cDanger.r, cDanger.g, cDanger.b, true)
        end

        if liveTs and liveTs > 0 then
            _G.GameTooltip:AddLine("Last Live AH Scan: " .. Economy:FormatRelativeAge(liveTs), cMuted.r, cMuted.g, cMuted.b)
        end
        _G.GameTooltip:Show()
    end)
    scanAHBtn:HookScript("OnLeave", function(selfBtn)
        if _G.GameTooltip and not Economy:IsForbiddenFrame(_G.GameTooltip) and _G.GameTooltip:IsOwned(selfBtn) then
            _G.GameTooltip:Hide()
        end
    end)
    win.scanAHBtn = scanAHBtn

    local statusPill = CreateFrame("Frame", nil, header)
    MarkOwned(statusPill)
    statusPill:SetSize(uiCfg.HeaderStatusMinWidth, uiCfg.HeaderStatusHeight)
    statusPill:SetPoint("RIGHT", scanAHBtn, "LEFT", -uiCfg.Gap, 0)
    statusPill:EnableMouse(true)
    uiKit:ApplyBackdrop(statusPill, Config.Colors.PillInactiveBg, theme.SlotBorderColor, uiCfg.CompactBorderThickness)

    local statusDot = statusPill:CreateTexture(nil, "ARTWORK")
    MarkOwned(statusDot)
    uiKit:SetPixelSize(statusDot, uiCfg.StatusDotSize, uiCfg.StatusDotSize)
    statusDot:SetPoint("LEFT", statusPill, "LEFT", 6, 0)
    local statusFS = CreateText(statusPill, theme.FontPath, uiCfg.SmallFontSize, Config.Colors.TextPrimary.r, Config.Colors.TextPrimary.g, Config.Colors.TextPrimary.b, "LEFT")
    statusFS:SetPoint("LEFT", statusDot, "RIGHT", 5, 0)
    statusFS:SetPoint("RIGHT", statusPill, "RIGHT", -6, 0)
    win.statusPill = statusPill
    win.statusDot = statusDot
    win.statusFS = statusFS

    statusPill:SetScript("OnEnter", function(selfPill)
        local status = Economy.PriceService:GetProviderStatus()
        if status and _G.GameTooltip then
            _G.GameTooltip:SetOwner(selfPill, "ANCHOR_BOTTOM")
            _G.GameTooltip:AddLine("Price Feed: " .. status.label, 1, 1, 1)
            _G.GameTooltip:AddLine(status.detail, 0.75, 0.80, 0.88, true)
            _G.GameTooltip:Show()
        end
    end)
    statusPill:SetScript("OnLeave", function(selfPill)
        if _G.GameTooltip and _G.GameTooltip:IsOwned(selfPill) then
            _G.GameTooltip:Hide()
        end
    end)

    -- 2. Tab Bar & Scope Toggle
    local tabBar = CreateFrame("Frame", nil, win)
    MarkOwned(tabBar)
    tabBar:SetHeight(uiCfg.TabBarHeight)
    tabBar:SetPoint("TOPLEFT", header, "BOTTOMLEFT", 0, -1)
    tabBar:SetPoint("TOPRIGHT", header, "BOTTOMRIGHT", 0, -1)
    local tabBg = tabBar:CreateTexture(nil, "BACKGROUND")
    MarkOwned(tabBg)
    tabBg:SetAllPoints(tabBar)
    uiKit:SetSolidColor(tabBg, theme.SlotBgColor.r, theme.SlotBgColor.g, theme.SlotBgColor.b, theme.SlotBgColor.a)

    local tabDivider = win:CreateTexture(nil, "ARTWORK")
    MarkOwned(tabDivider)
    tabDivider:SetHeight(uiKit:GetPixelSize(1, win))
    tabDivider:SetPoint("TOPLEFT", tabBar, "BOTTOMLEFT", 0, 0)
    tabDivider:SetPoint("TOPRIGHT", tabBar, "BOTTOMRIGHT", 0, 0)
    uiKit:SetSolidColor(tabDivider, Config.Colors.DividerColor.r, Config.Colors.DividerColor.g, Config.Colors.DividerColor.b, Config.Colors.DividerColor.a)

    -- Scope Toggle (This Char / Account) on right side of Tab Bar
    local scopeWrap = CreateFrame("Frame", nil, tabBar)
    MarkOwned(scopeWrap)
    scopeWrap:SetSize(uiCfg.ScopeToggleWidth, uiCfg.ScopeToggleBtnHeight)
    scopeWrap:SetPoint("RIGHT", tabBar, "RIGHT", -uiCfg.Padding, 0)
    local charBtn = CreateStyledButton(scopeWrap, math.floor(uiCfg.ScopeToggleWidth / 2) - 1, uiCfg.ScopeToggleBtnHeight, uiCfg.ScopeLabels.character, uiCfg.SmallFontSize)
    charBtn:SetPoint("LEFT", scopeWrap, "LEFT", 0, 0)
    charBtn.SetActiveState = function(selfBtn, active) SetPillActiveStyle(selfBtn, active) end
    charBtn:SetScript("OnClick", function()
        Economy:GetDB().settings.scope = "character"
        TerminalWindow.scrollOffset = 0
        TerminalWindow:Refresh()
    end)

    local acctBtn = CreateStyledButton(scopeWrap, math.floor(uiCfg.ScopeToggleWidth / 2) - 1, uiCfg.ScopeToggleBtnHeight, uiCfg.ScopeLabels.account, uiCfg.SmallFontSize)
    acctBtn:SetPoint("RIGHT", scopeWrap, "RIGHT", 0, 0)
    acctBtn.SetActiveState = function(selfBtn, active) SetPillActiveStyle(selfBtn, active) end
    acctBtn:SetScript("OnClick", function()
        Economy:GetDB().settings.scope = "account"
        TerminalWindow.scrollOffset = 0
        TerminalWindow:Refresh()
    end)
    win.charScopeBtn = charBtn
    win.acctScopeBtn = acctBtn

    -- 3. Footer Bar
    local footer = CreateFrame("Frame", nil, win)
    MarkOwned(footer)
    footer:SetHeight(uiCfg.FooterHeight)
    footer:SetPoint("BOTTOMLEFT", win, "BOTTOMLEFT", uiCfg.BorderThickness, uiCfg.BorderThickness)
    footer:SetPoint("BOTTOMRIGHT", win, "BOTTOMRIGHT", -uiCfg.BorderThickness, uiCfg.BorderThickness)
    local ftrBg = footer:CreateTexture(nil, "BACKGROUND")
    MarkOwned(ftrBg)
    ftrBg:SetAllPoints(footer)
    uiKit:SetSolidColor(ftrBg, theme.HeaderBgColor.r, theme.HeaderBgColor.g, theme.HeaderBgColor.b, theme.HeaderBgColor.a)

    local ftrDivider = win:CreateTexture(nil, "ARTWORK")
    MarkOwned(ftrDivider)
    ftrDivider:SetHeight(uiKit:GetPixelSize(1, win))
    ftrDivider:SetPoint("BOTTOMLEFT", footer, "TOPLEFT", 0, 0)
    ftrDivider:SetPoint("BOTTOMRIGHT", footer, "TOPRIGHT", 0, 0)
    uiKit:SetSolidColor(ftrDivider, Config.Colors.DividerColor.r, Config.Colors.DividerColor.g, Config.Colors.DividerColor.b, Config.Colors.DividerColor.a)

    local footerLeftFS = CreateText(footer, theme.FontPath, uiCfg.SmallFontSize, Config.Colors.TextMuted.r, Config.Colors.TextMuted.g, Config.Colors.TextMuted.b, "LEFT")
    footerLeftFS:SetPoint("LEFT", footer, "LEFT", uiCfg.Padding, 0)
    local footerRightFS = CreateText(footer, theme.FontPath, uiCfg.SmallFontSize, Config.Colors.TextMuted.r, Config.Colors.TextMuted.g, Config.Colors.TextMuted.b, "RIGHT")
    footerRightFS:SetPoint("RIGHT", footer, "RIGHT", -uiCfg.Padding, 0)
    footerRightFS:SetText("Click item to chart  ·  Shift-Click to link  ·  /econ")
    win.footerLeftFS = footerLeftFS
    win.footerRightFS = footerRightFS

    -- 4. Build Registered Tab Buttons & Containers
    local bodyContainerParent = CreateFrame("Frame", nil, win)
    MarkOwned(bodyContainerParent)
    bodyContainerParent:SetPoint("TOPLEFT", tabBar, "BOTTOMLEFT", 0, -1)
    bodyContainerParent:SetPoint("BOTTOMRIGHT", footer, "TOPRIGHT", 0, 1)

    local prevTabBtn = nil
    for _, tabDef in ipairs(self.tabs) do
        local tabBtn = CreateFrame("Button", nil, tabBar)
        MarkOwned(tabBtn)
        local tfs = CreateText(tabBtn, theme.FontPath, uiCfg.TabFontSize, Config.Colors.TextPrimary.r, Config.Colors.TextPrimary.g, Config.Colors.TextPrimary.b, "CENTER")
        tfs:SetPoint("CENTER", tabBtn, "CENTER", 0, 0)
        tfs:SetText(tabDef.label)
        tabBtn.labelFS = tfs

        local w = math.max(76, (tfs:GetStringWidth() or 56) + uiCfg.TabButtonPadX)
        tabBtn:SetSize(w, uiCfg.TabBarHeight)
        if not prevTabBtn then
            tabBtn:SetPoint("LEFT", tabBar, "LEFT", uiCfg.Padding, 0)
        else
            tabBtn:SetPoint("LEFT", prevTabBtn, "RIGHT", uiCfg.SmallGap, 0)
        end

        local underline = tabBtn:CreateTexture(nil, "OVERLAY")
        MarkOwned(underline)
        underline:SetHeight(uiCfg.TabUnderlineHeight)
        underline:SetPoint("BOTTOMLEFT", tabBtn, "BOTTOMLEFT", 2, 0)
        underline:SetPoint("BOTTOMRIGHT", tabBtn, "BOTTOMRIGHT", -2, 0)
        uiKit:SetSolidColor(underline, theme.Accents.Cyan.r, theme.Accents.Cyan.g, theme.Accents.Cyan.b, 1)
        tabBtn.underline = underline

        tabBtn:SetScript("OnClick", function()
            TerminalWindow:SelectTab(tabDef.id)
        end)
        self.tabButtons[tabDef.id] = tabBtn
        prevTabBtn = tabBtn

        local tabContainer = CreateFrame("Frame", nil, bodyContainerParent)
        MarkOwned(tabContainer)
        tabContainer:SetAllPoints(bodyContainerParent)
        tabContainer:Hide()
        tabDef.container = tabContainer
        tabDef.buildFn(tabContainer)
    end

    self:ApplySavedPosition()
    if #self.tabs > 0 then
        self:SelectTab(self.tabs[1].id)
    end
    return win
end

function TerminalWindow:UpdateScanAHButton(scanState, progress, itemCount)
    local win = self.frame
    if not win or not win.scanAHBtn then
        return
    end
    local btn = win.scanAHBtn
    local uiKit = GetUIKit()
    local theme = GetTheme()
    local uiCfg = Config.UI
    local colors = Config.Colors
    local svc = Economy.AuctionScanService

    local svcIsScanning = (svc and type(svc.IsScanning) == "function") and SafeBool(svc:IsScanning()) or false
    local isScanning = (not Economy:IsSecret(scanState) and scanState == "scanning") or svcIsScanning
    local isOpen = (svc and type(svc.IsAuctionHouseOpen) == "function") and SafeBool(svc:IsAuctionHouseOpen()) or false

    local pct = Economy:SafeNumber(progress, nil)
    if pct == nil then
        -- WHY: Guard GetScanProgress() with SafeNumber before numeric comparisons or string.format in WoW 16001.
        if svc and type(svc.GetScanProgress) == "function" then
            pct = Economy:SafeNumber(svc:GetScanProgress(), 0)
        else
            pct = 0
        end
    end

    local count = Economy:SafeNumber(itemCount, nil)
    if count == nil then
        -- WHY: Guard both callback itemCount and GetScannedItemCount() with SafeNumber before numeric comparisons or string.format in WoW 16001.
        if svc and type(svc.GetScannedItemCount) == "function" then
            count = Economy:SafeNumber(svc:GetScannedItemCount(), 0)
        else
            count = 0
        end
    end

    if not Economy:IsSecret(scanState) and scanState == "done" then
        btn.flashDone = true
        btn.scanDoneSeq = (btn.scanDoneSeq or 0) + 1
        local seq = btn.scanDoneSeq
        if type(C_Timer) == "table" and type(C_Timer.After) == "function" then
            C_Timer.After(uiCfg.RefreshFeedbackSec, function()
                if btn.scanDoneSeq == seq then
                    btn.flashDone = false
                    TerminalWindow:UpdateScanAHButton()
                end
            end)
        end
    elseif isScanning then
        btn.flashDone = false
    end

    if isScanning then
        btn.isActive = true
        uiKit:ApplyBackdrop(btn, colors.PillActiveBg, colors.PillActiveBorder, uiCfg.CompactBorderThickness)
        local wholeCount = math.floor(count)
        if pct > 0 then
            btn.labelFS:SetText(string.format(uiCfg.ScanAHProgressFmt, pct))
        elseif wholeCount > 0 and not Economy:IsSecret(uiCfg.ScanAHCountFmt) and type(uiCfg.ScanAHCountFmt) == "string" then
            btn.labelFS:SetText(string.format(uiCfg.ScanAHCountFmt, wholeCount))
        else
            btn.labelFS:SetText(uiCfg.ScanAHWaitingLabel)
        end
        btn.labelFS:SetTextColor(colors.StatusWarn.r, colors.StatusWarn.g, colors.StatusWarn.b, 1)
    elseif btn.flashDone then
        btn.isActive = true
        uiKit:ApplyBackdrop(btn, colors.PillActiveBg, colors.StatusOnline, uiCfg.CompactBorderThickness)
        btn.labelFS:SetText(uiCfg.ScanAHDoneLabel)
        btn.labelFS:SetTextColor(colors.StatusOnline.r, colors.StatusOnline.g, colors.StatusOnline.b, 1)
    elseif isOpen then
        btn.isActive = true
        uiKit:ApplyBackdrop(btn, colors.PillActiveBg, colors.PillActiveBorder, uiCfg.CompactBorderThickness)
        btn.labelFS:SetText(uiCfg.ScanAHButtonLabel)
        btn.labelFS:SetTextColor(theme.Accents.Cyan.r, theme.Accents.Cyan.g, theme.Accents.Cyan.b, 1)
    else
        btn.isActive = false
        uiKit:ApplyBackdrop(btn, colors.PillInactiveBg, theme.SlotBorderColor, uiCfg.CompactBorderThickness)
        btn.labelFS:SetText(uiCfg.ScanAHButtonLabel)
        btn.labelFS:SetTextColor(colors.TextMuted.r, colors.TextMuted.g, colors.TextMuted.b, 1)
    end
end

function TerminalWindow:Refresh()
    if not self.frame or not self.frame:IsShown() then
        return
    end
    local uiKit = GetUIKit()
    local uiCfg = Config.UI
    local db = Economy:GetDB()

    -- Header status pill & Scan AH button
    local status = Economy.PriceService:GetProviderStatus()
    local sc = Config.Colors[status.colorKey] or Config.Colors.StatusOffline
    uiKit:SetSolidColor(self.frame.statusDot, sc.r, sc.g, sc.b, sc.a)
    self.frame.statusFS:SetText(status.label)
    local pillW = math.max(uiCfg.HeaderStatusMinWidth, (self.frame.statusFS:GetStringWidth() or 60) + 26)
    self.frame.statusPill:SetWidth(pillW)
    self:UpdateScanAHButton()

    -- Scope buttons
    SetPillActiveStyle(self.frame.charScopeBtn, db.settings.scope == "character")
    SetPillActiveStyle(self.frame.acctScopeBtn, db.settings.scope == "account")

    -- Footer left hint
    local minSilver = Economy:GetMinAuctionProfitCopper() / Config.Inventory.CopperPerSilver
    local leftText = string.format("Min AH Profit: %.1fs (/econ threshold)", minSilver)
    if not status.hasAHFeed or status.colorKey == "StatusWarn" then
        leftText = leftText .. "  ·  " .. status.label
    end
    self.frame.footerLeftFS:SetText(leftText)

    -- Active tab refresh
    for _, tabDef in ipairs(self.tabs) do
        if tabDef.id == self.activeTabId and tabDef.container and type(tabDef.refreshFn) == "function" then
            tabDef.refreshFn(tabDef.container)
            break
        end
    end
end

function TerminalWindow:Show()
    Economy:RunOutOfCombat("show_terminal_window", function()
        local win = self:BuildWindow()
        win:Show()
        self:Refresh()
    end)
end

function TerminalWindow:Hide()
    if not self.frame then
        return
    end
    Economy:RunOutOfCombat("hide_terminal_window", function()
        if self.frame then
            self.frame:Hide()
        end
    end)
end

function TerminalWindow:Toggle()
    if self.frame and self.frame:IsShown() then
        self:Hide()
    else
        self:Show()
    end
end

function TerminalWindow:Init()
    if self.initialized then
        return
    end
    self.initialized = true

    self:RegisterTab("networth", "Net Worth", BuildNetWorthTab, RefreshNetWorthTab)

    local function OnDataChanged()
        if self.frame and self.frame:IsShown() then
            self:Refresh()
        end
    end

    Economy:RegisterCallback("INVENTORY_UPDATED", OnDataChanged)
    Economy:RegisterCallback("SETTINGS_UPDATED", OnDataChanged)
    Economy:RegisterCallback("PROVIDERS_UPDATED", OnDataChanged)
    Economy:RegisterCallback("AH_SCAN_STATE_CHANGED", function(scanState, progress, itemCount)
        TerminalWindow:UpdateScanAHButton(scanState, progress, itemCount)
        if not Economy:IsSecret(scanState) and scanState ~= "scanning" then
            OnDataChanged()
        end
    end)
end

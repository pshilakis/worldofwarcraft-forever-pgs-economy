-- ============================================================================
-- PGS_Economy - UI/CandlestickCanvas.lua
-- Single Responsibility: Pooled, zero-allocation-per-redraw OHLC candlestick
-- and volume bar chart widget backed by PGS.UIKit and WoW 16001 Secret-Value
-- safe geometry/data guards.
-- ============================================================================

local addonName, addonTable = ...
PGS_Economy = addonTable or PGS_Economy or {}

local Economy = PGS_Economy
local Config = Economy.Config

local CandlestickCanvas = {}
Economy.CandlestickCanvas = CandlestickCanvas

local CANVAS_CONSTANTS = {
    MIN_RENDER_WIDTH_PX   = 120,
    MIN_RENDER_HEIGHT_PX  = 100,
    MIN_PLOT_WIDTH_PX     = 20,
    MIN_USABLE_HEIGHT_PX  = 24,
    TAG_HEIGHT_PX         = 16,
    TAG_INSET_X_PX        = 3,
    TAG_TEXT_PAD_X_PX     = 4,
    AXIS_LABEL_INSET_X_PX = 6,
    X_AXIS_LABEL_PAD_Y_PX = 4,
    MIN_XTICK_GAP_8H_PX   = 82,
    MIN_XTICK_GAP_1D_PX   = 48,
    XTICK_EDGE_HALF_8H_PX = 38,
    XTICK_EDGE_HALF_1D_PX = 22,
    AVG_TAG_LABEL         = "14d Avg",
    TIMEFRAME_8H          = "8H",
    DATE_FMT_8H           = "%m/%d %H:00",
    DATE_FMT_1D           = "%m/%d",
}

-- ============================================================================
-- 1. PGS.UIKit Styled Helpers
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

local function CreateSolidTexture(parent, layer, sublevel, colorTbl)
    local uiKit = GetUIKit()
    local tex = parent:CreateTexture(nil, layer or "ARTWORK", nil, sublevel or 0)
    MarkOwned(tex)
    if type(colorTbl) == "table" then
        uiKit:SetSolidColor(tex, colorTbl.r, colorTbl.g, colorTbl.b, colorTbl.a)
    end
    return tex
end

local function CreateText(parent, fontPath, size, colorTbl, justifyH, layer, sublevel)
    local uiKit = GetUIKit()
    local theme = GetTheme()
    local fs = uiKit:CreateFontString(parent, size, theme.FontFlags, layer or "OVERLAY")
    MarkOwned(fs)
    if sublevel and fs.SetDrawLayer then
        fs:SetDrawLayer(layer or "OVERLAY", sublevel)
    end
    uiKit:LockFontString(fs, fontPath or theme.FontPath, size, theme.FontFlags)
    if justifyH and fs.SetJustifyH then
        fs:SetJustifyH(justifyH)
    end
    if type(colorTbl) == "table" and fs.SetTextColor then
        fs:SetTextColor(colorTbl.r, colorTbl.g, colorTbl.b, colorTbl.a or 1)
    end
    if fs.SetWordWrap then
        fs:SetWordWrap(false)
    end
    return fs
end

local function Clamp(val, minVal, maxVal)
    if val < minVal then
        return minVal
    end
    if val > maxVal then
        return maxVal
    end
    return val
end

local function ResolveCandleColors(colors, candleOpen, candleClose, prevClose)
    if candleClose > candleOpen then
        return colors.ChartBull, colors.ChartBullVol
    elseif candleClose < candleOpen then
        return colors.ChartBear, colors.ChartBearVol
    elseif prevClose ~= nil then
        if candleClose > prevClose then
            return colors.ChartBull, colors.ChartBullVol
        elseif candleClose < prevClose then
            return colors.ChartBear, colors.ChartBearVol
        end
    end
    return colors.ChartNeutral, colors.ChartNeutralVol
end

local function FormatCandleTimestamp(ts, timeframe)
    local safeTs = Economy:SafeNumber(ts, nil)
    if not safeTs or safeTs <= 0 or type(date) ~= "function" then
        return nil
    end
    local fmt = (timeframe == CANVAS_CONSTANTS.TIMEFRAME_8H)
        and CANVAS_CONSTANTS.DATE_FMT_8H
        or CANVAS_CONSTANTS.DATE_FMT_1D
    local okDate, label = pcall(date, fmt, safeTs)
    -- WHY: Guard date() output with IsSecret/SafeString before passing to FontString or string ops in WoW 16001.
    local safeLabel = okDate and Economy:SafeString(label, nil) or nil
    if safeLabel and safeLabel ~= "" then
        return safeLabel
    end
    return nil
end

-- ============================================================================
-- 2. Canvas Widget Factory (Pre-Allocated Zero-Allocation Pool)
-- ============================================================================
function CandlestickCanvas:Create(parent, onHoverChange)
    local uiKit = GetUIKit()
    local theme = GetTheme()
    local colors = Config.Colors
    local chartCfg = Config.Chart

    local canvasFrame = CreateFrame("Frame", nil, parent)
    MarkOwned(canvasFrame)
    canvasFrame:SetClipsChildren(true)
    uiKit:ApplyBackdrop(canvasFrame, colors.ChartBg, theme.SlotBorderColor, Config.UI.CompactBorderThickness)

    local baseLevel = canvasFrame:GetFrameLevel() or 1
    canvasFrame.onHoverChange = onHoverChange
    canvasFrame.candles = nil
    canvasFrame.stats = nil
    canvasFrame.options = {}
    canvasFrame.hoveredIndex = nil
    canvasFrame.hoverSeq = 0
    canvasFrame.renderedCount = 0
    canvasFrame.layout = nil
    canvasFrame.slotMeta = {}

    -- Structural dividers
    local yAxisDividerTex = CreateSolidTexture(canvasFrame, "BACKGROUND", -2, colors.DividerColor)
    local splitDividerTex = CreateSolidTexture(canvasFrame, "BACKGROUND", -2, colors.DividerColor)

    -- Gridline + Right Y-Axis label pool
    local gridPool = {}
    for g = 1, chartCfg.GridLineCount do
        local lineTex = CreateSolidTexture(canvasFrame, "BACKGROUND", -2, colors.ChartGrid)
        local labelFS = CreateText(canvasFrame, theme.ValueFontPath, chartCfg.AxisFontSize, colors.TextMuted, "RIGHT", "OVERLAY", 3)
        lineTex:Hide()
        labelFS:Hide()
        gridPool[g] = {
            lineTex = lineTex,
            labelFS = labelFS,
        }
    end

    -- Historical average line + badge + Vendor floor line
    local avgLineTex = CreateSolidTexture(canvasFrame, "BORDER", 1, colors.ChartAvgLine)
    avgLineTex:Hide()

    local avgTagFrame = CreateFrame("Frame", nil, canvasFrame)
    MarkOwned(avgTagFrame)
    avgTagFrame:SetFrameLevel(baseLevel + 2)
    uiKit:ApplyBackdrop(avgTagFrame, colors.ChartTagBg, theme.Accents.Cyan, Config.UI.CompactBorderThickness)
    local avgTagFS = CreateText(avgTagFrame, theme.FontPath, chartCfg.AxisFontSize, theme.Accents.Cyan, "CENTER", "OVERLAY", 1)
    avgTagFS:SetPoint("LEFT", avgTagFrame, "LEFT", CANVAS_CONSTANTS.TAG_TEXT_PAD_X_PX, 0)
    avgTagFS:SetPoint("RIGHT", avgTagFrame, "RIGHT", -CANVAS_CONSTANTS.TAG_TEXT_PAD_X_PX, 0)
    avgTagFS:SetText(CANVAS_CONSTANTS.AVG_TAG_LABEL)
    avgTagFrame:Hide()

    local vendorLineTex = CreateSolidTexture(canvasFrame, "BORDER", 1, colors.ChartVendorLine)
    vendorLineTex:Hide()

    -- Hover overlay pool (column highlight, vertical/horizontal crosshair, Y-axis badge)
    local hoverColTex = CreateSolidTexture(canvasFrame, "BORDER", 0, colors.ChartHoverCol)
    hoverColTex:Hide()

    local crossVTex = CreateSolidTexture(canvasFrame, "OVERLAY", 2, colors.ChartCrosshair)
    crossVTex:Hide()

    local crossHTex = CreateSolidTexture(canvasFrame, "OVERLAY", 2, colors.ChartCrosshair)
    crossHTex:Hide()

    local crossTagFrame = CreateFrame("Frame", nil, canvasFrame)
    MarkOwned(crossTagFrame)
    crossTagFrame:SetFrameLevel(baseLevel + 3)
    uiKit:ApplyBackdrop(crossTagFrame, colors.ChartTagBg, colors.ChartCrosshair, Config.UI.CompactBorderThickness)
    local crossTagFS = CreateText(crossTagFrame, theme.ValueFontPath, chartCfg.AxisFontSize, colors.TextPrimary, "RIGHT", "OVERLAY", 1)
    crossTagFS:SetPoint("LEFT", crossTagFrame, "LEFT", CANVAS_CONSTANTS.TAG_TEXT_PAD_X_PX, 0)
    crossTagFS:SetPoint("RIGHT", crossTagFrame, "RIGHT", -CANVAS_CONSTANTS.TAG_TEXT_PAD_X_PX, 0)
    crossTagFrame:Hide()

    -- Pre-allocated 42-candle slot pool
    local slotPool = {}
    for i = 1, chartCfg.MaxCandles do
        local wickTex = CreateSolidTexture(canvasFrame, "ARTWORK", 0, colors.ChartNeutral)
        local bodyTex = CreateSolidTexture(canvasFrame, "ARTWORK", 1, colors.ChartNeutral)
        local volTex = CreateSolidTexture(canvasFrame, "ARTWORK", 0, colors.ChartNeutralVol)
        wickTex:Hide()
        bodyTex:Hide()
        volTex:Hide()

        local hitBtn = CreateFrame("Button", nil, canvasFrame)
        MarkOwned(hitBtn)
        hitBtn:SetFrameLevel(baseLevel + 1)
        hitBtn:EnableMouse(true)
        hitBtn:Hide()

        local slot = {
            index       = i,
            candleIndex = nil,
            wickTex     = wickTex,
            bodyTex     = bodyTex,
            volTex      = volTex,
            hitBtn      = hitBtn,
        }

        hitBtn:SetScript("OnEnter", function()
            canvasFrame.hoverSeq = canvasFrame.hoverSeq + 1
            local idx = slot.candleIndex
            if not idx or not canvasFrame.candles or not canvasFrame.candles[idx] then
                return
            end
            canvasFrame.hoveredIndex = idx
            canvasFrame:UpdateHoverVisuals()
            if type(canvasFrame.onHoverChange) == "function" then
                canvasFrame.onHoverChange(idx, canvasFrame.candles[idx])
            end
        end)

        hitBtn:SetScript("OnLeave", function()
            local idx = slot.candleIndex
            local leaveSeq = canvasFrame.hoverSeq
            local function ClearIfStillLeft()
                if canvasFrame.hoverSeq ~= leaveSeq or canvasFrame.hoveredIndex ~= idx then
                    return
                end
                canvasFrame.hoveredIndex = nil
                canvasFrame:UpdateHoverVisuals()
                if type(canvasFrame.onHoverChange) == "function" then
                    canvasFrame.onHoverChange(nil, nil)
                end
            end

            if type(C_Timer) == "table" and type(C_Timer.After) == "function" then
                -- WHY: Defer leave cleanup by 1 tick so moving rapidly between adjacent slot hitboxes
                -- allows the target slot's OnEnter to advance hoverSeq before clearing, preventing flicker.
                C_Timer.After(0, ClearIfStillLeft)
            else
                ClearIfStillLeft()
            end
        end)

        slotPool[i] = slot
    end

    -- Pre-allocated X-axis timestamp tick pool
    local xTickPool = {}
    for t = 1, chartCfg.MaxXAxisTicks do
        local tickFS = CreateText(canvasFrame, theme.ValueFontPath, chartCfg.AxisFontSize, colors.TextMuted, "CENTER", "OVERLAY", 3)
        tickFS:Hide()
        xTickPool[t] = tickFS
    end

    -- Internal element registry on frame
    canvasFrame.pool = {
        yAxisDividerTex = yAxisDividerTex,
        splitDividerTex = splitDividerTex,
        gridPool        = gridPool,
        avgLineTex      = avgLineTex,
        avgTagFrame     = avgTagFrame,
        avgTagFS        = avgTagFS,
        vendorLineTex   = vendorLineTex,
        hoverColTex     = hoverColTex,
        crossVTex       = crossVTex,
        crossHTex       = crossHTex,
        crossTagFrame   = crossTagFrame,
        crossTagFS      = crossTagFS,
        slotPool        = slotPool,
        xTickPool       = xTickPool,
    }

    -- ========================================================================
    -- 3. Public & Lifecycle Methods on canvasFrame
    -- ========================================================================
    function canvasFrame:HideHoverVisuals()
        local p = self.pool
        p.hoverColTex:Hide()
        p.crossVTex:Hide()
        p.crossHTex:Hide()
        p.crossTagFrame:Hide()
    end

    function canvasFrame:UpdateHoverVisuals()
        local idx = self.hoveredIndex
        local layout = self.layout
        if not idx or not layout or idx < 1 or idx > self.renderedCount then
            self:HideHoverVisuals()
            return
        end

        local meta = self.slotMeta[idx]
        if not meta or meta.closeDist == nil then
            self:HideHoverVisuals()
            return
        end

        local p = self.pool
        local px1 = layout.px1
        local totalSlotH = math.max(px1, layout.volBotDist - layout.priceTopDist)

        p.hoverColTex:ClearAllPoints()
        p.hoverColTex:SetPoint("TOPLEFT", self, "TOPLEFT", meta.slotLeft, -layout.priceTopDist)
        p.hoverColTex:SetSize(math.max(px1, meta.slotWidth), totalSlotH)
        p.hoverColTex:Show()

        local vX = uiKit:RoundToPixel(meta.slotCenter - px1 * 0.5, self)
        p.crossVTex:ClearAllPoints()
        p.crossVTex:SetPoint("TOPLEFT", self, "TOPLEFT", vX, -layout.priceTopDist)
        p.crossVTex:SetSize(px1, totalSlotH)
        p.crossVTex:Show()

        p.crossHTex:ClearAllPoints()
        p.crossHTex:SetPoint("TOPLEFT", self, "TOPLEFT", layout.plotLeft, -meta.closeDist)
        p.crossHTex:SetSize(math.max(px1, layout.plotW), px1)
        p.crossHTex:Show()

        local tagH = CANVAS_CONSTANTS.TAG_HEIGHT_PX
        local tagW = math.max(px1, layout.axisW - (CANVAS_CONSTANTS.TAG_INSET_X_PX * 2))
        local tagCenterY = Clamp(meta.closeDist, layout.priceTopDist + tagH * 0.5, layout.priceBotDist - tagH * 0.5)
        local tagTopDist = uiKit:RoundToPixel(tagCenterY - tagH * 0.5, self)

        p.crossTagFrame:ClearAllPoints()
        p.crossTagFrame:SetPoint("TOPLEFT", self, "TOPLEFT", layout.axisLeft + CANVAS_CONSTANTS.TAG_INSET_X_PX, -tagTopDist)
        p.crossTagFrame:SetSize(tagW, tagH)
        p.crossTagFS:SetText(Economy:FormatMoney(meta.closeVal, true))
        p.crossTagFrame:Show()
    end

    function canvasFrame:Clear()
        local p = self.pool
        local wasHovered = (self.hoveredIndex ~= nil)
        self.hoverSeq = self.hoverSeq + 1
        self.hoveredIndex = nil
        self.renderedCount = 0
        self.layout = nil

        p.yAxisDividerTex:Hide()
        p.splitDividerTex:Hide()
        p.avgLineTex:Hide()
        p.avgTagFrame:Hide()
        p.vendorLineTex:Hide()
        self:HideHoverVisuals()

        for g = 1, #p.gridPool do
            p.gridPool[g].lineTex:Hide()
            p.gridPool[g].labelFS:Hide()
        end

        for i = 1, #p.slotPool do
            local slot = p.slotPool[i]
            slot.candleIndex = nil
            slot.wickTex:Hide()
            slot.bodyTex:Hide()
            slot.volTex:Hide()
            slot.hitBtn:Hide()
            self.slotMeta[i] = nil
        end

        for t = 1, #p.xTickPool do
            p.xTickPool[t]:Hide()
        end

        if wasHovered and type(self.onHoverChange) == "function" then
            self.onHoverChange(nil, nil)
        end
    end

    function canvasFrame:SetData(candles, options)
        local wasHovered = (self.hoveredIndex ~= nil)
        self.hoverSeq = self.hoverSeq + 1
        self.hoveredIndex = nil
        self.options = (type(options) == "table") and options or {}

        if wasHovered and type(self.onHoverChange) == "function" then
            self.onHoverChange(nil, nil)
        end

        if Economy:IsSecret(candles) or type(candles) ~= "table" or #candles == 0 then
            self.candles = nil
            self.stats = nil
            self:Clear()
            return
        end

        self.candles = candles
        local refAvg = Economy:SafeNumber(self.options.historicalAvg, nil)
        local okStats, stats = pcall(Economy.PriceService.ComputeCandleStats, Economy.PriceService, candles, refAvg)
        -- WHY: Guard ComputeCandleStats table with IsSecret before storing or inspecting numeric range fields.
        if okStats and not Economy:IsSecret(stats) and type(stats) == "table" then
            self.stats = stats
        else
            self.stats = nil
        end

        self:Render()
    end

    function canvasFrame:Render()
        local okW, rawW = pcall(self.GetWidth, self)
        local okH, rawH = pcall(self.GetHeight, self)
        -- WHY: Frame geometry getters (GetWidth/GetHeight) can return Secret numbers in WoW 16001 combat/restricted states;
        -- always coerce with Economy:SafeNumber before numeric comparison or layout math.
        local width = okW and Economy:SafeNumber(rawW, 0) or 0
        local height = okH and Economy:SafeNumber(rawH, 0) or 0

        if width < CANVAS_CONSTANTS.MIN_RENDER_WIDTH_PX
            or height < CANVAS_CONSTANTS.MIN_RENDER_HEIGHT_PX
            or type(self.candles) ~= "table"
            or #self.candles == 0
            or type(self.stats) ~= "table"
        then
            self:Clear()
            return
        end

        local cfg = Config.Chart
        local cls = Config.Colors
        local p = self.pool

        local yMin = Economy:SafeNumber(self.stats.yMin, nil)
        local yMax = Economy:SafeNumber(self.stats.yMax, nil)
        local ySpan = Economy:SafeNumber(self.stats.ySpan, nil)
        local maxVolume = Economy:SafeNumber(self.stats.maxVolume, 0) or 0

        if yMin == nil or yMax == nil then
            self:Clear()
            return
        end
        if ySpan == nil or ySpan <= 0 then
            ySpan = yMax - yMin
            if ySpan <= 0 then
                yMin = yMin - 1
                yMax = yMax + 1
                ySpan = 2
            end
        end

        local px1 = uiKit:GetPixelSize(1, self)
        local wickW = uiKit:GetPixelSize(cfg.WickWidthPx, self)
        local minBodyH = uiKit:GetPixelSize(cfg.MinBodyHeightPx, self)
        local minWickH = uiKit:GetPixelSize(cfg.MinWickHeightPx, self)
        local minVolH = uiKit:GetPixelSize(cfg.MinVolumeBarHeightPx, self)

        local padLeft = cfg.PadLeftPx
        local padRight = cfg.PadRightPx
        local padTop = cfg.PadTopPx
        local xAxisH = cfg.XAxisHeightPx
        local gap = cfg.SubplotGapPx

        local plotLeft = padLeft
        local axisLeft = width - padRight
        local plotW = axisLeft - plotLeft
        local usableH = height - padTop - xAxisH - gap

        if plotW < CANVAS_CONSTANTS.MIN_PLOT_WIDTH_PX or usableH < CANVAS_CONSTANTS.MIN_USABLE_HEIGHT_PX then
            self:Clear()
            return
        end

        local priceH = uiKit:RoundToPixel(usableH * cfg.PriceSubplotRatio, self)
        local volH = math.max(minVolH, usableH - priceH)
        local priceTopDist = padTop
        local priceBotDist = priceTopDist + priceH
        local splitDividerDist = uiKit:RoundToPixel(priceBotDist + (gap * 0.5), self)
        local volTopDist = priceBotDist + gap
        local volBotDist = volTopDist + volH

        self.layout = {
            width        = width,
            height       = height,
            px1          = px1,
            plotLeft     = plotLeft,
            plotRight    = axisLeft,
            plotW        = plotW,
            axisLeft     = axisLeft,
            axisW        = padRight,
            priceTopDist = priceTopDist,
            priceBotDist = priceBotDist,
            priceH       = priceH,
            volTopDist   = volTopDist,
            volBotDist   = volBotDist,
            volH         = volH,
            yMin         = yMin,
            yMax         = yMax,
            ySpan        = ySpan,
        }

        local function PriceToDist(priceVal)
            local rawDist = padTop + priceH - (((priceVal - yMin) / ySpan) * priceH)
            return Clamp(uiKit:RoundToPixel(rawDist, self), priceTopDist, priceBotDist)
        end

        -- 1. Dividers (right Y-axis column separator & price/volume horizontal split)
        p.yAxisDividerTex:ClearAllPoints()
        p.yAxisDividerTex:SetPoint("TOPLEFT", self, "TOPLEFT", axisLeft, -px1)
        p.yAxisDividerTex:SetSize(px1, math.max(px1, height - (px1 * 2)))
        p.yAxisDividerTex:Show()

        p.splitDividerTex:ClearAllPoints()
        p.splitDividerTex:SetPoint("TOPLEFT", self, "TOPLEFT", px1, -splitDividerDist)
        p.splitDividerTex:SetSize(math.max(px1, axisLeft - px1), px1)
        p.splitDividerTex:Show()

        -- 2. Horizontal gridlines & right Y-axis labels
        local gridCount = cfg.GridLineCount
        for g = 1, #p.gridPool do
            local entry = p.gridPool[g]
            if g <= gridCount then
                local frac = (gridCount > 1) and ((g - 1) / (gridCount - 1)) or 0.5
                local gridPrice = yMax - (frac * ySpan)
                local lineDist = uiKit:RoundToPixel(priceTopDist + (frac * priceH), self)

                entry.lineTex:ClearAllPoints()
                entry.lineTex:SetPoint("TOPLEFT", self, "TOPLEFT", plotLeft, -lineDist)
                entry.lineTex:SetSize(plotW, px1)
                entry.lineTex:Show()

                entry.labelFS:ClearAllPoints()
                entry.labelFS:SetPoint("RIGHT", self, "TOPLEFT", width - CANVAS_CONSTANTS.AXIS_LABEL_INSET_X_PX, -lineDist)
                entry.labelFS:SetText(Economy:FormatMoney(gridPrice, true))
                entry.labelFS:Show()
            else
                entry.lineTex:Hide()
                entry.labelFS:Hide()
            end
        end

        -- 3. Historical average reference line & badge
        local avgVal = Economy:SafeNumber(self.options.historicalAvg, nil)
        if avgVal and avgVal > 0 and avgVal >= yMin and avgVal <= yMax then
            local avgDist = PriceToDist(avgVal)
            p.avgLineTex:ClearAllPoints()
            p.avgLineTex:SetPoint("TOPLEFT", self, "TOPLEFT", plotLeft, -avgDist)
            p.avgLineTex:SetSize(plotW, px1)
            p.avgLineTex:Show()

            local tagH = CANVAS_CONSTANTS.TAG_HEIGHT_PX
            local tagW = math.max(px1, padRight - (CANVAS_CONSTANTS.TAG_INSET_X_PX * 2))
            local tagCenterY = Clamp(avgDist, priceTopDist + tagH * 0.5, priceBotDist - tagH * 0.5)
            local tagTopDist = uiKit:RoundToPixel(tagCenterY - tagH * 0.5, self)
            p.avgTagFrame:ClearAllPoints()
            p.avgTagFrame:SetPoint("TOPLEFT", self, "TOPLEFT", axisLeft + CANVAS_CONSTANTS.TAG_INSET_X_PX, -tagTopDist)
            p.avgTagFrame:SetSize(tagW, tagH)
            p.avgTagFrame:Show()
        else
            p.avgLineTex:Hide()
            p.avgTagFrame:Hide()
        end

        -- 4. Vendor floor reference line
        local vendorVal = Economy:SafeNumber(self.options.vendorUnit, nil)
        if vendorVal and vendorVal > 0 and vendorVal >= yMin and vendorVal <= yMax then
            local vendorDist = PriceToDist(vendorVal)
            p.vendorLineTex:ClearAllPoints()
            p.vendorLineTex:SetPoint("TOPLEFT", self, "TOPLEFT", plotLeft, -vendorDist)
            p.vendorLineTex:SetSize(plotW, px1)
            p.vendorLineTex:Show()
        else
            p.vendorLineTex:Hide()
        end

        -- 5. Candles & Volume Bars (clamped to MaxCandles)
        local n = math.min(#self.candles, cfg.MaxCandles)
        self.renderedCount = n

        local pitch = math.min(plotW / n, cfg.MaxSlotPitchPx)
        local startX = padLeft + math.max(0, (plotW - (pitch * n)) * 0.5)
        local candleW = math.max(cfg.MinCandleWidthPx, math.min(cfg.MaxCandleWidthPx, math.floor(pitch * cfg.CandleBodyFillRatio)))
        local bodyW = math.max(px1, uiKit:RoundToPixel(candleW, self))
        local totalSlotH = math.max(px1, volBotDist - priceTopDist)

        local prevValidClose = nil
        for i = 1, #p.slotPool do
            local slot = p.slotPool[i]
            local candle = (i <= n) and self.candles[i] or nil

            if candle and not Economy:IsSecret(candle) and type(candle) == "table" then
                local cOpen = Economy:SafeNumber(candle.o, nil)
                local cClose = Economy:SafeNumber(candle.c, nil)
                local cHigh = Economy:SafeNumber(candle.h, nil)
                local cLow = Economy:SafeNumber(candle.l, nil)
                local cVol = Economy:SafeNumber(candle.v, 0) or 0

                if cOpen ~= nil and cClose ~= nil then
                    if cHigh == nil then
                        cHigh = math.max(cOpen, cClose)
                    else
                        cHigh = math.max(cHigh, cOpen, cClose)
                    end
                    if cLow == nil then
                        cLow = math.min(cOpen, cClose)
                    else
                        cLow = math.min(cLow, cOpen, cClose)
                    end

                    local priceColor, volColor = ResolveCandleColors(cls, cOpen, cClose, prevValidClose)
                    prevValidClose = cClose

                    local slotLeft = startX + ((i - 1) * pitch)
                    local slotCenter = uiKit:RoundToPixel(slotLeft + (pitch * 0.5), self)
                    local bodyLeft = uiKit:RoundToPixel(slotCenter - (bodyW * 0.5), self)
                    local wickLeft = uiKit:RoundToPixel(slotCenter - (wickW * 0.5), self)

                    local distHigh = PriceToDist(cHigh)
                    local distLow = PriceToDist(cLow)
                    local rawWickH = distLow - distHigh
                    local wickH, wickTopDist
                    if rawWickH < minWickH then
                        wickH = minWickH
                        wickTopDist = Clamp(uiKit:RoundToPixel(((distHigh + distLow) * 0.5) - (wickH * 0.5), self), priceTopDist, priceBotDist - wickH)
                    else
                        wickH = rawWickH
                        wickTopDist = distHigh
                    end

                    uiKit:SetSolidColor(slot.wickTex, priceColor.r, priceColor.g, priceColor.b, priceColor.a)
                    slot.wickTex:ClearAllPoints()
                    slot.wickTex:SetPoint("TOPLEFT", self, "TOPLEFT", wickLeft, -wickTopDist)
                    slot.wickTex:SetSize(wickW, wickH)
                    slot.wickTex:Show()

                    local distOpen = PriceToDist(cOpen)
                    local distClose = PriceToDist(cClose)
                    local bodyTop = math.min(distOpen, distClose)
                    local bodyBot = math.max(distOpen, distClose)
                    local rawBodyH = bodyBot - bodyTop
                    local bodyH, bodyTopDist
                    if rawBodyH < minBodyH then
                        bodyH = minBodyH
                        bodyTopDist = Clamp(uiKit:RoundToPixel(((bodyTop + bodyBot) * 0.5) - (bodyH * 0.5), self), priceTopDist, priceBotDist - bodyH)
                    else
                        bodyH = rawBodyH
                        bodyTopDist = bodyTop
                    end

                    uiKit:SetSolidColor(slot.bodyTex, priceColor.r, priceColor.g, priceColor.b, priceColor.a)
                    slot.bodyTex:ClearAllPoints()
                    slot.bodyTex:SetPoint("TOPLEFT", self, "TOPLEFT", bodyLeft, -bodyTopDist)
                    slot.bodyTex:SetSize(bodyW, bodyH)
                    slot.bodyTex:Show()

                    if maxVolume > 0 and cVol > 0 then
                        local barH = Clamp(math.max(minVolH, uiKit:RoundToPixel((cVol / maxVolume) * volH, self)), minVolH, volH)
                        local barTopDist = uiKit:RoundToPixel(volBotDist - barH, self)
                        uiKit:SetSolidColor(slot.volTex, volColor.r, volColor.g, volColor.b, volColor.a)
                        slot.volTex:ClearAllPoints()
                        slot.volTex:SetPoint("TOPLEFT", self, "TOPLEFT", bodyLeft, -barTopDist)
                        slot.volTex:SetSize(bodyW, barH)
                        slot.volTex:Show()
                    else
                        slot.volTex:Hide()
                    end

                    slot.candleIndex = i
                    slot.hitBtn:ClearAllPoints()
                    slot.hitBtn:SetPoint("TOPLEFT", self, "TOPLEFT", slotLeft, -priceTopDist)
                    slot.hitBtn:SetSize(math.max(px1, pitch), totalSlotH)
                    slot.hitBtn:Show()

                    self.slotMeta[i] = {
                        slotLeft   = slotLeft,
                        slotWidth  = pitch,
                        slotCenter = slotCenter,
                        closeDist  = distClose,
                        closeVal   = cClose,
                        ts         = Economy:SafeNumber(candle.ts, nil) or Economy:SafeNumber(candle.t, nil),
                    }
                else
                    slot.candleIndex = nil
                    slot.wickTex:Hide()
                    slot.bodyTex:Hide()
                    slot.volTex:Hide()
                    slot.hitBtn:Hide()
                    self.slotMeta[i] = nil
                end
            else
                slot.candleIndex = nil
                slot.wickTex:Hide()
                slot.bodyTex:Hide()
                slot.volTex:Hide()
                slot.hitBtn:Hide()
                self.slotMeta[i] = nil
            end
        end

        -- 6. X-axis timestamp ticks (evenly distributed, non-overlapping)
        local timeframe = Economy:SafeString(self.options.timeframe, CANVAS_CONSTANTS.TIMEFRAME_8H)
        local minTickGap = (timeframe == CANVAS_CONSTANTS.TIMEFRAME_8H)
            and CANVAS_CONSTANTS.MIN_XTICK_GAP_8H_PX
            or CANVAS_CONSTANTS.MIN_XTICK_GAP_1D_PX
        local halfEdgeGuard = (timeframe == CANVAS_CONSTANTS.TIMEFRAME_8H)
            and CANVAS_CONSTANTS.XTICK_EDGE_HALF_8H_PX
            or CANVAS_CONSTANTS.XTICK_EDGE_HALF_1D_PX

        local spanPx = math.max(0, (n - 1) * pitch)
        local tickIndices = {}
        if n == 1 or spanPx < minTickGap then
            tickIndices[1] = n
        else
            local fitCount = Clamp(math.floor(spanPx / minTickGap) + 1, 2, math.min(cfg.MaxXAxisTicks, n))
            local lastAdded = 0
            for k = 1, fitCount do
                local idx = math.floor(1 + (((k - 1) / (fitCount - 1)) * (n - 1)) + 0.5)
                if idx > lastAdded then
                    tickIndices[#tickIndices + 1] = idx
                    lastAdded = idx
                end
            end
        end

        local tickOffsetY = -(volBotDist + CANVAS_CONSTANTS.X_AXIS_LABEL_PAD_Y_PX)
        for t = 1, #p.xTickPool do
            local tickFS = p.xTickPool[t]
            local cIdx = tickIndices[t]
            local meta = cIdx and self.slotMeta[cIdx] or nil
            local labelText = meta and FormatCandleTimestamp(meta.ts, timeframe) or nil

            if labelText then
                tickFS:ClearAllPoints()
                if (meta.slotCenter - halfEdgeGuard) < plotLeft then
                    tickFS:SetJustifyH("LEFT")
                    tickFS:SetPoint("TOPLEFT", self, "TOPLEFT", plotLeft, tickOffsetY)
                elseif (meta.slotCenter + halfEdgeGuard) > axisLeft then
                    tickFS:SetJustifyH("RIGHT")
                    tickFS:SetPoint("TOPRIGHT", self, "TOPLEFT", axisLeft, tickOffsetY)
                else
                    tickFS:SetJustifyH("CENTER")
                    tickFS:SetPoint("TOP", self, "TOPLEFT", meta.slotCenter, tickOffsetY)
                end
                tickFS:SetText(labelText)
                tickFS:Show()
            else
                tickFS:Hide()
            end
        end

        if self.hoveredIndex then
            self:UpdateHoverVisuals()
        else
            self:HideHoverVisuals()
        end
    end

    function canvasFrame:OnThemeFontUpdated()
        local curTheme = GetTheme()
        local p = self.pool
        local axisSize = Config.Chart.AxisFontSize
        for g = 1, #p.gridPool do
            uiKit:LockFontString(p.gridPool[g].labelFS, curTheme.ValueFontPath, axisSize, curTheme.FontFlags)
        end
        for t = 1, #p.xTickPool do
            uiKit:LockFontString(p.xTickPool[t], curTheme.ValueFontPath, axisSize, curTheme.FontFlags)
        end
        uiKit:LockFontString(p.avgTagFS, curTheme.FontPath, axisSize, curTheme.FontFlags)
        uiKit:LockFontString(p.crossTagFS, curTheme.ValueFontPath, axisSize, curTheme.FontFlags)
    end

    canvasFrame:SetScript("OnSizeChanged", function(self)
        self:Render()
    end)

    canvasFrame:SetScript("OnShow", function(self)
        self:Render()
    end)

    canvasFrame:SetScript("OnHide", function(self)
        local wasHovered = (self.hoveredIndex ~= nil)
        self.hoverSeq = self.hoverSeq + 1
        self.hoveredIndex = nil
        self:HideHoverVisuals()
        if wasHovered and type(self.onHoverChange) == "function" then
            self.onHoverChange(nil, nil)
        end
    end)

    return canvasFrame
end

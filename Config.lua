-- ============================================================================
-- PGS_Economy - Config.lua
-- Single Responsibility: Single Source of Truth for all economy thresholds,
-- container IDs, colors, and UI layout tokens. Zero magic numbers in modules.
-- ============================================================================

local addonName, addonTable = ...
PGS_Economy = addonTable or PGS_Economy or {}

PGS_Economy.Config = {
    General = {
        AddonName      = addonName or "PGS_Economy",
        Version        = "0.1.0",
        AddonPrefix    = "|cff00ccff[PGS Econ]|r",
        SlashPrimary   = "/econ",
        SlashSecondary = "/pgsecon",
        SchemaVersion  = 1,
    },

    Valuation = {
        AHCutRate                   = 0.05,  -- 5% standard faction Auction House cut
        EstimatedDepositMultiplier  = 0.15,  -- 12h Classic deposit = 15% of vendor sell price
        MinAuctionProfitCopper      = 500,   -- 5s minimum net profit over vendor to recommend AUCTION
        HighValueThresholdCopper    = 10000, -- 1g highlight threshold
        TSMPrimarySource            = "dbmarket",
        TSMSecondarySource          = "dbminbuyout",
        TSMHistoricalSource         = "dbhistorical",
        TSMAddonName                = "TradeSkillMaster",
        TSMAppHelperAddonName       = "TradeSkillMaster_AppHelper",
        AuctionatorCallerID         = "PGS_Economy",
        PoorQualityIndex            = 0,
        BindOnAcquireType           = 1,
        DefaultVendorUnit           = 0,
    },

    Inventory = {
        RegularBagIDs            = { 0, 1, 2, 3, 4 },
        BankBagIDs               = { 6, 7, 8, 9, 10, 11, 12, 13, 14 },
        ScanDebounceSec          = 0.25,
        ItemInfoRetryDebounceSec = 0.40,
        MaxItemInfoRetries       = 3,
        CopperPerGold            = 10000,
        CopperPerSilver          = 100,
        SecondsPerMinute         = 60,
        SecondsPerHour           = 3600,
        SecondsPerDay            = 86400,
        DefaultAccountTagLen     = 12,
    },

    Tooltip = {
        Enabled          = true,
        AllowedTooltips  = {
            GameTooltip    = true,
            ItemRefTooltip = true,
        },
        MarketLabel      = "AH Market",
        AppraisalLabel   = "Appraisal",
        BodyFontSize     = 11,
        CoinIconSize     = 11,
        MaxScanLines     = 40,
    },

    Colors = {
        Auction          = { r = 0.24, g = 0.88, b = 0.46, a = 1.00 }, -- Emerald green
        StackKeep        = { r = 0.24, g = 0.84, b = 0.78, a = 1.00 }, -- Soft teal-emerald for stackable commodities worth saving
        Vendor           = { r = 0.96, g = 0.70, b = 0.18, a = 1.00 }, -- Warm amber
        Soulbound        = { r = 0.56, g = 0.60, b = 0.68, a = 1.00 }, -- Muted slate
        NoData           = { r = 0.54, g = 0.66, b = 0.82, a = 1.00 }, -- Steel blue-grey
        LiquidGold       = { r = 1.00, g = 0.82, b = 0.16, a = 1.00 }, -- Gold
        BagsBar          = { r = 0.00, g = 0.80, b = 1.00, a = 1.00 }, -- Cyan
        BankBar          = { r = 0.48, g = 0.54, b = 0.96, a = 1.00 }, -- Indigo/violet-blue
        TextPrimary      = { r = 0.94, g = 0.96, b = 0.99, a = 1.00 },
        TextMuted        = { r = 0.62, g = 0.66, b = 0.74, a = 1.00 },
        TextDanger       = { r = 0.94, g = 0.34, b = 0.32, a = 1.00 },
        RowAltBg         = { r = 0.10, g = 0.11, b = 0.14, a = 0.92 },
        RowHoverBg       = { r = 0.18, g = 0.23, b = 0.30, a = 0.96 },
        PillActiveBg     = { r = 0.08, g = 0.22, b = 0.30, a = 0.96 },
        PillInactiveBg   = { r = 0.11, g = 0.12, b = 0.16, a = 0.92 },
        PillActiveBorder = { r = 0.00, g = 0.80, b = 1.00, a = 1.00 },
        DividerColor     = { r = 0.18, g = 0.20, b = 0.25, a = 1.00 },
        StatusOnline     = { r = 0.24, g = 0.88, b = 0.46, a = 1.00 },
        StatusWarn       = { r = 0.96, g = 0.70, b = 0.18, a = 1.00 },
        StatusOffline    = { r = 0.62, g = 0.66, b = 0.74, a = 1.00 },
        GoldCoinText     = { r = 1.00, g = 0.84, b = 0.00, a = 1.00 },
        SilverCoinText   = { r = 0.78, g = 0.78, b = 0.81, a = 1.00 },
        CopperCoinText   = { r = 0.93, g = 0.65, b = 0.37, a = 1.00 },
        ButtonHoverBg    = { r = 0.16, g = 0.20, b = 0.26, a = 0.96 },
        ScrollTrackBg    = { r = 0.05, g = 0.06, b = 0.08, a = 0.95 },
        ScrollThumbBg    = { r = 0.28, g = 0.34, b = 0.42, a = 0.95 },
        UnknownQuality   = { r = 0.80, g = 0.82, b = 0.86, a = 1.00 },
    },

    UI = {
        WindowName             = "PGS_EconomyWindow",
        WindowTitle            = "PGS ECONOMY",
        WindowWidth            = 920,
        WindowHeight           = 660,
        HeaderHeight           = 30,
        TabBarHeight           = 28,
        KpiHeight              = 66,
        KpiCount               = 4,
        WealthBarHeight        = 16,
        WealthLegendHeight     = 16,
        FilterBarHeight        = 26,
        ListHeaderHeight       = 22,
        FooterHeight           = 26,
        RowHeight              = 28,
        IconSize               = 22,
        VisibleRows            = 13,
        ScrollStepRows         = 4,
        ScrollbarWidth         = 8,
        ScrollbarMinThumbPx    = 22,
        BorderThickness        = 2,
        CompactBorderThickness = 1,
        Padding                = 12,
        Gap                    = 8,
        SmallGap               = 5,
        HeaderButtonHeight     = 20,
        HeaderRescanWidth      = 64,
        HeaderStatusHeight     = 20,
        HeaderStatusMinWidth   = 110,
        HeaderCloseOffsetX     = -5,
        HeaderCloseOffsetY     = -5,
        StatusDotSize          = 6,
        TabButtonHeight        = 22,
        TabButtonPadX          = 18,
        TabUnderlineHeight     = 2,
        ScopeToggleWidth       = 134,
        ScopeToggleBtnHeight   = 20,
        FilterPillHeight       = 22,
        FilterPillPadX         = 14,
        LocationBtnWidth       = 50,
        SortBtnWidth           = 84,
        TitleFontSize          = 13,
        TabFontSize            = 12,
        KpiLabelFontSize       = 10,
        KpiValueFontSize       = 15,
        RowFontSize            = 12,
        SmallFontSize          = 11,
        DefaultPoint           = "CENTER",
        DefaultX               = 0,
        DefaultY               = 40,
        Columns = {
            ItemOffsetX    = 8,
            ItemWidth      = 340,
            LocWidth       = 116,
            QtyWidth       = 54,
            VerdictWidth   = 104,
            NetValWidth    = 134,
            DeltaWidth     = 120,
        },
        ScopeLabels = {
            character = "This Char",
            account   = "Account",
        },
        FilterDefinitions = {
            { key = "all",      label = "All" },
            { key = "auction",  label = "Auction" },
            { key = "vendor",   label = "Vendor It" },
            { key = "unpriced", label = "Unpriced" },
        },
        LocationDefinitions = {
            { key = "both", label = "Both" },
            { key = "bags", label = "Bags" },
            { key = "bank", label = "Bank" },
        },
        SortLabels = {
            value  = "Value v",
            profit = "Profit v",
        },
        VerdictLabels = {
            AUCTION    = "AUCTION",
            STACK      = "STACK / AH",
            VENDOR     = "VENDOR IT",
            NO_AH_DATA = "UNPRICED",
            SOULBOUND  = "SOULBOUND",
        },
        EmptyListMessage = "No items match the current filter. Open bags or a bank, or adjust /econ threshold.",
    },
}

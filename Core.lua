-- ============================================================================
-- PGS_Economy - Core.lua
-- Single Responsibility: PGS dependency verification, Secret-Value safe
-- helpers, money/age formatters, PGS_EconomyDB lifecycle, internal callback
-- bus, slash command router (/econ), and PLAYER_LOGIN bootloader.
-- ============================================================================

local addonName, addonTable = ...
PGS_Economy = addonTable or PGS_Economy or {}

local Economy = PGS_Economy
local Config = Economy.Config

if type(Config) ~= "table"
    or type(Config.General) ~= "table"
    or type(Config.Valuation) ~= "table"
    or type(Config.Inventory) ~= "table"
    or type(Config.Inventory.CopperPerGold) ~= "number"
    or Config.Inventory.CopperPerGold <= 0
    or type(Config.Inventory.CopperPerSilver) ~= "number"
    or Config.Inventory.CopperPerSilver <= 0
    or type(Config.Tooltip) ~= "table"
    or type(Config.Tooltip.CoinIcons) ~= "table"
    or type(Config.Tooltip.CoinIcons.Gold) ~= "string"
    or Config.Tooltip.CoinIcons.Gold == ""
    or type(Config.Tooltip.CoinIcons.Silver) ~= "string"
    or Config.Tooltip.CoinIcons.Silver == ""
    or type(Config.Tooltip.CoinIcons.Copper) ~= "string"
    or Config.Tooltip.CoinIcons.Copper == ""
    or type(Config.Tooltip.CoinIconSize) ~= "number"
    or type(Config.Tooltip.CoinIconOffsetX) ~= "number"
    or type(Config.Tooltip.CoinIconOffsetY) ~= "number"
    or type(Config.Colors) ~= "table"
    or type(Config.Colors.GoldCoinText) ~= "table"
    or type(Config.Colors.SilverCoinText) ~= "table"
    or type(Config.Colors.CopperCoinText) ~= "table"
then
    error("[PGS_Economy] Missing required PGS_Economy.Config table, Tooltip.CoinIcons, or Colors.*CoinText settings.", 2)
end

-- ============================================================================
-- 1. Required Shared PGS Dependency Contract (UIKit, Theme, ColorUtil, IsSecret)
-- ============================================================================
function Economy:AssertPGSDependency()
    if type(_G.PGS) ~= "table"
        or type(_G.PGS.UIKit) ~= "table"
        or type(_G.PGS.Config) ~= "table"
        or type(_G.PGS.Config.Theme) ~= "table"
        or type(_G.PGS.ColorUtil) ~= "table"
        or type(_G.PGS.IsSecret) ~= "function"
    then
        error("[PGS_Economy] Missing required dependency PGS (UIKit, Config.Theme, ColorUtil, IsSecret).", 2)
    end
    return _G.PGS
end

Economy:AssertPGSDependency()

-- ============================================================================
-- 2. Secret-Value & Frame Safety Wrappers (WoW Forever 16001)
-- ============================================================================
function Economy:IsSecret(val)
    -- WHY: WoW 16001 wraps restricted combat/instance/tooltip values as opaque Secret Values or tables;
    -- always run IsSecret BEFORE truthiness, type(), arithmetic, string ops, or table indexing.
    return _G.PGS:IsSecret(val)
end

function Economy:IsForbiddenFrame(frame)
    return _G.PGS:IsForbiddenFrame(frame)
end

function Economy:SafeNumber(val, fallback)
    -- WHY: Guard PGS:IsSecret(val) before type(val) or numeric comparison to avoid Secret Value errors.
    if self:IsSecret(val) or type(val) ~= "number" then
        return fallback
    end
    return val
end

function Economy:SafeString(val, fallback)
    -- WHY: Guard PGS:IsSecret(val) before type(val) or string length/matching in WoW 16001.
    if self:IsSecret(val) or type(val) ~= "string" then
        return fallback
    end
    return val
end

function Economy:ColorToHex(colorTbl)
    if type(colorTbl) ~= "table" then
        return "|cffffffff"
    end
    return _G.PGS.ColorUtil:RGBToHex(colorTbl.r or 1, colorTbl.g or 1, colorTbl.b or 1)
end

-- ============================================================================
-- 3. Money & Relative Age Formatters
-- ============================================================================
local function FormatWithCommas(amount)
    -- WHY: Guard IsSecret before type() or numeric operations even on local formatters in WoW 16001.
    if Economy:IsSecret(amount) or type(amount) ~= "number" then
        return "0"
    end
    local n = math.floor(amount)
    local str = string.format("%.0f", n)
    if n > -1000 and n < 1000 then
        return str
    end
    while true do
        local formatted, replacements = string.gsub(str, "^(-?%d+)(%d%d%d)", "%1,%2")
        str = formatted
        if replacements == 0 then
            break
        end
    end
    return str
end

local function BuildCoinTag(iconPath)
    local tipCfg = Config.Tooltip
    if type(tipCfg) ~= "table"
        or type(iconPath) ~= "string"
        or iconPath == ""
        or type(tipCfg.CoinIconSize) ~= "number"
        or type(tipCfg.CoinIconOffsetX) ~= "number"
        or type(tipCfg.CoinIconOffsetY) ~= "number"
    then
        error("[PGS_Economy] Invalid Config.Tooltip coin icon configuration.", 2)
    end
    return string.format(
        "|T%s:%d:%d:%d:%d|t",
        iconPath,
        tipCfg.CoinIconSize,
        tipCfg.CoinIconSize,
        tipCfg.CoinIconOffsetX,
        tipCfg.CoinIconOffsetY
    )
end

function Economy:FormatMoney(copper, compactGold)
    -- WHY: Guard Secret Values via SafeNumber before numeric abs/floor/division in WoW 16001.
    local safeCopper = self:SafeNumber(copper, nil)
    if safeCopper == nil or safeCopper ~= safeCopper or math.abs(safeCopper) == math.huge then
        return "|cff888888--|r"
    end
    local absCopper = math.floor(math.abs(safeCopper) + 0.5)
    local invCfg = Config.Inventory
    local cpg = invCfg.CopperPerGold
    local cps = invCfg.CopperPerSilver
    local icons = Config.Tooltip.CoinIcons
    if type(icons) ~= "table" then
        error("[PGS_Economy] Missing required Config.Tooltip.CoinIcons table.", 2)
    end
    local colors = Config.Colors
    if type(colors) ~= "table"
        or type(colors.GoldCoinText) ~= "table"
        or type(colors.SilverCoinText) ~= "table"
        or type(colors.CopperCoinText) ~= "table"
    then
        error("[PGS_Economy] Missing required Config.Colors.*CoinText tables.", 2)
    end

    -- WHY: Use Blizzard inline |T...|t coin textures directly instead of GetCoinTextureString, which is
    -- unavailable as a global in WoW Forever 16001; color each denomination numeral via
    -- Config.Colors.*CoinText (Gold #ffd700, Silver #c7c7cf, Copper #eda55f) to match PGS_Bags styling.
    local goldTag = BuildCoinTag(icons.Gold)
    local silverTag = BuildCoinTag(icons.Silver)
    local copperTag = BuildCoinTag(icons.Copper)
    local gHex = self:ColorToHex(colors.GoldCoinText)
    local sHex = self:ColorToHex(colors.SilverCoinText)
    local cHex = self:ColorToHex(colors.CopperCoinText)

    if compactGold and absCopper >= cpg then
        local wholeGold = math.floor(absCopper / cpg)
        local remSilver = math.floor((absCopper % cpg) / cps)
        local goldPart = gHex .. FormatWithCommas(wholeGold) .. "|r" .. goldTag
        if remSilver > 0 and wholeGold < 100 then
            return goldPart .. " " .. sHex .. tostring(remSilver) .. "|r" .. silverTag
        end
        return goldPart
    end

    local g = math.floor(absCopper / cpg)
    local s = math.floor((absCopper % cpg) / cps)
    local c = absCopper % cps

    local parts = {}
    if g > 0 then
        parts[#parts + 1] = gHex .. FormatWithCommas(g) .. "|r" .. goldTag
    end
    if s > 0 or (g > 0 and c > 0) then
        parts[#parts + 1] = sHex .. tostring(s) .. "|r" .. silverTag
    end
    if c > 0 or #parts == 0 then
        parts[#parts + 1] = cHex .. tostring(c) .. "|r" .. copperTag
    end
    return table.concat(parts, " ")
end

function Economy:FormatSignedMoney(deltaCopper, compactGold)
    -- WHY: Guard Secret Values via SafeNumber before rounding or sign checks in WoW 16001.
    local safeDelta = self:SafeNumber(deltaCopper, nil)
    if safeDelta == nil or safeDelta ~= safeDelta or math.abs(safeDelta) == math.huge then
        return "|cff888888--|r"
    end
    local rounded = math.floor(safeDelta + (safeDelta >= 0 and 0.5 or -0.5))
    local formatted = self:FormatMoney(math.abs(rounded), compactGold)
    if rounded > 0 then
        return "+" .. formatted
    elseif rounded < 0 then
        return "-" .. formatted
    end
    return formatted
end

function Economy:FormatRelativeAge(timestamp)
    local safeTs = self:SafeNumber(timestamp, nil)
    if not safeTs or safeTs <= 0 then
        return "never"
    end
    local now = (type(time) == "function") and time() or 0
    local safeNow = self:SafeNumber(now, 0)
    local diff = math.max(0, safeNow - safeTs)
    local invCfg = Config.Inventory

    if diff < invCfg.SecondsPerMinute then
        return "just now"
    elseif diff < invCfg.SecondsPerHour then
        return string.format("%dm ago", math.floor(diff / invCfg.SecondsPerMinute))
    elseif diff < invCfg.SecondsPerDay then
        return string.format("%dh ago", math.floor(diff / invCfg.SecondsPerHour))
    end
    return string.format("%dd ago", math.floor(diff / invCfg.SecondsPerDay))
end

-- ============================================================================
-- 4. Independent PGS_EconomyDB Lifecycle
-- ============================================================================
local DB_DEFAULTS = {
    schemaVersion = Config.General.SchemaVersion,
    characters    = {},
    settings      = {
        scope                  = "character",
        filter                 = "all",
        location               = "both",
        sortBy                 = "value",
        minAuctionProfitCopper = nil,
    },
    windowPos     = nil,
}

function Economy:InitializeDB()
    if type(_G.PGS_EconomyDB) ~= "table" then
        _G.PGS_EconomyDB = {}
    end
    local db = _G.PGS_EconomyDB
    db.schemaVersion = Config.General.SchemaVersion
    if type(db.characters) ~= "table" then
        db.characters = {}
    end
    if type(db.settings) ~= "table" then
        db.settings = {}
    end
    local s = db.settings
    if s.scope ~= "character" and s.scope ~= "account" then
        s.scope = DB_DEFAULTS.settings.scope
    end
    if s.filter ~= "all" and s.filter ~= "auction" and s.filter ~= "vendor" and s.filter ~= "unpriced" then
        s.filter = DB_DEFAULTS.settings.filter
    end
    if s.location ~= "both" and s.location ~= "bags" and s.location ~= "bank" then
        s.location = DB_DEFAULTS.settings.location
    end
    if s.sortBy ~= "value" and s.sortBy ~= "profit" then
        s.sortBy = DB_DEFAULTS.settings.sortBy
    end
    if s.minAuctionProfitCopper ~= nil then
        local safeThresh = self:SafeNumber(s.minAuctionProfitCopper, nil)
        if not safeThresh or safeThresh < 0 then
            s.minAuctionProfitCopper = nil
        else
            s.minAuctionProfitCopper = math.floor(safeThresh)
        end
    end
    if db.liveScan ~= nil then
        -- WHY: Preserve valid PGS_EconomyDB.liveScan table across reloads while discarding secret or malformed entries in WoW 16001.
        if self:IsSecret(db.liveScan) or type(db.liveScan) ~= "table" then
            db.liveScan = nil
        else
            local liveTs = self:SafeNumber(db.liveScan.updatedAt, nil)
            if self:IsSecret(db.liveScan.items) or type(db.liveScan.items) ~= "table" or not liveTs or liveTs <= 0 then
                db.liveScan = nil
            end
        end
    end
    -- WHY: Preserve persistent PGS_EconomyDB.writCache across reloads while guarding against secret/malformed entries in WoW 16001.
    if self:IsSecret(db.writCache) or type(db.writCache) ~= "table" then
        db.writCache = {}
    end
    if self:IsSecret(db.writCache.byName) or type(db.writCache.byName) ~= "table" then
        db.writCache.byName = {}
    end
    -- WHY: Preserve persistent PGS_EconomyDB.writCache.nameToID (lowercase itemName -> itemID) across reloads while guarding against secret/malformed entries in WoW 16001.
    if self:IsSecret(db.writCache.nameToID) or type(db.writCache.nameToID) ~= "table" then
        db.writCache.nameToID = {}
    end
    return db
end

function Economy:GetDB()
    return self:InitializeDB()
end

function Economy:GetCharacterKey()
    local rawName
    if type(UnitName) == "function" then
        local okN, n = pcall(UnitName, "player")
        -- WHY: UnitName("player") can become a Secret Value in 16001 restricted contexts; check IsSecret before string ops.
        if okN then
            rawName = self:SafeString(n, nil)
        end
    end
    local rawRealm
    if type(GetRealmName) == "function" then
        local okR, r = pcall(GetRealmName)
        if okR then
            rawRealm = self:SafeString(r, nil)
        end
    end
    local safeName = (rawName and rawName ~= "") and rawName or "Unknown"
    local safeRealm = (rawRealm and rawRealm ~= "") and rawRealm or "UnknownRealm"
    return safeName .. "-" .. safeRealm, safeName, safeRealm
end

function Economy:GetMinAuctionProfitCopper()
    local db = self:GetDB()
    local custom = self:SafeNumber(db.settings.minAuctionProfitCopper, nil)
    if custom ~= nil and custom >= 0 then
        return custom
    end
    return Config.Valuation.MinAuctionProfitCopper
end

function Economy:Print(msg)
    local prefix = Config.General.AddonPrefix
    if DEFAULT_CHAT_FRAME and DEFAULT_CHAT_FRAME.AddMessage then
        DEFAULT_CHAT_FRAME:AddMessage(prefix .. " " .. tostring(msg))
    else
        print(prefix .. " " .. tostring(msg))
    end
end

-- ============================================================================
-- 5. Lightweight Callback Bus (Decouples Services from UI)
-- ============================================================================
local callbacks = {}

function Economy:RegisterCallback(eventName, fn)
    if type(eventName) ~= "string" or type(fn) ~= "function" then
        return
    end
    local list = callbacks[eventName]
    if not list then
        list = {}
        callbacks[eventName] = list
    end
    for _, existing in ipairs(list) do
        if existing == fn then
            return
        end
    end
    list[#list + 1] = fn
end

function Economy:FireCallback(eventName, ...)
    local list = callbacks[eventName]
    if not list then
        return
    end
    for i = 1, #list do
        local ok, err = pcall(list[i], ...)
        if not ok then
            self:Print("|cffff3333Callback error (" .. tostring(eventName) .. "):|r " .. tostring(err))
        end
    end
end

-- ============================================================================
-- 6. Combat-Deferred Execution Helper
-- ============================================================================
local pendingPostCombat = {}

function Economy:RunOutOfCombat(key, fn)
    if type(fn) ~= "function" then
        return
    end
    if InCombatLockdown and InCombatLockdown() then
        -- WHY: Defer frame visibility/layout mutations while InCombatLockdown() is active and flush on PLAYER_REGEN_ENABLED.
        pendingPostCombat[key or tostring(fn)] = fn
        return false
    end
    fn()
    return true
end

local function FlushPostCombatQueue()
    if InCombatLockdown and InCombatLockdown() then
        return
    end
    for key, fn in pairs(pendingPostCombat) do
        pendingPostCombat[key] = nil
        pcall(fn)
    end
end

-- ============================================================================
-- 7. Slash Command Router (/econ, /pgsecon)
-- ============================================================================
function Economy:HandleSlashCommand(rawInput)
    local input = self:SafeString(rawInput, "") or ""
    local trimmed = input:match("^%s*(.-)%s*$") or ""
    local cmd, arg = trimmed:match("^(%S+)%s*(.-)$")
    cmd = cmd and string.lower(cmd) or ""

    if cmd == "" then
        if self.TerminalWindow and self.TerminalWindow.Toggle then
            self.TerminalWindow:Toggle()
        end
        return
    end

    if cmd == "scan" then
        if self.InventoryService and self.InventoryService.ScanAllAvailable then
            self.InventoryService:ScanAllAvailable(false)
            local snap = self.InventoryService:BuildValuationSnapshot({ scope = "character" })
            local totalText = snap and snap.totals and self:FormatMoney(snap.totals.totalNetWorth) or "--"
            self:Print("Scan complete. Character Net Worth: " .. totalText)
        end
        return
    end

    if cmd == "ahscan" then
        if self.AuctionScanService and self.AuctionScanService.StartScan then
            local ok, errMsg = self.AuctionScanService:StartScan()
            if not ok then
                self:Print(errMsg or "Unable to start Auction House scan.")
            else
                self:Print("Auction House full scan started...")
            end
        else
            self:Print("AuctionScanService is not available.")
        end
        return
    end

    if cmd == "status" then
        local status = self.PriceService and self.PriceService:GetProviderStatus()
        local statusLabel = status and status.detail or "Unavailable"
        local snap = self.InventoryService and self.InventoryService:BuildValuationSnapshot({ scope = "account" })
        local charSnap = self.InventoryService and self.InventoryService:BuildValuationSnapshot({ scope = "character" })
        local charTotal = charSnap and charSnap.totals and self:FormatMoney(charSnap.totals.totalNetWorth) or "--"
        local acctTotal = snap and snap.totals and self:FormatMoney(snap.totals.totalNetWorth) or "--"
        local minSilver = self:GetMinAuctionProfitCopper() / Config.Inventory.CopperPerSilver
        self:Print(string.format(
            "Feed: %s | Char Net Worth: %s | Account (%d): %s | Min AH Profit: %.1fs",
            statusLabel,
            charTotal,
            (snap and snap.charCount) or 1,
            acctTotal,
            minSilver
        ))
        return
    end

    if cmd == "threshold" then
        local silverNum = tonumber(arg)
        if not silverNum or silverNum < 0 then
            local curSilver = self:GetMinAuctionProfitCopper() / Config.Inventory.CopperPerSilver
            self:Print(string.format("Usage: /econ threshold <silver> (current: %.1fs)", curSilver))
            return
        end
        local copper = math.floor((silverNum * Config.Inventory.CopperPerSilver) + 0.5)
        local db = self:GetDB()
        db.settings.minAuctionProfitCopper = copper
        self:Print(string.format("Min AH profit threshold set to %s.", self:FormatMoney(copper)))
        self:FireCallback("SETTINGS_UPDATED")
        return
    end

    if cmd == "reset" then
        local db = self:GetDB()
        db.windowPos = nil
        if self.TerminalWindow and self.TerminalWindow.ApplySavedPosition then
            self:RunOutOfCombat("reset_pos", function()
                self.TerminalWindow:ApplySavedPosition()
            end)
        end
        self:Print("Window position reset to center.")
        return
    end

    self:Print("Commands: |cffffd700/econ|r (toggle), |cffffd700/econ scan|r, |cffffd700/econ ahscan|r, |cffffd700/econ status|r, |cffffd700/econ threshold <silver>|r, |cffffd700/econ reset|r")
end

local function RegisterSlashCommands()
    _G.SLASH_PGSECONOMY1 = Config.General.SlashPrimary
    _G.SLASH_PGSECONOMY2 = Config.General.SlashSecondary
    SlashCmdList["PGSECONOMY"] = function(msg)
        Economy:HandleSlashCommand(msg)
    end
end

-- ============================================================================
-- 8. Bootloader (ADDON_LOADED -> PLAYER_LOGIN -> PLAYER_REGEN_ENABLED)
-- ============================================================================
local bootFrame = CreateFrame("Frame")
bootFrame:RegisterEvent("ADDON_LOADED")
bootFrame:RegisterEvent("PLAYER_LOGIN")
bootFrame:RegisterEvent("PLAYER_REGEN_ENABLED")

bootFrame:SetScript("OnEvent", function(_, event, arg1)
    if event == "ADDON_LOADED" then
        if not Economy:IsSecret(arg1) and arg1 == Config.General.AddonName then
            Economy:InitializeDB()
        elseif not Economy:IsSecret(arg1) and (arg1 == Config.Valuation.TSMAddonName or arg1 == Config.Valuation.TSMAppHelperAddonName or arg1 == "Auctionator") then
            Economy:FireCallback("PROVIDERS_UPDATED")
        end
    elseif event == "PLAYER_LOGIN" then
        Economy:AssertPGSDependency()
        Economy:InitializeDB()
        RegisterSlashCommands()
        if Economy.AuctionScanService and Economy.AuctionScanService.Init then
            Economy.AuctionScanService:Init()
        end
        if Economy.PriceService and Economy.PriceService.Init then
            Economy.PriceService:Init()
        end
        if Economy.InventoryService and Economy.InventoryService.Init then
            Economy.InventoryService:Init()
        end
        if Economy.TooltipAppraisal and Economy.TooltipAppraisal.Init then
            Economy.TooltipAppraisal:Init()
        end
        if Economy.TerminalWindow and Economy.TerminalWindow.Init then
            Economy.TerminalWindow:Init()
        end
        if Economy.MarketChartTab and Economy.MarketChartTab.Init then
            Economy.MarketChartTab:Init()
        end
    elseif event == "PLAYER_REGEN_ENABLED" then
        FlushPostCombatQueue()
    end
end)

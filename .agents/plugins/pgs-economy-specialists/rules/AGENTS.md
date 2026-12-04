# PGS Economy Specialist Team — Shared Engineering Rules

## 1. Consistent Specialist Reuse (Mandatory)
* Always delegate `PGS_Economy` domain work to the permanent `pgs-econ-*` subagents (`pgs-econ-sync`, `pgs-econ-pricing`, `pgs-econ-charts`, `pgs-econ-terminal`) whenever their quality remains high and consistent, rather than performing ad-hoc cross-module sweeps or inventing disposable one-off subagents for established domains.
* Prefer parallel dispatch across disjoint `pgs-econ-*` domains whenever a task spans multiple subsystems (e.g., Sync + Pricing + Charts + Terminal).

## 2. Visual Mockup First
* For major UI layout, chart, or tooltip redesigns, build an interactive HTML visual mockup artifact in `<appDataDir>\brain\<conversation-id>\` for user review and approval before editing `.lua` files.

## 3. Standalone Repo Isolation & Ownership Protocol
* **`PGS_Economy` Repository Independence**: `PGS_Economy` (`Interface/AddOns/PGS_Economy/*`) is its own standalone Git repository with independent `PGS_EconomyDB` SavedVariables. It consumes `PGS` strictly as a read-only dependency (`PGS.UIKit`, `PGS.Config.Theme`, `PGS.ColorUtil`, `PGS:IsSecret`, `PGS:IsForbiddenFrame`).
* **Forbidden Edits**: NEVER create, edit, or delete any file inside `Interface/AddOns/PGS/*` or `Interface/AddOns/PGS_Bags/*`, and NEVER read/write `PGS_SavedVars`.
* **Strict Single-Domain Write Scope**: Each `pgs-econ-*` specialist owns ONLY the exact files declared in its agent definition. You may read any file inside `PGS_Economy/` or `PGS/` for context, but NEVER edit outside your declared write scope.
* **No Silent Cross-Module Edits**: If completing a task requires changes to another specialist's files (`Config.lua`, `Core.lua`, `PGS_Economy.toc`, `Services/*`, `UI/*`, `Sync/*`), finish your own scoped work cleanly and return a structured **Contract Request** (`Target Owner`, `File`, `Requested Change`, `Reason`) to the Coordinator.

## 4. WoW Forever (`Interface: 16001`) Secret-Value & Combat Safety
* **Mandatory Secret-Value Gate**: Activate and follow `wow-16001-secret-values` before writing or editing Lua code touching unit, bag/container, item metadata, Auction House, tooltip, or frame-geometry APIs.
* **Order of Operations**: Always guard with `Economy:IsSecret(val)`, `Economy:SafeNumber(val, fallback)`, or `Economy:SafeString(val, fallback)` **BEFORE** evaluating truthiness (`if val`), `type(val)`, numeric comparisons, arithmetic, string ops, or table key indexing.
* **Combat Lockdown Discipline**: Never call `tip:Show()`, `tip:SetBagItem()`, `tip:SetHyperlink()`, `owner.UpdateTooltip()`, or protected window `Show()`/`Hide()`/`SetPoint()` during `InCombatLockdown()`. Defer UI transitions safely via `Economy:RunOutOfCombat(...)`.
* **Non-Mutating Overlays & Weak State**: Keep Blizzard frame metadata in module-local weak tables (`setmetatable({}, { __mode = "k" })`) and mark all owned widgets via `PGS.UIKit:MarkOwned(obj)` (plus `obj.isPGS = true`).

## 5. Mandatory Inline `-- WHY:` Comments
* Every Secret Value guard, combat/taint guard, Blizzard AH/tooltip API workaround, or load-bearing invariant MUST carry an inline `-- WHY:` comment directly explaining the exact engine behavior or bug prevented.

## 6. Design System, Anti-Hardcoding & Verification Discipline
* **Visual Consistency (`pgs-design-system`)**: Zero inline magic RGBA tables and zero hardcoded `SetTexCoord(0.08, ...)` in UI modules—use `PGS_Economy.Config.Colors`, `PGS_Economy.Config.Chart`, `PGS_Economy.Config.UI`, `PGS_Economy.Config.Tooltip`, `PGS.Config.Theme`, and `PGS.UIKit` helpers.
* **Single Source of Truth**: Keep tunable constants inside `Config.lua` or `Sync/config.json`, never scattered through logic methods.

## 7. Windows PowerShell & Bitdefender Safety (Mandatory)
* **NEVER** spawn nested PowerShell invocations (`powershell -NoProfile -Command ...`, `powershell.exe`, `pwsh`), `Invoke-Expression` (`iex`), `-EncodedCommand`, or `[char]` obfuscation inside `run_command`.
* Run Lua delimiter/block checks and Node.js checks directly in the current shell session.

## 8. Git Policy
* **NEVER** run `git commit` or `git push` automatically. Leave modifications in the working tree for explicit user review and approval.

## 9. Specialist Handoff Format
Conclude every task with:
* **Files Changed** (clickable `file:///` links or `None`)
* **Summary**
* **Secret-Value, Combat & Engine Audit** (or `N/A` for pure sync scripts)
* **Contract Requests** (or `None`)
* **Verification Results & In-Game Checklist**

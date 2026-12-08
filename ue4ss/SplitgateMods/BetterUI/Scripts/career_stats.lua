-- ============================================================================
-- BetterUI Module: career_stats.lua
-- Populates WBP_S_Career_Stats_C natively from local_stats.json:
--   - Supports category switching (GLOBAL / ARENA / ARENA ROYALE)
--   - Updates RowVMs + DEB_StatRows (16 Overview stat tiles)
--   - Updates SeasonFeaturedStatVMs + RadialStat1 & RadialStat2
--   - Updates RecentMatchScoresPerMinute + Update Average Scores(vm, spmList)
--   - Updates TimePlayedTimer + hides Overlay_WaitingForScores
-- ============================================================================

local CareerStats = {}

local VIS_COLLAPSED         = 1
local VIS_HIDDEN            = 2
local VIS_SELF_HIT_TEST_INV = 4

local function FormatDurationHMS(totalSec)
    local sec = math.max(0, math.floor(tonumber(totalSec) or 0))
    local h = math.floor(sec / 3600)
    local m = math.floor((sec % 3600) / 60)
    local s = sec % 60
    return string.format("%02d:%02d:%02d", h, m, s)
end

local function FormatStatText(val, decimals)
    if type(val) ~= "number" then return "0" end
    if decimals and decimals > 0 then
        return string.format("%." .. tostring(decimals) .. "f", val)
    end
    return tostring(math.floor(val + 0.5))
end

local function CategoryFromTag(tagStr, thirdBucket)
    local low = tostring(tagStr or ""):lower()
    if low:find("hangman", 1, true) or low:find("royale", 1, true) or low:find(".br", 1, true) or low:match("br$") then
        return thirdBucket
    elseif low:find("takedown", 1, true) then
        return "takedown"
    elseif low:find("arena", 1, true) then
        return "arena"
    end
    return "overall"
end

function CareerStats.New(opts)
    local self = {
        Core = opts.Core,
        Log = opts.Log or function() end,
        StripRichTextTags = opts.StripRichTextTags,
        ReadWidgetText = opts.ReadWidgetText,
        GetDynamicEntryBoxWidgets = opts.GetDynamicEntryBoxWidgets,
        thirdCategory = (opts.thirdCategory == "royale") and "royale" or "takedown",
        lastAppliedKey = "",
        lastCategoryLogged = "",
        loggedBarSample = false,
    }

    local function SyncCategoryButtonsLabel(statsW)
        local Core = self.Core
        local debCats = Core.SafeGet(statsW, "DEB_CareerCategories")
        if not Core.IsValidObj(debCats) then return end
        local btns = self.GetDynamicEntryBoxWidgets(debCats)
        local thirdLabel = (self.thirdCategory == "takedown") and "TAKEDOWN" or "ARENA ROYALE"
        local btn3 = btns[3]
        if Core.IsValidObj(btn3) then
            local reg = Core.SafeGet(btn3, "WBP_Button_Regular")
            if Core.IsValidObj(reg) then
                local curL = self.StripRichTextTags(self.ReadWidgetText(Core.SafeGet(reg, "Label")))
                if curL:upper() ~= thirdLabel then
                    Core.SafeSet(reg, "LabelName", Core.MakeFText(thirdLabel))
                    Core.SafeCall(Core.SafeGet(reg, "Label"), "SetText", Core.MakeFText(thirdLabel))
                end
            end
            local dctx = Core.SafeGet(btn3, "DataContext")
            if Core.IsValidObj(dctx) then
                local curN = Core.ToLuaString(Core.SafeGet(dctx, "CategoryDisplayName"))
                if curN:upper() ~= thirdLabel then
                    Core.SafeSet(dctx, "CategoryDisplayName", Core.MakeFText(thirdLabel))
                end
            end
        end
    end

    function self:Invalidate()
        self.lastAppliedKey = ""
    end

    function self:ApplyToScene(statsW, statsData, trackerRevision, force)
        local Core = self.Core
        if not Core.IsValidObj(statsW) or type(statsData) ~= "table" then return false end

        local vm = Core.SafeGet(statsW, "DataContext")
        if not Core.IsValidObj(vm) then return false end

        local catTag = Core.SafeGet(vm, "SelectedLayoutCategoryTag")
        local catTagStr = catTag and Core.ToLuaString(Core.SafeGet(catTag, "TagName")) or "GameStatsFilter.Category.All"
        local catKey = CategoryFromTag(catTagStr, self.thirdCategory)
        if self.lastCategoryLogged ~= (catKey .. ":" .. catTagStr) then
            self.lastCategoryLogged = catKey .. ":" .. catTagStr
            self.Log(string.format("Active Stats filter: cat=%s (tag='%s')", tostring(catKey), tostring(catTagStr)))
        end

        local applyKey = string.format("%s:%s:%d:%s",
            Core.GetAddress(statsW), catKey, tonumber(trackerRevision) or 0, tostring(statsData.updated_at or 0))

        local ovWait = Core.SafeGet(statsW, "Overlay_WaitingForScores")
        local ovPop  = Core.SafeGet(statsW, "Overlay_Populated")
        local swAvg  = Core.SafeGet(statsW, "Switcher_AverageScores")

        if not force and self.lastAppliedKey == applyKey then
            local now = os.clock()
            if (now - (self.lastHealCheckAt or 0)) < 1.5 then
                return false
            end
            self.lastHealCheckAt = now

            -- Fast O(1) self-healing guard (throttled to 1.5s): recover if C++ async backend failure reset widgets
            SyncCategoryButtonsLabel(statsW)
            local needsHeal = false
            if Core.IsValidObj(ovWait) then
                local okV, wVis = Core.SafeCall(ovWait, "GetVisibility")
                if not okV then wVis = Core.SafeGet(ovWait, "Visibility") end
                if wVis ~= VIS_COLLAPSED then needsHeal = true end
            end
            if not needsHeal and self.lastHasSpm and Core.IsValidObj(swAvg) then
                local okSw, swIdx = Core.SafeCall(swAvg, "GetActiveWidgetIndex")
                if okSw and swIdx ~= (self.lastGraphPageIdx or 0) then needsHeal = true end
            end
            if not needsHeal then
                local debRows = Core.SafeGet(statsW, "DEB_StatRows")
                local rowWs = self.GetDynamicEntryBoxWidgets(debRows)
                if #rowWs > 0 then
                    local grpWs = self.GetDynamicEntryBoxWidgets(Core.SafeGet(rowWs[1], "DEB_StatEntryGroups"))
                    if #grpWs > 0 then
                        local entWs = self.GetDynamicEntryBoxWidgets(Core.SafeGet(grpWs[1], "DEB_StatEntries"))
                        if #entWs > 0 then
                            local txtVal = Core.SafeGet(entWs[1], "TXT_StatValue")
                            local sTxt = Core.IsValidObj(txtVal) and self.StripRichTextTags(self.ReadWidgetText(txtVal)) or ""
                            if sTxt == "-" or sTxt == "" then needsHeal = true end
                        end
                    end
                end
            end
            if not needsHeal then
                return false
            end
            self.Log("Detected C++ backend reset on CareerStats (" .. catKey .. ") -> healing from local_stats.json")
        end

        SyncCategoryButtonsLabel(statsW)
        self.lastAppliedKey = applyKey
        self.lastHealCheckAt = os.clock()

        -- Pre-compute expected SPM list only when applying
        local spmList = {}
        for _, rm in ipairs(statsData.recent_matches or {}) do
            if catKey == "overall" or rm.category == catKey then
                spmList[#spmList + 1] = tonumber(rm.spm) or 0.0
            end
        end
        self.lastHasSpm = (#spmList > 0)

        Core.SafeSet(statsW, "NumRecentMatches", 0)

        local totals = (statsData.totals and statsData.totals.overall) or {}
        local bucket = (catKey == "overall")
            and totals
            or ((statsData.totals and statsData.totals.by_category and statsData.totals.by_category[catKey]) or {})

        local matches = tonumber(bucket.matches_played) or 0
        local kills = tonumber(bucket.kills) or 0
        local deaths = tonumber(bucket.deaths) or 0
        local assists = tonumber(bucket.assists) or 0
        local damage = tonumber(bucket.damage) or 0
        local avgDmg = (matches > 0) and math.floor((damage / matches) + 0.5) or 0

        local statMap = {
            ["Kills"]          = kills,
            ["Assists"]        = assists,
            ["Deaths"]         = deaths,
            ["Wins"]           = tonumber(bucket.wins) or 0,
            ["Killstreaks"]    = tonumber(bucket.killstreaks) or 0,
            ["Kickoffs"]       = tonumber(bucket.kickoffs) or 0,
            ["Headshot Kills"] = tonumber(bucket.headshot_kills) or 0,
            ["Paybacks"]       = tonumber(bucket.paybacks) or 0,
            ["Shutdowns"]      = tonumber(bucket.shutdowns) or 0,
            ["Damage (AVG)"]   = avgDmg,
            ["Avengers"]       = 0,
            ["Teabags"]        = 0,
            ["Double"]         = tonumber(bucket.multikill_double) or 0,
            ["Triple"]         = tonumber(bucket.multikill_triple) or 0,
            ["Four-Gone!"]     = tonumber(bucket.multikill_four_gone) or 0,
            ["Flank Kills"]    = tonumber(bucket.flank_kills) or 0,
            ["Kills Through"]  = tonumber(bucket.kills_through) or 0,
            ["Portal Kills"]   = tonumber(bucket.portal_kills) or 0,
        }

        -- 1) Update RowVMs in DataContext
        local rowVMs = Core.SafeGet(vm, "RowVMs")
        if rowVMs ~= nil then
            for _, rowVM in ipairs(Core.SnapshotTArray(rowVMs)) do
                local grpArr = Core.IsValidObj(rowVM) and Core.SafeGet(rowVM, "GroupVMs") or nil
                if grpArr ~= nil then
                    for _, grpVM in ipairs(Core.SnapshotTArray(grpArr)) do
                        local entArr = Core.IsValidObj(grpVM) and Core.SafeGet(grpVM, "EntryVMs") or nil
                        if entArr ~= nil then
                            for _, entVM in ipairs(Core.SnapshotTArray(entArr)) do
                                local st = Core.IsValidObj(entVM) and Core.SafeGet(entVM, "StatEntry") or nil
                                if st ~= nil then
                                    local sName = Core.ToLuaString(Core.SafeGet(st, "StatName"))
                                    local val = statMap[sName]
                                    if val ~= nil then
                                        Core.SafeSet(st, "StatValue", val)
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end

        local TAKEDOWN_SLOT_NAMES = {
            "Kills", "Assists", "Deaths", "Wins", "Killstreaks",
            "Kickoffs", "Headshot Kills", "Paybacks", "Shutdowns", "Damage (AVG)",
            "Double", "Triple", "Four-Gone!",
            "Flank Kills", "Kills Through", "Portal Kills",
        }

        -- 2) Update live DEB_StatRows entry widgets (relabel Royale layout -> Arena/Takedown layout when Takedown tab is active)
        local debRows = Core.SafeGet(statsW, "DEB_StatRows")
        local slotIdx = 0
        for rIdx, rowW in ipairs(self.GetDynamicEntryBoxWidgets(debRows)) do
            local debGroups = Core.SafeGet(rowW, "DEB_StatEntryGroups")
            for gIdx, grpW in ipairs(self.GetDynamicEntryBoxWidgets(debGroups)) do
                if catKey == "takedown" and rIdx == 3 and gIdx == 1 then
                    local grpTxt = Core.SafeGet(grpW, "TXT_StatGroupName")
                    if Core.IsValidObj(grpTxt) then
                        Core.SafeCall(grpTxt, "SetText", Core.MakeFText("MULTIKILLS"))
                    end
                end
                local debEntries = Core.SafeGet(grpW, "DEB_StatEntries")
                for _, entW in ipairs(self.GetDynamicEntryBoxWidgets(debEntries)) do
                    slotIdx = slotIdx + 1
                    local txtName = Core.SafeGet(entW, "TXT_StatName")
                    local txtVal = Core.SafeGet(entW, "TXT_StatValue")
                    local sName = Core.IsValidObj(txtName) and self.StripRichTextTags(self.ReadWidgetText(txtName)) or ""
                    if catKey == "takedown" and TAKEDOWN_SLOT_NAMES[slotIdx] then
                        sName = TAKEDOWN_SLOT_NAMES[slotIdx]
                        if Core.IsValidObj(txtName) then
                            Core.SafeCall(txtName, "SetText", Core.MakeFText(sName:upper()))
                        end
                    end
                    local val = statMap[sName]
                    if val ~= nil then
                        Core.SafeSet(entW, "StatValue", val)
                        if Core.IsValidObj(txtVal) then
                            Core.SafeCall(txtVal, "SetText", Core.MakeFText(FormatStatText(val, 0)))
                        end
                    end
                end
            end
        end

        -- 3) Update Radials (KD / KDA + Matches Played / Arena vs Royale %)
        local denom = math.max(1, deaths)
        local kd = (deaths > 0) and (kills / denom) or kills
        local kda = (deaths > 0) and ((kills + assists) / denom) or (kills + assists)

        local allMatches = tonumber(totals.matches_played) or 0
        local arenaMatches = tonumber(statsData.totals and statsData.totals.by_category and statsData.totals.by_category.arena and statsData.totals.by_category.arena.matches_played) or 0
        local thirdBucketData = statsData.totals and statsData.totals.by_category and statsData.totals.by_category[self.thirdCategory]
        local thirdMatches = tonumber(thirdBucketData and thirdBucketData.matches_played) or 0
        local arenaPct = (allMatches > 0) and math.floor((arenaMatches / allMatches) * 100 + 0.5) or 0
        local thirdPct = (allMatches > 0) and math.floor((thirdMatches / allMatches) * 100 + 0.5) or 0

        local featArr = Core.SafeGet(vm, "SeasonFeaturedStatVMs")
        local feats = featArr and Core.SnapshotTArray(featArr) or {}
        if Core.IsValidObj(feats[1]) then
            pcall(function()
                feats[1].PrimaryStatEntry.StatValue = kda
                local secs = Core.SnapshotTArray(feats[1].SecondaryStatEntries)
                if secs[1] then secs[1].StatValue = kd end
            end)
        end
        if Core.IsValidObj(feats[2]) then
            pcall(function()
                feats[2].PrimaryStatEntry.StatValue = matches
                local secs = Core.SnapshotTArray(feats[2].SecondaryStatEntries)
                if secs[1] then secs[1].StatValue = arenaPct end
                if secs[2] then secs[2].StatValue = thirdPct end
            end)
        end

        local rad1 = Core.SafeGet(statsW, "RadialStat1")
        if Core.IsValidObj(rad1) then
            Core.SafeSet(rad1, "TopValue", kda)
            Core.SafeSet(rad1, "BotValue", kd)
            Core.SafeCall(Core.SafeGet(rad1, "TXT_PrimaryValue"), "SetText", Core.MakeFText(FormatStatText(kda, 2)))
            Core.SafeCall(Core.SafeGet(rad1, "TXT_SecondaryValue"), "SetText", Core.MakeFText(FormatStatText(kd, 2)))
            Core.SafeCall(rad1, "Update Radial Values")
            Core.SafeCall(rad1, "Update Radial Design")
        end

        local rad2 = Core.SafeGet(statsW, "RadialStat2")
        if Core.IsValidObj(rad2) then
            local swSub = Core.SafeGet(rad2, "Switcher_SecondaryValue")
            if catKey ~= "takedown" and Core.IsValidObj(swSub) then
                local okS, curS = Core.SafeCall(swSub, "GetActiveWidgetIndex")
                if okS and type(curS) == "number" then
                    self.arenaRad2SwIdx = curS
                end
            end
            Core.SafeSet(rad2, "TopValue", matches)
            Core.SafeSet(rad2, "BotValue", (allMatches > 0) and (arenaMatches / allMatches) or 0.0)
            Core.SafeCall(Core.SafeGet(rad2, "TXT_PrimaryValue"), "SetText", Core.MakeFText(FormatStatText(matches, 0)))
            Core.SafeCall(Core.SafeGet(rad2, "TXT_SubTopValue"), "SetText", Core.MakeFText(tostring(arenaPct) .. "%"))
            Core.SafeCall(Core.SafeGet(rad2, "TXT_SubBotValue"), "SetText", Core.MakeFText(tostring(thirdPct) .. "%"))
            if self.thirdCategory == "takedown" then
                Core.SafeCall(Core.SafeGet(rad2, "TXT_SubBotValueName"), "SetText", Core.MakeFText("TAKEDOWN"))
            end
            if catKey == "takedown" then
                Core.SafeSet(rad2, "hasSubRadial", true)
                Core.SafeSet(rad2, "TopValueName", Core.MakeFText("GAMES PLAYED"))
                Core.SafeCall(Core.SafeGet(rad2, "TXT_PrimaryValueName"), "SetText", Core.MakeFText("GAMES PLAYED"))
                Core.SafeCall(Core.SafeGet(rad2, "TXT_SecondaryValue"), "SetText", Core.MakeFText(tostring(tonumber(bucket.wins) or 0)))
                Core.SafeCall(Core.SafeGet(rad2, "TXT_SecondaryValueName"), "SetText", Core.MakeFText("WINS"))
                if Core.IsValidObj(swSub) and self.arenaRad2SwIdx ~= nil then
                    Core.SafeCall(swSub, "SetActiveWidgetIndex", self.arenaRad2SwIdx)
                end
            end
            Core.SafeCall(rad2, "Update Radial Values")
            Core.SafeCall(rad2, "Update Radial Design")
        end
        Core.SafeCall(statsW, "Update Radials")

        -- 4) Update Time Played
        local tpTimer = Core.SafeGet(statsW, "TimePlayedTimer")
        local tpTxt = Core.IsValidObj(tpTimer) and Core.SafeGet(tpTimer, "TXT_Time") or nil
        if Core.IsValidObj(tpTxt) then
            Core.SafeCall(tpTxt, "SetText", Core.MakeFText(FormatDurationHMS(bucket.time_played_seconds)))
        end

        -- 5) Update Recent Match SPM Bar Graph (filtered by category when not overall)
        local debBarCount = 0
        local swAvgIdxOut = -1
        if #spmList > 0 then
            -- Compute average BEFORE SafeSet/SafeCall (ProcessEvent can wrap array elements as RemoteUnrealParam!)
            local sumSpm = 0.0
            local spmCopy = {}
            for i, v in ipairs(spmList) do
                local numV = tonumber(v) or 0.0
                sumSpm = sumSpm + numV
                spmCopy[i] = numV
            end
            local avgVal = math.floor((sumSpm / #spmList) + 0.5)

            Core.SafeSet(vm, "RecentMatchScoresPerMinute", spmCopy)
            Core.SafeSet(vm, "bRecentMatchScoresReady", true)
            Core.SafeCall(statsW, "Update Average Scores", vm, spmCopy)

            local debBars = Core.SafeGet(statsW, "DEB_BarGraphs")
            -- Locate exact child index inside Switcher_AverageScores that actually hosts DEB_BarGraphs!
            local graphPageIdx = nil
            local bpSwIdx = -1
            if Core.IsValidObj(swAvg) then
                local okBp, curBp = Core.SafeCall(swAvg, "GetActiveWidgetIndex")
                if okBp and type(curBp) == "number" then bpSwIdx = curBp end
                if Core.IsValidObj(debBars) then
                    local cur = debBars
                    local swAddr = Core.GetAddressKey(swAvg)
                    for _ = 1, 14 do
                        local okP, par = Core.SafeCall(cur, "GetParent")
                        if not (okP and Core.IsValidObj(par)) then break end
                        Core.SafeCall(cur, "SetVisibility", VIS_SELF_HIT_TEST_INV)
                        Core.SafeCall(cur, "SetRenderOpacity", 1.0)
                        if Core.GetAddressKey(par) == swAddr then
                            local okCi, cIdx = Core.SafeCall(swAvg, "GetChildIndex", cur)
                            if okCi and type(cIdx) == "number" then
                                graphPageIdx = cIdx
                            end
                            break
                        end
                        cur = par
                    end
                end
                Core.SafeCall(swAvg, "SetVisibility", VIS_SELF_HIT_TEST_INV)
                Core.SafeCall(swAvg, "SetRenderOpacity", 1.0)
                local targetSwIdx = (graphPageIdx ~= nil) and graphPageIdx or ((bpSwIdx >= 0) and bpSwIdx or 0)
                self.lastGraphPageIdx = targetSwIdx
                Core.SafeCall(swAvg, "SetActiveWidgetIndex", targetSwIdx)
                local okIdx, idxVal = Core.SafeCall(swAvg, "GetActiveWidgetIndex")
                if okIdx then swAvgIdxOut = idxVal end
            end

            if Core.IsValidObj(debBars) then
                Core.SafeCall(debBars, "SetVisibility", VIS_SELF_HIT_TEST_INV)
                Core.SafeCall(debBars, "SetRenderOpacity", 1.0)
                local barWs = self.GetDynamicEntryBoxWidgets(debBars)
                debBarCount = #barWs
                local minSpm, maxSpm = spmList[1], spmList[1]
                for _, v in ipairs(spmList) do
                    local nv = tonumber(v) or 0.0
                    if nv < minSpm then minSpm = nv end
                    if nv > maxSpm then maxSpm = nv end
                end
                for i, barW in ipairs(barWs) do
                    local scoreVal = tonumber(spmList[i]) or 0.0
                    if Core.IsValidObj(barW) then
                        local minH = tonumber(Core.SafeGet(barW, "BarMinHeight")) or 20.0
                        local maxH = tonumber(Core.SafeGet(barW, "BarMaxHeight")) or 110.0
                        if minH < 12.0 then minH = 12.0 end
                        if maxH <= minH then maxH = minH + 90.0 end
                        local alpha = 0.60
                        if #spmList > 1 and maxSpm > minSpm then
                            alpha = 0.15 + 0.85 * ((scoreVal - minSpm) / (maxSpm - minSpm))
                        end
                        local targetH = minH + (maxH - minH) * alpha
                        Core.SafeCall(barW, "SetVisibility", VIS_SELF_HIT_TEST_INV)
                        Core.SafeCall(barW, "SetRenderOpacity", 1.0)
                        Core.SafeSet(barW, "BarHeightAlpha", alpha)
                        Core.SafeSet(barW, "BarHeightOverride", targetH)
                        local sb = Core.SafeGet(barW, "Size_BarHeight")
                        if Core.IsValidObj(sb) then
                            Core.SafeCall(sb, "SetVisibility", VIS_SELF_HIT_TEST_INV)
                            Core.SafeCall(sb, "SetHeightOverride", targetH)
                        end
                        local bTxt = Core.SafeGet(barW, "TXT_BarValue")
                        if Core.IsValidObj(bTxt) then
                            Core.SafeCall(bTxt, "SetVisibility", VIS_SELF_HIT_TEST_INV)
                            Core.SafeCall(bTxt, "SetText", Core.MakeFText(tostring(math.floor(scoreVal + 0.5))))
                        end
                        if i == 1 and not self.loggedBarSample then
                            self.loggedBarSample = true
                            local okSv, sv = Core.SafeCall(swAvg, "GetVisibility")
                            local okDv, dv = Core.SafeCall(debBars, "GetVisibility")
                            local okBv, bv = Core.SafeCall(barW, "GetVisibility")
                            self.Log(string.format("Bar[1] diag: score=%.1f targetH=%.1f graphPage=%s bpSw=%d swIdx=%d vis(sw=%s,deb=%s,bar=%s)",
                                scoreVal, targetH, tostring(graphPageIdx), bpSwIdx, swAvgIdxOut, tostring(sv), tostring(dv), tostring(bv)))
                        end
                    end
                end
            end
            -- Ensure TXT_AvgScore always displays true average even on single-match lists
            local txtAvg = Core.SafeGet(statsW, "TXT_AvgScore")
            if Core.IsValidObj(txtAvg) then
                local curTxt = self.StripRichTextTags(self.ReadWidgetText(txtAvg))
                if curTxt == "" or curTxt == "0" or curTxt == "-" then
                    Core.SafeCall(txtAvg, "SetText", Core.MakeFText(tostring(avgVal)))
                end
            end
        else
            Core.SafeSet(vm, "RecentMatchScoresPerMinute", {})
            Core.SafeSet(vm, "bRecentMatchScoresReady", false)
            if Core.IsValidObj(swAvg) then
                Core.SafeCall(swAvg, "SetActiveWidgetIndex", 0)
            end
        end

        -- 6) Ensure populated overlay is shown and spinner is hidden
        if Core.IsValidObj(ovWait) then Core.SafeCall(ovWait, "SetVisibility", VIS_COLLAPSED) end
        if Core.IsValidObj(ovPop) then Core.SafeCall(ovPop, "SetVisibility", VIS_SELF_HIT_TEST_INV) end

        self.Log(string.format("Populated CareerStats (%s): matches=%d K/D/A=%d/%d/%d spmBars=%d debBars=%d swAvg=%d",
            catKey, matches, kills, deaths, assists, #spmList, debBarCount, swAvgIdxOut))
        return true
    end

    return self
end

return CareerStats

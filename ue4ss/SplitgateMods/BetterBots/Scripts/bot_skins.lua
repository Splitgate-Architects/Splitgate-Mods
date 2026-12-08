-- ============================================================================
-- BetterBots Module: bot_skins.lua (v2.1)
-- 100% Host-Only Bot Skin Variation (Character + Weapon + Portal Skins)
--
-- Architecture & Safety Guarantees:
--   - 100% Host-Only: Pre-loads & patches server-authoritative
--     UPortalWarsBotFactionLoadout BEFORE bots spawn (works on Match #1!)
--     and assigns match-persistent outfits to bot-only PlayerStates.
--   - NEVER modifies, unlocks, or touches any human PlayerState.
--   - ZERO FindAllOf / FindFirstOf during gameplay: uses O(1) StaticFindObject
--     / LoadAsset (once) and cached GetComponentByClass pointers per bot.
--   - Curated 60-skin NON-STOCK official pool (zero overlap with the 15 stock
--     default bot skins!) + 16 non-default portal skins + 23 per-weapon pools.
--   - Verified TArray & TMap write-back with clean restore on `/bots skins off`.
-- ============================================================================

local BotSkins = {}

local Core = nil
local LogFn = function() end

-- Exact FGameplayTag names verified from cooked Loadout_Generic.json
local TAG_CHAR_SKIN   = "LoadoutSlot.Skin.Generic"
local TAG_PORTAL_SKIN = "LoadoutSlot.PortalSkin"
local TAG_PRI_WEAPON  = "LoadoutSlot.Primary.Weapon.Generic"
local TAG_PRI_SKIN    = "LoadoutSlot.Primary.Skin.Generic"
local TAG_SEC_WEAPON  = "LoadoutSlot.Secondary.Weapon.Generic"
local TAG_SEC_SKIN    = "LoadoutSlot.Secondary.Skin.Generic"

-- Exact UE5 package asset paths for preloading selected match skins via LoadAsset
-- so AssetManager / CosmeticSelectionComponent never drops an unmounted/unloaded skin.
local CHAR_SKIN_PATHS = {
    ["030DA77A47CD642AD598EAA5BC8449F8"] = "/CHR_AER_Ember/SkinID_AER_Ember.SkinID_AER_Ember",
    ["0733FD524C6DD783E144F3ABD02F9C43"] = "/CHR_SBK_Panda/SkinID_SBK_Panda.SkinID_SBK_Panda",
    ["0CD8189F41654DF4CBB1FFB1AB3E8005"] = "/CHR_AER_Carr/SkinID_AER_Carr.SkinID_AER_Carr",
    ["0F7064FE4E2C4974FFE2E39B9C0F90DC"] = "/CHR_SBK_Greta/SkinID_SBK_Greta.SkinID_SBK_Greta",
    ["109C0FDD45A51ADBF75622BB10E27EA2"] = "/CHR_MER_IronCrush/SkinID_MER_IronCrush.SkinID_MER_IronCrush",
    ["146E2CD64505429E9D147493DCA4286B"] = "/CHR_AER_MickMidnight/SkinID_AER_MickMidnight.SkinID_AER_MickMidnight",
    ["14849D4B4FEAA84586DB669B3BB16FF2"] = "/CHR_MER_Azael/SkinID_MER_Azael.SkinID_MER_Azael",
    ["1526E5354DECE5CB16322B9CA207B156"] = "/CHR_MER_Badluck/SkinID_MER_Badluck.SkinID_MER_Badluck",
    ["157CD9FB43DFD6944D180BA792A9B25A"] = "/CHR_SBK_Rhinok/_Legacy/SkinID_SBK_RhinokLegacy.SkinID_SBK_RhinokLegacy",
    ["188BE9004AD706A9F77DF89E5B3051EA"] = "/CHR_MER_NurseX/SkinID_MER_NurseX.SkinID_MER_NurseX",
    ["1BBBBE4E44658C0FFAB6D587A55587DB"] = "/CHR_AER_OrionMaleUltra/SkinID_AER_OrionMaleUltra.SkinID_AER_OrionMaleUltra",
    ["1BF085F44AA1309BBDE5B9BE716A7646"] = "/CHR_SBK_MartianCowgirlX/SkinID_SBK_MartianCowgirlX.SkinID_SBK_MartianCowgirlX",
    ["1C2B54B049ADF224936AB0A2A3FA7AAC"] = "/CHR_SBK_Klaus/SkinID_SBK_Klaus.SkinID_SBK_Klaus",
    ["20E852A34014A5F7D0C212A35038506A"] = "/CHR_AER_Bolt/Camos/Rare/Platinum_01/SkinID_AER_Bolt_Platinum.SkinID_AER_Bolt_Platinum",
    ["216B3DE545799630FD26D9BEE21C40EA"] = "/CHR_MER_IronCrushUltra/SkinID_MER_IronCrushUltra.SkinID_MER_IronCrushUltra",
    ["2F2AEEE0499E1DE9B21FF2A2865B17A2"] = "/CHR_AER_Kleptomeleon/SkinID_AER_Kleptomeleon.SkinID_AER_Kleptomeleon",
    ["377F735E449C95B6EE9EAB98148F83C8"] = "/CHR_AER_Referee/SkinID_AER_Referee_Epic.SkinID_AER_Referee_Epic",
    ["3AD5C3C9469E4F9F2121A4852FC7A6B5"] = "/CHR_MER_Medic/SkinID_MER_Medic.SkinID_MER_Medic",
    ["4068F7BD49271273B6AE1FB00F57B498"] = "/CHR_SBK_Heisler/SkinID_SBK_Heisler.SkinID_SBK_Heisler",
    ["42F7F6B8491F4086D6AEB99CC9AB6FD5"] = "/CHR_AER_OrianaUltra/SkinID_AER_OrianaUltra.SkinID_AER_OrianaUltra",
    ["499414FA447872C3C6C6C1B5C2C8224F"] = "/CHR_AER_Anita/Variations/Variants/VarB/SkinID_AER_Anita_VarB.SkinID_AER_Anita_VarB",
    ["4B9D63644D312F3BD1263AAE9EDB6EA7"] = "/CHR_SBK_RustyDingo/SkinID_SBK_RustyDingo.SkinID_SBK_RustyDingo",
    ["4C4A20814F10A7728397388F5DFD2A89"] = "/CHR_AER_Bolt/SkinID_AER_Bolt.SkinID_AER_Bolt",
    ["4E302B1E49EF38E794C6F28DB6F41226"] = "/CHR_MER_Abadon/SkinID_MER_Abadon.SkinID_MER_Abadon",
    ["4F683510439476DB2F485092654532F3"] = "/CHR_SBK_Riko/SkinID_SBK_Riko_Epic.SkinID_SBK_Riko_Epic",
    ["5905F66644FE8DEE1E07C7B64F9121E5"] = "/CHR_MER_MassimX/SkinID_MER_MassimX.SkinID_MER_MassimX",
    ["67E730164723F72CC44230BB7D069108"] = "/CHR_SBK_Vanguard/SkinID_SBK_Vanguard.SkinID_SBK_Vanguard",
    ["6BCB94374F2FBDE3E1BAEC911785840A"] = "/CHR_SBK_Piledriver/SkinID_SBK_Piledriver.SkinID_SBK_Piledriver",
    ["6C700AF64FF678D63CFAC2AD29878833"] = "/CHR_MER_Illima/SkinID_MER_Illima.SkinID_MER_Illima",
    ["71CB9E3244901F1416A3208BB8B05987"] = "/CHR_SBK_Fray/Camos/Rare/Platinum_01/SkinID_SBK_Fray_Platinum.SkinID_SBK_Fray_Platinum",
    ["72469F59495D166F1D819C8C3F318A04"] = "/CHR_SBK_Murika/SkinID_SBK_Murika.SkinID_SBK_Murika",
    ["725517284C5694F05E841B9F62226D02"] = "/CHR_AER_Encore/SkinID_AER_Encore.SkinID_AER_Encore",
    ["764D5DC545687B5087949E817ED43916"] = "/CHR_MER_Cella/SkinID_MER_Cella.SkinID_MER_Cella",
    ["84573E0D4014A10A2198E68E0B18EF04"] = "/CHR_MER_Lorde/SkinID_MER_Lorde.SkinID_MER_Lorde",
    ["857A1C074AC94D602B1936A59E6F8787"] = "/CHR_AER_Eve/SkinID_AER_Eve.SkinID_AER_Eve",
    ["86A083574734EDED32EF9CAEAC95FF93"] = "/CHR_AER_OniX/SkinID_AER_OniX.SkinID_AER_OniX",
    ["8705C0244D3256D911A1C6AB5498FEF9"] = "/CHR_SBK_JabUltra/SkinID_SBK_JabUltra.SkinID_SBK_JabUltra",
    ["9260396A4F7519081291979DE2F16DEC"] = "/CHR_AER_Bolt/Camos/Rare/Proelium_01/SkinID_AER_Bolt_Proelium_01.SkinID_AER_Bolt_Proelium_01",
    ["936ED8124B9B61F187284CAF3823D157"] = "/CHR_AER_Dart/SkinID_AER_Dart.SkinID_AER_Dart",
    ["9735815146656500ABB25CAFE49DBE71"] = "/CHR_AER_CocoChaosUltra/SkinID_AER_CocoChaosUltra.SkinID_AER_CocoChaosUltra",
    ["97C600C14526E5D9B473B9B1C4A1B9E1"] = "/CHR_AER_NebulaX/SkinID_AER_NebulaX.SkinID_AER_NebulaX",
    ["9BC9EFB945769ADCCA32B485C16F919C"] = "/CHR_MER_Kadmon/SkinID_MER_Kadmon.SkinID_MER_Kadmon",
    ["9E0A48BD476CF00DC004AFB00F37CA37"] = "/CHR_SBK_OrionFemaleUltra/SkinID_SBK_OrionFemaleUltra.SkinID_SBK_OrionFemaleUltra",
    ["AA392FA14D737CDEA62D3BA7B6025376"] = "/CHR_AER_Diamond/SkinID_AER_Diamond.SkinID_AER_Diamond",
    ["AA7A96E34C98ED40E7329F8BAE3A9B83"] = "/CHR_AER_Iris/SkinID_AER_Iris.SkinID_AER_Iris",
    ["AC62160841E8008CB9FD5CB6E2097D60"] = "/CHR_MER_77Ultra/SkinID_MER_77Ultra.SkinID_MER_77Ultra",
    ["ADB010FE42B9F9066182A994C12B6A7E"] = "/CHR_SBK_YuriX/SkinID_SBK_YuriX.SkinID_SBK_YuriX",
    ["B64E576F462C655CF9507CA3617D98D1"] = "/CHR_SBK_MajorKill/SkinID_SBK_MajorKill.SkinID_SBK_MajorKill",
    ["BC65B12A42B045BAF350A9AE5512C2B7"] = "/CHR_AER_HawksterUltra/SkinID_AER_HawksterUltra.SkinID_AER_HawksterUltra",
    ["C5DE1D00412C09B04926658A78B7C6E4"] = "/CHR_MER_Ada/SkinID_MER_Ada_Epic.SkinID_MER_Ada_Epic",
    ["CD0EEF8B4970F1F3CE7375A76A6AA212"] = "/CHR_MER_MetalCrusher/SkinID_MER_MetalCrusher.SkinID_MER_MetalCrusher",
    ["D094212F4D0B37A416672887A08AE5A9"] = "/CHR_SBK_NandoUltra/SkinID_SBK_NandoUltra.SkinID_SBK_NandoUltra",
    ["DA015C854B639194D8E5268F8B109A61"] = "/CHR_SBK_Mechanic/SkinID_SBK_Mechanic.SkinID_SBK_Mechanic",
    ["DE6C16A04AC8D440B4B9F6826CD80BEC"] = "/CHR_AER_Javelin/SkinID_AER_Javelin.SkinID_AER_Javelin",
    ["DF4707074CD5AAA511365A948E2841F8"] = "/CHR_SBK_MetalGrinderUltra/SkinID_SBK_MetalGrinderUltra.SkinID_SBK_MetalGrinderUltra",
    ["F43BE1004242FFB327D297917D89FC73"] = "/CHR_AER_Anita/SkinID_AER_Anita.SkinID_AER_Anita",
    ["F609623441D208E2F9E5CDB3DD8746D2"] = "/CHR_AER_CocoChaos/SkinID_AER_CocoChaos.SkinID_AER_CocoChaos",
    ["F6F39F5E458E03ED0152179AFE735CF5"] = "/CHR_AER_Aki/SkinID_AER_Aki.SkinID_AER_Aki",
    ["F88ADE534F7807C2408F649A618CABEE"] = "/CHR_MER_Lucius/SkinID_MER_Lucius.SkinID_MER_Lucius",
    ["FFEEA41D493B29C0A9F47AA30AC810DA"] = "/CHR_SBK_Fray/SkinID_SBK_Fray.SkinID_SBK_Fray",
}

local PORTAL_SKIN_PATHS = {
    ["09A2021B441F5EBD7E2D12A88B59FB34"] = "/PSK_Cowgirl/PortalID_Cowgirl.PortalID_Cowgirl",
    ["1EE1D13049092A9D64827B85A65EE94C"] = "/PSK_COCO/PortalID_COCO.PortalID_COCO",
    ["2BB5F05A45CE3A4F93EE1AA3589B480D"] = "/PSK_1047/PortalID_1047.PortalID_1047",
    ["3160343E42075FEBFFBDB7A02D893F8B"] = "/PSK_NanoNurse/PortalID_NanoNurse.PortalID_NanoNurse",
    ["41122B4A41158038205A88B12D401559"] = "/PSK_Space/PortalID_Space.PortalID_Space",
    ["42A7A8E74961D37E5E7D07A0F5880F24"] = "/PSK_Bug/PortalID_Bug.PortalID_Bug",
    ["4A77600345655D6DCC6413BFE6D7ED12"] = "/PSK_SeasonFinale/PortalID_SeasonFinale.PortalID_SeasonFinale",
    ["4CAF17BD4D5932CB0DB5DB82CB643E39"] = "/PSK_WarpFracture/PortalID_WarpFracture.PortalID_WarpFracture",
    ["54E332084C59FA66A4D0A9AEC2CAD935"] = "/PSK_GamerGirl/PortalID_GamerGirl.PortalID_GamerGirl",
    ["6C9814AC40A5D9D23841A398A1D33219"] = "/PSK_Shield/PortalID_Shield.PortalID_Shield",
    ["90085D25443A940F9DFA2EA414E34F0B"] = "/PSK_Glitch/PortalID_Glitch.PortalID_Glitch",
    ["9602AC7F478EDB3A184FBFB8D8D6A7D9"] = "/PSK_Executive/PortalID_Executive.PortalID_Executive",
    ["99CD98D9430E01F4FE20A681A8DD19B5"] = "/PSK_Astra/PortalID_Astra.PortalID_Astra",
    ["C143A0E040F3886E5ABD4FA9B80E09A6"] = "/PSK_BadLuck/PortalID_BadLuck.PortalID_BadLuck",
    ["F4B974174DA18A18042289871E5B87AB"] = "/PSK_Equalizer/PortalID_Equalizer.PortalID_Equalizer",
    ["FDD7CE7043B9AE7691734C91D3D66ABF"] = "/PSK_Oni/PortalID_Oni.PortalID_Oni",
}

-- Verified NON-STOCK official Splitgate 2 Character Skin GUIDs (60 distinct skins;
-- strictly excludes all 15 stock BotFactionLoadout_Generic skins & _Dev skins!)
local OFFICIAL_CHAR_SKINS = {
    -- Aeros (22 non-stock skins)
    "F6F39F5E458E03ED0152179AFE735CF5", -- Aki
    "F43BE1004242FFB327D297917D89FC73", -- Anita
    "499414FA447872C3C6C6C1B5C2C8224F", -- Anita VarB
    "4C4A20814F10A7728397388F5DFD2A89", -- Bolt
    "20E852A34014A5F7D0C212A35038506A", -- Bolt Platinum
    "9260396A4F7519081291979DE2F16DEC", -- Bolt Proelium
    "0CD8189F41654DF4CBB1FFB1AB3E8005", -- Carr
    "F609623441D208E2F9E5CDB3DD8746D2", -- CocoChaos
    "9735815146656500ABB25CAFE49DBE71", -- CocoChaosUltra
    "936ED8124B9B61F187284CAF3823D157", -- Dart
    "AA392FA14D737CDEA62D3BA7B6025376", -- Diamond
    "030DA77A47CD642AD598EAA5BC8449F8", -- Ember
    "725517284C5694F05E841B9F62226D02", -- Encore
    "857A1C074AC94D602B1936A59E6F8787", -- Eve
    "BC65B12A42B045BAF350A9AE5512C2B7", -- HawksterUltra
    "AA7A96E34C98ED40E7329F8BAE3A9B83", -- Iris
    "DE6C16A04AC8D440B4B9F6826CD80BEC", -- Javelin
    "2F2AEEE0499E1DE9B21FF2A2865B17A2", -- Kleptomeleon
    "146E2CD64505429E9D147493DCA4286B", -- MickMidnight
    "97C600C14526E5D9B473B9B1C4A1B9E1", -- NebulaX
    "86A083574734EDED32EF9CAEAC95FF93", -- OniX
    "42F7F6B8491F4086D6AEB99CC9AB6FD5", -- OrianaUltra
    "1BBBBE4E44658C0FFAB6D587A55587DB", -- OrionMaleUltra
    "377F735E449C95B6EE9EAB98148F83C8", -- Referee Epic
    -- Meridian (16 non-stock skins)
    "AC62160841E8008CB9FD5CB6E2097D60", -- 77Ultra
    "4E302B1E49EF38E794C6F28DB6F41226", -- Abadon
    "C5DE1D00412C09B04926658A78B7C6E4", -- Ada
    "14849D4B4FEAA84586DB669B3BB16FF2", -- Azael
    "1526E5354DECE5CB16322B9CA207B156", -- Badluck
    "764D5DC545687B5087949E817ED43916", -- Cella
    "6C700AF64FF678D63CFAC2AD29878833", -- Illima
    "109C0FDD45A51ADBF75622BB10E27EA2", -- IronCrush
    "216B3DE545799630FD26D9BEE21C40EA", -- IronCrushUltra
    "9BC9EFB945769ADCCA32B485C16F919C", -- Kadmon
    "84573E0D4014A10A2198E68E0B18EF04", -- Lorde
    "F88ADE534F7807C2408F649A618CABEE", -- Lucius
    "5905F66644FE8DEE1E07C7B64F9121E5", -- MassimX
    "3AD5C3C9469E4F9F2121A4852FC7A6B5", -- Medic
    "CD0EEF8B4970F1F3CE7375A76A6AA212", -- MetalCrusher
    "188BE9004AD706A9F77DF89E5B3051EA", -- NurseX
    -- Sabrask (20 non-stock skins)
    "FFEEA41D493B29C0A9F47AA30AC810DA", -- Fray
    "71CB9E3244901F1416A3208BB8B05987", -- Fray Platinum
    "0F7064FE4E2C4974FFE2E39B9C0F90DC", -- Greta
    "4068F7BD49271273B6AE1FB00F57B498", -- Heisler
    "8705C0244D3256D911A1C6AB5498FEF9", -- JabUltra
    "1C2B54B049ADF224936AB0A2A3FA7AAC", -- Klaus
    "B64E576F462C655CF9507CA3617D98D1", -- MajorKill
    "1BF085F44AA1309BBDE5B9BE716A7646", -- MartianCowgirlX
    "DA015C854B639194D8E5268F8B109A61", -- Mechanic
    "DF4707074CD5AAA511365A948E2841F8", -- MetalGrinderUltra
    "72469F59495D166F1D819C8C3F318A04", -- Murika
    "D094212F4D0B37A416672887A08AE5A9", -- NandoUltra
    "9E0A48BD476CF00DC004AFB00F37CA37", -- OrionFemaleUltra
    "0733FD524C6DD783E144F3ABD02F9C43", -- Panda
    "6BCB94374F2FBDE3E1BAEC911785840A", -- Piledriver
    "157CD9FB43DFD6944D180BA792A9B25A", -- RhinokLegacy
    "4F683510439476DB2F485092654532F3", -- Riko Epic
    "4B9D63644D312F3BD1263AAE9EDB6EA7", -- RustyDingo
    "67E730164723F72CC44230BB7D069108", -- Vanguard
    "ADB010FE42B9F9066182A994C12B6A7E", -- YuriX
}

-- Verified official Splitgate 2 Portal Skin GUIDs (16 non-default skins)
local OFFICIAL_PORTAL_SKINS = {
    "2BB5F05A45CE3A4F93EE1AA3589B480D", -- 1047
    "99CD98D9430E01F4FE20A681A8DD19B5", -- Astra
    "C143A0E040F3886E5ABD4FA9B80E09A6", -- BadLuck
    "42A7A8E74961D37E5E7D07A0F5880F24", -- Bug
    "1EE1D13049092A9D64827B85A65EE94C", -- COCO
    "09A2021B441F5EBD7E2D12A88B59FB34", -- Cowgirl
    "F4B974174DA18A18042289871E5B87AB", -- Equalizer
    "9602AC7F478EDB3A184FBFB8D8D6A7D9", -- Executive
    "54E332084C59FA66A4D0A9AEC2CAD935", -- GamerGirl
    "90085D25443A940F9DFA2EA414E34F0B", -- Glitch
    "3160343E42075FEBFFBDB7A02D893F8B", -- NanoNurse
    "FDD7CE7043B9AE7691734C91D3D66ABF", -- Oni
    "4A77600345655D6DCC6413BFE6D7ED12", -- SeasonFinale
    "6C9814AC40A5D9D23841A398A1D33219", -- Shield
    "41122B4A41158038205A88B12D401559", -- Space
    "4CAF17BD4D5932CB0DB5DB82CB643E39", -- WarpFracture
}

-- Verified Per-Weapon Skin Pools (BaseWeaponGuid -> compatible WeaponSkinGuid[])
local OFFICIAL_WEAPON_SKINS = {
    ["16415BCE4C100DB0918CD5A08D534B55"] = {
        "7854A9874D917CE04122A7BF7D05C986", "1263C7984CF2D4EF94B1FAAF181F9D95",
        "7ED1906A4226F3A292D718A7844E6BFE", "F64B38BD49B1050D78BC03BBEC5A7B30",
        "3635972E48D0E8A07FD04FB147079E56", "A1A808F74A58F9AC7B0E6EA0464F0F1A",
    },
    ["4C4EAD1642B6DE34E8E6C6A3BE96DC42"] = {
        "76E1DF5940F75BF25EA9C9AADE3EE869", "5153400C4885C11E021947A308C68B99",
        "CDACB18B4E0889EB82CC6AB684E2E5B1", "56E477FF49606BD1CD389AAD3BE5ADB6",
        "9741B1EE488B520D3E9165AE1F1C8C57", "B3D94DED4997352309399685BC35D55C",
    },
    ["706B0E254A33CC7E50D537B0C3C004DF"] = {
        "87897FEF47D8774DE77778B89C10CCCE", "D0E2C29741631EE57B0E2C8A1EBAC60B",
        "042EAA164684B521C8D43C9D5B3820FD", "E94E8AE2433B3D7288B583B293C94180",
        "F8BA276B454D9C57FDE878A929C7EF98", "8752EC614CB01E7DA43C22ABB3F5A76A",
    },
    ["9AFD24304E6EF969609045973CE84515"] = {
        "F9CA3A56429896DC8B0E8C81799B85F2", "489BEEF44C2B62411A62DA8665E81A88",
        "3C7B6DF440CDB0C09B1EF09AE49D841F", "533AF18F4E3AF91AEAD500B556CA0F23",
        "7204CBC3477F54C0F0EF03BC38DA5A6B", "BB2A9A2F4829EBEDC83FEDAE3FC5401D",
    },
    ["9DFC96DE495035CC7EFDB6BADA9517C3"] = {
        "707417F44F14D4B04F6993B97D0B12FD", "857E8EA44CC8ED1A33FC708076058198",
        "0BC7624B472D940072E225B0079D7F85", "D71D5F9747E38F20AE1D2791B0D249A9",
        "ABFCD48C49A9AA424C2486BDB8486511", "74AF442141D5F06925BFEE8CFE632F10",
    },
    ["D4376C6D4FEAE3EBC7CBA9AF14E2B199"] = {
        "4D6F20D04B3B0F9AA698FEB0F248DB8D", "15D144164FC6A04990739DBBC9E94A69",
        "6EA2427D422257A0127CCA9C8821A751", "E276185E47AB8C54F1C6549DB588CE91",
        "BB58F0CA4E22B671B258F091C4D0140F", "AD8C6AE0498D523E73628D82D3927876",
    },
    ["1848DABD4ED821D6C97922AE2744032D"] = {
        "E5A7322741DE70408097F3967D0466CE", "E01080BB4161C864C8797D89F573FFF2",
        "62D150B54603A930F5EC90A0B54E6444", "4F59BF1741DC839A7111BEA2FDAF9C02",
        "F41FDE514C371241327C5EB813FBB73D", "A42C535C41AAA61683749A8AB37CFEE7",
    },
    ["9D7C48984E9F29144C43D595DEA27FBA"] = {
        "5BE7ABD2478E805FB906E3816C009D5A", "A76C0684410653B9FDFBADAB6670C340",
        "06F9F56843B4D638100378BF19DA76A6", "7598C479453F204BBCF3F4B02AEF874F",
        "51D80B1A4038EB8775A682AE2E15E6C9", "27FE419643D1FF0CB7E2A4A54F901FDE",
    },
    ["03C5C8614ECE7FDBCB44D2ACE50E90C8"] = {
        "38CB40C84393BDEE3A2DCFB987E66329", "50AA47414B6BE8BA7F8DEC8655B3EF07",
        "C4AEDE444E8D2CDDCB078B89B8E49197", "43ABA0F4418D1731E3B0FCBFFA5977FF",
        "3D83E03A4ED9B3D5B145118F4CC026E1", "1E7AC2CF49C595DE7EFFD08AB8868767",
    },
    ["DB76F68E45E64BEE07C9E78FCDA6E30C"] = {
        "D14A28A14EB47CA4CCFB4B9C1B628CD6", "252B41D448768D25AB2768987EC22BA1",
        "88377A0D4933E65C3FEBBBB79607C9B3", "80B28AE24F0F3CAD357FA29B677327DA",
        "4FDCE76B4F4938E42842D198BD58ACCA", "937CD4604023EBB17BC04886AB8017F4",
    },
    ["BDF7143C4FC4C5745926E983EB770937"] = {
        "07B38906408BF09EF6176F95B5ED05B8", "955290CD44C9AA4C8B1BB387B5F7EDDD",
        "2A06547B4407E986535E5E8670BBEC1A", "F1920EF444FF96A12788458AB64C15EE",
        "2A1E20D849A5290582F8129D8DF908DE", "9ED6FF8E4DDFA5F1C0F33589CC59865A",
    },
    ["AC9E56D4450DC5EFFE44E69543643D9B"] = {
        "F2A47C9A4CCED0B050AD6ABE3E0C1D8A", "7FB5B6AF48D704FE55ADD88E9C1BA065",
        "066C5A984F80FAC22731DAB750537D4A", "7F9C358E46C94B92BE5E50AEA3ABC1B7",
        "7D62D6AB4CBC3138CD7B668D95E8382C", "3C680497485FE5B43D8334A0AA52A269",
    },
    ["13CDC34E4A9A5C7ED22DE89EF6B11524"] = {
        "8363B3354629A59A5D11A685128E8E5E", "8A00DC2F43488D3624CAE4A6995C66E3",
        "FA15433441855C167A883DAC6EDB08F8", "86D5F41D4484A3142E127090871AA64F",
        "03B8598F42110E47666308823BD61D52", "2FBD34E14A9A12EA2A385B9D8CFB2865",
    },
    ["205A5F104273BCBF88C727B2297CE8A3"] = {
        "F176ACAE48C6218E16C543A61B4BEF02", "ED2BBF4F4A43A36F817C4DAEAB7F5DDA",
        "691BB3FD45BCD75326C3C5A239B6E434", "060B6C1B442AAE2C52CB24BF909E43F6",
        "D80AEA694C4FE24972BC05B01CFBEE19", "81C7A69A422923BE66A7609B27CD1EEA",
    },
    ["5CB0EBF044FFCC45938264BCBBA9A489"] = {
        "177B145F43C5E678077E45B3E218C1BB", "0602A8804EC7ED7612AB24862EF789A9",
        "205AE73846098B0DDE8E9792506732B3", "0CD8D9944C14EE39FD08DCB43308C1A9",
        "63C10A57443977D7B787D4B02DFF8436", "15727DFE492E02176EA78B9F4D3F3D78",
    },
    ["290D567844C212CFD969CA9CCA699219"] = {
        "2945E81E452657C9FDE36FB2D22788D6", "B40D79FA40FB50EF32C381936CA15A41",
        "77246F324C24B2342029B89F21054331", "A2DDC75044A9E46DF36AB2BF69C59F0F",
        "47561AC04FDC1A30E0CBF380364EB9BB", "090C19AF4B3EFE0C643D578498BC2B5A",
    },
    ["94DDE78B465E5444C7DC769C6AEE0E9D"] = {
        "92EFEC954C78A93D14398FA5B102918D", "ADB8053544E2B20E34E0438C61E1AFC5",
        "2EDC595E45EDCD3811AD01818284CD38", "22E66C4D443C59175010248FF76FFBB3",
        "A04E710B473E6D5B857849AD339E3746", "13D1AA00496D0627F76951AC513FD110",
    },
    ["7EC8FD884FD4A55B15C26B9E22DC7863"] = {
        "B92D4C2A40EA1499DA31A2BFEF984A34", "AC2CD42B431A9EA7F65FF78FC4247EF9",
        "5BF27D1648580051F7C0EE96204A6F53", "F14954654DCB0FB2D13BE08DDBE04198",
        "AFE459704B0C665398B82DB3FA1F6BCF", "EC61BD6E4E61DA19B5E267ACF8964C11",
    },
    ["77926C144CB729A4F31514A7979BDBB4"] = {
        "E59B987449CA7B30E5C26F9CDC7C39AB", "2691EB114B523403211DC69A60DF7527",
        "F0000E38406619AE34807A81686B68CC", "D3A23E3646C27035461C0DA3BC9A6227",
        "802C73154E77BC6FECCA92A0B924E3B0", "F057EAC54D9BE503C87F52A5A0C15262",
    },
    ["F17350B347AE9893D7A545AC8BE3FA87"] = {
        "C71ADE014F1BAB1666CFBBA7DFD7360B", "FC199B0A42580854B5958B923F957023",
        "9711585C499FDF153309119093C4DBBB", "E23DD8864AEEEB7347995C88E0C1F3F3",
        "30527BBB4B344AAFF6EDFEB29ECC02D7", "43095C4A45D870EE3F1FDA850A443056",
    },
    ["E50282264F031929F702A58A9C7DD74D"] = {
        "1090CFB24FCA8BDAED012A87B6A6BE53", "1708696F48DFCD27B1A38EADE742487C",
        "803F147446F4771D8535948B1B27B73C", "4B0A07C54E240A2A1D7DF0924E0A1616",
        "4BE94294441E130E2D2BA8B9EF0C2294",
    },
    ["756ED1084DF238171BB643B9F2975A79"] = {
        "B434248945C1530CBB60B183090FCC4B", "1266250146171A02D6C12785F9584226",
        "4AB662B04D32835F7D1B35ACAC708B92", "3112CFA247994081C9548D8F7D5E798D",
    },
    ["9865AA4E4CBC8AF97515F59653BA4516"] = {
        "21A905E64BEDDECF337EF2A8F42D9582", "2774EFEA42537D9947B959BB23D80C90",
        "66A2EF144072EAB8F09F9FB66491E159", "63791E594F09EFC8A10C0EAE2E8A3A73",
        "86FA86FF493D596565383C907BE83BC1", "BC05E5CC4611550CABE4EDAF123DF4E8",
    },
}

local PRIMARY_LOADOUT_PATH = "/FCT_Generic_Definitions/BotFactionLoadout_Generic.BotFactionLoadout_Generic"

local BOT_LOADOUT_PATHS = {
    PRIMARY_LOADOUT_PATH,
    "/FCT_Aeros_Definitions/BotFactionLoadout_Aeros.BotFactionLoadout_Aeros",
    "/FCT_Meridian_Definitions/BotFactionLoadout_Meridian.BotFactionLoadout_Meridian",
    "/FCT_Sabrask_Definitions/BotFactionLoadout_Sabrask.BotFactionLoadout_Sabrask",
}

local State = {
    initialized = false,
    cls_faction_storage = nil,
    cls_loadout_comp = nil,
    cls_cosmetic_comp = nil,
    cached_loadout_assets = {},
    preloaded_assets = {},
    verified_match_char_skins = {},
    verified_match_char_set = {},
    verified_match_portal_skins = {},
    bot_outfits = {},
    used_char_skins = {},
    assigned_bots = 0,
    loadout_assets_patched = 0,
    verified_bot_skin_slots = 0,
    verified_loadout_slots = 0,
    weapon_pools_count = 0,
    rng_seed = 0,
    warmup_in_progress = false,
    warmup_done = false,
}

local function _fallbackIsValid(o)
    return o:IsValid()
end

local function IsValidUObj(o)
    if Core and Core.IsValidObj then
        return Core.IsValidObj(o)
    end
    if o == nil then return false end
    local ok, v = pcall(_fallbackIsValid, o)
    return ok and v == true
end

local function NextRand(n)
    if n <= 1 then return 1 end
    State.rng_seed = (State.rng_seed * 1103515245 + 12345) % 2147483648
    return (State.rng_seed % n) + 1
end

local function ShuffledCopy(arr)
    local out = {}
    for i = 1, #arr do out[i] = arr[i] end
    for i = #out, 2, -1 do
        local j = NextRand(i)
        out[i], out[j] = out[j], out[i]
    end
    return out
end

local function PickRandomFrom(arr)
    if not arr or #arr == 0 then return nil end
    return arr[NextRand(#arr)]
end

local function PickUniqueCharSkin()
    local pool = (#State.verified_match_char_skins > 0) and State.verified_match_char_skins or OFFICIAL_CHAR_SKINS
    local available = {}
    for i = 1, #pool do
        local g = pool[i]
        if not State.used_char_skins[g] then
            available[#available + 1] = g
        end
    end
    if #available == 0 then
        State.used_char_skins = {}
        available = pool
    end
    local pick = PickRandomFrom(available)
    if pick then
        State.used_char_skins[pick] = true
    end
    return pick
end

local function PickWeaponSkin(weaponGuid)
    if type(weaponGuid) ~= "string" or #weaponGuid == 0 then return nil end
    local pool = OFFICIAL_WEAPON_SKINS[weaponGuid]
    if not pool or #pool == 0 then return nil end
    return PickRandomFrom(pool)
end

local function ResolveClassesOnce()
    if not State.cls_faction_storage then
        pcall(function()
            State.cls_faction_storage = StaticFindObject("/Script/PortalWarsCore.PortalWarsFactionStorageComponent")
        end)
    end
    if not State.cls_loadout_comp then
        pcall(function()
            State.cls_loadout_comp = StaticFindObject("/Script/GameFramework1047.GF1047LoadoutComponent")
        end)
    end
    if not State.cls_cosmetic_comp then
        pcall(function()
            State.cls_cosmetic_comp = StaticFindObject("/Script/GameFramework1047.GF1047CosmeticSelectionComponent")
        end)
    end
end

local function PreloadAndVerifyPool(poolGuids, pathMap, maxPreload)
    local shuffled = ShuffledCopy(poolGuids)
    local verified = {}
    local targetCount = math.min(#shuffled, maxPreload or 15)
    for i = 1, #shuffled do
        if #verified >= targetCount then break end
        local g = shuffled[i]
        local assetPath = pathMap and pathMap[g] or nil
        if assetPath then
            local obj = State.preloaded_assets[g]
            if not IsValidUObj(obj) then
                local okF, f = pcall(StaticFindObject, assetPath)
                if okF and IsValidUObj(f) then
                    obj = f
                elseif type(LoadAsset) == "function" then
                    local okL, l = pcall(LoadAsset, assetPath)
                    if okL and IsValidUObj(l) then obj = l end
                end
            end
            if IsValidUObj(obj) then
                State.preloaded_assets[g] = obj
                verified[#verified + 1] = g
            end
        end
    end
    return verified
end

function BotSkins.Init(opts)
    Core = (opts and opts.Core) or Core
    LogFn = (opts and opts.Log) or function() end
    State.rng_seed = math.floor((os.clock() * 100000) % 2147483647) + (os.time() % 100000)
    local wc = 0
    for _ in pairs(OFFICIAL_WEAPON_SKINS) do wc = wc + 1 end
    State.weapon_pools_count = wc
    ResolveClassesOnce()
    State.initialized = true
end

--- Reads/updates a `FGF1047LoadoutContainer.SelectedItems` TMap<FGameplayTag, FPrimaryAssetId> IN-PLACE.
--- Verifies write-back via both direct struct mutation and `vElem:set(assetId)` fallback.
local function PatchSelectedItemsMap(selectedItems, outfit, skinsCfg, backupOut)
    if not selectedItems then return 0 end
    local doChar = (skinsCfg.character_skins ~= false)
    local doWeap = (skinsCfg.weapon_skins ~= false)
    local doPort = (skinsCfg.portal_skins ~= false)

    -- Pass 1: discover current Primary/Secondary weapon GUIDs so weapon skins match the exact weapon
    local priWeaponGuid, secWeaponGuid = nil, nil
    pcall(function()
        selectedItems:ForEach(function(kElem, vElem)
            local okK, tagName = pcall(function() return kElem:get().TagName:ToString() end)
            if not okK or not tagName then return end
            if tagName == TAG_PRI_WEAPON or tagName == TAG_SEC_WEAPON then
                local okV, gName = pcall(function() return vElem:get().PrimaryAssetName:ToString() end)
                if okV and gName and #gName >= 16 then
                    if tagName == TAG_PRI_WEAPON then priWeaponGuid = gName
                    else secWeaponGuid = gName end
                end
            end
        end)
    end)

    if doWeap then
        if priWeaponGuid and (outfit.pri_weapon ~= priWeaponGuid or not outfit.pri_skin) then
            outfit.pri_weapon = priWeaponGuid
            outfit.pri_skin = PickWeaponSkin(priWeaponGuid)
        end
        if secWeaponGuid and (outfit.sec_weapon ~= secWeaponGuid or not outfit.sec_skin) then
            outfit.sec_weapon = secWeaponGuid
            outfit.sec_skin = PickWeaponSkin(secWeaponGuid)
        end
    end

    -- Pass 2: mutate existing FPrimaryAssetId.PrimaryAssetName in-place + verify write-back
    local changed = 0
    pcall(function()
        selectedItems:ForEach(function(kElem, vElem)
            local okK, tagName = pcall(function() return kElem:get().TagName:ToString() end)
            if not okK or not tagName then return end

            local newGuid = nil
            if doChar and (tagName == TAG_CHAR_SKIN or tagName:find("LoadoutSlot.Skin", 1, true)) then
                newGuid = outfit.char_skin
            elseif doPort and tagName == TAG_PORTAL_SKIN then
                newGuid = outfit.portal_skin
            elseif doWeap and (tagName == TAG_PRI_SKIN or tagName:find("LoadoutSlot.Primary.Skin", 1, true)) then
                newGuid = outfit.pri_skin
            elseif doWeap and (tagName == TAG_SEC_SKIN or tagName:find("LoadoutSlot.Secondary.Skin", 1, true)) then
                newGuid = outfit.sec_skin
            end

            if newGuid and #newGuid >= 16 then
                local okVal, assetId = pcall(function() return vElem:get() end)
                if okVal and assetId then
                    if backupOut and not backupOut[tagName] then
                        local okOrig, origName = pcall(function() return assetId.PrimaryAssetName:ToString() end)
                        if okOrig and origName then backupOut[tagName] = origName end
                    end
                    local okCur, curName = pcall(function() return assetId.PrimaryAssetName:ToString() end)
                    if not okCur or curName ~= newGuid then
                        pcall(function()
                            assetId.PrimaryAssetType.Name = FName("LoadoutItem")
                            assetId.PrimaryAssetName = FName(newGuid)
                            -- Ensure write-back if RemoteUnrealParam:get() returned a value copy
                            local okVerify, afterName = pcall(function() return vElem:get().PrimaryAssetName:ToString() end)
                            if not okVerify or afterName ~= newGuid then
                                pcall(function() vElem:set(assetId) end)
                            end
                            local okVerify2, finalName = pcall(function() return vElem:get().PrimaryAssetName:ToString() end)
                            if okVerify2 and finalName == newGuid then
                                changed = changed + 1
                            end
                        end)
                    end
                end
            end
        end)
    end)

    return changed
end

local function FindOrLoadBotLoadoutAsset(path)
    local okF, asset = pcall(StaticFindObject, path)
    if okF and IsValidUObj(asset) then return asset end
    -- Pre-load primary BotFactionLoadout_Generic BEFORE bots spawn on Match #1!
    if path == PRIMARY_LOADOUT_PATH and type(LoadAsset) == "function" then
        local okL, loaded = pcall(LoadAsset, path)
        if okL and IsValidUObj(loaded) then return loaded end
        local okF2, asset2 = pcall(StaticFindObject, path)
        if okF2 and IsValidUObj(asset2) then return asset2 end
    end
    return nil
end

local function PatchBotLoadoutAssetsOnly(skinsCfg)
    local patchedAssets = 0
    local verifiedSkins = 0
    local verifiedLoadoutSlots = 0
    local doChar = (skinsCfg.character_skins ~= false)
    local doWeap = (skinsCfg.weapon_skins ~= false)
    local doPort = (skinsCfg.portal_skins ~= false)

    local charPool = (#State.verified_match_char_skins > 0) and State.verified_match_char_skins or OFFICIAL_CHAR_SKINS
    local portPool = (#State.verified_match_portal_skins > 0) and State.verified_match_portal_skins or OFFICIAL_PORTAL_SKINS

    for i = 1, #BOT_LOADOUT_PATHS do
        local path = BOT_LOADOUT_PATHS[i]
        local asset = FindOrLoadBotLoadoutAsset(path)
        if IsValidUObj(asset) then
            local rec = State.cached_loadout_assets[path]
            if not rec then
                rec = { obj = asset, orig_skins = {}, orig_loadouts = {} }
                State.cached_loadout_assets[path] = rec
            else
                rec.obj = asset
            end

            -- 1) Replace BotSkins TArray slots in-place with preloaded NON-STOCK official skins
            if doChar and #State.verified_match_char_skins > 0 then
                pcall(function()
                    local arr = asset.BotSkins
                    local count = arr and arr:GetArrayNum() or 0
                    if count > 0 then
                        for idx = 1, count do
                            local item = arr[idx]
                            if item then
                                if not rec.orig_skins[idx] then
                                    local okO, origName = pcall(function() return item.PrimaryAssetName:ToString() end)
                                    if okO and origName then rec.orig_skins[idx] = origName end
                                end
                                local pick = charPool[((idx - 1) % #charPool) + 1]
                                if pick then
                                    item.PrimaryAssetType.Name = FName("LoadoutItem")
                                    item.PrimaryAssetName = FName(pick)
                                    local okV, after = pcall(function() return arr[idx].PrimaryAssetName:ToString() end)
                                    if okV and after == pick then
                                        verifiedSkins = verifiedSkins + 1
                                    end
                                end
                            end
                        end
                    end
                end)
            end

            -- 2) Randomize portal & weapon skins inside each weighted loadout entry
            if doPort or doWeap then
                pcall(function()
                    local loadouts = asset.Loadouts
                    local lCount = loadouts and loadouts:GetArrayNum() or 0
                    for li = 1, lCount do
                        local entry = loadouts[li]
                        if entry and entry.Container and entry.Container.SelectedItems then
                            if not rec.orig_loadouts[li] then rec.orig_loadouts[li] = {} end
                            local tmpOutfit = {
                                char_skin = nil,
                                portal_skin = PickRandomFrom(portPool),
                                pri_weapon = nil, pri_skin = nil,
                                sec_weapon = nil, sec_skin = nil,
                            }
                            verifiedLoadoutSlots = verifiedLoadoutSlots + PatchSelectedItemsMap(
                                entry.Container.SelectedItems, tmpOutfit, {
                                    character_skins = false,
                                    portal_skins = doPort,
                                    weapon_skins = doWeap,
                                }, rec.orig_loadouts[li]
                            )
                        end
                    end
                end)
            end

            patchedAssets = patchedAssets + 1
        end
    end

    State.loadout_assets_patched = patchedAssets
    State.verified_bot_skin_slots = verifiedSkins
    State.verified_loadout_slots = verifiedLoadoutSlots
    return patchedAssets, verifiedSkins, verifiedLoadoutSlots
end

--- Match-start O(1) expansion of UPortalWarsBotFactionLoadout assets (zero FindAllOf).
local function PatchBotFactionLoadoutAssets(skinsCfg)
    local doChar = (skinsCfg.character_skins ~= false)
    local doPort = (skinsCfg.portal_skins ~= false)

    -- Preload & verify selected match skins in RAM ONCE before patching BotFactionLoadout_Generic
    -- so AssetManager / CosmeticSelectionComponent never drops an unmounted/unloaded SkinID!
    -- Reuse already-preloaded skins on subsequent matches to avoid a 700ms LoadAsset hitch at match start.
    if doChar and #State.verified_match_char_skins < 15 then
        State.verified_match_char_skins = PreloadAndVerifyPool(OFFICIAL_CHAR_SKINS, CHAR_SKIN_PATHS, 15)
        State.verified_match_char_set = {}
        for _, g in ipairs(State.verified_match_char_skins) do
            State.verified_match_char_set[g] = true
        end
    elseif doChar then
        State.verified_match_char_skins = ShuffledCopy(State.verified_match_char_skins)
    end
    if doPort and #State.verified_match_portal_skins < 8 then
        State.verified_match_portal_skins = PreloadAndVerifyPool(OFFICIAL_PORTAL_SKINS, PORTAL_SKIN_PATHS, 8)
    elseif doPort then
        State.verified_match_portal_skins = ShuffledCopy(State.verified_match_portal_skins)
    end

    return PatchBotLoadoutAssetsOnly(skinsCfg)
end

function BotSkins.Restore()
    local restored = 0
    for _, rec in pairs(State.cached_loadout_assets) do
        local asset = rec.obj
        if IsValidUObj(asset) then
            pcall(function()
                local arr = asset.BotSkins
                local count = arr and arr:GetArrayNum() or 0
                for idx = 1, count do
                    local orig = rec.orig_skins[idx]
                    if orig and arr[idx] then
                        arr[idx].PrimaryAssetName = FName(orig)
                    end
                end
            end)
            pcall(function()
                local loadouts = asset.Loadouts
                local lCount = loadouts and loadouts:GetArrayNum() or 0
                for li = 1, lCount do
                    local origMap = rec.orig_loadouts[li]
                    local entry = loadouts[li]
                    if origMap and entry and entry.Container and entry.Container.SelectedItems then
                        entry.Container.SelectedItems:ForEach(function(kElem, vElem)
                            local okK, tagName = pcall(function() return kElem:get().TagName:ToString() end)
                            if okK and tagName and origMap[tagName] then
                                pcall(function()
                                    local a = vElem:get()
                                    a.PrimaryAssetName = FName(origMap[tagName])
                                    pcall(function() vElem:set(a) end)
                                end)
                            end
                        end)
                    end
                end
            end)
            restored = restored + 1
        end
    end
    State.bot_outfits = {}
    State.used_char_skins = {}
    State.assigned_bots = 0
    State.loadout_assets_patched = 0
    State.verified_bot_skin_slots = 0
    State.verified_loadout_slots = 0
    if restored > 0 then
        LogFn(string.format("[BotSkins] Restored stock bot loadout pools (%d assets).", restored))
    end
end

--- Staggered host/lobby-only asset warmup (2-3 LoadAsset calls per 60ms chunk, 0 client overhead!).
function BotSkins.StartStaggeredWarmup(skinsCfg)
    local cfg = skinsCfg or {}
    if type(cfg) == "table" and cfg.enabled == false then return false end
    if State.warmup_done or State.warmup_in_progress then return false end
    if State.loadout_assets_patched > 0 and State.verified_bot_skin_slots > 0 then
        State.warmup_done = true
        return true
    end
    if not Core or not Core.DelayGameThread then
        BotSkins.WarmupStartup(cfg)
        State.warmup_done = true
        return true
    end

    State.warmup_in_progress = true
    ResolveClassesOnce()

    local doChar = (cfg.character_skins ~= false)
    local doPort = (cfg.portal_skins ~= false)
    local charQueue = (doChar and #State.verified_match_char_skins < 15) and ShuffledCopy(OFFICIAL_CHAR_SKINS) or {}
    local portQueue = (doPort and #State.verified_match_portal_skins < 8) and ShuffledCopy(OFFICIAL_PORTAL_SKINS) or {}
    local cIdx, pIdx = 1, 1

    local function StepWarmup()
        local budget = 3
        while budget > 0 and cIdx <= #charQueue and #State.verified_match_char_skins < 15 do
            local g = charQueue[cIdx]
            cIdx = cIdx + 1
            local assetPath = CHAR_SKIN_PATHS[g]
            if assetPath then
                local obj = State.preloaded_assets[g]
                if not IsValidUObj(obj) then
                    local okF, f = pcall(StaticFindObject, assetPath)
                    if okF and IsValidUObj(f) then
                        obj = f
                    elseif type(LoadAsset) == "function" then
                        local okL, l = pcall(LoadAsset, assetPath)
                        if okL and IsValidUObj(l) then obj = l end
                    end
                end
                if IsValidUObj(obj) then
                    State.preloaded_assets[g] = obj
                    State.verified_match_char_skins[#State.verified_match_char_skins + 1] = g
                    State.verified_match_char_set[g] = true
                end
                budget = budget - 1
            end
        end

        while budget > 0 and pIdx <= #portQueue and #State.verified_match_portal_skins < 8 do
            local g = portQueue[pIdx]
            pIdx = pIdx + 1
            local assetPath = PORTAL_SKIN_PATHS[g]
            if assetPath then
                local obj = State.preloaded_assets[g]
                if not IsValidUObj(obj) then
                    local okF, f = pcall(StaticFindObject, assetPath)
                    if okF and IsValidUObj(f) then
                        obj = f
                    elseif type(LoadAsset) == "function" then
                        local okL, l = pcall(LoadAsset, assetPath)
                        if okL and IsValidUObj(l) then obj = l end
                    end
                end
                if IsValidUObj(obj) then
                    State.preloaded_assets[g] = obj
                    State.verified_match_portal_skins[#State.verified_match_portal_skins + 1] = g
                end
                budget = budget - 1
            end
        end

        local needMoreChar = (cIdx <= #charQueue and #State.verified_match_char_skins < 15)
        local needMorePort = (pIdx <= #portQueue and #State.verified_match_portal_skins < 8)
        if needMoreChar or needMorePort then
            Core.DelayGameThread(60, StepWarmup)
            return
        end

        State.warmup_in_progress = false
        State.warmup_done = true
        local n, vSkins, vSlots = PatchBotLoadoutAssetsOnly(cfg)
        LogFn(string.format("[BotSkins] Staggered host warmup complete (assets=%d, verifiedSkins=%d, verifiedSlots=%d | preloadedChars=%d, preloadedPortals=%d).",
            n, vSkins, vSlots, #State.verified_match_char_skins, #State.verified_match_portal_skins))
    end

    Core.DelayGameThread(60, StepWarmup)
    return true
end

--- Called ONCE 2.5s after startup (legacy synchronous entry point, kept for compat).
function BotSkins.WarmupStartup(skinsCfg)
    if type(skinsCfg) == "table" and skinsCfg.enabled == false then return 0 end
    if State.loadout_assets_patched > 0 and State.verified_bot_skin_slots > 0 then
        State.warmup_done = true
        return State.loadout_assets_patched
    end
    ResolveClassesOnce()
    local n, vSkins, vSlots = PatchBotFactionLoadoutAssets(skinsCfg or {})
    State.warmup_done = true
    LogFn(string.format("[BotSkins] Startup warmup patched (assets=%d, verifiedSkins=%d, verifiedSlots=%d | preloadedChars=%d, preloadedPortals=%d).",
        n, vSkins, vSlots, #State.verified_match_char_skins, #State.verified_match_portal_skins))
    return n
end

--- Called ONCE at match start (on listen-server host ONLY).
function BotSkins.OnMatchStart(skinsCfg)
    State.bot_outfits = {}
    State.used_char_skins = {}
    State.assigned_bots = 0
    ResolveClassesOnce()

    if type(skinsCfg) == "table" and skinsCfg.enabled == false then
        return 0
    end

    local n, vSkins, vSlots
    if State.warmup_in_progress then
        n, vSkins, vSlots = PatchBotLoadoutAssetsOnly(skinsCfg or {})
    else
        n, vSkins, vSlots = PatchBotFactionLoadoutAssets(skinsCfg or {})
        State.warmup_done = true
    end
    LogFn(string.format("[BotSkins] Match pools randomized (assets=%d, verifiedSkins=%d, verifiedSlots=%d | preloadedChars=%d, preloadedPortals=%d, nonStockChars=%d, portals=%d, weapons=%d).",
        n, vSkins, vSlots, #State.verified_match_char_skins, #State.verified_match_portal_skins, #OFFICIAL_CHAR_SKINS, #OFFICIAL_PORTAL_SKINS, State.weapon_pools_count))
    return n
end

--- Retry pool patch once at t=1.5s if Match #1 asset wasn't loaded at t=0s.
function BotSkins.EnsurePoolsPatched(skinsCfg)
    if State.loadout_assets_patched > 0 then return State.loadout_assets_patched end
    if type(skinsCfg) == "table" and skinsCfg.enabled == false then return 0 end
    local n, vSkins, vSlots = State.warmup_in_progress
        and PatchBotLoadoutAssetsOnly(skinsCfg or {})
        or PatchBotFactionLoadoutAssets(skinsCfg or {})
    if n > 0 then
        LogFn(string.format("[BotSkins] Late-loaded pools patched (assets=%d, verifiedSkins=%d, verifiedSlots=%d).",
            n, vSkins, vSlots))
    end
    return n
end

--- Assigns a match-persistent randomized official outfit to a BOT PlayerState.
--- STRICTLY rejects humans (`isBot ~= true`). Zero FindAllOf; caches components on `botState`.
function BotSkins.AssignBot(ps, psKey, isBot, botState, skinsCfg, forceReapply)
    if isBot ~= true then return false end
    if type(skinsCfg) == "table" and skinsCfg.enabled == false then return false end
    if not IsValidUObj(ps) or not psKey then return false end

    local outfit = State.bot_outfits[psKey]
    if outfit and not forceReapply and (outfit.done or outfit.applied_count > 0 or (outfit.attempts or 0) >= 3) then
        return false
    end

    if not outfit or forceReapply then
        local portPool = (#State.verified_match_portal_skins > 0) and State.verified_match_portal_skins or OFFICIAL_PORTAL_SKINS
        outfit = {
            char_skin = PickUniqueCharSkin(),
            portal_skin = PickRandomFrom(portPool),
            pri_weapon = nil,
            pri_skin = nil,
            sec_weapon = nil,
            sec_skin = nil,
            applied_count = 0,
            attempts = 0,
            done = false,
        }
        State.bot_outfits[psKey] = outfit
    end

    ResolveClassesOnce()

    local fsComp = botState and botState.skin_fs_comp or nil
    local loComp = botState and botState.skin_lo_comp or nil
    local cosComp = botState and botState.skin_cos_comp or nil

    if not IsValidUObj(fsComp) and State.cls_faction_storage then
        local ok, c = pcall(function() return ps:GetComponentByClass(State.cls_faction_storage) end)
        if ok and IsValidUObj(c) then
            fsComp = c
            if botState then botState.skin_fs_comp = c end
        end
    end

    if not IsValidUObj(loComp) and State.cls_loadout_comp then
        local ok, c = pcall(function() return ps:GetComponentByClass(State.cls_loadout_comp) end)
        if ok and IsValidUObj(c) then
            loComp = c
            if botState then botState.skin_lo_comp = c end
        end
    end

    if not IsValidUObj(cosComp) and State.cls_cosmetic_comp then
        local ok, c = pcall(function() return ps:GetComponentByClass(State.cls_cosmetic_comp) end)
        if ok and IsValidUObj(c) then
            cosComp = c
            if botState then botState.skin_cos_comp = c end
        end
    end

    if IsValidUObj(cosComp) then
        pcall(function() cosComp.bAllowApplicationOverExistingCosmetics = true end)
    end

    -- Preserve an already-assigned preloaded match skin on initial spawn so we don't
    -- swap a bot's valid spawned skin to a different GUID mid-spawn unless rerolling.
    local cfg = skinsCfg or {}
    local matchedExisting = false
    if not forceReapply and IsValidUObj(loComp) and next(State.verified_match_char_set) ~= nil then
        pcall(function()
            if loComp.CurrentLoadout and loComp.CurrentLoadout.SelectedItems then
                loComp.CurrentLoadout.SelectedItems:ForEach(function(kElem, vElem)
                    local okK, tagName = pcall(function() return kElem:get().TagName:ToString() end)
                    if okK and tagName and (tagName == TAG_CHAR_SKIN or tagName:find("LoadoutSlot.Skin", 1, true)) then
                        local okV, curG = pcall(function() return vElem:get().PrimaryAssetName:ToString() end)
                        if okV and curG and State.verified_match_char_set[curG] then
                            outfit.char_skin = curG
                            State.used_char_skins[curG] = true
                            matchedExisting = true
                        end
                    end
                end)
            end
        end)
    end

    local totalChanged = 0

    if IsValidUObj(fsComp) then
        pcall(function()
            if fsComp.CurrentLoadout and fsComp.CurrentLoadout.SelectedItems then
                totalChanged = totalChanged + PatchSelectedItemsMap(fsComp.CurrentLoadout.SelectedItems, outfit, cfg, nil)
            end
        end)
        pcall(function()
            if fsComp.QueuedLoadout and fsComp.QueuedLoadout.SelectedItems then
                totalChanged = totalChanged + PatchSelectedItemsMap(fsComp.QueuedLoadout.SelectedItems, outfit, cfg, nil)
            end
        end)
    end

    if IsValidUObj(loComp) then
        pcall(function()
            if loComp.CurrentLoadout and loComp.CurrentLoadout.SelectedItems then
                totalChanged = totalChanged + PatchSelectedItemsMap(loComp.CurrentLoadout.SelectedItems, outfit, cfg, nil)
            end
        end)
    end

    if totalChanged > 0 then
        pcall(function() ps:ForceNetUpdate() end)
        if outfit.applied_count == 0 then
            State.assigned_bots = State.assigned_bots + 1
            if State.assigned_bots == 1 then
                LogFn(string.format("[BotSkins] First bot assigned: char=%s portal=%s (changedSlots=%d, fs=%s, lo=%s, cos=%s).",
                    tostring(outfit.char_skin), tostring(outfit.portal_skin), totalChanged,
                    tostring(IsValidUObj(fsComp)), tostring(IsValidUObj(loComp)), tostring(IsValidUObj(cosComp))))
            end
        end
        outfit.applied_count = outfit.applied_count + 1
        outfit.done = true
        return true
    end

    if matchedExisting then
        if outfit.applied_count == 0 then
            State.assigned_bots = State.assigned_bots + 1
        end
        outfit.applied_count = outfit.applied_count + 1
        outfit.done = true
        return true
    end

    outfit.attempts = (outfit.attempts or 0) + 1
    if outfit.attempts >= 3 then
        outfit.done = true
    end
    return false
end

function BotSkins.RerollAll(botEntries, skinsCfg)
    State.used_char_skins = {}
    State.bot_outfits = {}
    State.assigned_bots = 0

    local cfg = skinsCfg or {}
    local nAssets, vSkins, vSlots = PatchBotFactionLoadoutAssets(cfg)
    local nBots = 0
    if type(botEntries) == "table" then
        for i = 1, #botEntries do
            local e = botEntries[i]
            if e and e.ps and e.key then
                if BotSkins.AssignBot(e.ps, e.key, true, e.state, cfg, true) then
                    nBots = nBots + 1
                end
            end
        end
    end
    LogFn(string.format("[BotSkins] Rerolled outfits (bots=%d, assets=%d, verifiedSkins=%d, verifiedSlots=%d; visible on next spawn).",
        nBots, nAssets, vSkins, vSlots))
    return nBots, nAssets
end

function BotSkins.GetSummary()
    return {
        initialized = State.initialized,
        assigned_bots = State.assigned_bots,
        loadout_assets_patched = State.loadout_assets_patched,
        verified_bot_skin_slots = State.verified_bot_skin_slots,
        verified_loadout_slots = State.verified_loadout_slots,
        preloaded_char_skins = #State.verified_match_char_skins,
        preloaded_portal_skins = #State.verified_match_portal_skins,
        char_pool_size = #OFFICIAL_CHAR_SKINS,
        portal_pool_size = #OFFICIAL_PORTAL_SKINS,
        weapon_pools_count = State.weapon_pools_count,
    }
end

return BotSkins

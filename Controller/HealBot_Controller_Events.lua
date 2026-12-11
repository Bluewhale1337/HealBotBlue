-- HealBot_Controller_Events.lua
-- Manages WoW Frame events and periodic updates, routing to respective services

HealBot_View_DirtyUnits = {}
HealBot_View_DirtyPower = {}
local unitsToRefresh = {}
local powerToRefresh = {}
local unresolvedToCheck = {}
local HealBot_Timer1, HealsIn_Timer = 0, 0;
HealBot_LastModState = ""
HealBot_EquipChangeTimer = 0
HealBot_SpellsInitFlag = 1
HealBot_Delay_RecalcParty = 0

-- HealBot_OnLoad: Registers core events and observers on addon load.
function HealBot_OnLoad(this)
    this:RegisterEvent("VARIABLES_LOADED");
    
    SLASH_HEALBOT1 = "/healbot";
    SLASH_HEALBOT2 = "/hb";
    SlashCmdList["HEALBOT"] = function(msg)
        HealBot_SlashCmd(msg);
    end
    HealBot_AddError(HEALBOT_ADDON .. HEALBOT_LOADED);
    
    -- Register MVC Observers
    HealBot_Model:RegisterObserver("UNIT_HEALTH_CHANGED", function(unitID)
        HealBot_View_DirtyUnits[unitID] = true
    end)
    HealBot_Model:RegisterObserver("UNIT_POWER_CHANGED", function(unitID)
        HealBot_View_DirtyPower[unitID] = true
    end)
    HealBot_Model:RegisterObserver("UNIT_AURA_CHANGED", function(unitID)
        HealBot_View_DirtyUnits[unitID] = true
    end)
    HealBot_Model:RegisterObserver("ROSTER_CHANGED", function()
        HealBot_Delay_RecalcParty = 1
    end)
    HealBot_Model:RegisterObserver("EQUIPMENT_CHANGED", function(unitID)
        if unitID == "player" then
            HealBot_EquipChangeTimer = 1
        end
    end)
end

-- HealBot_RegisterThis: Internal utility: HealBot_RegisterThis
function HealBot_RegisterThis(this)
    -- Deprecated / not used
end 

-- HealBot_OnUpdate: Main loop: processes dirty queues and timers.
function HealBot_OnUpdate(this, arg1)
    if HealBot_Comms_OnUpdate then
        HealBot_Comms_OnUpdate(arg1);
    end

    if HealBot_Action_TooltipUnit and HealBot_Tooltip:IsVisible() then
        local s = IsShiftKeyDown() and true or false
        local c = IsControlKeyDown() and true or false
        local a = IsAltKeyDown() and true or false
        
        if HealBot_LastModS ~= s or HealBot_LastModC ~= c or HealBot_LastModA ~= a then
            HealBot_LastModS = s
            HealBot_LastModC = c
            HealBot_LastModA = a
            HealBot_Action_RefreshTooltip(HealBot_Action_TooltipUnit)
        end
    else
        HealBot_LastModS = false
        HealBot_LastModC = false
        HealBot_LastModA = false
    end

    if HealBot_TargetRestorePending then
        HealBot_TargetRestoreTimer = HealBot_TargetRestoreTimer + arg1;
        if HealBot_TargetRestoreTimer >= 0.1 then
            local pending = HealBot_TargetRestorePending;
            HealBot_TargetRestorePending = nil;
            HealBot_TargetRestoreTimer = 0;
            if pending == "enemy" then
                TargetLastEnemy();
            elseif pending == "friend" then
                TargetLastTarget();
            elseif pending == "clear" then
                ClearTarget();
            end
        end
    end

    if HealBot_PendingShapeshiftCast then
        local pendingCast = HealBot_PendingShapeshiftCast
        
        -- Wait for server to process the unshift before attempting the cast
        if GetTime() >= pendingCast.fireTime then
            if not HealBot_GetShapeshiftForm() then
                -- Target the unit if necessary before casting
                -- Target the unit if necessary before casting
                if pendingCast.oldTarget ~= UnitName(pendingCast.target) then
                    TargetUnit(pendingCast.target)
                end
                
                -- 1. Initialize the MVC side effects (AnnounceCast, Incoming Heals) only ONCE
                if not pendingCast.started then
                    pendingCast.started = true
                    
                    -- Extract base spell
                    local baseSpell = pendingCast.spell
                    local parenIndex = string.find(pendingCast.spell, "%(")
                    if parenIndex then
                        baseSpell = string.sub(pendingCast.spell, 1, parenIndex - 1)
                    end
                    baseSpell = string.gsub(baseSpell, "%s+$", "")
                    
                    -- Force MVC updates since we guarantee the cast will eventually pierce the server
                    HealBot_CastFailed = true -- Trigger first attempt immediately
                    HealBot_CastingSpell = baseSpell
                    HealBot_CastingTarget = pendingCast.target
                    HealBot_Process_HealValue(baseSpell, pendingCast.target)
                    HealBot_AnnounceCast(pendingCast.spell, pendingCast.target)
                    
                    -- Restore target logic
                    if pendingCast.targetEnemy then
                        HealBot_TargetRestorePending = "enemy"
                    elseif pendingCast.oldTarget and pendingCast.oldTarget ~= UnitName(pendingCast.target) then
                        HealBot_TargetRestorePending = "friend"
                    elseif not pendingCast.oldTarget then
                        HealBot_TargetRestorePending = "clear"
                    end
                    HealBot_TargetRestoreTimer = 0
                end
                
                -- 2. Spam the cast until the server explicitly accepts it (firing SPELLCAST_START)
                if pendingCast.started then
                    if not pendingCast.nextSpam or GetTime() >= pendingCast.nextSpam then
                        pendingCast.nextSpam = GetTime() + 0.10
                        
                        -- Safely suppress UI errors
                        UIErrorsFrame:UnregisterEvent("UI_ERROR_MESSAGE")
                        
                        -- Only use HealBot's native cast wrapper
                        HealBot_CastSpellByName(pendingCast.spell)
                        
                        if SpellCanTargetUnit(pendingCast.target) then
                            SpellTargetUnit(pendingCast.target)
                        elseif SpellIsTargeting() then
                            SpellTargetUnit(pendingCast.target)
                            SpellStopTargeting()
                        end
                        
                        UIErrorsFrame:RegisterEvent("UI_ERROR_MESSAGE")
                    end
                end
            end
        end
        
        -- Failsafe timeout
        if HealBot_PendingShapeshiftCast and GetTime() > pendingCast.expires then
            HealBot_PendingShapeshiftCast = nil
            HealBot_StopCasting()
            HealBot_RecalcHeals()
        end
    end

    -- Process Dirty Queue for MVC View
    for k in pairs(unitsToRefresh) do unitsToRefresh[k] = nil end
    for unitID in pairs(HealBot_View_DirtyUnits) do
        unitsToRefresh[unitID] = true
        HealBot_View_DirtyUnits[unitID] = nil
        HealBot_View_DirtyPower[unitID] = nil -- No need to do power-only if full refresh is queued
    end
    for unitID in pairs(unitsToRefresh) do
        HealBot_Action_Refresh(unitID)
    end
    
    for k in pairs(powerToRefresh) do powerToRefresh[k] = nil end
    for unitID in pairs(HealBot_View_DirtyPower) do
        powerToRefresh[unitID] = true
        HealBot_View_DirtyPower[unitID] = nil
    end
    for unitID in pairs(powerToRefresh) do
        HealBot_Action_RefreshPower(unitID)
    end

    if HealBot_Action_UpdateDebuffAnimation then
        HealBot_Action_UpdateDebuffAnimation(arg1)
    end
    -- Periodic resolution of units with missing class identity
    if HealBot_Model and HealBot_Model.unresolvedUnits and next(HealBot_Model.unresolvedUnits) then
        HealBot_UnresolvedTimer = (HealBot_UnresolvedTimer or 0) + arg1
        if HealBot_UnresolvedTimer >= 0.5 then
            HealBot_UnresolvedTimer = 0
            for k in pairs(unresolvedToCheck) do unresolvedToCheck[k] = nil end
            for u in pairs(HealBot_Model.unresolvedUnits) do
                unresolvedToCheck[u] = true
            end
            for u in pairs(unresolvedToCheck) do
                if HealBot_Model:UpdateUnitIdentity(u) then
                    HealBot_View_DirtyUnits[u] = true
                end
            end
        end
    end

    if (HealBot_EquipChangeTimer or 0) > 0 then
        HealBot_EquipChangeTimer = HealBot_EquipChangeTimer - arg1
        if HealBot_EquipChangeTimer <= 0 then
            HealBot_EquipChangeTimer = 0
            HealBot_BonusScanner:ScanEquipment()
            HealBot_CalcEquipBonus = true;
            HealBot_RecalcSpells();
        end
    end
    if HealBot_Config.HealBot_Integrations_ShowHoTTimers == 1 then
        if not HealBot_HoT_Update_Timer or GetTime() >= HealBot_HoT_Update_Timer then
            HealBot_HoT_Update_Timer = GetTime() + 0.25
            if HealBot_UpdateActiveHoTTimers then
                HealBot_UpdateActiveHoTTimers()
            elseif HealBot_Action_UpdatePlayerHoTs then
                HealBot_Action_UpdatePlayerHoTs()
            end
        end
    else
        if (HealBot_PlayerHoTsListFrame and HealBot_PlayerHoTsListFrame:IsVisible()) or HealBot_Overlays_Active then
            if HealBot_PlayerHoTsListFrame and HealBot_PlayerHoTsListFrame:IsVisible() then
                HealBot_PlayerHoTsListFrame:Hide()
            end
            if HealBot_ClearHoTOverlays then
                HealBot_ClearHoTOverlays()
            end
            HealBot_Overlays_Active = false
        end
    end

    HealBot_Timer1 = HealBot_Timer1 + arg1;
    if HealBot_Timer1 >= 2.5 then
        if not HealBot_IsFighting then
            HealsIn_Timer = HealsIn_Timer + 1;
            if HealsIn_Timer >= 10 then
                for k in pairs(HealBot_HealsIn) do HealBot_HealsIn[k] = nil end
                for k in pairs(HealBot_Healers) do HealBot_Healers[k] = nil end
                HealsIn_Timer = 0;
            end
            

            
            if HealBot_SpellsInitFlag > 1 then
                HealBot_SpellsInitFlag = HealBot_SpellsInitFlag + 1;
                if HealBot_SpellsInitFlag > 2 then
                    local cnt = HealBot_InitSpells();
                    HealBot_SpellsInitFlag = 0;
                    HealBot_RecalcSpells();
                end
            end
            if HealBot_Delay_RecalcParty > 0 then
                HealBot_Delay_RecalcParty = HealBot_Delay_RecalcParty + 1
                if HealBot_Delay_RecalcParty > 1 then
                    HealBot_Delay_RecalcParty = 0;
                    HealBot_RecalcParty();
                end
            end
        else
            HealsIn_Timer = 0;
        end
        HealBot_Timer1 = 0;
        HealBot_SpamCnt = 0;
    end
end

local HealBot_EventHandlers = {
    ["UNIT_HEALTH"] = function(this, arg1)
        if HealBot_Model:UpdateUnitHealth(arg1) then
            HealBot_Model:NotifyObservers("UNIT_HEALTH_CHANGED", arg1)
        end
        HealBot_OnEvent_UnitHealth(this, arg1)
    end,
    ["UNIT_MANA"] = function(this, arg1)
        if arg1 ~= "player" and HealBot_Config.ShowManaBars == 0 then return end
        if HealBot_Model:UpdateUnitPower(arg1) then
            HealBot_Model:NotifyObservers("UNIT_POWER_CHANGED", arg1)
        end
    end,
    ["UNIT_RAGE"] = function(this, arg1)
        if arg1 ~= "player" and HealBot_Config.ShowManaBars == 0 then return end
        if HealBot_Model:UpdateUnitPower(arg1) then
            HealBot_Model:NotifyObservers("UNIT_POWER_CHANGED", arg1)
        end
    end,
    ["UNIT_ENERGY"] = function(this, arg1)
        if arg1 ~= "player" and HealBot_Config.ShowManaBars == 0 then return end
        if HealBot_Model:UpdateUnitPower(arg1) then
            HealBot_Model:NotifyObservers("UNIT_POWER_CHANGED", arg1)
        end
    end,
    ["UNIT_DISPLAYPOWER"] = function(this, arg1)
        if arg1 ~= "player" and HealBot_Config.ShowManaBars == 0 then return end
        if HealBot_Model:UpdateUnitPower(arg1) then
            HealBot_Model:NotifyObservers("UNIT_POWER_CHANGED", arg1)
        end
    end,
    ["UNIT_AURA"] = function(this, arg1)
        HealBot_Model:MarkAuraChanged(arg1)
        HealBot_Model:NotifyObservers("UNIT_AURA_CHANGED", arg1)
        HealBot_OnEvent_UnitAura(this, arg1)
    end,
    ["UNIT_NAME_UPDATE"] = function(this, arg1)
        if arg1 and HealBot_Model:UpdateUnitIdentity(arg1) then
            HealBot_View_DirtyUnits[arg1] = true
        end
    end,
    ["PLAYER_TARGET_CHANGED"] = function(this)
        if HealBot_Model:UpdateUnitIdentity("target") then
            HealBot_Model:NotifyObservers("ROSTER_CHANGED", "target")
        end
        HealBot_Model:UpdateUnitStatus("target")
        HealBot_Model:UpdateUnitHealth("target")
        HealBot_Model:UpdateUnitPower("target")
        HealBot_OnEvent_PlayerTargetChanged(this)
    end,
    ["PARTY_MEMBERS_CHANGED"] = function(this)
        HealBot_Model:RefreshUnit("player")
        for _, unit in ipairs(HealBot_Model.partyMembers) do
            HealBot_Model:RefreshUnit(unit)
        end
        for _, unit in ipairs(HealBot_Model.raidMembers) do
            HealBot_Model:RefreshUnit(unit)
        end
        if HealBot_Model and HealBot_Model.PopulateAllGUIDs then
            HealBot_Model:PopulateAllGUIDs()
        end
        HealBot_Model:NotifyObservers("ROSTER_CHANGED")
        HealBot_OnEvent_PartyMembersChanged(this)
    end,
    ["RAID_ROSTER_UPDATE"] = function(this)
        HealBot_Model:RefreshUnit("player")
        for _, unit in ipairs(HealBot_Model.partyMembers) do
            HealBot_Model:RefreshUnit(unit)
        end
        for _, unit in ipairs(HealBot_Model.raidMembers) do
            HealBot_Model:RefreshUnit(unit)
        end
        if HealBot_Model and HealBot_Model.PopulateAllGUIDs then
            HealBot_Model:PopulateAllGUIDs()
        end
        HealBot_Model:NotifyObservers("ROSTER_CHANGED")
        HealBot_OnEvent_PartyMembersChanged(this)
    end,
    ["RAID_TARGET_UPDATE"] = function(this)
        if HealBot_Action_UnitButtons then
            for unit, _ in pairs(HealBot_Action_UnitButtons) do
                HealBot_View_DirtyUnits[unit] = true
            end
        end
    end,
    ["PLAYER_ENTERING_WORLD"] = function(this)
        HealBot_Model:RefreshUnit("player")
        HealBot_Model:RefreshUnit("pet")
        for _, unit in ipairs(HealBot_Model.partyMembers) do
            HealBot_Model:RefreshUnit(unit)
        end
        for _, unit in ipairs(HealBot_Model.raidMembers) do
            HealBot_Model:RefreshUnit(unit)
        end
        if HealBot_Model and HealBot_Model.PopulateAllGUIDs then
            HealBot_Model:PopulateAllGUIDs()
        end
        HealBot_OnEvent_PlayerEnteringWorld(this)
    end,
    ["VARIABLES_LOADED"] = function(this)
        HealBot_OnEvent_VariablesLoaded(this)
        HealBot_Integrations_Toggle()
    end,
    -- Legacy pass-throughs
    ["CHAT_MSG_ADDON"] = function(this, arg1, arg2, arg3, arg4) HealBot_OnEvent_AddonMsg(this, arg1, arg2, arg3, arg4) end,
    ["SPELLCAST_START"] = function(this, arg1, arg2) HealBot_OnEvent_SpellcastStart(this, arg1, arg2) end,
    ["SPELLCAST_STOP"] = function(this) HealBot_OnEvent_SpellcastStop(this, "SPELLCAST_STOP") end,
    ["SPELLCAST_INTERRUPTED"] = function(this) HealBot_OnEvent_SpellcastStop(this, "SPELLCAST_INTERRUPTED") end,
    ["SPELLCAST_FAILED"] = function(this) HealBot_OnEvent_SpellcastStop(this, "SPELLCAST_FAILED") end,
    ["PLAYER_REGEN_DISABLED"] = function(this) HealBot_OnEvent_PlayerRegenDisabled(this) end,
    ["PLAYER_REGEN_ENABLED"] = function(this) HealBot_OnEvent_PlayerRegenEnabled(this) end,
    ["PARTY_MEMBER_DISABLE"] = function(this, arg1) HealBot_OnEvent_PartyMemberDisable(this, arg1) end,
    ["PARTY_MEMBER_ENABLE"] = function(this, arg1) HealBot_OnEvent_PartyMemberEnable(this, arg1) end,
    ["CHAT_MSG_SYSTEM"] = function(this, arg1) HealBot_OnEvent_SystemMsg(this, arg1) end,
    ["ZONE_CHANGED_NEW_AREA"] = function(this) HealBot_OnEvent_ZoneChanged(this) end,
    ["UPDATE_INVENTORY_ALERTS"] = function(this)
        HealBot_Model:NotifyObservers("EQUIPMENT_CHANGED", "player")
        HealBot_OnEvent_PlayerEquipmentChanged(this)
    end,
    ["UNIT_INVENTORY_CHANGED"] = function(this, arg1)
        if arg1 ~= "player" then return end
        HealBot_Model:NotifyObservers("EQUIPMENT_CHANGED", arg1)
        HealBot_OnEvent_PlayerEquipmentChanged2(this, arg1)
    end,
    ["UNIT_PET"] = function(this, arg1) HealBot_OnEvent_PartyMembersChanged(this) end,
    ["SPELLS_CHANGED"] = function(this, arg1) HealBot_OnEvent_SpellsChanged(this, arg1) end,
    ["SPELLCAST_DELAYED"] = function(this, arg1) HealBot_OnEvent_SpellcastDelayed(this, arg1) end
}

-- HealBot_OnEvent: Event dispatcher for WoW UI events.
function HealBot_OnEvent(this, event, arg1, arg2, arg3, arg4)
    local handler = HealBot_EventHandlers[event]
    if handler then
        handler(this, arg1, arg2, arg3, arg4)
    else
        HealBot_AddDebug("OnEvent (" .. event .. ")")
    end
end

-- HealBot_OnEvent_VariablesLoaded: Applies config defaults and initializes state.
function HealBot_OnEvent_VariablesLoaded(this)
    local function DeepCopyMissing(src, dest)
        for k, v in pairs(src) do
            if type(v) == "table" then
                if type(dest[k]) ~= "table" then dest[k] = {} end
                DeepCopyMissing(v, dest[k])
            else
                if dest[k] == nil then
                    dest[k] = v
                end
            end
        end
    end
    DeepCopyMissing(HealBot_ConfigDefaults, HealBot_Config)

    local locClass = UnitClass("player")
    if locClass and (not HealBot_Config.KeyCombo[locClass] or not next(HealBot_Config.KeyCombo[locClass])) then
        HealBot_Config.KeyCombo[locClass] = { ["Left"] = "Target" }
    end
    
    local foundModern = false
    if HealBot_Config.Skins then
        for _, skin in ipairs(HealBot_Config.Skins) do
            if skin == "Modern Flat" then foundModern = true break end
        end
        if not foundModern then
            table.insert(HealBot_Config.Skins, "Modern Flat")
        end
    end
    
    HealBot_InitData();

    if HealBot_Config and HealBot_Config.CDCOverlay == 6 and not HealBot_Config.CDCOverlay_v2 then
        HealBot_Config.CDCOverlay = 7
    end
    if HealBot_Config then
        HealBot_Config.CDCOverlay_v2 = 1
    end

    if not HealBot_PartyFrameHooked then
        local origShowPartyFrame = ShowPartyFrame;
        ShowPartyFrame = function()
            if HealBot_Config.HideParty == 1 then
                if HidePartyFrame then HidePartyFrame(); end
            elseif origShowPartyFrame then
                origShowPartyFrame();
            end
        end
        HealBot_PartyFrameHooked = true;
    end
    
    if HealBot_Config.HideParty == 1 and HidePartyFrame then
        HidePartyFrame();
    end
    
    HealBot_BonusScanner:ScanEquipment();

    if HealBot_Init_CustomTanksLookup then
        HealBot_Init_CustomTanksLookup();
    end

    HealBot_Action_ShowFrame();
    HealBot_Action_ResetSkin();

    this:RegisterEvent("ZONE_CHANGED_NEW_AREA");
    this:RegisterEvent("PLAYER_REGEN_DISABLED");
    this:RegisterEvent("PLAYER_REGEN_ENABLED");
    this:RegisterEvent("PLAYER_TARGET_CHANGED");
    this:RegisterEvent("PARTY_MEMBERS_CHANGED");
    this:RegisterEvent("RAID_ROSTER_UPDATE");
    this:RegisterEvent("RAID_TARGET_UPDATE");
    this:RegisterEvent("PARTY_MEMBER_DISABLE");
    this:RegisterEvent("PARTY_MEMBER_ENABLE");
    this:RegisterEvent("UNIT_PET");
    this:RegisterEvent("UNIT_HEALTH");
    this:RegisterEvent("UNIT_MANA");
    this:RegisterEvent("UNIT_RAGE");
    this:RegisterEvent("UNIT_ENERGY");
    this:RegisterEvent("UNIT_DISPLAYPOWER");
    this:RegisterEvent("SPELLS_CHANGED");
    this:RegisterEvent("SPELLCAST_START");
    this:RegisterEvent("SPELLCAST_STOP");
    this:RegisterEvent("SPELLCAST_INTERRUPTED");
    this:RegisterEvent("SPELLCAST_FAILED");
    this:RegisterEvent("SPELLCAST_DELAYED");
    this:RegisterEvent("UNIT_AURA");
    this:RegisterEvent("UNIT_NAME_UPDATE");
    this:RegisterEvent("UPDATE_INVENTORY_ALERTS");
    this:RegisterEvent("UNIT_INVENTORY_CHANGED");
    this:RegisterEvent("CHAT_MSG_ADDON");
    this:RegisterEvent("CHAT_MSG_SYSTEM");
    this:RegisterEvent("PLAYER_ENTERING_WORLD");
    HealBot_SpellsInitFlag = 2;
end

-- HealBot_OnEvent_UnitHealth: Internal utility: HealBot_OnEvent_UnitHealth
function HealBot_OnEvent_UnitHealth(this, unit)
    if (not HealBot_Heals[unit]) then return end
    HealBot_CheckCasting(unit);
    if unit == HealBot_Action_TooltipUnit then
        HealBot_Action_RefreshTooltip(HealBot_Action_TooltipUnit);
    end
end

-- HealBot_OnEvent_UnitMana: Internal utility: HealBot_OnEvent_UnitMana
function HealBot_OnEvent_UnitMana(this, unit)
    if (unit ~= "player") then return end
    HealBot_RecalcHeals();
end

-- HealBot_OnEvent_ZoneChanged: Internal utility: HealBot_OnEvent_ZoneChanged
function HealBot_OnEvent_ZoneChanged(this)
    HealBot_ResetRangeScale();
    HealBot_Delay_RecalcParty = 1;
end

-- HealBot_OnEvent_PlayerRegenDisabled: Internal utility: HealBot_OnEvent_PlayerRegenDisabled
function HealBot_OnEvent_PlayerRegenDisabled(this)
  if HealBot_Options_BuffOverrideDialog and HealBot_Options_BuffOverrideDialog:IsVisible() then
      HealBot_Options_BuffOverrideDialog:Hide()
  end
  if HealBot_Options_TanksDialog and HealBot_Options_TanksDialog:IsVisible() then
      HealBot_Options_TanksDialog:Hide()
  end
  -- Removed HealBot_RecalcParty();
  if (UnitIsDeadOrGhost("player")) or (UnitOnTaxi("player")) then
    if HealBot_Config.AutoClose==1 and HealBot_Config.ActionVisible~=0 then 
      HealBot_Action.ProgrammaticHide = true;
      HealBot_Action:Hide(); 
      HealBot_Action.ProgrammaticHide = nil;
    end;
  else
    HealBot_Action_ShowFrame();
    
    -- Reapply user settings to override the engine's white default
    if HealBot_Config and HealBot_Config.Current_Skin then
      local skin = HealBot_Config.Current_Skin;
      if HealBot_Config.backcolr and HealBot_Config.backcolr[skin] then
        HealBot_Action:SetBackdropColor(
          HealBot_Config.backcolr[skin],
          HealBot_Config.backcolg[skin],
          HealBot_Config.backcolb[skin],
          HealBot_Config.backcola[skin]
        );
        HealBot_Action:SetBackdropBorderColor(
          HealBot_Config.borcolr[skin],
          HealBot_Config.borcolg[skin],
          HealBot_Config.borcolb[skin],
          HealBot_Config.borcola[skin]
        );
      end
    end

    HealBot_IsFighting = true;
  end
--  HealBot_RecalcHeals();
end

-- HealBot_OnEvent_PlayerRegenEnabled: Internal utility: HealBot_OnEvent_PlayerRegenEnabled
function HealBot_OnEvent_PlayerRegenEnabled(this)
    HealBot_IsFighting = false;
    HealBot_Delay_RecalcParty = 1;
    
    if HealBot_IncomingHealers then
        for sender, data in pairs(HealBot_IncomingHealers) do
            if not HealBot_FindUnitID(sender) then
                HealBot_IncomingHealers[sender] = nil
            end
        end
    end
end

-- HealBot_OnEvent_PlayerTargetChanged: Internal utility: HealBot_OnEvent_PlayerTargetChanged
function HealBot_OnEvent_PlayerTargetChanged(this)
    if HealBot_Action_UnitButtons and HealBot_Action_UnitButtons["target"] then
        HealBot_View_DirtyUnits["target"] = true
        HealBot_OnEvent_UnitAura(nil, "target");
    end
end

-- HealBot_OnEvent_PartyMembersChanged: Internal utility: HealBot_OnEvent_PartyMembersChanged
function HealBot_OnEvent_PartyMembersChanged(this)
    HealBot_Model:PreserveStateByGUID()
    HealBot_Integrations_PruneNampower()
    if HealBot_UpdateUnitIDCache then HealBot_UpdateUnitIDCache() end
    if HealBot_IsFighting then
        HealBot_Action_PartyChanged()
    end
    HealBot_Delay_RecalcParty = 1;
end

-- HealBot_OnEvent_PartyMemberDisable: Internal utility: HealBot_OnEvent_PartyMemberDisable
function HealBot_OnEvent_PartyMemberDisable(this, unit)
    HealBot_RecalcHeals();  
end

-- HealBot_OnEvent_SystemMsg: Internal utility: HealBot_OnEvent_SystemMsg
function HealBot_OnEvent_SystemMsg(this, msg)
    if type(msg) == "string" then
        local tmpTest, tmpTest, deserter = string.find(msg, HEALBOT_HASLEFTRAID);
        if not deserter then
            local tmpTest, tmpTest, deserter = string.find(msg, HEALBOT_HASLEFTPARTY);
        end
        if deserter then
            if (HealBot_Healers[deserter]) then
                local tmpTest, unitname, heal_val, heal_valn
                tmpTest, tmpTest, unitname, heal_val = string.find(HealBot_Healers[deserter], ">> (%a+) <<=>> (.%d+) <<" );
                heal_valn = tonumber(heal_val)
                HealBot_Healers[deserter] = nil;
                HealBot_AddDebug("Healer " .. deserter .. " left the group - Last known activity was heal " .. unitname .. " for " .. heal_val .. " << trapped in event SystemMsg");
                if heal_valn > 0 and HealBot_HealsIn[unitname] then
                    HealBot_HealsIn[unitname] = HealBot_HealsIn[unitname] - heal_valn;
                    if HealBot_HealsIn[unitname] < 0 then
                        HealBot_HealsIn[unitname] = 0;
                    end
                end
            end
        elseif msg == HEALBOT_YOULEAVETHEGROUP or msg == HEALBOT_YOULEAVETHERAID then
            HealBot_Delay_RecalcParty = 1;
        end
    end
end

-- HealBot_OnEvent_PartyMemberEnable: Internal utility: HealBot_OnEvent_PartyMemberEnable
function HealBot_OnEvent_PartyMemberEnable(this, unit)
    HealBot_RecalcHeals();
end

-- HealBot_OnEvent_PlayerEquipmentChanged: Internal utility: HealBot_OnEvent_PlayerEquipmentChanged
function HealBot_OnEvent_PlayerEquipmentChanged(this)
    HealBot_EquipChangeTimer = 1;
end

-- HealBot_OnEvent_PlayerEquipmentChanged2: Internal utility: HealBot_OnEvent_PlayerEquipmentChanged2
function HealBot_OnEvent_PlayerEquipmentChanged2(this, unit)
    if unit == "player" then
        HealBot_EquipChangeTimer = 1;
    end
end

-- HealBot_OnEvent_SpellsChanged: Internal utility: HealBot_OnEvent_SpellsChanged
function HealBot_OnEvent_SpellsChanged(this, arg1)
    if arg1 then return; end
    HealBot_AddDebug("HB: SpellsChanged");
    if HealBot_CacheSpellIDs then HealBot_CacheSpellIDs() end
    HealBot_SpellsInitFlag = 2;
end

-- HealBot_OnEvent_TalentsChanged: Internal utility: HealBot_OnEvent_TalentsChanged
function HealBot_OnEvent_TalentsChanged(this, arg1)
    HealBot_AddDebug("HB: TalentsChanged");
    if HealBot_UpdateTalentRanks then HealBot_UpdateTalentRanks() end
end

-- HealBot_OnEvent_PlayerEnteringWorld: Internal utility: HealBot_OnEvent_PlayerEnteringWorld
function HealBot_OnEvent_PlayerEnteringWorld(this)
    HealBot_IsFighting = false;
    -- Re-apply the refresh hook late in case another addon overrode it during load
    if HealBot_ApplyRefreshHook then
        HealBot_ApplyRefreshHook()
    end
    if HealBot_UpdateUnitIDCache then HealBot_UpdateUnitIDCache() end
end

-- HealBot_OnEvent_SpellcastStart: Internal utility: HealBot_OnEvent_SpellcastStart
function HealBot_OnEvent_SpellcastStart(this, spell, duration)
    HealBot_IsCasting = true;
    HealBot_PendingShapeshiftCast = nil;
    HealBot_RecalcHeals();
    HealBot_CheckCasting();
    if spell == HEALBOT_RESURRECTION or spell == HEALBOT_ANCESTRALSPIRIT or spell == HEALBOT_REBIRTH or spell == HEALBOT_REDEMPTION then
        local tName = UnitName("target") or (HealBot_CastingTarget and UnitName(HealBot_CastingTarget));
        if tName then 
            HealBot_SendAddonMessage("CTRA", "RES " .. tName);
            HealBot_SendAddonMessage("HealComm", "Resurrection/" .. tName .. "/start/");
            HealBot_IamRessing = true;
        end
    end
end

-- HealBot_OnEvent_SpellcastDelayed: Broadcasts spell pushback delay to HealComm
function HealBot_OnEvent_SpellcastDelayed(this, delay)
    if not HealBot_IsCasting or not delay then return end
    if HealBot_CastingTarget and HealBot_CastingGroupMembers and table.getn(HealBot_CastingGroupMembers) > 1 then
        HealBot_SendAddonMessage("HealComm", "GrpHealdelay/" .. delay .. "/");
    elseif HealBot_CastingTarget then
        HealBot_SendAddonMessage("HealComm", "Healdelay/" .. delay .. "/");
    end
end

-- HealBot_OnEvent_SpellcastStop: Internal utility: HealBot_OnEvent_SpellcastStop
function HealBot_OnEvent_SpellcastStop(this, eventName)
    HealBot_IsCasting = false;
    if eventName == "SPELLCAST_FAILED" or eventName == "SPELLCAST_INTERRUPTED" then
        HealBot_CastFailed = true;
        if HealBot_PendingShapeshiftCast then
            return;
        end
    end
    
    if HealBot_PendingShapeshiftCast and eventName == "SPELLCAST_STOP" then
        if HealBot_CastFailed or not HealBot_PendingShapeshiftCast.started then
            -- This STOP is either the trailing event of a failed/interrupted cast,
            -- or it is the STOP event from the unshift spell itself.
            -- Do not wipe the queue yet!
            return;
        end
    end

    if eventName == "SPELLCAST_STOP" and not HealBot_CastFailed and HealBot_CastingSpell and HealBot_CastingTarget then
        local hotTarget = UnitName(HealBot_CastingTarget);
        if hotTarget then
            local normSpell = string.lower(HealBot_CastingSpell);
            local parenIndex = string.find(normSpell, "%(");
            if parenIndex then
                normSpell = string.sub(normSpell, 1, parenIndex - 1);
            end
            normSpell = string.gsub(normSpell, "^%s+", "");
            normSpell = string.gsub(normSpell, "%s+$", "");

            if normSpell == "renew" or (HEALBOT_RENEW and normSpell == string.lower(HEALBOT_RENEW)) then
                HealBot_SendAddonMessage("HealComm", "Renew/" .. hotTarget .. "/15/");
            elseif normSpell == "rejuvenation" or (HEALBOT_REJUVENATION and normSpell == string.lower(HEALBOT_REJUVENATION)) then
                HealBot_SendAddonMessage("HealComm", "Reju/" .. hotTarget .. "/12/");
            elseif normSpell == "regrowth" or (HEALBOT_REGROWTH and normSpell == string.lower(HEALBOT_REGROWTH)) then
                HealBot_SendAddonMessage("HealComm", "Regr/" .. hotTarget .. "/21/");
            end
        end
    end

    HealBot_PendingShapeshiftCast = nil;
    HealBot_StopCasting();
    HealBot_RecalcHeals();
    if HealBot_IamRessing then
        HealBot_SendAddonMessage("CTRA", "RESNO");
        HealBot_SendAddonMessage("HealComm", "Resurrection/stop/");
        HealBot_IamRessing = false;
    end
end

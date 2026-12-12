-- DeathMark: show a mark on the target frame when Shadow Word: Death would kill the target.
--
-- The damage comes from the spell's tooltip text. That text can be secret (or stale) in combat, so every readable
-- value is remembered per character and the last one is used whenever the tooltip can't be read.
--
-- Secret-value rules (Midnight/Forever): the target's health is secret, so it is never compared. Instead it is fed
-- to invisible StatusBars whose ranges are plain numbers, and the mark sits in clip frames tied to their fills:
--   alive bar, range [0, 1]:        fill is full when health >= 1, empty when dead
--   kill bar,  range [dmg, dmg+1]:  fill is empty when health <= dmg, full above it
-- The mark is clipped to (alive fill) and to (the part of the kill bar that is NOT filled), so it is visible
-- exactly when 1 <= health <= dmg.
--
-- The same marks can also be put on enemy nameplates, one set per nameplate.
--
-- A second, red-tinted mark covers "under 20% health and within double the damage": the same gates with
-- [2*dmg, 2*dmg+1], plus one fed by UnitHealthPercent through a step curve (1 under 20%, else 0), and one that
-- keeps it hidden while the normal mark is up.

local ADDON = ...
local issecret = issecretvalue or function() return false end

local SWD_ID = 32379
local SWD_NAME = "Shadow Word: Death"
local SWD_ICON = "Interface\\Icons\\Spell_Shadow_DemonicFortitude"
local TEX = "Interface\\TargetingFrame\\UI-StatusBar"
local SPIRIT_TAP_ID = 15271
local REGEN_WIDTH = 240
local LOW_HEALTH = 0.2 -- below this fraction of health ...
local LOW_MULT = 2     -- ... the spell is taken to hit this many times as hard (red mark)

local DEFAULTS = {
  position = "portrait", -- "portrait" (over the target's portrait) or "above" (above the target frame)
  size = 48,             -- icon size
  pulse = true,
  nameplates = true,     -- also show the marks on enemy nameplates
  plateSize = 24,        -- icon size on nameplates
  platePosition = "left", -- left / right of the nameplate's health bar, or above the nameplate
  low = true,            -- red mark when the target is under 20% and within double the damage
  gray = true,           -- gray the mark out while the spell is on cooldown, unusable or out of range
  regen = true,          -- Spirit Tap / mana bars while out of combat with Spirit Tap up
  spellPower = true,     -- add shadow spell power to the tooltip damage
  use = "low",           -- which end of a "X to Y" tooltip range to trust: low, avg, high
  percent = 100,         -- adjustment applied to the tooltip damage (e.g. 90 = play it safe)
}

local db, cdb
local spellID, known = SWD_ID, false
local lastText -- last readable description, for /deathmark
local target             -- the target frame's display (see "The marks")
local plateDisplays = {} -- [nameplate frame] = display
local unitDisplays = {}  -- [nameplate unit token] = display currently showing that unit
local testUntil = 0
local TEST_TIME = 8

local function Say(msg) print("|cffb48cffDeathMark|r: " .. msg) end

-- A value we may branch on: secrets become the fallback.
local function Plain(v, fallback)
  if issecret(v) then return fallback end
  return v
end

------------------------------------------------------------------------------------------------
-- Tooltip damage
------------------------------------------------------------------------------------------------
local function FindSpell()
  local name = C_Spell.GetSpellName(SWD_ID)
  if type(name) ~= "string" or issecret(name) then name = SWD_NAME end
  -- A lookup by name only finds spells in the spellbook, and gives the rank the player actually has.
  local info = C_Spell.GetSpellInfo(name)
  if info and info.spellID and not issecret(info.spellID) then
    spellID, known = info.spellID, true
  else
    spellID = SWD_ID
    known = (IsPlayerSpell and IsPlayerSpell(SWD_ID)) or (IsSpellKnown and IsSpellKnown(SWD_ID)) or false
  end
end

local function ToNumber(s)
  return tonumber((s:gsub("[,%.]", "")))
end

-- First number in the description is the damage; "572 to 664" (or "572-664", "572 bis 664") is a range.
local function ParseDamage(text)
  local _, e, a = text:find("(%d[%d,%.]*)")
  if not a then return end
  local low = ToNumber(a)
  if not low or low <= 0 then return end
  local b = text:sub(e + 1):match("^%s*%D%D?%D?%s*(%d[%d,%.]*)")
  local high = b and ToNumber(b) or low
  if high < low then high = low end
  return low, high
end

-- Shadow spell power: general spell power plus shadow-only bonuses. Like the tooltip it can be secret in
-- combat, so the last readable value is remembered per character.
local SHADOW = 6 -- spell school index
local function ReadSpellPower()
  if not GetSpellBonusDamage then return end
  local ok, sp = pcall(GetSpellBonusDamage, SHADOW)
  if ok and not issecret(sp) and type(sp) == "number" then cdb.sp = sp end
end

local function SpellPower()
  return db.spellPower and cdb.sp or 0
end

local requested = false
local function ReadDamage()
  if not known then return end
  ReadSpellPower()
  local ok, text = pcall(C_Spell.GetSpellDescription, spellID)
  if not ok or issecret(text) or type(text) ~= "string" then return end
  if text == "" then
    if not requested and C_Spell.RequestLoadSpellData then
      requested = true
      pcall(C_Spell.RequestLoadSpellData, spellID)
    end
    return
  end
  local low, high = ParseDamage(text)
  if not low then return end
  lastText = text
  if cdb.low ~= low or cdb.high ~= high then
    cdb.low, cdb.high = low, high
    return true
  end
end

-- Health at or below which the normal mark shows: (tooltip damage + spell power) x adjustment.
local function Threshold()
  local low, high = cdb.low, cdb.high
  if not low then return end
  local base = low
  if db.use == "high" then base = high elseif db.use == "avg" then base = (low + high) / 2 end
  return math.floor((base + SpellPower()) * db.percent / 100)
end

------------------------------------------------------------------------------------------------
-- The marks
------------------------------------------------------------------------------------------------
-- A "display" is one set of gates and marks for one unit: the target frame has one, and each nameplate gets its
-- own (kept with the nameplate frame, which the game reuses for other units).
--   { host, unit, plate, aliveBar, killBar, lowBar, overBar, doubleBar, marks = { normal, red }, grayed }
local function MakeGate(d, parent)
  local sb = CreateFrame("StatusBar", nil, parent)
  sb:SetAllPoints(d.host)
  sb:SetStatusBarTexture(TEX)
  sb:SetStatusBarColor(0, 0, 0, 0)
  sb:SetMinMaxValues(0, 1)
  sb:SetValue(0)
  return sb
end

-- A frame whose children are only visible inside the bar's fill (value at or above the bar's max) ...
local function FillClip(bar)
  local fill = bar:GetStatusBarTexture()
  local clip = CreateFrame("Frame", nil, bar)
  clip:SetPoint("TOPLEFT", fill, "TOPLEFT")
  clip:SetPoint("BOTTOMRIGHT", fill, "BOTTOMRIGHT")
  clip:SetClipsChildren(true)
  return clip
end

-- ... or only in the part the fill does NOT cover (value at or below the bar's min).
local function RestClip(bar)
  local clip = CreateFrame("Frame", nil, bar)
  clip:SetPoint("TOPLEFT", bar:GetStatusBarTexture(), "TOPRIGHT")
  clip:SetPoint("BOTTOMRIGHT", bar, "BOTTOMRIGHT")
  clip:SetClipsChildren(true)
  return clip
end

local function MakeMark(d, parent, r, g, b)
  local m = { frame = CreateFrame("Frame", nil, parent) }
  m.frame:SetAllPoints(d.host)
  m.icon = m.frame:CreateTexture(nil, "ARTWORK")
  m.icon:SetPoint("CENTER")
  m.icon:SetTexCoord(0.07, 0.93, 0.07, 0.93)
  m.icon:SetVertexColor(r, g, b)
  m.glow = m.frame:CreateTexture(nil, "OVERLAY")
  m.glow:SetTexture("Interface\\Buttons\\UI-ActionButton-Border")
  m.glow:SetBlendMode("ADD")
  m.glow:SetVertexColor(1, 0.1, 0.1)
  m.glow:SetPoint("CENTER")
  m.pulse = m.frame:CreateAnimationGroup()
  m.pulse:SetLooping("BOUNCE")
  local a = m.pulse:CreateAnimation("Alpha")
  a:SetFromAlpha(1)
  a:SetToAlpha(0.35)
  a:SetDuration(0.35)
  d.marks[#d.marks + 1] = m
end

-- 1 while health is under 20%, 0 otherwise: lets the game answer "is the target low?" as a (secret) number.
local lowCurve
local function LowCurve()
  if lowCurve == nil then
    lowCurve = false
    if UnitHealthPercent and C_CurveUtil and C_CurveUtil.CreateCurve and Enum.LuaCurveType then
      local c = C_CurveUtil.CreateCurve()
      c:SetType(Enum.LuaCurveType.Step)
      c:AddPoint(0, 1)
      c:AddPoint(LOW_HEALTH, 0)
      lowCurve = c
    end
  end
  return lowCurve
end

local function NewDisplay(parent, unit)
  local d = { unit = unit, marks = {} }
  d.host = CreateFrame("Frame", nil, parent)
  d.host:Hide()

  d.aliveBar = MakeGate(d, d.host)
  local alive = FillClip(d.aliveBar)

  -- Normal mark: alive and health <= damage.
  d.killBar = MakeGate(d, alive)
  MakeMark(d, RestClip(d.killBar), 1, 1, 1)

  -- Red mark: alive, under 20%, health above damage but <= double damage.
  d.lowBar = MakeGate(d, alive)
  d.overBar = MakeGate(d, FillClip(d.lowBar))
  d.doubleBar = MakeGate(d, FillClip(d.overBar))
  MakeMark(d, RestClip(d.doubleBar), 1, 0.15, 0.15)
  return d
end

-- Castable on this unit right now? Returns true/false, or nil plus a secret "is ready" boolean when only the
-- game may know. The cooldown's numbers are secret in combat, but the GCD-free duration object's IsZero is
-- normally readable.
local function Castable(unit)
  if C_Spell.IsSpellUsable then
    local ok, usable = pcall(C_Spell.IsSpellUsable, spellID)
    if ok and not issecret(usable) and not usable then return false end
  end
  if C_Spell.IsSpellInRange then
    local ok, inRange = pcall(C_Spell.IsSpellInRange, spellID, unit)
    if ok and not issecret(inRange) and inRange == false then return false end
  end
  if C_Spell.GetSpellCooldownDuration then
    local ok, dur = pcall(C_Spell.GetSpellCooldownDuration, spellID, true) -- true: ignore the global cooldown
    if ok and dur and dur.IsZero then
      local ready = dur:IsZero()
      if issecret(ready) then return nil, ready end
      return ready and true or false
    end
  end
  local ok, cd = pcall(C_Spell.GetSpellCooldown, spellID)
  if ok and type(cd) == "table" and not issecret(cd.isActive) and not issecret(cd.isOnGCD) then
    return not (cd.isActive and not cd.isOnGCD)
  end
  return true
end

-- d.grayed is the display's current look: true gray, false live, "secret" (see UpdateGray), nil not set yet.
local function SetGray(d, gray)
  if d.grayed == gray then return end
  d.grayed = gray
  for _, m in ipairs(d.marks) do
    m.icon:SetDesaturated(gray)
    m.glow:SetShown(not gray)
    if db.pulse and not gray then
      m.pulse:Play()
    else
      m.pulse:Stop()
      m.frame:SetAlpha(gray and 0.75 or 1)
    end
  end
end

local function UpdateGray(d)
  if not db.gray or GetTime() < testUntil then SetGray(d, false) return end
  local castable, secretReady = Castable(d.unit)
  if castable ~= nil then SetGray(d, not castable) return end
  -- Readiness is secret: let the game turn it into a desaturation amount; the rest of the look stays live.
  if d.grayed ~= "secret" then
    SetGray(d, false)
    d.grayed = "secret" -- the icons' saturation is no longer ours to know; don't restart the pulse every update
  end
  local eval = C_CurveUtil and C_CurveUtil.EvaluateColorValueFromBoolean
  for _, m in ipairs(d.marks) do
    if not (eval and m.icon.SetDesaturation
        and pcall(function() m.icon:SetDesaturation(eval(secretReady, 0, 1)) end)) then
      m.icon:SetDesaturated(false)
    end
  end
end

local function SizeDisplay(d, size)
  d.host:SetSize(size * 1.9, size * 1.9) -- room for the glow, which is wider than the icon
  local tex = C_Spell.GetSpellTexture and C_Spell.GetSpellTexture(spellID)
  for _, m in ipairs(d.marks) do
    m.icon:SetSize(size, size)
    m.glow:SetSize(size * 1.8, size * 1.8)
    m.icon:SetTexture(Plain(tex) or SWD_ICON)
  end
  d.grayed = nil -- reapply the look (pulse setting may have changed)
end

local function TargetPortrait()
  local f = TargetFrame
  if type(f) ~= "table" then return end
  local c = f.TargetFrameContainer
  return f.portrait or (type(c) == "table" and c.Portrait) or _G.TargetFramePortrait
end

-- The nameplate's health bar when we may touch it, else the nameplate itself.
local function PlateAnchor(plate)
  local uf = plate.UnitFrame
  if type(uf) == "table" and not (uf.IsForbidden and uf:IsForbidden()) then
    local hb = uf.healthBar or uf.HealthBar
    if type(hb) == "table" and hb.GetObjectType then return hb end
  end
  return plate
end

local function LayoutPlate(d)
  local size = db.plateSize
  SizeDisplay(d, size)
  -- The icon sits in the middle of a host 1.9x its size, so pull the host in by the 0.45-size margin.
  local inset, anchor = size * 0.45, PlateAnchor(d.plate)
  d.host:ClearAllPoints()
  if db.platePosition == "above" then
    d.host:SetPoint("BOTTOM", d.plate, "TOP", 0, -inset)
  elseif db.platePosition == "right" then
    d.host:SetPoint("LEFT", anchor, "RIGHT", 2 - inset, 0)
  else
    d.host:SetPoint("RIGHT", anchor, "LEFT", inset - 2, 0)
  end
end

local function Layout()
  local size = db.size
  SizeDisplay(target, size)
  target.host:ClearAllPoints()
  local portrait = db.position == "portrait" and TargetPortrait()
  if portrait then
    target.host:SetPoint("CENTER", portrait, "CENTER")
  elseif TargetFrame then
    target.host:SetPoint("BOTTOM", TargetFrame, "TOP", 0, -size * 0.45 - 4)
  else
    target.host:SetPoint("CENTER", UIParent, "CENTER", 0, 120)
  end
  for _, d in pairs(plateDisplays) do LayoutPlate(d) end
end

local function SetSafe(bar, value)
  return pcall(bar.SetValue, bar, value)
end

local function UpdateDisplay(d)
  local unit = d.unit
  if not unit or (d.plate and not db.nameplates) then d.host:Hide() return end

  local testLeft = testUntil - GetTime()
  if testLeft > 0 then -- first half: normal mark, second half: red mark
    local red = testLeft < TEST_TIME / 2 and 1 or 0
    for _, bar in ipairs({ d.killBar, d.overBar, d.doubleBar }) do bar:SetMinMaxValues(0, 1) end
    d.aliveBar:SetValue(1)
    d.killBar:SetValue(red)
    d.lowBar:SetValue(red)
    d.overBar:SetValue(red)
    d.doubleBar:SetValue(0)
    UpdateGray(d)
    d.host:Show()
    return
  end

  local dmg = known and Threshold()
  if not dmg or dmg < 1
      or not Plain(UnitExists(unit), false)
      or not Plain(UnitCanAttack("player", unit), false)
      or Plain(UnitIsDeadOrGhost(unit), false) then
    d.host:Hide()
    return
  end

  local health = UnitHealth(unit)
  d.killBar:SetMinMaxValues(dmg, dmg + 1)
  d.overBar:SetMinMaxValues(dmg, dmg + 1)
  d.doubleBar:SetMinMaxValues(dmg * LOW_MULT, dmg * LOW_MULT + 1)
  local ok = SetSafe(d.aliveBar, health) and SetSafe(d.killBar, health)
  if ok then
    local curve = db.low and LowCurve()
    local okLow = curve and pcall(function() d.lowBar:SetValue(UnitHealthPercent(unit, true, curve)) end)
        and SetSafe(d.overBar, health) and SetSafe(d.doubleBar, health)
    if not okLow then d.lowBar:SetValue(0) end -- no red mark
    UpdateGray(d)
  end
  d.host:SetShown(ok)
end

local function Update()
  if not target then return end
  UpdateDisplay(target)
  for _, d in pairs(plateDisplays) do UpdateDisplay(d) end
end

local function Build()
  target = NewDisplay(TargetFrame or UIParent, "target")
  target.host:SetFrameStrata("HIGH")
end

------------------------------------------------------------------------------------------------
-- Nameplates
------------------------------------------------------------------------------------------------
local function AttachPlate(unit)
  if not db.nameplates or not (C_NamePlate and C_NamePlate.GetNamePlateForUnit) then return end
  local ok, plate = pcall(C_NamePlate.GetNamePlateForUnit, unit)
  if not ok or type(plate) ~= "table" or (plate.IsForbidden and plate:IsForbidden()) then return end
  local d = plateDisplays[plate]
  if not d then
    d = NewDisplay(plate)
    d.plate = plate
    d.host:SetFrameLevel(plate:GetFrameLevel() + 20)
    plateDisplays[plate] = d
    LayoutPlate(d)
  end
  if d.unit and d.unit ~= unit then unitDisplays[d.unit] = nil end
  d.unit = unit
  unitDisplays[unit] = d
  UpdateDisplay(d)
end

local function DetachPlate(unit)
  local d = unitDisplays[unit]
  if not d then return end
  unitDisplays[unit] = nil
  d.unit = nil
  d.host:Hide()
end

-- Pick up nameplates that are already on screen (login, or the setting being turned on).
local function ScanPlates()
  if not db.nameplates or not (C_NamePlate and C_NamePlate.GetNamePlates) then return end
  local ok, plates = pcall(C_NamePlate.GetNamePlates)
  if not ok or type(plates) ~= "table" then return end
  for _, plate in ipairs(plates) do
    local unit = plate.unitToken or plate.namePlateUnitToken
    if type(unit) == "string" and not issecret(unit) then AttachPlate(unit) end
  end
end

------------------------------------------------------------------------------------------------
-- Spirit Tap reminder: out of combat with Spirit Tap up, show its timer and your mana as two bars
------------------------------------------------------------------------------------------------
local MANA = 0 -- power type
local inCombat = false -- tracked from the regen events: InCombatLockdown() lags behind them
local regen    -- { frame, tapBar, manaBar, timeText, manaText, expires, timer }

local function MakeRegenBar(parent, r, g, b)
  local bar = CreateFrame("StatusBar", nil, parent)
  bar:SetStatusBarTexture(TEX)
  bar:SetStatusBarColor(r, g, b)
  bar:SetMinMaxValues(0, 1)
  bar:SetValue(0)
  local bg = bar:CreateTexture(nil, "BACKGROUND")
  bg:SetPoint("TOPLEFT", -1, 1)
  bg:SetPoint("BOTTOMRIGHT", 1, -1)
  bg:SetColorTexture(0, 0, 0, 0.6)
  return bar
end

-- Seconds left on Spirit Tap, as text. Plain numbers when the aura's times are readable, otherwise the
-- (possibly secret) remaining time of its duration object goes straight into the font string.
local function RegenTick()
  if regen.expires then
    local left = math.max(0, regen.expires - GetTime())
    regen.tapBar:SetValue(left)
    regen.timeText:SetFormattedText("Spirit Tap  %.1fs", left)
  elseif not (regen.timer and pcall(function()
      regen.timeText:SetFormattedText("Spirit Tap  %.1fs", regen.timer:GetRemainingDuration())
    end)) then
    regen.timeText:SetText("Spirit Tap")
  end
end

local function BuildRegen()
  local f = CreateFrame("Frame", nil, UIParent)
  f:SetSize(REGEN_WIDTH, 60)
  f:SetFrameStrata("HIGH") -- above unit frames, action bars and other ordinary UI
  f:SetFrameLevel(100)
  f:Hide()
  regen = { frame = f }

  regen.tapBar = MakeRegenBar(f, 0.85, 0.75, 1)
  regen.tapBar:SetSize(REGEN_WIDTH, 14)
  regen.tapBar:SetPoint("BOTTOM", f, "CENTER", 0, 2)
  regen.manaBar = MakeRegenBar(f, 0.2, 0.45, 1)
  regen.manaBar:SetSize(REGEN_WIDTH, 14)
  regen.manaBar:SetPoint("TOP", f, "CENTER", 0, -2)

  regen.timeText = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightLarge")
  regen.timeText:SetPoint("BOTTOM", regen.tapBar, "TOP", 0, 5)
  regen.manaText = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightLarge")
  regen.manaText:SetPoint("TOP", regen.manaBar, "BOTTOM", 0, -5)
  for _, fs in ipairs({ regen.timeText, regen.manaText }) do -- dark outline so the text reads over anything
    local font, size = fs:GetFont()
    fs:SetFont(font, size, "OUTLINE")
    fs:SetShadowColor(0, 0, 0, 1)
    fs:SetShadowOffset(1, -1)
  end

  f:SetScript("OnUpdate", RegenTick)
end

local function LayoutRegen()
  -- Middle of the screen, three quarters of the way up.
  regen.frame:ClearAllPoints()
  regen.frame:SetPoint("CENTER", UIParent, "CENTER", 0, UIParent:GetHeight() / 4 + 185)
end

local function FindSpiritTap()
  local name = Plain(C_Spell.GetSpellName(SPIRIT_TAP_ID)) or "Spirit Tap"
  for i = 1, 255 do
    local ok, aura = pcall(C_UnitAuras.GetAuraDataByIndex, "player", i, "HELPFUL")
    if not ok or issecret(aura) or not aura then return end
    if not issecret(aura.name) and aura.name == name then return aura end
  end
end

local function UpdateRegen()
  if not regen then return end
  local testing = GetTime() < testUntil
  local aura
  if not testing then
    aura = db.regen and not inCombat and FindSpiritTap()
    if not aura then regen.frame:Hide() return end
  end

  -- Spirit Tap bar
  local expires, duration = testUntil, TEST_TIME
  if aura then expires, duration = aura.expirationTime, aura.duration end
  regen.expires, regen.timer = nil, nil
  if not issecret(expires) and not issecret(duration) and type(duration) == "number" and duration > 0 then
    regen.expires = expires
    regen.tapBar:SetMinMaxValues(0, duration)
  else
    local ok, timer = pcall(C_UnitAuras.GetAuraDuration, "player", aura.auraInstanceID)
    if ok and timer and regen.tapBar.SetTimerDuration and pcall(regen.tapBar.SetTimerDuration, regen.tapBar, timer,
        Enum.StatusBarInterpolation.Immediate, Enum.StatusBarTimerDirection.RemainingTime) then
      regen.timer = timer
    else -- no timing to show: a full bar, and just the name above it
      regen.tapBar:SetMinMaxValues(0, 1)
      regen.tapBar:SetValue(1)
    end
  end

  -- Mana bar and percent
  local mana, max = UnitPower("player", MANA), UnitPowerMax("player", MANA)
  regen.manaBar:SetMinMaxValues(0, max)
  regen.manaBar:SetValue(mana)
  if not issecret(mana) and not issecret(max) and max > 0 then
    regen.manaText:SetFormattedText("%.0f%% mana", mana / max * 100)
  elseif not (UnitPowerPercent and CurveConstants and pcall(function()
      regen.manaText:SetFormattedText("%.0f%% mana", UnitPowerPercent("player", MANA, false, CurveConstants.ScaleTo100))
    end)) then
    regen.manaText:SetText("Mana")
  end

  RegenTick()
  regen.frame:Show()
end

local function Refresh()
  if not target then return end
  ScanPlates()
  Layout()
  Update()
  LayoutRegen()
  UpdateRegen()
end

------------------------------------------------------------------------------------------------
-- Settings panel (Esc > Options > AddOns > DeathMark)
------------------------------------------------------------------------------------------------
local function RegisterSettings()
  if not (Settings and Settings.RegisterVerticalLayoutCategory) then return end
  local category = Settings.RegisterVerticalLayoutCategory("DeathMark")

  local function Add(key, name)
    local setting = Settings.RegisterAddOnSetting(category, "DeathMark_" .. key, key, DeathMarkDB,
      type(DEFAULTS[key]), name, DEFAULTS[key])
    setting:SetValueChangedCallback(Refresh)
    return setting
  end
  local function Slider(key, name, min, max, step, tooltip)
    if not (Settings.CreateSlider and Settings.CreateSliderOptions) then return end
    local options = Settings.CreateSliderOptions(min, max, step)
    if MinimalSliderWithSteppersMixin then
      options:SetLabelFormatter(MinimalSliderWithSteppersMixin.Label.Right)
    end
    Settings.CreateSlider(category, Add(key, name), options, tooltip)
  end

  Settings.CreateDropdown(category, Add("position", "Position"), function()
    local c = Settings.CreateControlTextContainer()
    c:Add("portrait", "Over the target's portrait")
    c:Add("above", "Above the target frame")
    return c:GetData()
  end, "Where the mark appears on the target frame.")
  Slider("size", "Icon size", 24, 96, 4, "Size of the mark on the target frame.")
  Settings.CreateCheckbox(category, Add("nameplates", "Show on nameplates"),
    "Also show the marks on enemy nameplates, for every enemy whose nameplate is visible.")
  Settings.CreateDropdown(category, Add("platePosition", "Nameplate position"), function()
    local c = Settings.CreateControlTextContainer()
    c:Add("left", "Left of the health bar")
    c:Add("right", "Right of the health bar")
    c:Add("above", "Above the nameplate")
    return c:GetData()
  end, "Where the mark appears on a nameplate.")
  Slider("plateSize", "Nameplate icon size", 12, 64, 2, "Size of the mark on nameplates.")
  Settings.CreateCheckbox(category, Add("pulse", "Pulse"), "Make the mark pulse.")
  Settings.CreateCheckbox(category, Add("low", "Red mark under 20% health"),
    "Also show the mark, tinted red, when the target is under 20% health and has less than double the "
      .. "spell's damage left.")
  Settings.CreateCheckbox(category, Add("gray", "Gray out when not castable"),
    "Gray the mark out while Shadow Word: Death is on cooldown, unusable (e.g. no mana) or out of range.")
  Settings.CreateDropdown(category, Add("use", "Tooltip damage to use"), function()
    local c = Settings.CreateControlTextContainer()
    c:Add("low", "Lowest (safest)")
    c:Add("avg", "Average")
    c:Add("high", "Highest")
    return c:GetData()
  end, "When the tooltip gives a damage range, which value the target's health has to be under.")
  Settings.CreateCheckbox(category, Add("spellPower", "Add spell power"),
    "Add your shadow spell power (general spell power plus shadow-only bonuses) to the tooltip damage.")
  Slider("percent", "Damage adjustment (%)", 50, 150, 5,
    "Scales the damage (tooltip plus spell power) before comparing. Lower it to play safe against resists, "
      .. "raise it if you have damage bonuses the tooltip doesn't show.")
  Settings.CreateCheckbox(category, Add("regen", "Spirit Tap mana reminder"),
    "While Spirit Tap is active and you are out of combat, show its remaining time and your mana as two bars "
      .. "near the top of the screen.")

  Settings.RegisterAddOnCategory(category)
end

------------------------------------------------------------------------------------------------
-- Slash command
------------------------------------------------------------------------------------------------
local function Slash(msg)
  local cmd = (msg or ""):lower():match("^%s*(%S*)")
  if cmd == "test" then
    testUntil = GetTime() + TEST_TIME
    Update()
    UpdateRegen()
    Say("showing the normal mark, then the red one, for " .. TEST_TIME / 2
      .. " seconds each on the target frame (you need a target) and on visible "
      .. "nameplates, and the Spirit Tap bars.")
    return
  end
  FindSpell()
  ReadDamage()
  if not known then
    Say("Shadow Word: Death isn't in your spellbook, so nothing is shown.")
    return
  end
  if not cdb.low then
    Say("couldn't read a damage number from the tooltip yet (spell " .. spellID .. ").")
  else
    local range = cdb.low == cdb.high and tostring(cdb.low) or (cdb.low .. " to " .. cdb.high)
    Say(("tooltip damage %s + %d spell power; marking targets at or below %d health (spell %d)."):format(range,
      SpellPower(), Threshold(), spellID))
    if db.low then
      print(("  Red mark: under %d%% health and at or below %d health."):format(LOW_HEALTH * 100,
        Threshold() * LOW_MULT))
    end
  end
  if lastText then print("  Tooltip: " .. lastText) end
  print("  /deathmark test - show the mark for a few seconds")
end

------------------------------------------------------------------------------------------------
-- Events
------------------------------------------------------------------------------------------------
local ev = CreateFrame("Frame")
ev:RegisterEvent("ADDON_LOADED")
ev:SetScript("OnEvent", function(self, event, arg1)
  if event == "ADDON_LOADED" then
    if arg1 ~= ADDON then return end
    DeathMarkDB = DeathMarkDB or {}
    DeathMarkCharDB = DeathMarkCharDB or {}
    db, cdb = DeathMarkDB, DeathMarkCharDB
    for k, v in pairs(DEFAULTS) do if db[k] == nil then db[k] = v end end

    Build()
    BuildRegen()
    RegisterSettings()
    SLASH_DEATHMARK1 = "/deathmark"
    SlashCmdList.DEATHMARK = Slash

    for _, e in ipairs({ "PLAYER_ENTERING_WORLD", "SPELLS_CHANGED", "PLAYER_TARGET_CHANGED", "UNIT_HEALTH",
        "UNIT_MAXHEALTH", "PLAYER_REGEN_ENABLED", "SPELL_UPDATE_COOLDOWN", "SPELL_UPDATE_USABLE",
        "PLAYER_REGEN_DISABLED", "UNIT_AURA", "UNIT_POWER_UPDATE", "UNIT_MAXPOWER", "DISPLAY_SIZE_CHANGED",
        "UI_SCALE_CHANGED", "NAME_PLATE_UNIT_ADDED", "NAME_PLATE_UNIT_REMOVED" }) do
      self:RegisterEvent(e)
    end
    -- The tooltip number moves with gear, buffs and talents; just re-read it regularly. Unreadable (secret)
    -- reads are ignored, so in combat the last good value stays in use. Also a safety net for missed events,
    -- and how the mark notices a cooldown ending (there is no event for that).
    C_Timer.NewTicker(0.25, function()
      ReadDamage()
      Update()
      UpdateRegen()
    end)
    inCombat = InCombatLockdown() and true or false
    FindSpell()
    Refresh()
    return
  end
  if event == "UNIT_HEALTH" or event == "UNIT_MAXHEALTH" then
    if arg1 == "target" then UpdateDisplay(target) end
    if unitDisplays[arg1] then UpdateDisplay(unitDisplays[arg1]) end
  elseif event == "NAME_PLATE_UNIT_ADDED" then
    AttachPlate(arg1)
  elseif event == "NAME_PLATE_UNIT_REMOVED" then
    DetachPlate(arg1)
  elseif event == "UNIT_AURA" or event == "UNIT_POWER_UPDATE" or event == "UNIT_MAXPOWER" then
    if arg1 == "player" then UpdateRegen() end
  elseif event == "PLAYER_REGEN_DISABLED" then
    inCombat = true
    UpdateRegen()
  elseif event == "PLAYER_TARGET_CHANGED" or event == "SPELL_UPDATE_COOLDOWN" or event == "SPELL_UPDATE_USABLE" then
    Update()
  else -- entering world, spellbook changes, leaving combat, screen size changes
    if event == "PLAYER_REGEN_ENABLED" then inCombat = false end
    FindSpell()
    ReadDamage()
    Refresh()
  end
end)

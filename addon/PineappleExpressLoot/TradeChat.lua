-- TradeChat.lua: tell the group what changed hands in a trade.
--   "Zoid traded [Sword], 2x [Potion] and 5g to Kalaena."
--   "Zoid enchanted [Cloak] for Kalaena: Greater Resistance."
-- Settings > General: when I'm master looter (the default), every trade, or never,
-- and enchants on their own. A tick box on the trade window decides for one trade.
local _, PEL = ...
PEL = PEL or (_G.PEL_TEST or {})
local U = PEL.Util

local X = {}
PEL.TradeChat = X

local ENCHANT_SLOT = 7      -- "will not be traded": where an item is put to be enchanted
local cur                   -- the open trade: { name, now, agreed, brokeAt, ticked }
local heard = {}            -- [player] = when their addon said it's announcing our trade

local function clock() return (GetTime and GetTime()) or time() end
local function get(key) return PEL.MyRolls.get(key) end
function X.gargulRuns() return PEL.Gargul and PEL.Gargul.installed() or false end

----------------------------------------------------------------------
-- What's in the window
----------------------------------------------------------------------
local function side(linkFn, infoFn, moneyFn)
  local out = { items = {}, gold = 0 }
  for i = 1, ENCHANT_SLOT do
    local link = linkFn and linkFn(i)
    if link and not U.hidden(link) then
      local info = infoFn and { infoFn(i) } or {}
      local n = info[3]
      if i < ENCHANT_SLOT then
        n = not U.hidden(n) and tonumber(n) or 1
        out.items[#out.items + 1] = { link = link, n = n }
      else
        -- the enchant's name comes after the quality; the exact place differs per side
        for k = 5, 7 do
          local v = info[k]
          if type(v) == "string" and not U.hidden(v) and v ~= "" then out.enchant = { link = link, text = v } break end
        end
      end
    end
  end
  local gold = moneyFn and moneyFn()
  if not U.hidden(gold) then out.gold = tonumber(gold) or 0 end
  return out
end

function X.read()
  return { mine = side(GetTradePlayerItemLink, GetTradePlayerItemInfo, GetPlayerTradeMoney),
           theirs = side(GetTradeTargetItemLink, GetTradeTargetItemInfo, GetTargetTradeMoney) }
end

-- The window is emptied around the moment a trade goes through, so what both
-- sides agreed to is kept until something changes for good.
local AGREED_FOR = 3
local function deal()
  if not cur then return nil end
  if cur.agreed and (not cur.brokeAt or clock() - cur.brokeAt < AGREED_FOR) then return cur.agreed end
  return cur.now
end

----------------------------------------------------------------------
-- Text
----------------------------------------------------------------------
function X.money(copper)
  local g, s, c = math.floor(copper / 10000), math.floor(copper / 100) % 100, copper % 100
  local t = {}
  if g > 0 then t[#t + 1] = g .. "g" end
  if s > 0 then t[#t + 1] = s .. "s" end
  if c > 0 then t[#t + 1] = c .. "c" end
  return table.concat(t, " ")
end

-- One side's lines, split so each fits in a chat message (item links are long).
local function sideLines(out, from, to, s)
  local parts = {}
  for _, it in ipairs(s.items) do parts[#parts + 1] = (it.n > 1 and (it.n .. "x ") or "") .. it.link end
  if s.gold > 0 then parts[#parts + 1] = X.money(s.gold) end
  local i = 1
  while i <= #parts do
    local head, tail = from .. " traded ", " to " .. to .. "."
    local room = 250 - #head - #tail
    local take = { parts[i] }
    local len = #parts[i]
    i = i + 1
    while parts[i] and len + #parts[i] + 5 <= room do
      take[#take + 1] = parts[i]
      len = len + #parts[i] + 5
      i = i + 1
    end
    local last = #take > 1 and table.remove(take) or nil
    out[#out + 1] = head .. table.concat(take, ", ") .. (last and (" and " .. last) or "") .. tail
  end
end

function X.lines(d, me, them)
  local out = {}
  sideLines(out, me, them, d.mine)
  sideLines(out, them, me, d.theirs)
  -- the item in the last slot belongs to whoever gets the enchant
  if d.theirs.enchant then out[#out + 1] = me .. " enchanted " .. d.theirs.enchant.link .. " for " .. them .. ": " .. d.theirs.enchant.text .. "." end
  if d.mine.enchant then out[#out + 1] = them .. " enchanted " .. d.mine.enchant.link .. " for " .. me .. ": " .. d.mine.enchant.text .. "." end
  return out
end

----------------------------------------------------------------------
-- Say it or not
----------------------------------------------------------------------
function X.channel()
  if not (IsInGroup and IsInGroup()) then return nil end
  -- a battleground or dungeon finder group on its own
  if not IsInGroup(1) and IsInGroup(2) then return "INSTANCE_CHAT" end
  return (IsInRaid and IsInRaid()) and "RAID" or "PARTY"
end

-- By the settings, for this deal. Gargul announces trades itself, so with it
-- running ours stay quiet unless you tick the box.
function X.auto(d)
  if not X.channel() or X.gargulRuns() then return false end
  local mode = get("tradeSay")
  if mode == "always" then return true end
  if mode == "ml" and PEL:RealMasterLooter() then return true end
  return (get("tradeSayEnchants") and d and (d.mine.enchant or d.theirs.enchant)) and true or false
end

function X.should()
  if not cur then return false end
  if cur.ticked ~= nil then return cur.ticked end
  return X.auto(deal())
end

local function post(list, channel)
  for _, l in ipairs(list) do
    if channel and SendChatMessage then SendChatMessage(l, channel) else PEL:Print(l) end
  end
end

-- The trade went through.
function X.done()
  local t, d = cur, deal()
  if not t or t.finished or not d then return end
  t.finished = true
  if not X.should() then return end
  local me, ch = U.stripRealm(PEL:Me() or (UnitName and UnitName("player")) or "?"), X.channel()
  local list = X.lines(d, me, U.stripRealm(t.name))
  if #list == 0 then return end
  local function go()
    if clock() - (heard[U.fullKey(t.name)] or -100) < 5 then return end   -- they said it
    if ch and PEL.Roll and PEL.Roll.send then PEL.Roll.send("X;" .. U.fullKey(t.name)) end
    post(list, ch)
  end
  -- both of us may run this: one goes first, the other waits to hear about it
  if ch and C_Timer and C_Timer.After and U.fullKey(me) > U.fullKey(t.name) then C_Timer.After(1.5, go) else go() end
end

-- "X;<who>": that player's addon is announcing its trade with <who>.
function X.onHeard(sender, who)
  if U.samePlayer(who or "", PEL:Me() or "") then heard[U.fullKey(sender)] = clock() end
end

----------------------------------------------------------------------
-- The tick box on the trade window
----------------------------------------------------------------------
local tick
function X.tickTo(on) if cur then cur.ticked = on and true or false end end
local function paintTick()
  if not tick and TradeFrame and CreateFrame then
    tick = CreateFrame("CheckButton", "PELAnnounceTrade", TradeFrame, "UICheckButtonTemplate")
    tick:SetSize(24, 24)
    tick:SetPoint("TOPLEFT", TradeFrame, "BOTTOMLEFT", 6, 0)
    tick.label = tick:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    tick.label:SetPoint("LEFT", tick, "RIGHT", 2, 0)
    tick.label:SetText("Announce this trade (PEL)")
    tick:SetScript("OnClick", function(self) X.tickTo(self:GetChecked()) end)
    X.tick = tick
  end
  if tick then tick:SetChecked(X.should()) end
end

----------------------------------------------------------------------
-- Events
----------------------------------------------------------------------
function X.onEvent(event, a1, a2)
  if event == "TRADE_SHOW" then
    local name = UnitName and UnitName("NPC")
    if not name or U.hidden(name) then cur = nil return end
    cur = { name = name, now = X.read() }
    paintTick()
    return
  end
  if not cur or cur.finished then return end
  if event == "TRADE_ACCEPT_UPDATE" then
    if tonumber(a1) == 1 and tonumber(a2) == 1 then
      cur.agreed, cur.brokeAt = X.read(), nil
    elseif cur.agreed and not cur.brokeAt then
      cur.brokeAt = clock()
    end
  else
    cur.now = X.read()
  end
  paintTick()
end

PEL:On("TRADE_DONE", function() X.done() end)

local f = CreateFrame("Frame")
for _, e in ipairs({ "TRADE_SHOW", "TRADE_ACCEPT_UPDATE", "TRADE_PLAYER_ITEM_CHANGED", "TRADE_TARGET_ITEM_CHANGED",
                     "TRADE_MONEY_CHANGED", "PLAYER_TRADE_MONEY" }) do pcall(f.RegisterEvent, f, e) end
f:SetScript("OnEvent", function(_, event, a1, a2)
  if not PEL.db then return end
  local ok, err = pcall(X.onEvent, event, a1, a2)
  if not ok then PEL:Print("trade announcement error: " .. tostring(err)) end
end)

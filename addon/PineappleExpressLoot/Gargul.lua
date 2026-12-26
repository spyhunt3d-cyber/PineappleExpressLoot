-- Gargul.lua: take part in a raid whose master looter runs the Gargul addon
-- (a pug, say) without having Gargul yourself.
--
-- This only listens. It reads the addon messages Gargul sends to the group and
-- shows rolls in our own popup; your click does a normal /roll, which Gargul
-- counts like anyone else's. It never sends anything as Gargul, and nothing it
-- hears goes into the guild's data (awards, +1s, reserves).
--
-- Written from scratch against the message format; no Gargul code is used or
-- included. The format: one table, packed with LibSerialize and LibDeflate and cut
-- into chat-sized pieces the way AceComm does.
local _, PEL = ...
PEL = PEL or (_G.PEL_TEST or {})
local U, Roll = PEL.Util, PEL.Roll

local G = {}
PEL.Gargul = G

local PREFIX = "GargulComm2"
-- message numbers (field "a"); everything else is ignored
local SOFTRES, ROLL_START, ROLL_STOP, AUCTION, MULTI_AUCTION, AWARDS, GROUP_LOOT = 3, 10, 11, 17, 20, 35, 39

local MAX_PARTS, MAX_BYTES, STALE = 600, 300000, 60

G.reserves = {}     -- [itemId] = { names } from the raid's own Softres list
G.awards = {}       -- [their id] = { item, name }, this session only
G.ranges = {}       -- [sender] = { hash, map } for bonus rolls

local function now() return (GetTime and GetTime()) or time() end
local function me() return (UnitName and UnitName("player")) or "" end

-- With Gargul itself running there's nothing to add.
function G.installed()
  local fn = (C_AddOns and C_AddOns.IsAddOnLoaded) or IsAddOnLoaded
  local ok, loaded = pcall(fn or function() end, "Gargul")
  return ok and loaded and true or false
end

function G.enabled()
  return (not PEL.MyRolls or PEL.MyRolls.get("gargulRolls")) and not G.installed()
end

----------------------------------------------------------------------
-- Pieces -> message
----------------------------------------------------------------------
local pieces = {}   -- [sender] = { t, bytes, ... }

-- Returns the whole text once it's complete. First byte: 1 first piece, 2 middle,
-- 3 last, 4 a short message that happens to start with one of those bytes.
function G.join(text, sender)
  local mark = text:byte(1)
  if not mark then return nil end
  if mark == 4 then return text:sub(2) end
  if mark > 9 then return text end
  local part = text:sub(2)
  if mark == 1 then
    pieces[sender] = { t = now(), bytes = #part, part }
    return nil
  end
  local p = pieces[sender]
  if not p or (mark ~= 2 and mark ~= 3) then return nil end
  p.bytes = p.bytes + #part
  if now() - p.t > STALE or #p >= MAX_PARTS or p.bytes > MAX_BYTES then pieces[sender] = nil return nil end
  p[#p + 1], p.t = part, now()
  if mark == 3 then
    pieces[sender] = nil
    return table.concat(p)
  end
end

function G.decode(text)
  local ok, msg = pcall(function()
    local deflate, serialize = LibStub("LibDeflate"), LibStub("LibSerialize")
    local packed = deflate:DecodeForWoWAddonChannel(text)
    local plain = packed and deflate:DecompressDeflate(packed)
    if not plain then return nil end
    local good, t = serialize:Deserialize(plain)
    return good and t or nil
  end)
  if ok and type(msg) == "table" and type(msg.a) == "number" then return msg end
end

----------------------------------------------------------------------
-- Rolls
----------------------------------------------------------------------
-- Their button names -> ours, so auto roll rules for main spec, off spec and
-- transmog work there too. Anything else gets an id of its own.
local KNOWN = { MS = "MS", MAINSPEC = "MS", MAIN = "MS", NEED = "MS", OS = "OS", OFFSPEC = "OS", OFF = "OS", GREED = "OS",
                TM = "TM", TMOG = "TM", XMOG = "TM", TRANSMOG = "TM" }

local function clean(s, max)
  if type(s) ~= "string" then return nil end
  s = s:gsub("|", ""):gsub("%c", " "):gsub("^%s+", ""):gsub("%s+$", "")
  if s == "" then return nil end
  return s:sub(1, max)
end

-- { { id, label, min, max } } from their button list: { name, min, max, order }.
function G.choices(list, bonus)
  local rows = {}
  local function add(label, lo, hi, order)
    label, lo, hi = clean(label, 14), tonumber(lo), tonumber(hi)
    if not (label and lo and hi) or lo < 1 or hi < lo or hi > 1000000 or lo % 1 ~= 0 or hi % 1 ~= 0 then return end
    rows[#rows + 1] = { label = label, min = lo, max = hi, order = tonumber(order) or 99, n = #rows }
  end
  if bonus then add(bonus.label, bonus.min, bonus.max, 0) end
  for _, b in pairs(type(list) == "table" and list or {}) do
    if type(b) == "table" and #rows < 8 then add(b[1], b[2], b[3], b[4]) end
  end
  table.sort(rows, function(a, b) if a.order ~= b.order then return a.order < b.order end return a.n < b.n end)
  local used = {}
  for i, r in ipairs(rows) do
    local id = KNOWN[(r.label:upper():gsub("[^%a]", ""))]
    if not id or used[id] then id = "G" .. i end
    used[id] = true
    r.id = id
  end
  return rows
end

-- My bonus range, when the raid uses them: { i = name, h = version, R = { [player] = "lo-hi" } }.
-- The list only comes along when it changed, so the last one is kept.
local function bonusFor(b, sender)
  if type(b) ~= "table" or not clean(b.i, 14) then return nil end
  local key = U.fullKey(sender)
  if type(b.R) == "table" then G.ranges[key] = { hash = b.h, map = b.R } end
  local known = G.ranges[key]
  if not known or known.hash ~= b.h then return nil, true end
  for name, r in pairs(known.map) do
    if type(name) == "string" and type(r) == "string" and U.samePlayer(name, me()) then
      local lo, hi = r:match("^(%d+)%-(%d+)$")
      if lo then return { label = b.i, min = lo, max = hi } end
    end
  end
end

local count = 0
function G.start(c, sender)
  if type(c) ~= "table" then return false end
  local itemId = tonumber(tostring(c.item or ""):match("item:(%d+)")) or tonumber(c.item)
  local secs = math.floor(tonumber(c.time) or 0)
  if not itemId or secs < 1 or secs > 600 then return false end
  local cur = Roll.incoming
  -- a roll of our own is up: that one stays
  if cur and not cur.foreign and now() - cur.startedAt < cur.seconds then return false end
  local bonus, unknown = bonusFor(c.b, sender)
  local choices = G.choices(c.SupportedRolls, bonus)
  if #choices == 0 then choices = { { id = "MS", label = "Roll", min = 1, max = 100 } } end
  count = count + 1
  local inc = { id = "gargul" .. count, itemId = itemId, seconds = secs, startedAt = now(), foreign = "Gargul",
                interest = {}, rolls = {}, worn = {}, starter = sender, choices = choices, note = clean(c.note, 120) }
  -- the same item again while it's still up: only the clock starts over
  if cur and cur.foreign and cur.itemId == itemId and U.samePlayer(cur.starter, sender) then
    inc.rolls, inc.rolled, inc.rolledKind, inc.chosen = cur.rolls, cur.rolled, cur.rolledKind, cur.rolled and cur.chosen or nil
  end
  Roll.incoming = inc
  if unknown then PEL:Print("This raid also uses " .. clean(c.b.i, 14) .. " rolls. Your range for those isn't known here, so ask the master looter.") end
  if PEL.MyRolls then PEL.MyRolls.onStart(inc) end
  PEL:Fire("ROLL_POPUP")
  return true
end

function G.stop(sender)
  local inc = Roll.incoming
  if not (inc and inc.foreign and U.samePlayer(inc.starter, sender)) then return false end
  Roll.incoming = nil
  PEL:Fire("ROLL_POPUP")
  return true
end

----------------------------------------------------------------------
-- Awards and reserves
----------------------------------------------------------------------
-- { { op = 1 new, 2 changed, 3 removed, Award = { checksum, itemLink, awardedTo, timestamp } } }
function G.award(list)
  if type(list) ~= "table" then return end
  for _, m in ipairs(list) do
    if type(m) == "table" then
      local a = m.Award
      if m.op == 3 then
        if m.checksum ~= nil then G.awards[m.checksum] = nil end
      elseif type(a) == "table" and a.checksum ~= nil and type(a.awardedTo) == "string" then
        local id = tonumber(tostring(a.itemLink or ""):match("item:(%d+)"))
        if id then
          G.awards[a.checksum] = { item = id, name = U.stripRealm(a.awardedTo) }
          -- not for an old award that's only being passed around again
          local fresh = math.abs(time() - (tonumber(a.timestamp) or 0)) < 900
          if m.op == 1 and fresh and U.samePlayer(a.awardedTo, me()) then Roll.toast(id, "gargul" .. tostring(a.checksum)) end
        end
      end
    end
  end
  PEL:Fire("ROLL_LIST")
end

function G.wonBy(itemId)
  local out = {}
  for _, a in pairs(G.awards) do if a.item == itemId then out[#out + 1] = a.name end end
  table.sort(out)
  return out
end

-- The raid's Softres export, the same string you'd paste into Import. Kept apart
-- from the guild's reserves, and only until you leave the group.
function G.softres(text)
  if type(text) ~= "string" or #text > MAX_BYTES then return false end
  local ok, doc = pcall(PEL.Softres.decode, text)
  if not ok or not doc then return false end
  local out, players = {}, 0
  for name, ids in pairs((PEL.Softres.reserves(doc))) do
    players = players + 1
    local seen = {}
    for _, id in ipairs(ids) do
      if not seen[id] then
        seen[id] = true
        out[id] = out[id] or {}
        table.insert(out[id], name)
      end
    end
  end
  for _, names in pairs(out) do table.sort(names) end
  G.reserves = out
  PEL:Print("Got this raid's soft reserves (" .. players .. " players). Roll windows show who reserved an item.")
  PEL:Fire("ROLL_LIST")
  return true
end

function G.reservedBy(itemId) return G.reserves[itemId] or {} end
function G.iReserved(itemId)
  for _, n in ipairs(G.reservedBy(itemId)) do if U.samePlayer(n, me()) then return true end end
  return false
end

function G.forget()
  G.reserves, G.awards, G.ranges, G.told, pieces = {}, {}, {}, {}, {}
  if Roll.incoming and Roll.incoming.foreign then Roll.incoming = nil PEL:Fire("ROLL_POPUP") end
end

----------------------------------------------------------------------
-- What can't be done without Gargul: say so once
----------------------------------------------------------------------
G.told = {}
local function tellOnce(key, text)
  if G.told[key] then return end
  G.told[key] = true
  PEL:Print(text)
end

----------------------------------------------------------------------
-- Messages
----------------------------------------------------------------------
function G:OnMessage(text, sender)
  if U.hidden(text, sender) or type(text) ~= "string" or not sender then return end
  if not G.enabled() or not (IsInGroup and IsInGroup()) or U.samePlayer(sender, me()) then return end
  -- only from the leader, an assistant or the master looter; checked before unpacking
  if not Roll.isAuthorizedSender(sender) then return end
  local whole = G.join(text, U.fullKey(sender))
  local msg = whole and G.decode(whole)
  if not msg then return end
  -- "r": meant for one player
  if msg.r and not U.samePlayer(tostring(msg.r), me()) then return end
  local a, c = msg.a, msg.b
  if a == ROLL_START then G.start(c, sender)
  elseif a == ROLL_STOP then G.stop(sender)
  elseif a == AWARDS then G.award(c)
  elseif a == SOFTRES then G.softres(c)
  elseif a == AUCTION then
    local id = type(c) == "table" and tonumber(tostring(c.item or ""):match("item:(%d+)"))
    if id then
      local info = Roll.info(id)
      local bid = tonumber(c.minimumBid)
      PEL:Print("Gold auction: " .. (info.link or info.name or ("item " .. id)) .. (bid and (", from " .. bid .. "g") or "") .. ". Bid by typing the amount in raid chat.")
    end
  elseif a == MULTI_AUCTION then
    tellOnce("multi", "This raid started a Gargul gold auction for several items at once. That one needs the Gargul addon itself.")
  elseif a == GROUP_LOOT then
    tellOnce("gml", "This raid wants to use Gargul Master Loot, where the addon rolls for everyone. That needs the Gargul addon itself.")
  end
end

local reg = (C_ChatInfo and C_ChatInfo.RegisterAddonMessagePrefix) or RegisterAddonMessagePrefix
if reg then pcall(reg, PREFIX) end
local f = CreateFrame("Frame")
f:RegisterEvent("CHAT_MSG_ADDON")
f:RegisterEvent("GROUP_ROSTER_UPDATE")
f:SetScript("OnEvent", function(_, event, prefix, text, _, sender)
  if not PEL.db then return end
  if event == "GROUP_ROSTER_UPDATE" then
    if not (IsInGroup and IsInGroup()) and (next(G.reserves) or next(G.awards) or next(G.told)) then G.forget() end
  elseif not U.hidden(prefix) and prefix == PREFIX then
    G:OnMessage(text, sender)
  end
end)

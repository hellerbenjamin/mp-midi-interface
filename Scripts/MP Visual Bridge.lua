-- MP Visual Bridge
-- Publishes the focused plugin / its track / meters / transport for the
-- MP Visual web page (reaper_www_root/mpvis.html) via REAPER ExtState.
-- Run once from Actions > Load ReaScript; it keeps running in the background.
-- Run it again (or terminate it from the "already running" dialog) to stop.

local SECTION    = "MPVIS3"  -- bump when the data format changes; old copies then go unread
local MP_DIR     = os.getenv("HOME") .. "/Library/Application Support/MP/Host"
local LINK_DIR   = MP_DIR .. "/Link Presets"
local PER_PAGE   = 32      -- encoder slots per page in MP's screen layout (ring of 8+8+8+8)
local MAX_AUTO   = 128     -- params shown for plugins with no link preset
local STATE_HZ   = 25
local MAX_TRACKS = 64

----------------------------------------------------------------------------
-- tiny JSON writer (no backslashes emitted, so REAPER's web escaping is moot)
----------------------------------------------------------------------------
local function js(x)
  x = tostring(x or "")
  x = x:gsub("[%c]", " "):gsub("\\", "/"):gsub('"', "'")
  return '"' .. x .. '"'
end
local function jn(x, fmt)
  x = tonumber(x) or 0
  if x ~= x or x == math.huge or x == -math.huge then x = 0 end
  return string.format(fmt or "%.4f", x)
end
local function jb(x) return x and "true" or "false" end

local function unxml(s)
  return (s:gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&quot;", "'"):gsub("&apos;", "'"):gsub("&amp;", "&"))
end

local function hexColour(argb)
  -- MP stores colours as "aarrggbb"; "0" means none
  if not argb or #argb < 8 then return "" end
  return "#" .. argb:sub(3, 8)
end

local function norm(s) return (s or ""):lower():gsub("[^%w]", "") end

----------------------------------------------------------------------------
-- MP link preset index (Link Presets/<Vendor>/<Kind>/<Vendor> - <Product>.mphlink)
----------------------------------------------------------------------------
local linkIndex = {}

local function scanDir(dir)
  local i = 0
  while true do
    local f = reaper.EnumerateFiles(dir, i)
    if not f then break end
    local base = f:match("^(.*)%.mphlink$")
    if base then
      local vendor, product = base:match("^(.-)%s+%-%s+(.+)$")
      if not vendor then vendor, product = "", base end
      linkIndex[#linkIndex + 1] = {
        path = dir .. "/" .. f, name = base,
        nvendor = norm(vendor), nproduct = norm(product),
      }
    end
    i = i + 1
  end
  i = 0
  while true do
    local d = reaper.EnumerateSubdirectories(dir, i)
    if not d then break end
    scanDir(dir .. "/" .. d)
    i = i + 1
  end
end

-- "VST3: UADx API Vision Channel Strip (Universal Audio (UADx))"
--   -> product "apivisionchannelstrip", vendor "universalaudiouadx"
local function splitFxName(raw)
  local s = raw:gsub("^%w+i?:%s*", "")
  local product, vendor = s:match("^(.-)%s*%((.*)%)%s*$")
  if not product or product == "" then product, vendor = s, "" end
  local np = norm(product)
  np = np:gsub("^uadx", ""):gsub("^uad", "")
  return np, norm(vendor), norm(s)
end

local function findLink(fxRaw)
  local np, nv, nall = splitFxName(fxRaw)
  if np == "" then return nil end
  local best, bestScore = nil, 0
  for _, e in ipairs(linkIndex) do
    local score = 0
    if e.nproduct == np then
      score = 1000
    elseif #e.nproduct >= 4 and #np - #e.nproduct >= 4 and np:sub(1, #e.nproduct) == e.nproduct then
      -- e.g. "api2500buscompressor" -> "api2500"; a short tail ("massivex") isn't a match
      score = 500 + #e.nproduct
    end
    if score > 0 and e.nvendor ~= "" and (nv:find(e.nvendor, 1, true) or nall:find(e.nvendor, 1, true)) then
      score = score + 100
    end
    if score > bestScore then best, bestScore = e, score end
  end
  return best
end

local function readLinkEncoders(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local raw = f:read("a")
  f:close()
  local list = {}
  for attrs in raw:gmatch("<encoder%s(.-)/>") do
    local a = {}
    for k, v in attrs:gmatch('([%w_%-]+)="([^"]*)"') do a[k] = v end
    local p = tonumber(a.parameter) or -1
    local label = unxml(a.label or "")
    if p < 0 or label == "No parameter" then label, p = "", -1 end
    list[#list + 1] = { label = label, param = p, colour = hexColour(a.backgroundColour) }
  end
  return list
end

----------------------------------------------------------------------------
-- Learned knob maps. MP decides per plugin which parameter each knob drives
-- (it skips some parameters, differently per plugin), and that map never
-- reaches disk. So we watch: when the page reports a knob turn and REAPER
-- reports a parameter change on the target plugin at the same moment, that
-- knob drives that parameter. Saved per plugin, one line each:
--   <plugin name> TAB <0-based knob index across pages> TAB <param>
----------------------------------------------------------------------------
local LEARN_FILE = reaper.GetResourcePath() .. "/Scripts/MP Visual learned.txt"
local LEARN_WINDOW = 0.35   -- seconds between knob event and param change
local learned = {}          -- learned[plugin][idx] = param

local function loadLearned()
  local f = io.open(LEARN_FILE, "r")
  if not f then return end
  for line in f:lines() do
    local name, idx, p = line:match("^(.-)\t(%d+)\t(%d+)$")
    if name then
      learned[name] = learned[name] or {}
      learned[name][tonumber(idx)] = tonumber(p)
    end
  end
  f:close()
end

local function saveLearned()
  local f = io.open(LEARN_FILE, "w")
  if not f then return end
  local names = {}
  for name in pairs(learned) do names[#names + 1] = name end
  table.sort(names)
  for _, name in ipairs(names) do
    local idxs = {}
    for idx in pairs(learned[name]) do idxs[#idxs + 1] = idx end
    table.sort(idxs)
    for _, idx in ipairs(idxs) do
      f:write(name, "\t", idx, "\t", learned[name][idx], "\n")
    end
  end
  f:close()
end

----------------------------------------------------------------------------
-- REAPER helpers
----------------------------------------------------------------------------
local function trackColour(tr)
  local c = reaper.GetTrackColor(tr)
  if not c or c == 0 then return "" end
  local r, g, b = reaper.ColorFromNative(c)
  return string.format("#%02x%02x%02x", r, g, b)
end

local function trackName(tr)
  local idx = math.floor(reaper.GetMediaTrackInfo_Value(tr, "IP_TRACKNUMBER"))
  if idx == -1 then return "MASTER", idx end
  local _, nm = reaper.GetTrackName(tr)
  if (nm or "") == "" then nm = "Track " .. idx end
  return nm, idx
end

local function fxName(tr, fx)
  local _, nm = reaper.TrackFX_GetFXName(tr, fx, "")
  return nm or ""
end

-- original plugin name, even if the user renamed the FX in the chain
local function fxOrigName(tr, fx)
  if reaper.TrackFX_GetNamedConfigParm then
    local ok, nm = reaper.TrackFX_GetNamedConfigParm(tr, fx, "fx_name")
    if ok and nm ~= "" then return nm end
  end
  return fxName(tr, fx)
end

local function trackFromNumber(tn)
  if tn == 0 then return reaper.GetMasterTrack(0) end
  return reaper.GetTrack(0, tn - 1)
end

local function validTrack(tr)
  return tr and reaper.ValidatePtr2(0, tr, "MediaTrack*")
end

local function peak(tr, ch) return reaper.Track_GetPeakInfo(tr, ch) or 0 end

----------------------------------------------------------------------------
-- Target plugin: focused FX window -> previous target (until selection
-- changes) -> first FX on the selected track
----------------------------------------------------------------------------
local target      -- { tr, fx, guid }
local lastSelGuid

local function locateGuid(tr, guid)
  for i = 0, reaper.TrackFX_GetCount(tr) - 1 do
    if reaper.TrackFX_GetFXGUID(tr, i) == guid then return i end
  end
end

-- When you select a different track, a plugin window that is merely still open
-- elsewhere stops winning until you focus a plugin again.
local lastFocusKey, ignoreFocusKey

local function resolveTarget(sel)
  local selGuid = sel and reaper.GetTrackGUID(sel)

  local rv, tn, _, fx = (reaper.GetFocusedFX2 or reaper.GetFocusedFX)()
  local focusKey = (rv and (rv & 1) == 1 and fx and fx >= 0) and (tn .. ":" .. fx) or nil
  if selGuid ~= lastSelGuid and focusKey == lastFocusKey then
    ignoreFocusKey = focusKey
  elseif focusKey ~= ignoreFocusKey then
    ignoreFocusKey = nil
  end
  lastFocusKey = focusKey

  if focusKey and focusKey ~= ignoreFocusKey then
    local tr = trackFromNumber(tn)
    if validTrack(tr) then
      target = { tr = tr, fx = fx, guid = reaper.TrackFX_GetFXGUID(tr, fx) }
      lastSelGuid = selGuid
      return target
    end
  end

  if target and selGuid == lastSelGuid and validTrack(target.tr) then
    if reaper.TrackFX_GetFXGUID(target.tr, target.fx) ~= target.guid then
      target.fx = locateGuid(target.tr, target.guid)
    end
    if target.fx then return target end
  end

  lastSelGuid = selGuid
  target = nil
  if sel and reaper.TrackFX_GetCount(sel) > 0 then
    target = { tr = sel, fx = 0, guid = reaper.TrackFX_GetFXGUID(sel, 0) }
  end
  return target
end

----------------------------------------------------------------------------
-- Encoder definitions for the current target
----------------------------------------------------------------------------
local defs = {}          -- { {label, param, colour}, ... }
local defsKey, defsRev = nil, 0
local page = 1

local function pluginKey(t)
  return (fxOrigName(t.tr, t.fx):gsub("[\t\r\n]", " "))
end

local function buildDefs(t, force)
  local key = t and (t.guid .. "|" .. fxOrigName(t.tr, t.fx)) or "none"
  if key == defsKey and not force then return end
  if key ~= defsKey then
    page = 1
    reaper.DeleteExtState(SECTION, "page", false)
  end
  defsKey = key

  local source, list = "none", {}
  if t then
    local orig = fxOrigName(t.tr, t.fx)
    local link = findLink(orig)
    list = link and readLinkEncoders(link.path)
    if list and #list > 0 then
      source = link.name
    else
      source, list = "auto", {}
      local np = math.min(reaper.TrackFX_GetNumParams(t.tr, t.fx), MAX_AUTO)
      for p = 0, np - 1 do
        local _, pn = reaper.TrackFX_GetParamName(t.tr, t.fx, p, "")
        list[#list + 1] = { label = pn, param = p, colour = "" }
      end
    end
  end
  -- learned knobs win: each learned knob shows the param MP really drives,
  -- and that param is removed from wherever the preset/auto list put it
  local nLearned = 0
  local lm = t and learned[pluginKey(t)]
  if lm then
    local taken = {}
    for _, p in pairs(lm) do taken[p] = true end
    for i, d in ipairs(list) do
      if taken[d.param] then list[i] = { label = "", param = -1, colour = "" } end
    end
    for idx, p in pairs(lm) do
      for i = #list + 1, idx do list[i] = { label = "", param = -1, colour = "" } end
      local _, pn = reaper.TrackFX_GetParamName(t.tr, t.fx, p, "")
      local old = list[idx + 1]
      list[idx + 1] = { label = pn, param = p, colour = old and old.colour or "" }
      nLearned = nLearned + 1
    end
  end
  defs = list

  -- drop trailing empty pages so the page count reflects what's mapped
  local last = 0
  for i, d in ipairs(defs) do if d.param >= 0 then last = i end end
  local count = math.max(PER_PAGE, math.ceil(last / PER_PAGE) * PER_PAGE)

  local e = {}
  for i = 1, math.min(count, #defs) do
    local d = defs[i]
    e[i] = "[" .. js(d.label) .. "," .. d.param .. "," .. js(d.colour) .. "]"
  end
  defsRev = defsRev + 1
  reaper.SetExtState(SECTION, "defs",
    '{"rev":' .. defsRev .. ',"perPage":' .. PER_PAGE .. ',"source":' .. js(source) ..
    ',"learned":' .. nLearned .. ',"enc":[' .. table.concat(e, ",") .. '],"btn":[]}', false)
end

----------------------------------------------------------------------------
-- Last touched parameter (for the big focus readout)
----------------------------------------------------------------------------
local touchKey, touchSeq = "", 0
local lastTouch = '{"seq":0}'
local touchEv    -- last param change: { tr, fx, p, t }
local knobEv     -- last knob turn reported by the page: { idx, t }
local candidate  -- pairing seen once, waiting for confirmation: { name, idx, p }

local function readKnob()
  local k = reaper.GetExtState(SECTION, "knob")
  if k == "" then return end
  reaper.DeleteExtState(SECTION, "knob", false)
  local idx = tonumber(k:match("^(%d+)"))
  if idx then knobEv = { idx = idx, t = reaper.time_precise() } end
end

-- pair a knob turn with a param change on the target plugin
local function tryLearn(t)
  if not (t and knobEv and touchEv) then return end
  if math.abs(knobEv.t - touchEv.t) > LEARN_WINDOW then return end
  local idx, p = knobEv.idx, touchEv.p
  if touchEv.tr ~= t.tr or touchEv.fx ~= t.fx then knobEv, touchEv = nil, nil; return end
  knobEv, touchEv = nil, nil
  local name = pluginKey(t)
  local lm = learned[name] or {}
  if lm[idx] == p then candidate = nil; return end
  -- need the same pairing twice in a row, so a leftover change from the
  -- previous knob can't be pinned on the next one
  if not (candidate and candidate.name == name and candidate.idx == idx and candidate.p == p) then
    candidate = { name = name, idx = idx, p = p }
    return
  end
  candidate = nil
  for i, q in pairs(lm) do if q == p then lm[i] = nil end end
  lm[idx] = p
  learned[name] = lm
  saveLearned()
  buildDefs(t, true)
end

local function updateTouch()
  local rv, tn, fx, p = reaper.GetLastTouchedFX()
  if not rv or (tn >> 16) ~= 0 then return end  -- ignore take FX
  local tr = trackFromNumber(tn & 0xFFFF)
  if not validTrack(tr) then return end
  local _, pname = reaper.TrackFX_GetParamName(tr, fx, p, "")
  local _, fval  = reaper.TrackFX_GetFormattedParamValue(tr, fx, p, "")
  local nv       = reaper.TrackFX_GetParamNormalized(tr, fx, p)
  local key = tn .. ":" .. fx .. ":" .. p .. ":" .. (fval or "") .. ":" .. jn(nv)
  if key ~= touchKey then
    if touchKey ~= "" then
      touchSeq = touchSeq + 1
      touchEv = { tr = tr, fx = fx, p = p, t = reaper.time_precise() }
    end
    touchKey = key
    lastTouch = '{"seq":' .. touchSeq .. ',"track":' .. js((trackName(tr))) ..
      ',"fx":' .. js(fxName(tr, fx)) .. ',"param":' .. p .. ',"name":' .. js(pname) ..
      ',"value":' .. js(fval) .. ',"norm":' .. jn(nv) .. '}'
  end
end

----------------------------------------------------------------------------
-- main publish
----------------------------------------------------------------------------
-- Commands from the web page (taps): "track_<0-based index>" or "fx_<track number>_<fx index>"
local function handleCommand()
  local c = reaper.GetExtState(SECTION, "cmd")
  if c == "" then return end
  reaper.DeleteExtState(SECTION, "cmd", false)

  if c == "forget" then
    if target then
      learned[pluginKey(target)] = nil
      saveLearned()
      buildDefs(target, true)
    end
    return
  end

  local idx = c:match("^track_(%d+)$")
  if idx then
    local tr = reaper.GetTrack(0, tonumber(idx))
    if tr then
      reaper.SetOnlyTrackSelected(tr)
      reaper.Main_OnCommand(40913, 0)  -- scroll selected track into view
    end
    return
  end

  -- fader moves from the mini mixer: "vol_<0-based index>_<0..1000 slider pos>" or "_u" for 0 dB
  local vi, vp = c:match("^vol_(%d+)_(%w+)$")
  if vi then
    local tr = reaper.GetTrack(0, tonumber(vi))
    if tr then
      local vol
      if vp == "u" then vol = 1
      else
        local pos = tonumber(vp) or 0
        vol = pos <= 0 and 0 or 10 ^ (reaper.SLIDER2DB(pos) / 20)
      end
      reaper.CSurf_OnVolumeChange(tr, vol, false)
    end
    return
  end

  local tn, fx = c:match("^fx_(%-?%d+)_(%d+)$")
  if tn then
    tn, fx = tonumber(tn), tonumber(fx)
    local tr = tn == -1 and reaper.GetMasterTrack(0) or reaper.GetTrack(0, tn - 1)
    if tr and fx < reaper.TrackFX_GetCount(tr) then
      reaper.TrackFX_Show(tr, fx, 3)    -- open/raise its window so MP follows it too
      target = { tr = tr, fx = fx, guid = reaper.TrackFX_GetFXGUID(tr, fx) }
      local sel = reaper.GetSelectedTrack(0, 0) or reaper.GetLastTouchedTrack()
      lastSelGuid = sel and reaper.GetTrackGUID(sel)
      -- until the new window actually takes focus, don't let the old one win
      ignoreFocusKey = lastFocusKey
    end
  end
end

local function publish()
  handleCommand()
  readKnob()
  local sel = reaper.GetSelectedTrack(0, 0) or reaper.GetLastTouchedTrack()
  local t = resolveTarget(sel)
  buildDefs(t)

  local req = tonumber(reaper.GetExtState(SECTION, "page"))
  if req then
    page = math.max(1, math.floor(req))
    reaper.DeleteExtState(SECTION, "page", false)
  end

  local out = {}
  out[#out + 1] = '"defsRev":' .. defsRev
  out[#out + 1] = '"page":' .. page

  local ps = reaper.GetPlayState()
  local pos = (ps & 1 == 1 or ps & 4 == 4) and reaper.GetPlayPosition() or reaper.GetCursorPosition()
  out[#out + 1] = '"transport":{"play":' .. jb(ps & 1 == 1) .. ',"pause":' .. jb(ps & 2 == 2) ..
    ',"rec":' .. jb(ps & 4 == 4) .. ',"pos":' .. js(reaper.format_timestr_pos(pos, "", -1)) ..
    ',"bpm":' .. jn(reaper.Master_GetTempo(), "%.2f") .. '}'

  -- the header follows the plugin you're working on; otherwise the selected track
  local tr = t and t.tr or sel
  if tr then
    local name, idx = trackName(tr)
    local vol = reaper.GetMediaTrackInfo_Value(tr, "D_VOL")
    local db  = vol > 0 and 20 * math.log(vol, 10) or -150
    out[#out + 1] = '"track":{"idx":' .. idx .. ',"name":' .. js(name) ..
      ',"color":' .. js(trackColour(tr)) .. ',"db":' .. jn(db, "%.2f") ..
      ',"pan":' .. jn(reaper.GetMediaTrackInfo_Value(tr, "D_PAN"), "%.3f") ..
      ',"mute":' .. jb(reaper.GetMediaTrackInfo_Value(tr, "B_MUTE") > 0) ..
      ',"solo":' .. jb(reaper.GetMediaTrackInfo_Value(tr, "I_SOLO") > 0) ..
      ',"arm":' .. jb(reaper.GetMediaTrackInfo_Value(tr, "I_RECARM") > 0) ..
      ',"pl":' .. jn(peak(tr, 0)) .. ',"pr":' .. jn(peak(tr, 1)) .. '}'

    local fxs = {}
    for i = 0, reaper.TrackFX_GetCount(tr) - 1 do
      fxs[#fxs + 1] = '[' .. js(fxName(tr, i)) .. ',' .. jb(reaper.TrackFX_GetEnabled(tr, i)) .. ']'
    end
    out[#out + 1] = '"fxlist":[' .. table.concat(fxs, ",") .. ']'
  end

  local enc = {}
  if t then
    out[#out + 1] = '"fx":{"idx":' .. t.fx .. ',"name":' .. js(fxName(t.tr, t.fx)) .. '}'
    local np = reaper.TrackFX_GetNumParams(t.tr, t.fx)
    for slot = 0, PER_PAGE - 1 do
      local d = defs[(page - 1) * PER_PAGE + slot + 1]
      local p = d and d.param or -1
      if p >= 0 and p < np then
        local _, pn = reaper.TrackFX_GetParamName(t.tr, t.fx, p, "")
        local _, fv = reaper.TrackFX_GetFormattedParamValue(t.tr, t.fx, p, "")
        enc[#enc + 1] = '[' .. jn(reaper.TrackFX_GetParamNormalized(t.tr, t.fx, p)) .. ',' .. js(fv) .. ',' .. js(pn) .. ']'
      else
        enc[#enc + 1] = 'null'
      end
    end
  end
  out[#out + 1] = '"enc":[' .. table.concat(enc, ",") .. ']'

  -- mini mixer
  local trs = {}
  local curGuid = tr and reaper.GetTrackGUID(tr)
  local tGuid = t and reaper.GetTrackGUID(t.tr)
  for i = 0, math.min(reaper.CountTracks(0), MAX_TRACKS) - 1 do
    local x = reaper.GetTrack(0, i)
    -- this track's FX chain, like the FX slots in REAPER's mixer
    local xf = {}
    for k = 0, reaper.TrackFX_GetCount(x) - 1 do
      xf[#xf + 1] = '[' .. js(fxName(x, k)) .. ',' .. jb(reaper.TrackFX_GetEnabled(x, k)) .. ']'
    end
    local active = (tGuid and reaper.GetTrackGUID(x) == tGuid) and t.fx or -1
    local xv = reaper.GetMediaTrackInfo_Value(x, "D_VOL")
    local xdb = xv > 0 and 20 * math.log(xv, 10) or -150
    trs[#trs + 1] = '[' .. js((trackName(x))) .. ',' .. js(trackColour(x)) .. ',' ..
      jn(math.max(peak(x, 0), peak(x, 1))) .. ',' ..
      jb(reaper.GetMediaTrackInfo_Value(x, "B_MUTE") > 0) .. ',' ..
      jb(reaper.GetMediaTrackInfo_Value(x, "I_SOLO") > 0) .. ',' ..
      jb(reaper.GetTrackGUID(x) == curGuid) .. ',' ..
      '[' .. table.concat(xf, ",") .. '],' .. active .. ',' ..
      -- fader position on REAPER's own curve (0..1), then the volume in dB
      jn(reaper.DB2SLIDER(xdb) / 1000) .. ',' .. jn(xdb, "%.2f") .. ']'
  end
  out[#out + 1] = '"tracks":[' .. table.concat(trs, ",") .. ']'
  out[#out + 1] = '"unity":' .. jn(reaper.DB2SLIDER(0) / 1000)

  updateTouch()
  tryLearn(t)
  out[#out + 1] = '"touch":' .. lastTouch

  reaper.SetExtState(SECTION, "state", "{" .. table.concat(out, ",") .. "}", false)
end

-- Single instance: each launch claims ownership; an older instance that sees
-- a different owner stops itself, so re-running the script always replaces it.
local INSTANCE = tostring(reaper.time_precise()) .. tostring(math.random(1e9))
reaper.SetExtState(SECTION, "owner", INSTANCE, false)

local lastPub = -1
local function loop()
  if reaper.GetExtState(SECTION, "owner") ~= INSTANCE then return end
  local now = reaper.time_precise()
  if now - lastPub >= 1 / STATE_HZ then lastPub = now; publish() end
  reaper.defer(loop)
end

reaper.atexit(function()
  if reaper.GetExtState(SECTION, "owner") == INSTANCE then
    reaper.SetExtState(SECTION, "state", "", false)
  end
end)

scanDir(LINK_DIR)
loadLearned()
loop()

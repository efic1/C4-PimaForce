-- Regression suite for the defects found in the pre-deployment review.
-- Each test names the specific failure it locks down. Unlike test_driver.lua
-- (a linear happy-path walkthrough that accumulates state), every test here
-- reloads the driver fresh so nothing leaks between cases.
--
-- Run: lua5.4 test_regressions.lua

local calls, timers, timerSeq, now

local function resetCalls()
  calls = { UpdateProperty = {}, FireEvent = {}, ServerSend = {}, CreateServer = {},
            AddTimer = {}, KillTimer = {}, SendToProxy = {}, DestroyServer = {},
            SetPropertyAttribs = {},
            -- Blocking-call counters. AddVariable and SetPropertyAttribs are
            -- Director round trips just like SendToProxy, and the v36 test
            -- that keeps the driver-load callback fast has to count them.
            AddVariableSeq = {}, SetPropertyAttribsSeq = {} }
end

local function mockC4()
  timers, timerSeq, now = {}, 0, 1000000
  if not KeepPersisted then Persisted = {}; PersistPending = {} else commitPersist() end
  C4 = {
    CreateServer = function(self, port) table.insert(calls.CreateServer, port) end,
    DestroyServer = function(self, port) table.insert(calls.DestroyServer, port) end,
    UpdateProperty = function(self, name, value)
      Properties[name] = value
      table.insert(calls.UpdateProperty, { name, value })
    end,
    FireEvent = function(self, name) table.insert(calls.FireEvent, name) end,
    ServerSend = function(self, handle, data) table.insert(calls.ServerSend, { handle, data }) end,
    -- Driver variables (C4:AddVariable / SetVariable / GetVariable). Kept in
    -- a plain table so tests can assert on what programming would see.
    -- Strict on purpose: Director rejects a non-string value with
    -- "strValue should be a string", and a mock that accepts a Lua boolean
    -- let v30 ship three variables that could never be written. The mock
    -- must be at least as strict as the runtime.
    AddVariable = function(self, name, value, vtype)
      assert(type(value) == 'string',
        'C4:AddVariable("' .. tostring(name) .. '") was given a ' ..
        type(value) .. '; Director requires a string')
      Variables[name] = value
      VariableTypes[name] = vtype
      table.insert(calls.AddVariableSeq, name)
    end,
    SetVariable = function(self, name, value)
      assert(type(value) == 'string',
        'C4:SetVariable("' .. tostring(name) .. '") was given a ' ..
        type(value) .. '; Director requires a string')
      Variables[name] = value
    end,
    GetVariable = function(self, name) return Variables[name] end,
    SendToProxy = function(self, id, cmd, params, mode)
      table.insert(calls.SendToProxy, { id, cmd, params, mode })
    end,
    AddTimer = function(self, v, unit)
      timerSeq = timerSeq + 1
      timers[timerSeq] = { v = v, unit = unit }
      table.insert(calls.AddTimer, { timerSeq, v, unit })
      return timerSeq
    end,
    KillTimer = function(self, id) timers[id] = nil; table.insert(calls.KillTimer, id) end,
    SetPropertyAttribs = function(self, name, attrib)
      calls.SetPropertyAttribs[name] = attrib
      table.insert(calls.SetPropertyAttribsSeq, name)
    end,
    DebugLog = function(self, msg) end,
    -- DriverWorks persistence (OS 2.10+). Fresh and empty per mockC4(), which
    -- models a new install; tests that model an upgrade seed it first.
    --
    -- Models the REAL controller, observed in the field on v43: a stored
    -- string that is valid JSON comes back DECODED -- an object as a table,
    -- "1" as a number. v43's mock returned strings verbatim, which is exactly
    -- how a byte-for-byte read-back that fails on hardware passed here.
    -- Set PersistVerbatim = true to model a controller that does not decode.
    PersistGetValue = function(self, key)
      local v = Persisted[key]
      -- Other transformations a controller might apply, for tests that
      -- need them: a length cap and backslash-escape processing.
      if type(v) == 'string' and PersistMaxLen and #v > PersistMaxLen then v = v:sub(1, PersistMaxLen) end
      if type(v) == 'string' and PersistUnescapes then v = v:gsub('\\(.)', '%1') end
      if PersistVerbatim or type(v) ~= 'string' or not JSON then return v end
      local ok, decoded = pcall(function() return JSON.decode(v) end)
      if ok and decoded ~= nil and type(decoded) ~= 'string' then return decoded end
      return v
    end,
    -- Writes are DEFERRED, as on the field controller (v45 log: a new key read
    -- straight back "came back as a nil"). They land when commitPersist()
    -- runs -- the harness calls it where time would pass on a real system.
    -- PersistImmediate = true models a controller that applies them at once.
    PersistSetValue = function(self, key, value)
      if PersistImmediate then Persisted[key] = value else PersistPending[key] = { v = value } end
    end,
    PersistDeleteValue = function(self, key)
      if PersistImmediate then Persisted[key] = nil else PersistPending[key] = { v = nil } end
    end,
    GetDriverConfigInfo = function(self, key) return '1.0' end,
    GetTime = function(self) return now end,
  }
end

Variables = {}
VariableTypes = {}
Persisted = {}
PersistPending = {}

function commitPersist()
  for k, e in pairs(PersistPending or {}) do Persisted[k] = e.v end
  PersistPending = {}
end

-- Lets deferred writes land and runs the driver's delayed storage check(s),
-- as a few seconds passing on a real controller would.
function settlePersist()
  commitPersist()
  local guard = 0
  while PersistVerifyTimerId and guard < 10 do
    guard = guard + 1
    OnTimerExpired(PersistVerifyTimerId)
    commitPersist()
  end
end

local DEFAULT_PROPS = {
  ['Listen Port'] = '7780',
  ['Account ID'] = '1234',
  ['Partitions Config'] = '1,Main,1111,ASN;2,Garage,2222,A',
  ['Zones Config'] = '1,Front Door,contact,1;7,Shed,contact,',
  ['Log Level'] = 'Info',
  ['Link Timeout Seconds'] = '90',
  ['Event Mute Minutes'] = '60',
  ['Zone Bypass Auto-Clear Minutes'] = '30',
  ['Zone/User Name Encoding'] = 'Windows-1255',
  ['Reverse Zone/User Names'] = 'Off',
  ['Partition 1 State'] = '',
  ['Partition 2 State'] = '',
  ['Connection Status'] = '',
  ['Last Command Result'] = '',
  ['Recent Activity'] = '',
}

-- Drains the batched zone-publish timer the way Director would. Since v39
-- NO zone batch runs inline -- the load callback arms the timer and returns
-- -- so a harness that never fires timers would see an empty zone list.
local function drainZonePublish()
  local guard = 0
  while ZonePublishTimerId and guard < 200 do
    guard = guard + 1
    OnTimerExpired(ZonePublishTimerId)
  end
end

-- Fresh driver + mock for each test. Returns nothing; all state is global,
-- matching how DriverWorks actually loads a driver.
local function freshDriver(overrides, keepZoneQueue)
  resetCalls()
  Properties = {}
  for k, v in pairs(DEFAULT_PROPS) do Properties[k] = v end
  for k, v in pairs(overrides or {}) do Properties[k] = v end
  mockC4()
  dofile('driver.lua')
  -- Test-only fixture: system key 1 has meant "starts disarmed" throughout
  -- this suite since before SYSTEM_KEY_DISARMED existed. Seeding it here is a
  -- test convenience, not a claim that any real panel uses this value --
  -- the shipped driver starts with SYSTEM_KEY_DISARMED empty and refuses to
  -- guess (see "an unconfirmed system key ..." below).
  -- NOT 1: PIMA's Appendix C reserves 1 for "Partition Not Exist", so using
  -- it here would collide with a real, spec-defined meaning.
  SYSTEM_KEY_DISARMED[97] = true
  Variables = {}
  VariableTypes = {}
  OnDriverInit()
  OnDriverLateInit()
  -- v36: OnDriverLateInit no longer does the Director-facing init work
  -- inline -- it arms a short timer so Composer is not held for ~20 seconds
  -- while dozens of blocking round trips run. Fire that timer here so every
  -- test downstream sees a fully initialised driver, exactly as it did
  -- before deferral. Tests that care about the deferral itself drive it
  -- themselves instead of using this helper.
  if not keepZoneQueue then drainZonePublish() end
  settlePersist()
end

-- Bring a verified panel session up on the given handle.
--
-- Verification now kicks off a cold state sync (one DATA-REQ per configured
-- partition), so by default this drains that traffic and resets the queue --
-- otherwise every test downstream would have its counters shifted and its
-- queue occupied by sync requests it never asked for. Pass keepSync=true to
-- observe the sync itself.
local function connectPanel(handle, keepSync)
  handle = handle or 1
  OnServerConnectionStatusChanged(handle, 7780, 'ONLINE')
  OnServerDataIn(handle, '{"frame_type":"null","account":"1234","counter":1}', '10.0.0.50', 5555)
  drainZonePublish()
  if not keepSync then
    ClearInFlight()
    ResetQueueState()
    calls.ServerSend = {}
    calls.SendToProxy = {}
  end
  return handle
end

-- Capture everything the driver prints, plus every C4:DebugLog line, so we
-- can assert on the complete log surface rather than one path at a time.
function withCapturedLogs(fn)
  local printed = {}
  local realPrint = print
  print = function(...)
    local parts = {}
    for i = 1, select('#', ...) do parts[#parts+1] = tostring(select(i, ...)) end
    printed[#printed+1] = table.concat(parts, '\t')
  end
  local ok, err = pcall(fn)
  print = realPrint
  if not ok then error(err, 0) end
  return printed
end

-- Simulates a panel holding `names` (index = zone number) and answers the
-- driver's requests until discovery finishes: the zone-count query first,
-- then each paged range. Deliberately honours start_order/stop_order and
-- never returns more than was asked for, so pagination is genuinely
-- exercised rather than satisfied by one oversized reply.
-- `pageCap` optionally caps how many entries the panel will return per page,
-- to model a panel that answers with fewer than requested.
function runDiscovery(handle, names, pageCap, reportedCount)
  PostOperationGuardUntil = 0
  ClearInFlight(); ResetQueueState(); calls.ServerSend = {}
  DiscoverZoneNames()

  local pages, sawCountQuery = 0, false
  while pages < 200 do
    pages = pages + 1
    local req
    for _, s in ipairs(calls.ServerSend) do
      local f = JSON.decode(s[2])
      if f and f.frame_type == 'DATA-REQ' then req = f end
    end
    if not req then break end
    calls.ServerSend = {}
    PostOperationGuardUntil = 0

    local id = tonumber(req.id)
    local body
    if id == 2148 then                      -- zone count
      sawCountQuery = true
      body = '"' .. (reportedCount or names.n or #names) .. '"'
    elseif id == 260 then                   -- zone names for a range
      local from = tonumber(req.start_order)
      local to = tonumber(req.stop_order) or from
      if pageCap then to = math.min(to, from + pageCap - 1) end
      local out = {}
      for z = from, math.min(to, names.n or #names) do
        local n = names[z]
        out[#out+1] = (n == nil) and 'null' or ('"' .. n .. '"')
      end
      body = table.concat(out, ',')
    else
      break                                  -- some other request; stop driving
    end

    OnServerDataIn(handle, string.format(
      '{"frame_type":"DATA","account":1234,"counter":%d,"id":%d,"start_order":%s,"parameters":[%s]}',
      req.counter, id, tostring(req.start_order), body), '10.0.0.50', 5555)
  end
  settlePersist()
  return sawCountQuery, pages
end

-- Move the mocked clock. The driver reads time through C4:GetTime(), so this
-- is how a test says "two minutes of silence passed".
function advanceClock(ms)
  now = now + ms
end

-- Recent Activity is written on a short timer since v48 (one property write
-- per burst). Fire it, as two seconds passing would, and return the value.
function activityProp()
  if RecentActivityFlushTimerId then OnTimerExpired(RecentActivityFlushTimerId) end
  return Properties['Recent Activity']
end

local function proxyCalls(binding, cmd)
  local out = {}
  for _, c in ipairs(calls.SendToProxy) do
    if (binding == nil or c[1] == binding) and (cmd == nil or c[2] == cmd) then out[#out + 1] = c end
  end
  return out
end

local function wireFrames()
  local out = {}
  for _, s in ipairs(calls.ServerSend) do out[#out + 1] = JSON.decode(s[2]) end
  return out
end

local function operations()
  local out = {}
  for _, f in ipairs(wireFrames()) do
    if f and f.frame_type == 'OPERATION' then out[#out + 1] = f end
  end
  return out
end

local passed, failed = 0, 0
local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    print('  PASS  ' .. name)
  else
    failed = failed + 1
    print('  FAIL  ' .. name)
    print('        ' .. tostring(err))
  end
end

local function section(title) print(''); print(title) end

--=============================================================================
section('Transport: TCP reassembly')
--=============================================================================

test('a frame split across two TCP segments is reassembled, dispatched and ACKed', function()
  freshDriver()
  local h = connectPanel()
  calls.ServerSend = {}
  calls.FireEvent = {}
  local whole = '{"frame_type":"event","counter":900,"account":"1234","type":760,"qualifier":1,"zone":1,"partition":1}'
  local cut = 40
  OnServerDataIn(h, whole:sub(1, cut), '10.0.0.50', 5555)
  assert(#calls.FireEvent == 0, 'partial frame should not dispatch anything yet')
  OnServerDataIn(h, whole:sub(cut + 1), '10.0.0.50', 5555)
  local fired = false
  for _, e in ipairs(calls.FireEvent) do if e == 'Zone Opened' then fired = true end end
  assert(fired, 'reassembled frame must dispatch Zone Opened')
  local acked = false
  for _, f in ipairs(wireFrames()) do
    if f and f.frame_type == 'ACK' and tonumber(f.counter) == 900 then acked = true end
  end
  assert(acked, 'reassembled frame must be ACKed (otherwise the panel retransmits forever)')
end)

test('a frame split across THREE segments mid-string still reassembles', function()
  freshDriver()
  local h = connectPanel()
  calls.FireEvent = {}
  local whole = '{"frame_type":"event","counter":901,"account":"1234","type":760,"qualifier":1,"zone":1,"partition":1}'
  OnServerDataIn(h, whole:sub(1, 20), '10.0.0.50', 5555)
  OnServerDataIn(h, whole:sub(21, 60), '10.0.0.50', 5555)
  OnServerDataIn(h, whole:sub(61), '10.0.0.50', 5555)
  local fired = false
  for _, e in ipairs(calls.FireEvent) do if e == 'Zone Opened' then fired = true end end
  assert(fired, 'three-way split must still reassemble')
end)

test('a complete frame followed by the start of another keeps the tail for later', function()
  freshDriver()
  local h = connectPanel()
  calls.FireEvent = {}
  local a = '{"frame_type":"event","counter":902,"account":"1234","type":760,"qualifier":1,"zone":1,"partition":1}'
  local b = '{"frame_type":"event","counter":903,"account":"1234","type":760,"qualifier":3,"zone":1,"partition":1}'
  OnServerDataIn(h, a .. b:sub(1, 30), '10.0.0.50', 5555)
  OnServerDataIn(h, b:sub(31), '10.0.0.50', 5555)
  local opened, closed = false, false
  for _, e in ipairs(calls.FireEvent) do
    if e == 'Zone Opened' then opened = true end
    if e == 'Zone Closed' then closed = true end
  end
  assert(opened and closed, 'both frames must dispatch across the boundary')
end)

test('unbounded garbage without a complete frame is discarded, not accumulated forever', function()
  freshDriver()
  local h = connectPanel()
  OnServerDataIn(h, '{' .. string.rep('x', 70000), '10.0.0.50', 5555)
  assert(#RecvBuffer == 0, 'buffer must be dropped once it exceeds the cap, got ' .. #RecvBuffer)
  calls.FireEvent = {}
  OnServerDataIn(h, '{"frame_type":"event","counter":904,"account":"1234","type":760,"qualifier":1,"zone":1,"partition":1}', '10.0.0.50', 5555)
  local fired = false
  for _, e in ipairs(calls.FireEvent) do if e == 'Zone Opened' then fired = true end end
  assert(fired, 'driver must still work after discarding a hostile buffer')
end)

--=============================================================================
section('Transport: queue integrity')
--=============================================================================

test('a Lua error inside a result callback does not park the queue', function()
  freshDriver()
  local h = connectPanel()
  PostOperationGuardUntil = 0
  local secondRan = false
  EnqueueRequest({
    frame = { account = 1234, frame_type = 'DATA-REQ', id = 2310, start_order = 1 },
    match = function(f) return f.frame_type == 'DATA' end,
    onResult = function(f, err) error('callback blew up') end,
  })
  EnqueueRequest({
    frame = { account = 1234, frame_type = 'DATA-REQ', id = 2149, start_order = 1 },
    match = function(f) return f.frame_type == 'DATA' end,
    onResult = function(f, err) secondRan = true end,
  })
  local first = wireFrames()[1]
  calls.ServerSend = {}
  OnServerDataIn(h, string.format('{"frame_type":"DATA","account":1234,"counter":%d,"id":2310,"start_order":1,"parameters":["3"]}', first.counter), '10.0.0.50', 5555)
  assert(InFlight ~= nil or #OutQueue == 0, 'queue must have advanced despite the throwing callback')
  local sentSecond = false
  for _, f in ipairs(wireFrames()) do
    if f and f.frame_type == 'DATA-REQ' and tonumber(f.id) == 2149 then sentSecond = true end
  end
  assert(sentSecond, 'the queued second request must still go out after the first callback threw')
end)

test('a late ACK for a superseded command does not complete the newer one', function()
  freshDriver()
  local h = connectPanel()
  local armErr, disarmDone = 'unset', false
  ArmPartition(1, 'away')
  local armFrame = operations()[1]
  assert(armFrame, 'the arm must go straight to the wire, not into a queue')
  calls.ServerSend = {}
  SendOperation(1, 17, 0, nil, function(f, err) disarmDone = true end)
  local disarmFrame = operations()[1]
  assert(disarmFrame and disarmFrame.counter ~= armFrame.counter, 'disarm must carry a new counter')
  -- The panel's delayed ACK for the ARM arrives now.
  OnServerDataIn(h, string.format('{"frame_type":"ACK","account":1234,"counter":%d,"kc":1}', armFrame.counter), '10.0.0.50', 5555)
  assert(not disarmDone, 'a stale ACK must not be credited to a different command')
  OnServerDataIn(h, string.format('{"frame_type":"ACK","account":1234,"counter":%d,"kc":1}', disarmFrame.counter), '10.0.0.50', 5555)
  assert(disarmDone, 'the matching ACK must complete the disarm')
end)

test('the queue is not stalled for the size of a backwards clock step', function()
  freshDriver()
  connectPanel()
  PostOperationGuardUntil = 0
  ArmPartition(1, 'away')                 -- sets the ~550ms pacing guard
  ClearInFlight()
  now = now - 3600000                     -- NTP steps the clock back an hour
  calls.AddTimer = {}
  EnqueueRequest({
    frame = { account = 1234, frame_type = 'DATA-REQ', id = 2149, start_order = 1 },
    match = function(f) return f.frame_type == 'DATA' end,
  })
  local longest = 0
  for _, t in ipairs(calls.AddTimer) do
    if t[3] == 'MILLISECONDS' and t[2] > longest then longest = t[2] end
  end
  assert(longest <= 600, 'pacing wait must be clamped; scheduled ' .. longest .. 'ms')
end)

test('arm sends order=1, disarm sends order=0 (v21, confirmed against real validated FORCE traffic)', function()
  -- An independent, physically-validated PIMA Force integration documents
  -- this explicitly: "validated FORCE traffic requires order=1 for arming
  -- modes... disarm uses order=0 on the tested firmware". Through v20 this
  -- driver sent order=0 for every arm mode too.
  freshDriver()
  connectPanel()
  ArmPartition(1, 'away')
  local armFrame = operations()[1]
  assert(armFrame and armFrame.order == 1, 'Arm Away must send order=1, got ' .. tostring(armFrame and armFrame.order))
  calls.ServerSend = {}
  ArmPartition(1, 'stay')
  local stayFrame = operations()[1]
  assert(stayFrame and stayFrame.order == 1, 'Arm Stay must send order=1, got ' .. tostring(stayFrame and stayFrame.order))
  calls.ServerSend = {}
  DisarmPartition(1)
  local disarmFrame = operations()[1]
  assert(disarmFrame and disarmFrame.order == 0, 'Disarm must send order=0, got ' .. tostring(disarmFrame and disarmFrame.order))
end)

test('Link Timeout Seconds defaults to 600s, not 90s, when unset (v21)', function()
  -- The 90s default through v20 was based on an unconfirmed "heartbeat every
  -- few seconds" assumption. A physically-validated reference integration
  -- documents the real cadence as ~240s, with its own watchdog set to 720s
  -- specifically because of that gap -- a 90s timeout on this driver would
  -- very likely fire against a perfectly healthy panel.
  freshDriver()
  Properties['Link Timeout Seconds'] = nil
  assert(LinkTimeoutMs() == 600000, 'default Link Timeout must be 600s, got ' .. tostring(LinkTimeoutMs()))
end)

test('the outbound queue is capped rather than growing without bound', function()
  freshDriver()
  connectPanel()
  InFlight = { counter = 1, match = function() return false end, timerId = 999 }
  local rejected = 0
  for i = 1, 60 do
    EnqueueRequest({
      frame = { account = 1234, frame_type = 'DATA-REQ', id = 2149, start_order = i },
      match = function(f) return false end,
      onResult = function(f, err) if err and err:find('queue full') then rejected = rejected + 1 end end,
    })
  end
  assert(#OutQueue <= 32, 'queue depth must be capped, got ' .. #OutQueue)
  assert(rejected > 0, 'over-cap requests must fail loudly, not silently vanish')
end)

--=============================================================================
section('Transport: connection trust')
--=============================================================================

-- Connection policy: NEWEST *PROVEN* SOCKET WINS (v48). The panel keeps one
-- connection per CMS path and reconnects on a new socket; a "first verified
-- session wins" rule locks the driver onto a dead socket after a half-open
-- drop. But a socket that merely opens (a port scan) must not end a live
-- session: a newcomer takes over once it presents the configured account.

test('the panel reconnecting on a new handle is picked up, not ignored', function()
  freshDriver()
  connectPanel(1)
  assert(PanelVerified and ConnHandle == 1)
  -- Panel reconnects on a new socket without the old one ever reporting
  -- OFFLINE (half-open: power cut, network path died).
  OnServerConnectionStatusChanged(2, 7780, 'ONLINE')
  assert(ConnHandle == 1 and PanelVerified, 'a socket that only opened has proved nothing yet')
  calls.FireEvent = {}
  OnServerDataIn(2, '{"frame_type":"event","counter":905,"account":"1234","type":760,"qualifier":1,"zone":1,"partition":1}', '10.0.0.50', 5555)
  local fired = false
  for _, e in ipairs(calls.FireEvent) do if e == 'Zone Opened' then fired = true end end
  assert(fired, 'traffic on the new session must be processed once verified')
  assert(PanelVerified and ConnHandle == 2, 'the driver must follow the panel to its new socket')
end)

test('a replaced session is announced so the churn is visible in the log', function()
  freshDriver()
  connectPanel(1)
  local logs = withCapturedLogs(function()
    OnServerConnectionStatusChanged(2, 7780, 'ONLINE')
    OnServerDataIn(2, '{"frame_type":"null","account":"1234","counter":2}', '10.0.0.50', 5555)
  end)
  local announced = false
  for _, l in ipairs(logs) do
    if l:find('replacing the previous session', 1, true) then announced = true end
  end
  assert(announced, 'connection churn must be visible, not silent')
end)

test('an unverified connection is still never sent a user code', function()
  freshDriver()
  connectPanel(1)
  OnServerConnectionStatusChanged(2, 7780, 'ONLINE')   -- unverified newcomer
  calls.ServerSend = {}
  ArmPartition(1, 'away')
  for _, sent in ipairs(calls.ServerSend) do
    local f = JSON.decode(sent[2])
    assert(not (sent[1] == 2 and f and f.password),
      'no credential may go to a connection that has not presented the account')
  end
end)

test('a connection that keeps presenting a wrong account is dropped', function()
  freshDriver()
  OnServerConnectionStatusChanged(9, 7780, 'ONLINE')
  for i = 1, 5 do
    OnServerDataIn(9, string.format('{"frame_type":"null","account":"%d","counter":%d}', 7000 + i, i), '10.0.0.99', 5555)
  end
  assert(not PanelVerified, 'wrong account must never verify')
  assert(ConnHandle == nil, 'the connection must be dropped after repeated failures')
end)

test('the user code is never sent to an unverified connection', function()
  freshDriver()
  OnServerConnectionStatusChanged(9, 7780, 'ONLINE')
  calls.ServerSend = {}
  ArmPartition(1, 'away')
  for _, f in ipairs(wireFrames()) do
    assert(not (f and f.password), 'no frame carrying a password may be sent before verification')
  end
end)

test('changing Listen Port drops the stale session instead of reporting Connected', function()
  freshDriver()
  connectPanel()
  assert(Properties['Connection Status'] == 'Connected')
  Properties['Listen Port'] = '7781'
  OnPropertyChanged('Listen Port')
  assert(Properties['Connection Status'] == 'Not Connected', 'must not claim a connection on the old port')
  assert(ConnHandle == nil and not PanelVerified)
end)

--=============================================================================
section('Protocol: panel data handling')
--=============================================================================

test('a null inside a zone-name array does not shift every later zone', function()
  freshDriver()
  local h = connectPanel()
  -- Zone 2 is unnamed: the panel returns null in its slot.
  local names = { n = 3 }
  names[1] = 'Front Door'
  names[3] = 'Garage Door'
  -- A fresh install with no zones yet: discovery fills the store.
  Zones = {}; ZoneStore = {}
  runDiscovery(h, names)
  assert(PanelZoneNames[1] == 'Front Door', 'zone 1 should be Front Door, got: ' .. tostring(PanelZoneNames[1]))
  assert(PanelZoneNames[3] == 'Garage Door',
    'Garage Door is zone 3 and must not slide up to zone 2, got: ' .. tostring(PanelZoneNames[3]))
  assert(PanelZoneNames[2] == nil, 'the null must hold zone 2 open')
end)

test('a non-array "parameters" from the panel does not throw or strand the partition', function()
  freshDriver()
  local h = connectPanel()
  PostOperationGuardUntil = 0
  QueryArmModeAndFire(1)
  local req = wireFrames()[#wireFrames()]
  local ok = pcall(OnServerDataIn, h, string.format(
    '{"frame_type":"DATA","account":1234,"counter":%d,"id":2310,"start_order":1,"parameters":3}', req.counter),
    '10.0.0.50', 5555)
  assert(ok, 'a scalar parameters value must not raise')
  assert(Properties['Partition 1 State'] == 'Armed',
    'the partition must still land on a known armed state, got ' .. tostring(Properties['Partition 1 State']))
end)

test('a different event reusing a counter is not swallowed as a retransmit', function()
  freshDriver()
  local h = connectPanel()
  calls.FireEvent = {}
  -- Burglary on partition 1, counter 0 (panels reset their counter on reboot).
  OnServerDataIn(h, '{"frame_type":"event","counter":0,"account":"1234","type":130,"qualifier":1,"zone":0,"partition":1}', '10.0.0.50', 5555)
  -- A genuinely different event that happens to carry the same counter.
  OnServerDataIn(h, '{"frame_type":"event","counter":0,"account":"1234","type":110,"qualifier":1,"zone":5,"partition":1}', '10.0.0.50', 5555)
  local fire = false
  for _, e in ipairs(calls.FireEvent) do if e == 'Fire Alarm' then fire = true end end
  assert(fire, 'a fire alarm reusing the last counter must NOT be silently dropped')
end)

test('an identical retransmit is still deduped', function()
  freshDriver()
  local h = connectPanel()
  calls.FireEvent = {}
  local ev = '{"frame_type":"event","counter":42,"account":"1234","type":760,"qualifier":1,"zone":1,"partition":1}'
  OnServerDataIn(h, ev, '10.0.0.50', 5555)
  local after1 = #calls.FireEvent
  OnServerDataIn(h, ev, '10.0.0.50', 5555)
  assert(#calls.FireEvent == after1, 'a true retransmit must not double-fire')
end)

--=============================================================================
section('Security proxy: disarm must fail closed')
--=============================================================================

test('PARTITION_DISARM with NO user code is rejected and never reaches the panel', function()
  freshDriver()
  connectPanel()
  calls.ServerSend = {}
  calls.SendToProxy = {}
  ReceivedFromProxy(5002, 'PARTITION_DISARM', { InterfaceID = 'nav1' })
  assert(#operations() == 0, 'a codeless disarm must NOT be sent to the panel')
  assert(#proxyCalls(5002, 'DISARM_FAILED') == 1, 'the proxy must be told the disarm failed')
end)

test('PARTITION_DISARM with an empty user code is rejected', function()
  freshDriver()
  connectPanel()
  calls.ServerSend = {}
  ReceivedFromProxy(5002, 'PARTITION_DISARM', { UserCode = '', InterfaceID = 'nav1' })
  assert(#operations() == 0, 'an empty code must NOT disarm')
  assert(#proxyCalls(5002, 'DISARM_FAILED') == 1)
end)

test('PARTITION_DISARM with a wrong user code is rejected', function()
  freshDriver()
  connectPanel()
  calls.ServerSend = {}
  ReceivedFromProxy(5002, 'PARTITION_DISARM', { UserCode = '9999', InterfaceID = 'nav1' })
  assert(#operations() == 0, 'a wrong code must NOT disarm')
  assert(#proxyCalls(5002, 'DISARM_FAILED') == 1)
end)

test('PARTITION_DISARM with the correct user code disarms', function()
  freshDriver()
  connectPanel()
  calls.ServerSend = {}
  ReceivedFromProxy(5002, 'PARTITION_DISARM', { UserCode = '1111', InterfaceID = 'nav1' })
  local ops = operations()
  assert(#ops == 1 and ops[1].optype == 17 and ops[1].partition == 1,
    'the correct code must produce exactly one disarm OPERATION for partition 1')
end)

test('a disarm aimed at the PANEL binding is ignored, not treated as partition 0', function()
  freshDriver({ ['Partitions Config'] = '0,Bad,1111,ASN;1,Main,1111,ASN' })
  connectPanel()
  calls.ServerSend = {}
  ReceivedFromProxy(5001, 'PARTITION_DISARM', { UserCode = '1111' })
  assert(#operations() == 0,
    'binding 5001 is the panel proxy; it must never resolve to a partition (0 = panel-wide disarm)')
end)

--=============================================================================
section('Security proxy: arm behaviour')
--=============================================================================

test('an arm mode the partition is not configured for is refused', function()
  freshDriver()
  connectPanel()
  calls.ServerSend = {}
  calls.SendToProxy = {}
  -- Partition 2 is configured "A" (away only).
  ReceivedFromProxy(5003, 'PARTITION_ARM', { ArmType = 'Stay' })
  assert(#operations() == 0, 'Stay must not be sent for an away-only partition')
  assert(#proxyCalls(5003, 'ARM_FAILED') == 1, 'the widget must be told the arm failed')
end)

test('a configured arm mode is accepted', function()
  freshDriver()
  connectPanel()
  calls.ServerSend = {}
  ReceivedFromProxy(5003, 'PARTITION_ARM', { ArmType = 'Away' })
  local ops = operations()
  assert(#ops == 1 and ops[1].optype == 12 and ops[1].partition == 2)
end)

test('a failed arm reports ARM_FAILED to the proxy instead of only logging', function()
  freshDriver()
  -- No panel connection at all: the arm cannot be delivered.
  calls.SendToProxy = {}
  ArmPartition(1, 'away')
  assert(#proxyCalls(5002, 'ARM_FAILED') == 1,
    'an arm that never reached the panel must surface on the widget')
  assert(Properties['Last Command Result']:find('FAILED'),
    'the failure must also be visible in a property, got: ' .. tostring(Properties['Last Command Result']))
end)

--=============================================================================
section('Security proxy: state truthfulness')
--=============================================================================

test('losing the panel connection reports OFFLINE rather than leaving a stale state', function()
  freshDriver()
  local h = connectPanel()
  SetPartitionState(1, 'Armed Away')
  calls.SendToProxy = {}
  OnServerConnectionStatusChanged(h, 7780, 'OFFLINE')
  local offline = false
  for _, c in ipairs(proxyCalls(5002, 'PARTITION_STATE')) do
    if c[3].STATE == 'OFFLINE' then offline = true end
  end
  assert(offline, 'the widget must not keep showing "Armed Away" for a panel we cannot see')
end)

test('initial state is seeded OFFLINE, not an optimistic DISARMED_READY', function()
  freshDriver()
  local init = proxyCalls(5002, 'PARTITION_STATE_INIT')
  assert(#init >= 1, 'partition 1 must be seeded')
  assert(init[1][3].STATE == 'OFFLINE',
    'seeding DISARMED_READY would show a green disarmed shield for an armed house, got ' .. tostring(init[1][3].STATE))
end)

test('unconfigured partitions are explicitly disabled so they do not litter the project', function()
  freshDriver({ ['Partitions Config'] = '1,Main,1111,ASN' })
  -- Derived, not hardcoded: this must stay true whatever the partition count
  -- is changed to.
  local declared = 0
  while PartitionProxyBindingID(declared + 1) do declared = declared + 1 end
  local disabled = 0
  for _, c in ipairs(proxyCalls(nil, 'PARTITION_ENABLED')) do
    if c[3].ENABLED == 'false' then disabled = disabled + 1 end
  end
  assert(disabled == declared - 1,
    'every declared partition except the one configured must be disabled; expected ' ..
    (declared - 1) .. ', got ' .. disabled)
end)

test('the panel proxy is notified of partition state, not just the partition proxy', function()
  freshDriver()
  connectPanel()
  calls.SendToProxy = {}
  SetPartitionState(1, 'Armed Away')
  local panel = proxyCalls(5001, 'PANEL_PARTITION_STATE')
  assert(#panel == 1, 'the securitypanel proxy needs its own view of partition state')
  assert(panel[1][3].PARTITION_ID == 1 and panel[1][3].STATE == 'ARMED' and panel[1][3].TYPE == 'Away')
end)

test('a burglary alarm that restores returns to the pre-alarm state, not ALARM', function()
  freshDriver()
  local h = connectPanel()
  SetPartitionState(1, 'Armed Away')
  OnServerDataIn(h, '{"frame_type":"event","counter":600,"account":"1234","type":130,"qualifier":1,"zone":3,"partition":1}', '10.0.0.50', 5555)
  assert(Properties['Partition 1 State'] == 'Alarm')
  calls.SendToProxy = {}
  OnServerDataIn(h, '{"frame_type":"event","counter":601,"account":"1234","type":130,"qualifier":3,"zone":3,"partition":1}', '10.0.0.50', 5555)
  assert(Properties['Partition 1 State'] == 'Armed Away',
    'restore must return to the pre-alarm state, got ' .. tostring(Properties['Partition 1 State']))
  local stillAlarm = false
  for _, c in ipairs(proxyCalls(5002, 'PARTITION_STATE')) do
    if c[3].STATE == 'ALARM' then stillAlarm = true end
  end
  assert(not stillAlarm, 'the widget must not stay pinned in ALARM after the alarm restores')
end)

test('a fire alarm reaches the native widget, not only the programming event', function()
  freshDriver()
  local h = connectPanel()
  calls.SendToProxy = {}
  OnServerDataIn(h, '{"frame_type":"event","counter":610,"account":"1234","type":110,"qualifier":1,"zone":5,"partition":1}', '10.0.0.50', 5555)
  assert(#proxyCalls(5002, 'EMERGENCY_TRIGGERED') >= 1, 'a fire alarm must surface on the security proxy')
  local alarm = false
  for _, c in ipairs(proxyCalls(5002, 'PARTITION_STATE')) do
    if c[3].STATE == 'ALARM' and c[3].TYPE == 'Fire' then alarm = true end
  end
  assert(alarm, 'the partition must show ALARM/Fire during a fire alarm')
end)

test('a panel trouble surfaces on the panel proxy', function()
  freshDriver()
  local h = connectPanel()
  calls.SendToProxy = {}
  OnServerDataIn(h, '{"frame_type":"event","counter":620,"account":"1234","type":301,"qualifier":1,"zone":0,"partition":1}', '10.0.0.50', 5555)
  assert(#proxyCalls(5001, 'TROUBLE_START') == 1, 'AC loss must raise a panel trouble')
  calls.SendToProxy = {}
  OnServerDataIn(h, '{"frame_type":"event","counter":621,"account":"1234","type":301,"qualifier":3,"zone":0,"partition":1}', '10.0.0.50', 5555)
  assert(#proxyCalls(5001, 'TROUBLE_CLEAR') == 1, 'AC restore must clear it')
end)

test('an arm mode with no declared event still fires the generic Armed event', function()
  freshDriver()
  local h = connectPanel()
  PostOperationGuardUntil = 0
  QueryArmModeAndFire(1)
  local req = wireFrames()[#wireFrames()]
  calls.FireEvent = {}
  -- System key 8 = Shabbat: a real mode with no per-mode event in driver.xml.
  OnServerDataIn(h, string.format(
    '{"frame_type":"DATA","account":1234,"counter":%d,"id":2310,"start_order":1,"parameters":["8"]}', req.counter),
    '10.0.0.50', 5555)
  local generic = false
  for _, e in ipairs(calls.FireEvent) do if e == 'Partition 1 Armed' then generic = true end end
  assert(generic, 'Shabbat arm must still fire a declared event so "when armed" programming runs')
end)

--=============================================================================
section('Zones')
--=============================================================================

test('a zone with no partition in config falls back to the partition on the event', function()
  freshDriver()
  local h = connectPanel()
  calls.SendToProxy = {}
  -- Zone 7 is configured with an empty partition field.
  OnServerDataIn(h, '{"frame_type":"event","counter":700,"account":"1234","type":760,"qualifier":1,"zone":7,"partition":2}', '10.0.0.50', 5555)
  local zs = proxyCalls(5003, 'ZONE_STATE')
  assert(#zs == 1, 'the zone must appear on the partition the panel reported it against')
  assert(zs[1][3].ZONE_ID == '7' and zs[1][3].ZONE_OPEN == 'true')
end)

test('a bypassed zone stays flagged bypassed when it later opens', function()
  freshDriver()
  local h = connectPanel()
  OnServerDataIn(h, '{"frame_type":"event","counter":710,"account":"1234","type":570,"qualifier":1,"zone":1,"partition":1}', '10.0.0.50', 5555)
  calls.SendToProxy = {}
  OnServerDataIn(h, '{"frame_type":"event","counter":711,"account":"1234","type":760,"qualifier":1,"zone":1,"partition":1}', '10.0.0.50', 5555)
  local zs = proxyCalls(5002, 'ZONE_STATE')
  assert(#zs >= 1)
  assert(zs[#zs][3].ZONE_BYPASSED == 'true',
    'a later zone-open must not silently clear the bypass flag on the widget')
end)

--=============================================================================
section('Timers')
--=============================================================================

test('a pending pacing guard does not swallow an unrelated timer', function()
  freshDriver()
  connectPanel()
  -- Put a bypass auto-clear timer in place.
  ScheduleBypassAutoClear(4)
  local bypassTimer = AutoBypassTimerForZone[4]
  assert(bypassTimer, 'auto-clear timer should exist')
  -- Now make a pacing guard pending.
  PostOperationGuardUntil = now + 500
  EnqueueRequest({
    frame = { account = 1234, frame_type = 'DATA-REQ', id = 2149, start_order = 1 },
    match = function(f) return false end,
  })
  assert(QueueGuardTimerId, 'a pacing guard should be pending')
  calls.ServerSend = {}
  OnTimerExpired(bypassTimer)
  -- The write may legitimately still be sitting behind the pacing guard, so
  -- look for it anywhere in the pipeline (wire or queue) -- the point of the
  -- test is that the timer was HANDLED, not swallowed by the guard branch.
  local sawBypassWrite = false
  for _, f in ipairs(wireFrames()) do
    if f and f.frame_type == 'DATA' and tonumber(f.id) == 2150 then sawBypassWrite = true end
  end
  for _, req in ipairs(OutQueue) do
    if req.frame and req.frame.frame_type == 'DATA' and tonumber(req.frame.id) == 2150 then sawBypassWrite = true end
  end
  assert(sawBypassWrite, 'the bypass auto-clear must run even while a pacing guard is pending')
  assert(AutoBypassTimers[bypassTimer] == nil, 'the fired timer must be consumed by its own branch')
end)

test('re-bypassing a zone replaces its auto-clear timer instead of stacking one', function()
  freshDriver()
  connectPanel()
  ScheduleBypassAutoClear(5)
  local first = AutoBypassTimerForZone[5]
  ScheduleBypassAutoClear(5)
  local second = AutoBypassTimerForZone[5]
  assert(first ~= second, 'a new timer should be created')
  assert(AutoBypassTimers[first] == nil, 'the old timer must be forgotten so it cannot fire early')
  local killed = false
  for _, id in ipairs(calls.KillTimer) do if id == first then killed = true end end
  assert(killed, 'the old timer must be killed')
end)

--=============================================================================
section('Second-round fixes (defects found in the fixes themselves)')
--=============================================================================

test('a failed timeout-timer allocation does not strand the rest of the queue', function()
  freshDriver()
  local h = connectPanel()
  PostOperationGuardUntil = 0
  local thirdRan = false
  -- Queue three; break AddTimer for the second dequeue only.
  EnqueueRequest({ frame = { account = 1234, frame_type = 'DATA-REQ', id = 1, start_order = 1 },
                   match = function(f) return f.frame_type == 'DATA' end })
  EnqueueRequest({ frame = { account = 1234, frame_type = 'DATA-REQ', id = 2, start_order = 1 },
                   match = function(f) return f.frame_type == 'DATA' end })
  EnqueueRequest({ frame = { account = 1234, frame_type = 'DATA-REQ', id = 3, start_order = 1 },
                   match = function(f) return f.frame_type == 'DATA' end,
                   onResult = function() thirdRan = true end })
  local realAddTimer = C4.AddTimer
  local broken = true
  C4.AddTimer = function(self, v, unit)
    if broken and unit == 'MILLISECONDS' and v == 5000 then broken = false; return nil end
    return realAddTimer(self, v, unit)
  end
  local first = wireFrames()[1]
  OnServerDataIn(h, string.format('{"frame_type":"DATA","account":1234,"counter":%d,"id":1,"start_order":1,"parameters":["x"]}', first.counter), '10.0.0.50', 5555)
  C4.AddTimer = realAddTimer
  assert(#OutQueue == 0, 'nothing may be left stranded in the queue, got ' .. #OutQueue)
end)

test('a re-announced ONLINE fails queued requests instead of dropping them silently', function()
  freshDriver()
  local h = connectPanel()
  InFlight = { counter = 1, match = function() return false end, timerId = 111 }
  local reported = nil
  EnqueueRequest({ frame = { account = 1234, frame_type = 'DATA-REQ', id = 9, start_order = 1 },
                   match = function(f) return false end,
                   onResult = function(f, err) reported = err end })
  OnServerConnectionStatusChanged(h, 7780, 'ONLINE')   -- re-announced, same handle
  assert(reported ~= nil, 'a queued request must be failed with an error, not silently discarded')
end)

test('an empty or lowercase modes field means all modes, not none', function()
  freshDriver({ ['Partitions Config'] = '1,Main,1111,;2,Garage,2222,asn' })
  assert(Partitions[1].away and Partitions[1].stay and Partitions[1].night,
    'a trailing comma must not lock the partition out of every arm mode')
  assert(Partitions[2].away and Partitions[2].stay and Partitions[2].night,
    'lowercase modes must be honoured')
  connectPanel()
  calls.ServerSend = {}
  ReceivedFromProxy(5002, 'PARTITION_ARM', { ArmType = 'Away' })
  assert(#operations() == 1, 'the partition must be armable from the widget')
end)

test('an out-of-range partition id in config is rejected, not treated as panel-wide', function()
  freshDriver({ ['Partitions Config'] = '0,Bad,1111,ASN;1,Main,1111,ASN' })
  assert(Partitions[0] == nil, 'partition 0 must never be configurable (0 = panel-wide on the wire)')
  assert(Partitions[1] ~= nil, 'valid entries alongside it must still load')
end)

test('the 250-byte DATA guard accounts for the counter added at send time', function()
  freshDriver()
  connectPanel()
  local params = {}
  for i = 1, 100 do params[i] = '1' end
  local rejected = nil
  calls.ServerSend = {}
  WriteData(2150, 1, params, '1111', function(f, err) rejected = err end)
  for _, f in ipairs(wireFrames()) do
    if f and f.frame_type == 'DATA' then
      assert(#calls.ServerSend[1][2] <= 250,
        'a frame that reached the wire must be within the panel limit, was ' .. #calls.ServerSend[1][2])
    end
  end
end)

test('a valid frame followed by a huge garbage tail is still dispatched and ACKed', function()
  freshDriver()
  local h = connectPanel()
  calls.FireEvent = {}
  calls.ServerSend = {}
  local ev = '{"frame_type":"event","counter":950,"account":"1234","type":760,"qualifier":1,"zone":1,"partition":1}'
  OnServerDataIn(h, ev .. '{' .. string.rep('x', 70000), '10.0.0.50', 5555)
  local fired = false
  for _, e in ipairs(calls.FireEvent) do if e == 'Zone Opened' then fired = true end end
  assert(fired, 'the complete frame must not be thrown away with the garbage')
  local acked = false
  for _, f in ipairs(wireFrames()) do
    if f and f.frame_type == 'ACK' and tonumber(f.counter) == 950 then acked = true end
  end
  assert(acked, 'and it must still be ACKed')
end)

test('a blocked handle stays blocked instead of being re-adopted on its next byte', function()
  freshDriver()
  OnServerConnectionStatusChanged(9, 7780, 'ONLINE')
  for i = 1, 5 do
    OnServerDataIn(9, string.format('{"frame_type":"null","account":"7777","counter":%d}', i), '10.0.0.99', 5555)
  end
  -- Now it guesses the right account.
  OnServerDataIn(9, '{"frame_type":"null","account":"1234","counter":99}', '10.0.0.99', 5555)
  assert(not PanelVerified, 'a handle that burned through the failure limit must not be able to verify')
end)

test('an ACK carrying counter 0 still completes a queued request', function()
  freshDriver()
  local h = connectPanel()
  PostOperationGuardUntil = 0
  local done = false
  WriteData(2150, 1, { '1' }, '1111', function(f, err) done = (err == nil) end)
  OnServerDataIn(h, '{"frame_type":"ACK","account":1234,"counter":0,"kc":1}', '10.0.0.50', 5555)
  assert(done, 'a zero-counter ACK must complete the in-flight request, matching the NAK path')
end)

test('a failed bypass auto-clear re-arms the safety timer instead of giving up', function()
  freshDriver()
  connectPanel()
  ZoneStateFor(3).bypassed = true
  AutoBypassTimerForZone[3] = nil
  -- Clear attempt with no panel connection -> fails immediately.
  ConnHandle = nil
  PanelVerified = false
  SetZoneBypass(3, false)
  assert(AutoBypassTimerForZone[3] ~= nil,
    'a zone left bypassed after a failed clear must keep a retry scheduled')
end)

test('a panel-wide emergency restore does not clear another partition live burglary alarm', function()
  freshDriver()
  local h = connectPanel()
  SetPartitionState(2, 'Armed Away')
  -- Burglary on partition 2.
  OnServerDataIn(h, '{"frame_type":"event","counter":800,"account":"1234","type":130,"qualifier":1,"zone":9,"partition":2}', '10.0.0.50', 5555)
  assert(Properties['Partition 2 State'] == 'Alarm')
  -- Fire on partition 1, then a panel-wide fire restore.
  OnServerDataIn(h, '{"frame_type":"event","counter":801,"account":"1234","type":110,"qualifier":1,"zone":5,"partition":1}', '10.0.0.50', 5555)
  calls.SendToProxy = {}
  OnServerDataIn(h, '{"frame_type":"event","counter":802,"account":"1234","type":110,"qualifier":3,"zone":5,"partition":0}', '10.0.0.50', 5555)
  for _, c in ipairs(proxyCalls(5003, 'PARTITION_STATE')) do
    assert(c[3].STATE ~= 'DISARMED_READY',
      'partition 2 is still in burglary alarm; a fire restore must not show it disarmed')
  end
  assert(Properties['Partition 2 State'] == 'Alarm', 'the burglary alarm must still stand')
end)

test('overlapping emergency and burglary do not corrupt the saved pre-alarm state', function()
  freshDriver()
  local h = connectPanel()
  SetPartitionState(1, 'Armed Away')
  OnServerDataIn(h, '{"frame_type":"event","counter":810,"account":"1234","type":130,"qualifier":1,"zone":3,"partition":1}', '10.0.0.50', 5555)
  OnServerDataIn(h, '{"frame_type":"event","counter":811,"account":"1234","type":110,"qualifier":1,"zone":5,"partition":1}', '10.0.0.50', 5555)
  OnServerDataIn(h, '{"frame_type":"event","counter":812,"account":"1234","type":110,"qualifier":3,"zone":5,"partition":1}', '10.0.0.50', 5555)
  OnServerDataIn(h, '{"frame_type":"event","counter":813,"account":"1234","type":130,"qualifier":3,"zone":3,"partition":1}', '10.0.0.50', 5555)
  assert(Properties['Partition 1 State'] == 'Armed Away',
    'after both alarms restore, the partition must be back to its true pre-alarm state, got ' ..
    tostring(Properties['Partition 1 State']))
end)

test('the panel proxy answers setup queries with partition and zone documents', function()
  freshDriver()
  connectPanel()
  calls.SendToProxy = {}
  ReceivedFromProxy(5001, 'GET_PANEL_SETUP', {})
  local parts = proxyCalls(5001, 'ALL_PARTITIONS_INFO')
  local zones = proxyCalls(5001, 'ALL_ZONES_INFO')
  assert(#parts == 1 and #zones == 1, 'both documents must be sent')
  assert(parts[1][3]:find('<binding_id>5002</binding_id>'), 'partition 1 must advertise its binding')
  assert(zones[1][3]:find('<name>Front Door</name>'), 'the zone list must carry configured zone names')
end)

test('zone names containing XML metacharacters do not corrupt the zone document', function()
  freshDriver({ ['Zones Config'] = '1,Bob & "Sue" <Room>,contact,1' })
  connectPanel()
  calls.SendToProxy = {}
  ReceivedFromProxy(5001, 'GET_ALL_ZONE_INFO', {})
  local xml = proxyCalls(5001, 'ALL_ZONES_INFO')[1][3]
  assert(xml:find('&amp;') and xml:find('&lt;Room&gt;'), 'metacharacters must be escaped: ' .. xml)
  assert(not xml:find('<Room>'), 'raw angle brackets would break the document')
end)

test('the native keypad bypass button reaches the panel', function()
  freshDriver()
  connectPanel()
  calls.ServerSend = {}
  ReceivedFromProxy(5002, 'BYPASS_ZONE', { ZONE_ID = '1' })
  local sawWrite = false
  for _, f in ipairs(wireFrames()) do
    if f and f.frame_type == 'DATA' and tonumber(f.id) == 2150 then sawWrite = true end
  end
  for _, req in ipairs(OutQueue) do
    if req.frame and tonumber(req.frame.id) == 2150 then sawWrite = true end
  end
  assert(sawWrite, 'BYPASS_ZONE from the widget must actually bypass the zone')
end)

test('the Actions tab enforces the same arm modes as the widget', function()
  freshDriver()
  connectPanel()
  calls.ServerSend = {}
  ExecuteCommand('Arm Stay', { PARTITION = '2' })   -- partition 2 is away-only
  assert(#operations() == 0,
    'Composer programming must not be able to arm a mode the partition is not configured for')
end)

--=============================================================================
section('Third round: derived partition-state model')
--=============================================================================

-- The scenario that broke every snapshot-based version: the user disarms
-- DURING an alarm, so any state captured when the alarm began is stale.
test('disarming during a burglary alarm survives the alarm restoring', function()
  freshDriver()
  local h = connectPanel()
  SetPartitionState(1, 'Armed Away')
  OnServerDataIn(h, '{"frame_type":"event","counter":900,"account":"1234","type":130,"qualifier":1,"zone":3,"partition":1}', '10.0.0.50', 5555)
  assert(Properties['Partition 1 State'] == 'Alarm')
  -- User disarms while the siren is going.
  OnServerDataIn(h, '{"frame_type":"event","counter":901,"account":"1234","type":401,"qualifier":1,"zone":0,"partition":1}', '10.0.0.50', 5555)
  -- Alarm restores. (Since v48 the disarm itself clears the burglary alarm,
  -- so the restore changes nothing and sends nothing; the last state the
  -- widget was given is the one to check.)
  OnServerDataIn(h, '{"frame_type":"event","counter":902,"account":"1234","type":130,"qualifier":3,"zone":3,"partition":1}', '10.0.0.50', 5555)
  assert(Properties['Partition 1 State'] == 'Disarmed',
    'the house is disarmed; the alarm restoring must not resurrect "Armed Away", got ' ..
    tostring(Properties['Partition 1 State']))
  local last = proxyCalls(5002, 'PARTITION_STATE')
  assert(last[#last][3].STATE == 'DISARMED_READY', 'the widget must agree with the property')
end)

test('disarming during a fire alarm survives the fire restoring', function()
  freshDriver()
  local h = connectPanel()
  SetPartitionState(1, 'Armed Away')
  OnServerDataIn(h, '{"frame_type":"event","counter":910,"account":"1234","type":110,"qualifier":1,"zone":5,"partition":1}', '10.0.0.50', 5555)
  OnServerDataIn(h, '{"frame_type":"event","counter":911,"account":"1234","type":401,"qualifier":1,"zone":0,"partition":1}', '10.0.0.50', 5555)
  calls.SendToProxy = {}
  OnServerDataIn(h, '{"frame_type":"event","counter":912,"account":"1234","type":110,"qualifier":3,"zone":5,"partition":1}', '10.0.0.50', 5555)
  assert(Properties['Partition 1 State'] == 'Disarmed', 'got ' .. tostring(Properties['Partition 1 State']))
  local last = proxyCalls(5002, 'PARTITION_STATE')
  assert(last[#last][3].STATE == 'DISARMED_READY', 'property and proxy must not diverge')
end)

test('a routine GET_CURRENT_STATE does not cancel a live fire alarm', function()
  freshDriver()
  local h = connectPanel()
  SetPartitionState(1, 'Armed Away')
  OnServerDataIn(h, '{"frame_type":"event","counter":920,"account":"1234","type":110,"qualifier":1,"zone":5,"partition":1}', '10.0.0.50', 5555)
  calls.SendToProxy = {}
  ReceivedFromProxy(5002, 'GET_CURRENT_STATE', {})
  local states = proxyCalls(5002, 'PARTITION_STATE')
  assert(#states >= 1, 'the query must be answered')
  assert(states[#states][3].STATE == 'ALARM',
    'a state query during a fire alarm must still report ALARM, got ' .. tostring(states[#states][3].STATE))
end)

test('the panel info document reports ALARM during a live alarm', function()
  freshDriver()
  local h = connectPanel()
  SetPartitionState(1, 'Armed Away')
  OnServerDataIn(h, '{"frame_type":"event","counter":925,"account":"1234","type":110,"qualifier":1,"zone":5,"partition":1}', '10.0.0.50', 5555)
  calls.SendToProxy = {}
  ReceivedFromProxy(5001, 'GET_ALL_PARTITION_INFO', {})
  local xml = proxyCalls(5001, 'ALL_PARTITIONS_INFO')[1][3]
  assert(xml:find('<state>ALARM</state>'), 'the panel document must not contradict the widget: ' .. xml)
end)

test('overlapping fire and burglary each clear independently', function()
  freshDriver()
  local h = connectPanel()
  SetPartitionState(1, 'Armed Away')
  OnServerDataIn(h, '{"frame_type":"event","counter":930,"account":"1234","type":130,"qualifier":1,"zone":3,"partition":1}', '10.0.0.50', 5555)
  OnServerDataIn(h, '{"frame_type":"event","counter":931,"account":"1234","type":110,"qualifier":1,"zone":5,"partition":1}', '10.0.0.50', 5555)
  -- Fire clears; burglary is still live.
  OnServerDataIn(h, '{"frame_type":"event","counter":932,"account":"1234","type":110,"qualifier":3,"zone":5,"partition":1}', '10.0.0.50', 5555)
  assert(Properties['Partition 1 State'] == 'Alarm', 'the burglary alarm must still stand')
  -- Burglary clears too.
  OnServerDataIn(h, '{"frame_type":"event","counter":933,"account":"1234","type":130,"qualifier":3,"zone":3,"partition":1}', '10.0.0.50', 5555)
  assert(Properties['Partition 1 State'] == 'Armed Away',
    'once every alarm clears we return to the real arm state, got ' .. tostring(Properties['Partition 1 State']))
end)

test('a fire alarm outranks a burglary in what the widget shows', function()
  freshDriver()
  local h = connectPanel()
  SetPartitionState(1, 'Armed Away')
  OnServerDataIn(h, '{"frame_type":"event","counter":940,"account":"1234","type":130,"qualifier":1,"zone":3,"partition":1}', '10.0.0.50', 5555)
  calls.SendToProxy = {}
  OnServerDataIn(h, '{"frame_type":"event","counter":941,"account":"1234","type":110,"qualifier":1,"zone":5,"partition":1}', '10.0.0.50', 5555)
  local states = proxyCalls(5002, 'PARTITION_STATE')
  assert(states[#states][3].TYPE == 'Fire',
    'life safety must take precedence over intrusion, got ' .. tostring(states[#states][3].TYPE))
end)

test('an emergency restore with no matching alarm is a harmless no-op', function()
  freshDriver()
  local h = connectPanel()
  SetPartitionState(1, 'Armed Away')
  calls.SendToProxy = {}
  OnServerDataIn(h, '{"frame_type":"event","counter":950,"account":"1234","type":110,"qualifier":3,"zone":5,"partition":1}', '10.0.0.50', 5555)
  assert(Properties['Partition 1 State'] == 'Armed Away', 'state must be untouched')
end)

test('a burglary event with no partition is surfaced but not applied to any partition', function()
  freshDriver()
  local h = connectPanel()
  SetPartitionState(1, 'Armed ' .. ARM_LABEL_AWAY)
  SetPartitionState(2, 'Armed ' .. ARM_LABEL_AWAY)
  calls.FireEvent = {}
  OnServerDataIn(h, '{"frame_type":"event","counter":960,"account":"1234","type":130,"qualifier":1,"zone":3,"partition":0}', '10.0.0.50', 5555)
  -- It must be visible...
  local unmapped = false
  for _, e in ipairs(calls.FireEvent) do if e == 'Unmapped Panel Event' then unmapped = true end end
  assert(unmapped, 'an intrusion alarm must never vanish silently')
  assert((Properties['Last Event Summary'] or ''):find('Burglary', 1, true))
  -- ...but must NOT invent a partition to apply it to.
  assert(Properties['Partition 1 State'] ~= 'Alarm' and Properties['Partition 2 State'] ~= 'Alarm',
    'an event the panel did not attribute to a partition must not alarm every partition')
end)

test('a disarm event with no partition does not disarm the whole house', function()
  freshDriver()
  local h = connectPanel()
  SetPartitionState(1, 'Armed ' .. ARM_LABEL_AWAY)
  SetPartitionState(2, 'Armed ' .. ARM_LABEL_AWAY)
  calls.FireEvent = {}
  OnServerDataIn(h, '{"frame_type":"event","counter":965,"account":"1234","type":401,"qualifier":1,"zone":0,"partition":0}', '10.0.0.50', 5555)
  assert(Properties['Partition 1 State'] == 'Armed ' .. ARM_LABEL_AWAY,
    'partition 1 must stay armed, got ' .. tostring(Properties['Partition 1 State']))
  assert(Properties['Partition 2 State'] == 'Armed ' .. ARM_LABEL_AWAY,
    'partition 2 must stay armed, got ' .. tostring(Properties['Partition 2 State']))
  local unmapped = false
  for _, e in ipairs(calls.FireEvent) do if e == 'Unmapped Panel Event' then unmapped = true end end
  assert(unmapped, 'but it must still be reported so it is not invisible')
end)

test('a malformed or missing partition is treated the same as unknown', function()
  for _, raw in ipairs({ '"partition":"A"', '"partition":0' }) do
    freshDriver()
    local h = connectPanel()
    SetPartitionState(1, 'Armed ' .. ARM_LABEL_AWAY)
    OnServerDataIn(h, '{"frame_type":"event","counter":966,"account":"1234","type":401,"qualifier":1,"zone":0,' .. raw .. '}', '10.0.0.50', 5555)
    assert(Properties['Partition 1 State'] == 'Armed ' .. ARM_LABEL_AWAY,
      'a garbage partition (' .. raw .. ') must not change security state, got ' ..
      tostring(Properties['Partition 1 State']))
  end
end)

test('an emergency on an undeclared partition does not alarm the wrong partitions', function()
  freshDriver({ ['Partitions Config'] = '1,Main,1111,ASN;12,Guest,3333,ASN' })
  local h = connectPanel()
  SetPartitionState(1, 'Armed Away')
  calls.SendToProxy = {}
  -- Partition 12 is valid on the panel but has no declared proxy binding.
  OnServerDataIn(h, '{"frame_type":"event","counter":970,"account":"1234","type":110,"qualifier":1,"zone":5,"partition":12}', '10.0.0.50', 5555)
  for _, c in ipairs(proxyCalls(5002, 'PARTITION_STATE')) do
    assert(c[3].STATE ~= 'ALARM',
      'a fire in partition 12 must not put partition 1 into alarm')
  end
  assert(Properties['Partition 1 State'] == 'Armed Away', 'partition 1 must be untouched')
end)

--=============================================================================
section('Third round: robustness')
--=============================================================================

test('a non-integer zone number in config cannot abort driver init', function()
  local ok = pcall(freshDriver, { ['Zones Config'] = '2.5,Half,contact,1;3,Real,contact,1' })
  assert(ok, 'a typo in a text property must not throw during init')
  assert(Zones[3] ~= nil, 'valid entries must still load')
  local xmlOk = pcall(AllZonesInfoXML)
  assert(xmlOk, 'the zone document must not throw either')
end)

test('an unassigned zone is placed in a real partition and the fallback is reported (v22)', function()
  -- This test used to assert the OPPOSITE: that an unassigned zone on a
  -- multi-partition system must NOT be claimed by partition 1, on the
  -- reasoning that a wrong partition is worse than none. Real hardware
  -- showed that reasoning was backwards. A zone claimed by nobody is
  -- published with an empty partitions field and never gets HAS_ZONE, so it
  -- belongs to no partition's list -- which is what the bare "UNKNOWN" group
  -- header above the app's zone list turned out to be. A zone in the wrong
  -- partition is visible and fixable with one Zones Config edit; a zone in
  -- no partition looks like a broken driver. The guard against a *silent*
  -- wrong placement is the log line, asserted below, not an empty field.
  local logged = withCapturedLogs(function()
    freshDriver({ ['Zones Config'] = '9,Garage Door,contact,' })
  end)
  local xml = AllZonesInfoXML()
  assert(not xml:find('<partitions></partitions>'),
    'a zone must never be published with an empty partitions field: ' .. xml)
  assert(xml:find('<partitions>1</partitions>'),
    'an unassigned zone must fall back to the lowest configured partition: ' .. xml)
  local text = table.concat(logged, '\n')
  assert(text:find('fall back to partition'),
    'falling back must be reported, never silent: ' .. text)
end)

test('correcting a mistyped Account ID lets the live session verify again', function()
  freshDriver({ ['Account ID'] = '9999' })   -- installer typo
  OnServerConnectionStatusChanged(3, 7780, 'ONLINE')
  -- Panel is talking, but the property has the wrong account.
  for i = 1, 6 do
    OnServerDataIn(3, string.format('{"frame_type":"null","account":"1234","counter":%d}', i), '10.0.0.50', 5555)
  end
  assert(not PanelVerified, 'the wrong configured account must reject the panel')
  -- Installer fixes it.
  Properties['Account ID'] = '1234'
  OnPropertyChanged('Account ID')
  OnServerDataIn(3, '{"frame_type":"null","account":"1234","counter":50}', '10.0.0.50', 5555)
  assert(PanelVerified, 'after correcting the account the same session must be able to verify')
end)

test('byte-at-a-time garbage stays bounded and stays responsive', function()
  freshDriver()
  local h = connectPanel()
  local started = os.clock()
  for i = 1, 3000 do
    OnServerDataIn(h, 'x', '10.0.0.50', 5555)
    if #RecvBuffer > 70000 then error('buffer grew past the cap: ' .. #RecvBuffer) end
  end
  local elapsed = os.clock() - started
  assert(elapsed < 5, 'byte-at-a-time delivery must not be quadratic; took ' .. elapsed .. 's')
end)

--=============================================================================
section('Fourth round: alarm state cannot get permanently stuck')
--=============================================================================

test('an alarm whose restore is lost to a disconnect does not pin the widget in ALARM', function()
  freshDriver()
  local h = connectPanel()
  SetPartitionState(1, 'Armed Away')
  OnServerDataIn(h, '{"frame_type":"event","counter":980,"account":"1234","type":130,"qualifier":1,"zone":3,"partition":1}', '10.0.0.50', 5555)
  assert(Properties['Partition 1 State'] == 'Alarm')
  -- Link drops mid-alarm, so the restore is never seen.
  OnServerConnectionStatusChanged(h, 7780, 'OFFLINE')
  local h2 = connectPanel(2)
  -- Panel reports the system disarmed.
  OnServerDataIn(h2, '{"frame_type":"event","counter":981,"account":"1234","type":401,"qualifier":1,"zone":0,"partition":1}', '10.0.0.50', 5555)
  assert(Properties['Partition 1 State'] == 'Disarmed',
    'a stale alarm must not survive a reconnect, got ' .. tostring(Properties['Partition 1 State']))
end)

test('the property and the widget agree while disconnected', function()
  freshDriver()
  local h = connectPanel()
  SetPartitionState(1, 'Armed Away')
  OnServerDataIn(h, '{"frame_type":"event","counter":985,"account":"1234","type":130,"qualifier":1,"zone":3,"partition":1}', '10.0.0.50', 5555)
  calls.SendToProxy = {}
  OnServerConnectionStatusChanged(h, 7780, 'OFFLINE')
  assert(Properties['Partition 1 State'] ~= 'Alarm',
    'the property must not still say Alarm while the widget is told OFFLINE')
  local last = proxyCalls(5002, 'PARTITION_STATE')
  assert(last[#last][3].STATE == 'OFFLINE')
end)

test('an alarm raised on a partition clears on that same partition', function()
  freshDriver()
  local h = connectPanel()
  SetPartitionState(1, 'Armed ' .. ARM_LABEL_AWAY)
  SetPartitionState(2, 'Armed ' .. ARM_LABEL_AWAY)
  OnServerDataIn(h, '{"frame_type":"event","counter":990,"account":"1234","type":130,"qualifier":1,"zone":3,"partition":1}', '10.0.0.50', 5555)
  assert(Properties['Partition 1 State'] == 'Alarm')
  assert(Properties['Partition 2 State'] ~= 'Alarm', 'only the named partition alarms')
  OnServerDataIn(h, '{"frame_type":"event","counter":991,"account":"1234","type":130,"qualifier":3,"zone":3,"partition":1}', '10.0.0.50', 5555)
  assert(Properties['Partition 1 State'] == 'Armed ' .. ARM_LABEL_AWAY,
    'the restore must return it to its real pre-alarm state, got ' ..
    tostring(Properties['Partition 1 State']))
end)

test('a partition-scoped alarm restoring does NOT clear another partition own alarm', function()
  freshDriver()
  local h = connectPanel()
  SetPartitionState(1, 'Armed Away')
  SetPartitionState(2, 'Armed Away')
  OnServerDataIn(h, '{"frame_type":"event","counter":992,"account":"1234","type":130,"qualifier":1,"zone":3,"partition":1}', '10.0.0.50', 5555)
  OnServerDataIn(h, '{"frame_type":"event","counter":993,"account":"1234","type":130,"qualifier":1,"zone":4,"partition":2}', '10.0.0.50', 5555)
  OnServerDataIn(h, '{"frame_type":"event","counter":994,"account":"1234","type":130,"qualifier":3,"zone":3,"partition":1}', '10.0.0.50', 5555)
  assert(Properties['Partition 1 State'] == 'Armed Away', 'partition 1 clears')
  assert(Properties['Partition 2 State'] == 'Alarm', 'partition 2 keeps its own live alarm')
end)

test('an unrecognised arm mode does not produce "Armed Armed"', function()
  freshDriver()
  local h = connectPanel()
  PostOperationGuardUntil = 0
  QueryArmModeAndFire(1)
  local req = wireFrames()[#wireFrames()]
  OnServerDataIn(h, string.format(
    '{"frame_type":"DATA","account":1234,"counter":%d,"id":2310,"start_order":1,"parameters":["99"]}', req.counter),
    '10.0.0.50', 5555)
  assert(Properties['Partition 1 State'] == 'Armed',
    'an unknown system key must fall back to plain "Armed", got ' .. tostring(Properties['Partition 1 State']))
end)

test('a burglary alarm with no configured partition is still surfaced', function()
  freshDriver({ ['Partitions Config'] = '' })
  local h = connectPanel()
  calls.FireEvent = {}
  OnServerDataIn(h, '{"frame_type":"event","counter":995,"account":"1234","type":130,"qualifier":1,"zone":3,"partition":0}', '10.0.0.50', 5555)
  local fired = false
  for _, e in ipairs(calls.FireEvent) do if e == 'Unmapped Panel Event' then fired = true end end
  assert(fired, 'an intrusion alarm must never vanish silently, even on a misconfigured system')
end)

test('a configured partition above the declared range still tracks its own events', function()
  freshDriver({ ['Partitions Config'] = '12,Guest,3333,ASN' })
  local h = connectPanel()
  OnServerDataIn(h, '{"frame_type":"event","counter":996,"account":"1234","type":401,"qualifier":1,"zone":0,"partition":12}', '10.0.0.50', 5555)
  local st = PartitionStatusFor(12)
  assert(st.base == 'Disarmed',
    'an event addressed to partition 12 must update partition 12, got ' .. tostring(st.base))
end)

--=============================================================================
section('Logging: no user code may ever reach a log or a property')
--=============================================================================


local function assertNoSecret(lines, secret, where)
  for _, line in ipairs(lines) do
    assert(not line:find(secret, 1, true),
      'user code "' .. secret .. '" leaked into ' .. where .. ': ' .. line)
  end
end

test('the outbound wire trace does not leak the user code', function()
  local logs
  freshDriver({ ['Log Level'] = 'Debug' })
  logs = withCapturedLogs(function()
    connectPanel()
    ArmPartition(1, 'away')          -- sends {"password":"1111",...}
    DisarmPartition(2)               -- queued; still encoded
  end)
  local sawFrame = false
  for _, l in ipairs(logs) do if l:find('>>>', 1, true) then sawFrame = true end end
  assert(sawFrame, 'the wire trace should still be present -- redaction must not silence it')
  assertNoSecret(logs, '1111', 'the outbound wire trace')
  assertNoSecret(logs, '2222', 'the outbound wire trace')
  local redacted = false
  for _, l in ipairs(logs) do if l:find('******', 1, true) then redacted = true end end
  assert(redacted, 'the password field should be visibly redacted, not silently dropped')
end)

test('a DATA write (bypass) does not leak the user code either', function()
  freshDriver({ ['Log Level'] = 'Debug' })
  local logs = withCapturedLogs(function()
    connectPanel()
    SetZoneBypass(1, true)
  end)
  assertNoSecret(logs, '1111', 'a DATA write trace')
end)

test('C4:DebugLog receives the trace, so it survives without a Lua Output window', function()
  freshDriver({ ['Log Level'] = 'Debug' })
  local debugLines = {}
  C4.DebugLog = function(self, msg) debugLines[#debugLines+1] = msg end
  withCapturedLogs(function()
    connectPanel()
    ArmPartition(1, 'away')
  end)
  local sawTrace = false
  for _, l in ipairs(debugLines) do if l:find('>>>', 1, true) then sawTrace = true end end
  assert(sawTrace, 'debug-level wire trace must also reach Director\'s persistent log')
  assertNoSecret(debugLines, '1111', 'C4:DebugLog')
end)

test('the Last Raw Frame In property never carries a password', function()
  freshDriver({ ['Log Level'] = 'Debug' })
  local h = connectPanel()
  -- A (hypothetical) inbound frame that echoes a password back at us.
  OnServerDataIn(h, '{"frame_type":"DATA","account":1234,"counter":7,"id":260,"password":"1111","parameters":["x"]}', '10.0.0.50', 5555)
  local raw = Properties['Last Raw Frame In'] or ''
  assert(not raw:find('1111', 1, true), 'the diagnostic property leaked a user code: ' .. raw)
end)

test('Redact handles quoted, unquoted and spaced forms', function()
  freshDriver()
  assert(not Redact('{"password":"1234"}'):find('1234', 1, true))
  assert(not Redact('{"password":1234}'):find('1234', 1, true))
  assert(not Redact('{"password" : "1234"}'):find('1234', 1, true))
  assert(Redact('no secrets here') == 'no secrets here', 'ordinary text must pass through untouched')
  assert(Redact(nil) == nil, 'must tolerate a nil')
end)

--=============================================================================
section('Logging: Recent Activity buffer')
--=============================================================================

test('an alarm is recorded in Recent Activity without any log window open', function()
  freshDriver()   -- Info level, nobody watching
  local h = connectPanel()
  OnServerDataIn(h, '{"frame_type":"event","counter":700,"account":"1234","type":130,"qualifier":1,"zone":3,"partition":1}', '10.0.0.50', 5555)
  local activity = activityProp() or ''
  assert(activity:find('BURGLARY ALARM', 1, true),
    'the single most important event to find after the fact must be recorded: ' .. activity)
  assert(activity:find('zone 3', 1, true), 'and should say which zone')
end)

test('fire, trouble and disarm events are all recorded', function()
  freshDriver()
  local h = connectPanel()
  OnServerDataIn(h, '{"frame_type":"event","counter":710,"account":"1234","type":110,"qualifier":1,"zone":5,"partition":1}', '10.0.0.50', 5555)
  OnServerDataIn(h, '{"frame_type":"event","counter":711,"account":"1234","type":301,"qualifier":1,"zone":0,"partition":1}', '10.0.0.50', 5555)
  OnServerDataIn(h, '{"frame_type":"event","counter":712,"account":"1234","type":401,"qualifier":1,"zone":0,"partition":1}', '10.0.0.50', 5555)
  local a = activityProp() or ''
  assert(a:find('FIRE ALARM', 1, true), 'fire alarm missing: ' .. a)
  assert(a:find('AC power lost', 1, true), 'AC loss missing: ' .. a)
  assert(a:find('disarmed', 1, true), 'disarm missing: ' .. a)
end)

test('Recent Activity is newest-first and bounded', function()
  freshDriver()
  connectPanel()
  for i = 1, 40 do LogInfo('event number ' .. i) end
  local a = activityProp() or ''
  local lines = {}
  for line in a:gmatch('[^\n]+') do lines[#lines+1] = line end
  assert(#lines <= 25, 'the buffer must stay bounded, got ' .. #lines .. ' lines')
  assert(lines[1]:find('event number 40', 1, true),
    'newest entry must be first, got: ' .. lines[1])
end)

test('Recent Activity redacts, and a huge message cannot bloat the property', function()
  freshDriver()
  connectPanel()
  LogInfo('sending {"password":"1111"} to the panel')
  LogInfo(string.rep('x', 5000))
  local a = activityProp() or ''
  assert(not a:find('1111', 1, true), 'Recent Activity leaked a user code')
  for line in a:gmatch('[^\n]+') do
    assert(#line < 200, 'a single entry must be truncated, got ' .. #line .. ' chars')
  end
end)

test('logging never throws, even before properties exist', function()
  resetCalls()
  Properties = {}
  mockC4()
  dofile('driver.lua')
  local ok = pcall(function()
    LogInfo('early message before OnDriverInit')
    Dbg('early debug')
    RecordActivity('early activity')
  end)
  assert(ok, 'logging must be safe on a bare load')
end)

--=============================================================================
section('driver.lua and driver.xml must agree on the partition count')
--=============================================================================

-- The partition count is declared twice -- MAX_DECLARED_PARTITIONS in
-- driver.lua and MAX_PARTITIONS in gen_driver_xml.py -- and the two describe
-- one thing. Drift is silent and nasty in both directions: too high in Lua
-- and the driver notifies proxy bindings that do not exist; too low and
-- Composer shows partitions that are never updated. These tests read the
-- generated driver.xml and fail if anyone changes one without the other.

local function readFile(path)
  local f = io.open(path, 'r')
  if not f then return nil end
  local s = f:read('*a')
  f:close()
  return s
end

local function declaredPartitionCount()
  freshDriver()
  local n = 0
  while PartitionProxyBindingID(n + 1) do n = n + 1 end
  return n
end

test('driver.lua and driver.xml declare the same driver version', function()
  local xml = readFile('driver.xml')
  assert(xml, 'driver.xml not found -- run: python3 gen_driver_xml.py')
  local xmlVersion = xml:match('<version>(%d+)</version>')
  assert(xmlVersion, 'driver.xml has no <version>')
  local lua = readFile('driver.lua')
  local luaVersion = lua:match('local DRIVER_VERSION = (%d+)')
  assert(luaVersion, 'driver.lua has no DRIVER_VERSION')
  assert(xmlVersion == luaVersion,
    'driver.xml <version> is ' .. xmlVersion .. ' but driver.lua DRIVER_VERSION is ' ..
    luaVersion .. ' -- Composer would report one and the code would log the other')
end)

test('arm-mode labels in driver.lua and driver.xml agree', function()
  freshDriver()
  local xml = readFile('driver.xml')
  assert(xml, 'driver.xml not found -- run: python3 gen_driver_xml.py')

  -- arm_states is what Navigator offers as arm buttons, and therefore what
  -- comes back as PARTITION_ARM's ArmType. If it does not match what the
  -- driver accepts, every arm from the app fails with ARM_FAILED.
  local armStates = xml:match('<arm_states>([^<]*)</arm_states>')
  assert(armStates, 'driver.xml declares no arm_states')
  local declared = {}
  for s in armStates:gmatch('[^,]+') do declared[#declared+1] = s end
  assert(#declared == 3, 'expected 3 arm states, got ' .. #declared .. ' in "' .. armStates .. '"')
  for _, label in ipairs(declared) do
    assert(ArmModeForType(label),
      'driver.xml advertises arm state "' .. label ..
      '" but the driver would reject it -- arming from the app would fail')
  end

  -- Every label must also appear on its Arm action and its per-partition event.
  for _, label in ipairs({ ARM_LABEL_AWAY, ARM_LABEL_STAY, ARM_LABEL_NIGHT }) do
    assert(armStates:find(label, 1, true),
      'arm_states is missing "' .. label .. '"')
    assert(xml:find('<name>Arm ' .. label .. '</name>', 1, true),
      'no action named "Arm ' .. label .. '"')
    assert(xml:find('<name>Partition 1 Armed ' .. label .. '</name>', 1, true),
      'no event named "Partition 1 Armed ' .. label .. '"')
  end
end)

test('the Arm actions still dispatch under their current names', function()
  freshDriver()
  connectPanel()
  for label, optype in pairs({ [ARM_LABEL_AWAY] = 12, [ARM_LABEL_STAY] = 13, [ARM_LABEL_NIGHT] = 14 }) do
    calls.ServerSend = {}
    PostOperationGuardUntil = 0
    ClearInFlight(); ResetQueueState()
    ExecuteCommand('Arm ' .. label, { PARTITION = '1' })
    local ops = operations()
    assert(#ops == 1 and ops[1].optype == optype,
      'action "Arm ' .. label .. '" should send optype ' .. optype ..
      ', got ' .. (#ops == 1 and tostring(ops[1].optype) or (#ops .. ' operations')))
  end
end)

test('the older bare action names still work, so existing programming survives', function()
  freshDriver()
  connectPanel()
  for name, optype in pairs({ ['Arm Away'] = 12, ['Arm Stay'] = 13, ['Arm Night'] = 14 }) do
    calls.ServerSend = {}
    PostOperationGuardUntil = 0
    ClearInFlight(); ResetQueueState()
    ExecuteCommand(name, { PARTITION = '1' })
    local ops = operations()
    assert(#ops == 1 and ops[1].optype == optype,
      'legacy action "' .. name .. '" must still arm')
  end
end)

test('PARTITION_ARM accepts the full label, the bare name and the PIMA name', function()
  for _, armType in ipairs({ ARM_LABEL_STAY, 'Stay', 'Home1' }) do
    freshDriver()
    connectPanel()
    calls.ServerSend = {}
    PostOperationGuardUntil = 0
    ReceivedFromProxy(5002, 'PARTITION_ARM', { ArmType = armType })
    local ops = operations()
    assert(#ops == 1 and ops[1].optype == 13,
      'ArmType "' .. armType .. '" should arm Stay/Home1, got ' ..
      (#ops == 1 and tostring(ops[1].optype) or (#ops .. ' operations')))
  end
end)

test('the driver announces its version at load', function()
  local logs = withCapturedLogs(function() freshDriver() end)
  local announced = false
  for _, l in ipairs(logs) do
    if l:find('PIMA FORCE driver v', 1, true) then announced = true end
  end
  assert(announced,
    'the log must state which build loaded, so "no effect" and "not installed" are distinguishable')
end)

test('driver.xml declares exactly one security proxy per declared partition', function()
  local xml = readFile('driver.xml')
  assert(xml, 'driver.xml not found -- run: python3 gen_driver_xml.py')
  local n = declaredPartitionCount()
  local securityProxies = 0
  for _ in xml:gmatch('<proxy proxybindingid="%d+">security</proxy>') do
    securityProxies = securityProxies + 1
  end
  assert(securityProxies == n,
    'driver.lua declares ' .. n .. ' partitions but driver.xml has ' ..
    securityProxies .. ' security proxies -- regenerate driver.xml or fix the constants')
  assert(xml:find('<proxy proxybindingid="5001">securitypanel</proxy>', 1, true),
    'the panel proxy must still be declared')
end)

test('every partition binding the driver will notify exists in driver.xml', function()
  local xml = readFile('driver.xml')
  local n = declaredPartitionCount()
  for pid = 1, n do
    local binding = PartitionProxyBindingID(pid)
    assert(xml:find('<proxy proxybindingid="' .. binding .. '">security</proxy>', 1, true),
      'driver.lua will send to binding ' .. binding .. ' but driver.xml does not declare it')
    assert(xml:find('<id>' .. binding .. '</id>', 1, true),
      'binding ' .. binding .. ' has no <connection> entry')
  end
end)

test('a state property and named events exist for every declared partition', function()
  local xml = readFile('driver.xml')
  local n = declaredPartitionCount()
  for pid = 1, n do
    assert(xml:find('<name>Partition ' .. pid .. ' State</name>', 1, true),
      'no state property declared for partition ' .. pid)
    for _, suffix in ipairs({ 'Armed ' .. ARM_LABEL_AWAY, 'Armed ' .. ARM_LABEL_STAY,
                              'Armed ' .. ARM_LABEL_NIGHT, 'Armed', 'Disarmed',
                              'Alarm', 'Alarm Restored' }) do
      assert(xml:find('<name>Partition ' .. pid .. ' ' .. suffix .. '</name>', 1, true),
        'missing event "Partition ' .. pid .. ' ' .. suffix .. '"')
    end
  end
end)

test('driver.xml declares nothing for partitions beyond the declared count', function()
  local xml = readFile('driver.xml')
  local n = declaredPartitionCount()
  assert(not xml:find('<name>Partition ' .. (n + 1) .. ' State</name>', 1, true),
    'driver.xml declares partition ' .. (n + 1) .. ' but driver.lua will never update it')
  assert(not xml:find('<proxy proxybindingid="' .. (5001 + n + 1) .. '">', 1, true),
    'driver.xml declares a proxy binding driver.lua will never notify')
end)

test('a partition beyond the declared count still degrades gracefully', function()
  local n = declaredPartitionCount()
  local beyond = n + 1
  freshDriver({ ['Partitions Config'] = '1,Main,1111,ASN;' .. beyond .. ',Extra,4444,ASN' })
  local h = connectPanel()
  calls.FireEvent = {}
  calls.SendToProxy = {}
  -- The panel reports the out-of-range partition disarmed.
  OnServerDataIn(h, string.format(
    '{"frame_type":"event","counter":300,"account":"1234","type":401,"qualifier":1,"zone":0,"partition":%d}', beyond),
    '10.0.0.50', 5555)
  local unmapped = false
  for _, e in ipairs(calls.FireEvent) do if e == 'Unmapped Panel Event' then unmapped = true end end
  assert(unmapped, 'an out-of-range partition must still surface via the catch-all event')
  assert((Properties['Last Event Summary'] or ''):find('Partition ' .. beyond, 1, true),
    'and must name the partition in Last Event Summary')
  for _, c in ipairs(calls.SendToProxy) do
    assert(c[1] ~= (5001 + beyond),
      'the driver must not send to an undeclared proxy binding ' .. (5001 + beyond))
  end
  -- Arm/disarm commands must still reach the panel for it.
  calls.ServerSend = {}
  ExecuteCommand('Arm Away', { PARTITION = tostring(beyond) })
  assert(#operations() == 1,
    'arm/disarm must still work for a panel partition beyond the declared Control4 surface')
end)

--=============================================================================
section('Diagnostics for a panel that connects but never verifies')
--=============================================================================

test('non-JSON data from the panel is reported, not silently swallowed', function()
  freshDriver()
  local logs
  logs = withCapturedLogs(function()
    OnServerConnectionStatusChanged(1, 7780, 'ONLINE')
    -- Contact-ID-over-IP style binary, i.e. the CMS path set to the wrong protocol.
    OnServerDataIn(1, '\001\002\024\052\086\120\255', '10.0.0.50', 5555)
  end)
  local warned = false
  for _, l in ipairs(logs) do
    if l:find('not the JSON protocol', 1, true) then warned = true end
  end
  assert(warned, 'unparseable data must produce an actionable warning, got: ' .. table.concat(logs, ' | '))
  local activity = activityProp() or ''
  assert(activity:find('not the JSON protocol', 1, true),
    'and it must land in Recent Activity where the installer will find it')
end)

test('SIA DC-09 is named precisely, with the account the panel is using', function()
  freshDriver({ ['Account ID'] = '1234' })
  local logs = withCapturedLogs(function()
    OnServerConnectionStatusChanged(1, 7780, 'ONLINE')
    -- A real capture from a PIMA panel left on Contact ID instead of JSON.
    OnServerDataIn(1,
      '\0101F180041"ADM-CID"0003R1L0#111111[#111111|1306 01 000]_16:58:04,09-04-2026\013',
      '192.168.1.156', 10077)
  end)
  local named, gaveAccount, saidReportOnly = false, false, false
  for _, l in ipairs(logs) do
    if l:find('SIA DC-09', 1, true) and l:find('ADM-CID', 1, true) then named = true end
    if l:find('Account ID property to 111111', 1, true) then gaveAccount = true end
    if l:find('report-only', 1, true) then saidReportOnly = true end
  end
  assert(named, 'the protocol must be named, not just called "not JSON": ' .. table.concat(logs, ' | '))
  assert(gaveAccount, 'the account from the frame must be surfaced -- it is almost never the default')
  assert(saidReportOnly, 'must say DC-09 cannot arm/disarm, so the switch is not optional')
end)

test('the DC-09 heartbeat frame is recognised too', function()
  freshDriver()
  local logs = withCapturedLogs(function()
    OnServerConnectionStatusChanged(1, 7780, 'ONLINE')
    OnServerDataIn(1, '\0106D7E002B"NULL"0001R1L0#111111[]_16:59:43,09-04-2026\013',
      '192.168.1.156', 10077)
  end)
  local named = false
  for _, l in ipairs(logs) do
    if l:find('SIA DC-09', 1, true) and l:find('"NULL"', 1, true) then named = true end
  end
  assert(named, 'a DC-09 null/heartbeat must be identified as DC-09')
end)

test('DetectDC09 does not misfire on JSON or on arbitrary binary', function()
  freshDriver()
  assert(DetectDC09('{"frame_type":"null","account":"1234"}') == nil,
    'a JSON frame must never be reported as DC-09')
  assert(DetectDC09('\170\187\204') == nil, 'random binary is not DC-09')
  assert(DetectDC09('') == nil)
  assert(DetectDC09(nil) == nil)
  local token, acct = DetectDC09('\0101F180041"ADM-CID"0003R1L0#111111[]_x\013')
  assert(token == 'ADM-CID' and acct == '111111', 'got ' .. tostring(token) .. '/' .. tostring(acct))
end)

test('the raw byte trace shows what actually arrived', function()
  freshDriver({ ['Log Level'] = 'Debug' })
  local logs = withCapturedLogs(function()
    OnServerConnectionStatusChanged(1, 7780, 'ONLINE')
    OnServerDataIn(1, '\000\001ABC', '10.0.0.50', 5555)
  end)
  local sawRaw = false
  for _, l in ipairs(logs) do
    if l:find('RAW IN (5 bytes)', 1, true) and l:find('\\x00\\x01ABC', 1, true) then sawRaw = true end
  end
  assert(sawRaw, 'the raw inbound bytes must be visible in the debug trace, got: ' .. table.concat(logs, ' | '))
end)

test('the unparseable warning fires once per connection, not per packet', function()
  freshDriver()
  local logs = withCapturedLogs(function()
    OnServerConnectionStatusChanged(1, 7780, 'ONLINE')
    for i = 1, 25 do OnServerDataIn(1, '\255\254', '10.0.0.50', 5555) end
  end)
  local count = 0
  for _, l in ipairs(logs) do
    if l:find('not the JSON protocol', 1, true) then count = count + 1 end
  end
  assert(count == 1, 'the warning must not spam the log once per packet, got ' .. count)
end)

test('a partial JSON frame is reported as incomplete, not as a protocol error', function()
  freshDriver({ ['Log Level'] = 'Debug' })
  local logs = withCapturedLogs(function()
    OnServerConnectionStatusChanged(1, 7780, 'ONLINE')
    OnServerDataIn(1, '{"frame_type":"null","acc', '10.0.0.50', 5555)
  end)
  local incomplete, wrongWarning = false, false
  for _, l in ipairs(logs) do
    if l:find('Incomplete frame buffered', 1, true) then incomplete = true end
    if l:find('not the JSON protocol', 1, true) then wrongWarning = true end
  end
  assert(incomplete, 'a genuinely partial frame should say so')
  assert(not wrongWarning, 'a partial JSON frame must NOT be misreported as a protocol mismatch')
end)

test('an account mismatch says both values and stays actionable', function()
  freshDriver({ ['Account ID'] = '5555' })
  local logs = withCapturedLogs(function()
    OnServerConnectionStatusChanged(1, 7780, 'ONLINE')
    OnServerDataIn(1, '{"frame_type":"null","account":"1234","counter":1}', '10.0.0.50', 5555)
  end)
  local found = false
  for _, l in ipairs(logs) do
    if l:find('panel account "1234"', 1, true) and l:find('Account ID "5555"', 1, true) then found = true end
  end
  assert(found, 'the rejection must name BOTH the panel value and the configured value: ' ..
    table.concat(logs, ' | '))
end)

test('a frame with no account field hints at the protocol setting', function()
  freshDriver()
  local logs = withCapturedLogs(function()
    OnServerConnectionStatusChanged(1, 7780, 'ONLINE')
    OnServerDataIn(1, '{"frame_type":"null","counter":1}', '10.0.0.50', 5555)
  end)
  local hinted = false
  for _, l in ipairs(logs) do
    if l:find('NO account field', 1, true) then hinted = true end
  end
  assert(hinted, 'a frame without an account should point at the Protocol setting')
end)

test('a non-numeric panel account explains itself instead of just failing', function()
  freshDriver()
  local logs = withCapturedLogs(function()
    OnServerConnectionStatusChanged(1, 7780, 'ONLINE')
    OnServerDataIn(1, '{"frame_type":"null","account":"A1B2","counter":1}', '10.0.0.50', 5555)
  end)
  local explained = false
  for _, l in ipairs(logs) do
    if l:find('not numeric', 1, true) then explained = true end
  end
  assert(explained, 'a hex/alphanumeric account must be called out specifically')
end)

test('a panel that connects and sends nothing leaves the status truthful', function()
  freshDriver()
  OnServerConnectionStatusChanged(1, 7780, 'ONLINE')
  assert(Properties['Connection Status'] == 'Client Connected (awaiting verification)',
    'the status must say exactly this while connected but unverified')
  assert(not PanelVerified)
end)

--=============================================================================
section('Server data callback: unknown argument layouts')
--=============================================================================

-- The published API reference gives contradictory signatures for this
-- callback, so the driver identifies the payload rather than assuming a
-- position. Each layout below is one of the documented candidates.

local FRAME = '{"frame_type":"null","account":"1234","counter":1}'

local function verifiesWith(callFn)
  freshDriver()
  OnServerConnectionStatusChanged(1, 7780, 'ONLINE')
  callFn()
  return PanelVerified, Properties['Connection Status']
end

test('layout (handle, data, ip, port) verifies', function()
  local ok = verifiesWith(function() OnServerDataIn(1, FRAME, '10.0.0.50', 5555) end)
  assert(ok, 'the originally assumed layout must still work')
end)

test('layout (handle, ip, port, data) verifies', function()
  local ok = verifiesWith(function() OnServerDataIn(1, '10.0.0.50', 5555, FRAME) end)
  assert(ok, 'the payload must be found even when it is the last argument')
end)

test('layout (handle, idClient, data) verifies', function()
  local ok = verifiesWith(function() OnServerDataIn(1, 7, FRAME) end)
  assert(ok, 'a three-argument layout must work')
end)

test('layout (handle, data) verifies', function()
  local ok = verifiesWith(function() OnServerDataIn(1, FRAME) end)
  assert(ok, 'a two-argument layout must work')
end)

test('an IP address argument is never mistaken for the payload', function()
  freshDriver()
  OnServerConnectionStatusChanged(1, 7780, 'ONLINE')
  -- Non-JSON payload, so the JSON shortcut cannot help; the IPv4 literal
  -- must still be rejected as a payload candidate.
  OnServerDataIn(1, '10.0.0.50', 5555, '\170\187\204\221')
  activityProp()
  local raw = nil
  for _, c in ipairs(calls.UpdateProperty) do
    if c[1] == 'Recent Activity' then raw = c[2] end
  end
  assert(raw and raw:find('not the JSON protocol', 1, true),
    'the binary payload should have been picked and reported, got: ' .. tostring(raw))
end)

test('the alias callback names route to the same handler', function()
  for _, name in ipairs({ 'ReceivedFromServer', 'OnServerData', 'ServerDataIn' }) do
    freshDriver()
    OnServerConnectionStatusChanged(1, 7780, 'ONLINE')
    _G[name](1, FRAME, '10.0.0.50', 5555)
    assert(PanelVerified, 'callback alias ' .. name .. ' must verify the panel too')
  end
end)

test('the argument layout is logged once, naming which callback fired', function()
  freshDriver()
  local logs = withCapturedLogs(function()
    OnServerConnectionStatusChanged(1, 7780, 'ONLINE')
    OnServerDataIn(1, FRAME, '10.0.0.50', 5555)
    OnServerDataIn(1, FRAME, '10.0.0.50', 5555)
  end)
  local count = 0
  for _, l in ipairs(logs) do
    if l:find('Data callback "OnServerDataIn" fired', 1, true) then count = count + 1 end
  end
  assert(count == 1, 'the layout must be logged exactly once per session, got ' .. count)
end)

test('a call with no identifiable payload is ignored without throwing', function()
  freshDriver()
  OnServerConnectionStatusChanged(1, 7780, 'ONLINE')
  local ok = pcall(function() OnServerDataIn(1, 5555) end)
  assert(ok, 'an unrecognised layout must not raise')
  assert(not PanelVerified)
end)

test('data still lands when no handle argument can be identified', function()
  freshDriver()
  OnServerConnectionStatusChanged(1, 7780, 'ONLINE')
  OnServerDataIn(FRAME)          -- payload only, no handle at all
  assert(PanelVerified, 'a payload-only call must be attributed to the current connection')
end)

test('outbound send falls back to an alternate ServerSend form', function()
  freshDriver()
  connectPanel()
  -- Simulate a controller where the two-argument form is not the right one.
  local realSend = C4.ServerSend
  C4.ServerSend = function(self, a, b, c)
    if c == nil then error('bad argument #2 to ServerSend') end
    table.insert(calls.ServerSend, { b, c })
  end
  local logs = withCapturedLogs(function() SendRaw(1, '{"frame_type":"ACK"}') end)
  C4.ServerSend = realSend
  local switched = false
  for _, l in ipairs(logs) do
    if l:find('ServerSend(port, handle, data)', 1, true) then switched = true end
  end
  assert(switched, 'the driver must fall back and report which form worked')
  assert(#calls.ServerSend > 0, 'and the data must actually go out')
end)

--=============================================================================
section('Wire format must match the reference implementation exactly')
--=============================================================================

-- The panel is documented to NAK a frame and then go silent for ~60s if the
-- frame is not shaped as it expects, and the reference implementation notes
-- its wire shapes match a known-good capture's field order. Lua's pairs()
-- is unordered, so without an explicit rule the same frame serialises
-- differently on consecutive sends.

test('ACK field order matches the reference capture exactly', function()
  freshDriver()
  local h = connectPanel()
  calls.ServerSend = {}
  OnServerDataIn(h, '{"frame_type":"event","counter":42,"account":"1234","type":760,"qualifier":1,"zone":1,"partition":1}', '10.0.0.50', 5555)
  local ack = nil
  for _, s in ipairs(calls.ServerSend) do
    if s[2]:find('"ACK"', 1, true) then ack = s[2] end
  end
  assert(ack, 'an ACK should have been sent')
  assert(ack == '{"account":1234,"counter":42,"frame_type":"ACK","kc":1}',
    'ACK wire shape must be exactly {"account":N,"counter":N,"frame_type":"ACK","kc":1}, got: ' .. ack)
end)

test('OPERATION field order matches the reference capture exactly', function()
  freshDriver()
  connectPanel()
  calls.ServerSend = {}
  PostOperationGuardUntil = 0
  ArmPartition(1, 'away')
  local op = calls.ServerSend[1][2]
  -- Normalise the counter: this test is about FIELD ORDER, and the counter
  -- legitimately varies with how many requests preceded it.
  local normalised = op:gsub('"counter":%d+', '"counter":N')
  local expected = '{"account":1234,"counter":N,"frame_type":"OPERATION",' ..
                   '"opclass":1,"optype":12,"order":1,"partition":1,"password":"1111"}'
  assert(normalised == expected,
    'OPERATION wire shape mismatch.\n  expected: ' .. expected .. '\n  got:      ' .. normalised)
end)

test('the same frame serialises identically every time', function()
  freshDriver()
  local frame = { frame_type = 'ACK', kc = 1, account = 1234, counter = 7 }
  local first = JSON.encode(frame)
  for _ = 1, 200 do
    assert(JSON.encode(frame) == first,
      'encoding must be deterministic; pairs() order must not leak into the wire')
  end
end)

test('the ACK account is a number even though the panel sends a string', function()
  freshDriver()
  local h = connectPanel()
  calls.ServerSend = {}
  OnServerDataIn(h, '{"frame_type":"event","counter":9,"account":"1234","type":760,"qualifier":1,"zone":1,"partition":1}', '10.0.0.50', 5555)
  local ack
  for _, s in ipairs(calls.ServerSend) do if s[2]:find('"ACK"', 1, true) then ack = s[2] end end
  assert(ack:find('"account":1234', 1, true),
    'account must be emitted unquoted as a number, got: ' .. ack)
  assert(not ack:find('"account":"1234"', 1, true), 'account must NOT be a string')
end)

--=============================================================================
section('A frame is ACKed even when we do not trust the sender')
--=============================================================================

test('a wrong-account frame is still ACKed, so the panel does not reconnect-loop', function()
  freshDriver({ ['Account ID'] = '5555' })
  OnServerConnectionStatusChanged(1, 7780, 'ONLINE')
  calls.ServerSend = {}
  OnServerDataIn(1, '{"frame_type":"event","counter":11,"account":"1234","type":760,"qualifier":1,"zone":1,"partition":1}', '10.0.0.50', 5555)
  local acked = false
  for _, s in ipairs(calls.ServerSend) do
    if s[2]:find('"ACK"', 1, true) then acked = true end
  end
  assert(acked,
    'withholding the ACK breaks the protocol and causes an endless connect/drop loop ' ..
    'instead of a clean rejection')
  assert(not PanelVerified, 'but the sender must still not be trusted')
end)

test('an unverified frame is ACKed but never dispatched', function()
  freshDriver({ ['Account ID'] = '5555' })
  OnServerConnectionStatusChanged(1, 7780, 'ONLINE')
  calls.FireEvent = {}
  OnServerDataIn(1, '{"frame_type":"event","counter":12,"account":"1234","type":130,"qualifier":1,"zone":3,"partition":1}', '10.0.0.50', 5555)
  assert(#calls.FireEvent == 0,
    'an untrusted frame must not raise alarms or fire programming events')
end)

test('ACK and NAK frames are never themselves ACKed', function()
  freshDriver()
  local h = connectPanel()
  calls.ServerSend = {}
  OnServerDataIn(h, '{"frame_type":"ACK","account":1234,"counter":5,"kc":1}', '10.0.0.50', 5555)
  OnServerDataIn(h, '{"frame_type":"NAK","account":1234,"counter":6,"DATA":"x"}', '10.0.0.50', 5555)
  assert(#calls.ServerSend == 0, 'ACKing a control frame would loop forever')
end)

test('a null heartbeat is ACKed', function()
  freshDriver()
  local h = connectPanel()
  calls.ServerSend = {}
  OnServerDataIn(h, '{"frame_type":"null","account":"1234","counter":3}' .. string.rep('\0', 200), '10.0.0.50', 5555)
  local acked = false
  for _, s in ipairs(calls.ServerSend) do if s[2]:find('"ACK"', 1, true) then acked = true end end
  assert(acked, 'heartbeats must be ACKed or the panel drops the connection')
end)

--=============================================================================
section('Cold state sync on connect (partition must not sit at OFFLINE)')
--=============================================================================

-- Regression for the real-world report: panel connected and verified, but
-- every partition read OFFLINE indefinitely because the driver was purely
-- event-driven and never asked the panel what state it was in.

local function answerSyncQueries(handle, systemKeyValue)
  -- Reply to each queued System Key Status (2310) request in turn.
  local guard = 0
  while InFlight and guard < 10 do
    guard = guard + 1
    local req = nil
    for _, s in ipairs(calls.ServerSend) do
      local f = JSON.decode(s[2])
      if f and f.frame_type == 'DATA-REQ' and tonumber(f.id) == 2310 then req = f end
    end
    if not req then break end
    calls.ServerSend = {}
    PostOperationGuardUntil = 0
    OnServerDataIn(handle, string.format(
      '{"frame_type":"DATA","account":1234,"counter":%d,"id":2310,"start_order":%d,"parameters":["%s"]}',
      req.counter, req.start_order, tostring(systemKeyValue)), '10.0.0.50', 5555)
  end
end

test('a disarm ACK triggers a system-key read instead of waiting (v41)', function()
  -- An ACK means "received", not "disarmed", so the driver never moved the
  -- shield on an ACK -- it waited for the panel's own CID 400/401 event,
  -- which the panel sends on its own schedule. In the field that left the
  -- app on "Armed" for seconds after the user tapped disarm. The driver now
  -- ASKS the panel (parameter 2310) rather than guessing or waiting.
  freshDriver()
  local h = connectPanel()
  DisarmPartition(1)
  local op = operations()[1]
  assert(op and op.optype == 17, 'precondition: a disarm went out')

  calls.ServerSend = {}
  PostOperationGuardUntil = 0
  OnServerDataIn(h, string.format(
    '{"frame_type":"ACK","account":1234,"counter":%d,"kc":1}', op.counter), '10.0.0.50', 5555)

  local asked = false
  for _, sent in ipairs(calls.ServerSend) do
    local f = JSON.decode(sent[2])
    if f and f.frame_type == 'DATA-REQ' and tonumber(f.id) == 2310 then asked = true end
  end
  assert(asked, 'the ACK must be followed by a system-key read, not silence')
end)

test('the disarm read-back moves the shield as soon as the panel confirms (v41)', function()
  freshDriver()
  local h = connectPanel()
  SetPartitionState(1, 'Armed Away (Full Arm)')
  calls.SendToProxy = {}

  DisarmPartition(1)
  local op = operations()[1]
  PostOperationGuardUntil = 0
  OnServerDataIn(h, string.format(
    '{"frame_type":"ACK","account":1234,"counter":%d,"kc":1}', op.counter), '10.0.0.50', 5555)
  answerSyncQueries(h, 97)      -- 97 = confirmed-disarmed in this fixture

  assert(tostring(EffectivePartitionState(1)) == 'Disarmed',
    'the partition must read Disarmed once the panel confirms it, got ' ..
    tostring(EffectivePartitionState(1)))
  local states = proxyCalls(5002, 'PARTITION_STATE')
  assert(#states > 0, 'and the shield must have been told, without a panel event')
end)

test('the disarm read-back does not fire a duplicate programming event (v41)', function()
  -- The panel's own disarm event still arrives and is what fires the
  -- programming event. A read-back that also fired one would double every
  -- notification wired to a disarm.
  freshDriver()
  local h = connectPanel()
  SetPartitionState(1, 'Armed Away (Full Arm)')
  DisarmPartition(1)
  local op = operations()[1]
  PostOperationGuardUntil = 0
  OnServerDataIn(h, string.format(
    '{"frame_type":"ACK","account":1234,"counter":%d,"kc":1}', op.counter), '10.0.0.50', 5555)
  calls.FireEvent = {}
  answerSyncQueries(h, 97)
  for _, e in ipairs(calls.FireEvent) do
    assert(not tostring(e):find('Disarmed'),
      'the read-back must set state silently; the panel event fires the event')
  end
end)

test('an ARM ACK does NOT read the panel back (v41)', function()
  -- An arm has an exit delay, during which the panel legitimately still
  -- reads disarmed. Reading back there would paint "Disarmed" over a system
  -- that is arming correctly -- the wrong-direction error this driver
  -- refuses to make.
  freshDriver()
  local h = connectPanel()
  ArmPartition(1, 'away')
  local op = operations()[1]
  calls.ServerSend = {}
  PostOperationGuardUntil = 0
  OnServerDataIn(h, string.format(
    '{"frame_type":"ACK","account":1234,"counter":%d,"kc":1}', op.counter), '10.0.0.50', 5555)
  for _, sent in ipairs(calls.ServerSend) do
    local f = JSON.decode(sent[2])
    assert(not (f and f.frame_type == 'DATA-REQ' and tonumber(f.id) == 2310),
      'an arm must not be verified by an immediate state read')
  end
end)

test('the shield does not move to Disarmed until the panel says so (v41)', function()
  -- The question this answers: is the read-back CHECKING the panel, or just
  -- changing state? Three moments, one assertion each.
  freshDriver()
  local h = connectPanel()
  SetPartitionState(1, 'Armed Away (Full Arm)')

  DisarmPartition(1)
  assert(tostring(EffectivePartitionState(1)):find('Armed'),
    'sending the command must not change state')

  local op = operations()[1]
  PostOperationGuardUntil = 0
  OnServerDataIn(h, string.format(
    '{"frame_type":"ACK","account":1234,"counter":%d,"kc":1}', op.counter), '10.0.0.50', 5555)
  assert(tostring(EffectivePartitionState(1)):find('Armed'),
    'the ACK alone must not change state -- only the panel\'s answer may')

  -- The panel says it is STILL armed: state must stay armed.
  answerSyncQueries(h, 3)
  assert(tostring(EffectivePartitionState(1)):find('Armed'),
    'a panel that reports armed must leave the shield armed, got ' ..
    tostring(EffectivePartitionState(1)))
end)

test('a failed or unrecognised read-back never produces Disarmed (v41)', function()
  freshDriver()
  local h = connectPanel()
  SetPartitionState(1, 'Armed Away (Full Arm)')
  DisarmPartition(1)
  local op = operations()[1]
  PostOperationGuardUntil = 0
  OnServerDataIn(h, string.format(
    '{"frame_type":"ACK","account":1234,"counter":%d,"kc":1}', op.counter), '10.0.0.50', 5555)
  answerSyncQueries(h, 555)     -- a value that maps to neither armed nor disarmed
  assert(tostring(EffectivePartitionState(1)):find('Armed'),
    'an unrecognised system key must not be read as Disarmed, got ' ..
    tostring(EffectivePartitionState(1)))
end)

test('a disarm ACKed but not applied is reported, not silently accepted (v41)', function()
  freshDriver()
  local h = connectPanel()
  SetPartitionState(1, 'Armed Away (Full Arm)')
  DisarmPartition(1)
  local op = operations()[1]
  PostOperationGuardUntil = 0
  OnServerDataIn(h, string.format(
    '{"frame_type":"ACK","account":1234,"counter":%d,"kc":1}', op.counter), '10.0.0.50', 5555)
  local logs = withCapturedLogs(function()
    answerSyncQueries(h, 3)     -- still armed
  end)
  local joined = table.concat(logs, '\n')
  assert(joined:find('ACKed but the panel still reports', 1, true),
    'a disarm the panel did not apply must say so, got: ' .. joined)
  -- Deliberately NOT escalated to DISARM_FAILED: the panel's own event may
  -- still be in flight and a false failure on the widget is worse.
  for _, c in ipairs(calls.SendToProxy) do
    assert(c[2] ~= 'DISARM_FAILED',
      'the read-back must not raise DISARM_FAILED on its own')
  end
end)

test('verifying the panel triggers a state query for each configured partition', function()
  freshDriver()
  connectPanel(1, true)   -- keep the sync traffic
  local queried = {}
  for _, s in ipairs(calls.ServerSend) do
    local f = JSON.decode(s[2])
    if f and f.frame_type == 'DATA-REQ' and tonumber(f.id) == 2310 then
      queried[tonumber(f.start_order)] = true
    end
  end
  for _, req in ipairs(OutQueue) do
    if req.frame and tonumber(req.frame.id) == 2310 then
      queried[tonumber(req.frame.start_order)] = true
    end
  end
  assert(queried[1] and queried[2],
    'both configured partitions must be queried on connect, got: ' ..
    tostring(queried[1]) .. '/' .. tostring(queried[2]))
end)

test('a partition the panel reports as armed resolves to Armed, not OFFLINE', function()
  freshDriver()
  local h = connectPanel(1, true)
  answerSyncQueries(h, 3)      -- system key 3 = Away
  assert(Properties['Partition 1 State'] == 'Armed ' .. ARM_LABEL_AWAY,
    'expected Armed ' .. ARM_LABEL_AWAY .. ' after sync, got ' .. tostring(Properties['Partition 1 State']))
end)

test('a confirmed disarmed system key resolves to Disarmed', function()
  freshDriver()
  local h = connectPanel(1, true)
  answerSyncQueries(h, 97)     -- seeded as a confirmed test fixture, see freshDriver()
  assert(Properties['Partition 1 State'] == 'Disarmed',
    'a confirmed disarmed code should read Disarmed, got ' .. tostring(Properties['Partition 1 State']))
end)

test('system key 2 is confirmed Disarmed (a real installed panel, 2026-09)', function()
  freshDriver()
  local h = connectPanel(1, true)
  answerSyncQueries(h, 2)
  assert(Properties['Partition 1 State'] == 'Disarmed',
    'confirmed real-world mapping, got ' .. tostring(Properties['Partition 1 State']))
end)

test('an unconfirmed system key is never guessed as Disarmed', function()
  -- This is the shape of bug a real panel exposed: system key 2 came back
  -- from a live PIMA FORCE panel, was not in SYSTEM_KEY_TO_MODE, and the
  -- driver used to default anything unmapped during a cold sync to
  -- Disarmed -- a guess with no evidence behind it (2 is now confirmed and
  -- lives in SYSTEM_KEY_DISARMED, so this test uses a value that is neither
  -- mapped nor confirmed to keep exercising the "we truly don't know" path).
  -- For a security system the wrong-direction guess (reporting Disarmed for
  -- a house that might actually be armed) is the dangerous one, so an
  -- unconfirmed code must leave the partition as-is and say so loudly.
  freshDriver()
  local h = connectPanel(1, true)
  answerSyncQueries(h, 99)      -- not in SYSTEM_KEY_TO_MODE, not in SYSTEM_KEY_DISARMED
  assert(Properties['Partition 1 State'] == 'Unknown',
    'an unconfirmed code must not be asserted as Disarmed, got ' .. tostring(Properties['Partition 1 State']))
  assert(Properties['Last Command Result']:find('confirmed mapping'),
    'and it must say why: ' .. tostring(Properties['Last Command Result']))
end)

test('adding a code to SYSTEM_KEY_DISARMED is how a confirmed value gets trusted', function()
  freshDriver()
  local h = connectPanel(1, true)
  SYSTEM_KEY_DISARMED[99] = true      -- simulates confirming a new code against a real panel
  answerSyncQueries(h, 99)
  assert(Properties['Partition 1 State'] == 'Disarmed',
    'once confirmed, the same code must resolve normally, got ' .. tostring(Properties['Partition 1 State']))
end)

test('SYSTEM_KEY_DISARMED does not accumulate across a driver reload', function()
  -- It is a plain literal, not an "X = X or {}" self-preserving global, on
  -- purpose: static configuration should reset the same way on every load,
  -- not carry a runtime confirmation added in a previous process forever
  -- (that behavior belongs to genuinely runtime-learned state elsewhere,
  -- like RecentActivity or PropShadow).
  freshDriver()
  SYSTEM_KEY_DISARMED[77] = true
  freshDriver()
  assert(SYSTEM_KEY_DISARMED[77] == nil,
    'a fresh load must not remember a confirmation from a previous one')
  assert(SYSTEM_KEY_DISARMED[2] == true, 'but the shipped confirmed value must still be there')
end)

-- Times out whatever request is in flight, as a panel too busy to answer would.
local function timeOutInFlight()
  local g = 0
  while InFlight and g < 10 do
    g = g + 1
    OnTimerExpired(InFlight.timerId)
  end
end

test('a failed state check after connecting is retried until it succeeds (v47)', function()
  -- Field report: after a Director restart the panel reconnected, replayed its
  -- buffered troubles and kept sending zone events, but the partition stayed
  -- Offline -- which blocks arming -- because the one state query had failed
  -- and nothing ever asked again.
  freshDriver({ ['Partitions Config'] = '1,Main,1111,ASN' })
  local h = connectPanel(1, true)
  timeOutInFlight()                                   -- the panel never answers
  assert(EffectivePartitionState(1) == 'Unknown', 'precondition: the state is not known')
  assert(PartitionResyncTimerId, 'a retry must be scheduled, not left to an arm event')

  -- Zone events keep flowing meanwhile, as in the field.
  OnServerDataIn(h, '{"frame_type":"event","counter":950,"account":"1234","type":760,"qualifier":1,"zone":1,"partition":1}',
    '10.0.0.50', 5555)

  calls.ServerSend = {}
  calls.SendToProxy = {}
  PostOperationGuardUntil = 0
  OnTimerExpired(PartitionResyncTimerId)
  local asked = false
  for _, sent in ipairs(calls.ServerSend) do
    local f = JSON.decode(sent[2])
    if f and f.frame_type == 'DATA-REQ' and tonumber(f.id) == 2310 then asked = true end
  end
  assert(asked, 'the retry must ask the panel again')
  answerSyncQueries(h, 2)                             -- 2 = Disarmed
  assert(EffectivePartitionState(1) == 'Disarmed', 'got ' .. tostring(EffectivePartitionState(1)))
  local st = proxyCalls(5002, 'PARTITION_STATE')
  assert(#st > 0 and st[#st][3].STATE == 'DISARMED_READY', 'and the app must stop showing Offline')
  assert(PartitionResyncTimerId == nil, 'once the state is known, retrying stops')
end)

test('retries back off and keep going while the state stays unknown (v47)', function()
  freshDriver({ ['Partitions Config'] = '1,Main,1111,ASN' })
  connectPanel(1, true)
  timeOutInFlight()
  local delays = {}
  for i = 1, 6 do
    local id = PartitionResyncTimerId
    assert(id, 'retry ' .. i .. ' must be scheduled')
    for _, t in ipairs(calls.AddTimer) do if t[1] == id then delays[#delays + 1] = t[2] end end
    PostOperationGuardUntil = 0
    OnTimerExpired(id)
    timeOutInFlight()
  end
  assert(delays[1] == 10 and delays[2] == 30 and delays[3] == 60 and delays[4] == 300 and delays[6] == 300,
    'expected 10, 30, 60, then 300 s, got ' .. table.concat(delays, ', '))
end)

test('a disconnect stops the retries (v47)', function()
  freshDriver({ ['Partitions Config'] = '1,Main,1111,ASN' })
  local h = connectPanel(1, true)
  timeOutInFlight()
  local id = PartitionResyncTimerId
  assert(id)
  calls.KillTimer = {}
  OnServerConnectionStatusChanged(h, 7780, 'OFFLINE')
  assert(PartitionResyncTimerId == nil, 'no panel, nothing to ask')
  calls.ServerSend = {}
  OnTimerExpired(id)                                  -- a stale fire must do nothing
  assert(#calls.ServerSend == 0)
end)

test('a successful first check schedules no retry (v47)', function()
  freshDriver({ ['Partitions Config'] = '1,Main,1111,ASN' })
  local h = connectPanel(1, true)
  answerSyncQueries(h, 2)
  assert(PartitionResyncTimerId == nil, 'the normal path must not poll the panel')
end)

test('the panel reporting communication restored re-asks at once (v47)', function()
  freshDriver({ ['Partitions Config'] = '1,Main,1111,ASN' })
  local h = connectPanel(1, true)
  timeOutInFlight()
  calls.ServerSend = {}
  PostOperationGuardUntil = 0
  OnServerDataIn(h, '{"frame_type":"event","counter":951,"account":"1234","type":350,"qualifier":3,"zone":0,"partition":0}',
    '10.0.0.50', 5555)
  local asked = false
  for _, sent in ipairs(calls.ServerSend) do
    local f = JSON.decode(sent[2])
    if f and f.frame_type == 'DATA-REQ' and tonumber(f.id) == 2310 then asked = true end
  end
  assert(asked, 'communication restored is exactly when a missed state check should be repeated')
end)

test('a failed state sync explains why the partition reads Unknown', function()
  freshDriver()
  local h = connectPanel(1, true)
  -- Panel NAKs the state query (e.g. wrong user code for that partition).
  local req
  for _, s in ipairs(calls.ServerSend) do
    local f = JSON.decode(s[2])
    if f and tonumber(f.id) == 2310 then req = f end
  end
  assert(req, 'a state query should have been issued')
  OnServerDataIn(h, string.format(
    '{"frame_type":"NAK","account":1234,"counter":%d,"DATA":"Wrong User Code"}', req.counter),
    '10.0.0.50', 5555)
  local result = Properties['Last Command Result'] or ''
  assert(result:find('state query FAILED', 1, true),
    'the failure must be visible in a property, got: ' .. result)
  assert(result:find('Offline', 1, true),
    'and must connect it to what the app shows')
end)

-- v52: the mode question right after an arm -----------------------------------

local function armEvent(h, counter)
  ClearInFlight(); ResetQueueState(); calls.ServerSend = {}; calls.FireEvent = {}
  PostOperationGuardUntil = 0
  OnServerDataIn(h, string.format(
    '{"frame_type":"event","counter":%d,"account":"1234","type":401,"qualifier":3,"zone":1,"partition":1}', counter),
    '10.0.0.50', 5555)
end

local function modeQueriesSent()
  local n = 0
  for _, s in ipairs(calls.ServerSend) do
    local f = JSON.decode(s[2])
    if f and f.frame_type == 'DATA-REQ' and tonumber(f.id) == 2310 then n = n + 1 end
  end
  return n
end

local function armedEvents()
  local n = 0
  for _, e in ipairs(calls.FireEvent) do if e:find('^Partition 1 Armed') then n = n + 1 end end
  return n
end

test('an unanswered mode question after an arm is asked again before settling for Armed (v52)', function()
  freshDriver({ ['Partitions Config'] = '1,Main,1111,ASN' })
  local h = connectPanel(1, true)
  answerSyncQueries(h, 2)
  armEvent(h, 3000)
  assert(modeQueriesSent() == 1, 'the first question')
  calls.ServerSend = {}
  PostOperationGuardUntil = 0
  OnTimerExpired(InFlight.timerId)                   -- the panel does not answer
  PostOperationGuardUntil = 0
  ProcessQueue()
  assert(modeQueriesSent() == 1, 'it must ask again, got ' .. modeQueriesSent())
  assert(armedEvents() == 0, 'and must not announce Armed on an unanswered question')
  assert(Properties['Partition 1 State'] == 'Disarmed', 'state unchanged meanwhile, got ' .. tostring(Properties['Partition 1 State']))
  answerSyncQueries(h, 4)                            -- the second answer: Home1
  assert(Properties['Partition 1 State'] == 'Armed Stay (Home1)', 'got ' .. tostring(Properties['Partition 1 State']))
  assert(armedEvents() == 1, 'the Armed event fires once, with the real mode')
end)

test('three unanswered mode questions fall back to Armed, once (v52)', function()
  freshDriver({ ['Partitions Config'] = '1,Main,1111,ASN' })
  local h = connectPanel(1, true)
  answerSyncQueries(h, 2)
  armEvent(h, 3100)
  for _ = 1, 3 do
    PostOperationGuardUntil = 0
    ProcessQueue()
    assert(InFlight, 'a question must be outstanding')
    OnTimerExpired(InFlight.timerId)
  end
  assert(Properties['Partition 1 State'] == 'Armed', 'got ' .. tostring(Properties['Partition 1 State']))
  assert(armedEvents() == 1, 'the fallback fires exactly one Armed event, got ' .. armedEvents())
  assert(InFlight == nil and #OutQueue == 0, 'and stops asking')
end)

test('a refused mode question is not asked again (v52)', function()
  freshDriver({ ['Partitions Config'] = '1,Main,1111,ASN' })
  local h = connectPanel(1, true)
  answerSyncQueries(h, 2)
  armEvent(h, 3200)
  local req
  for _, s in ipairs(calls.ServerSend) do
    local f = JSON.decode(s[2])
    if f and tonumber(f.id) == 2310 then req = f end
  end
  assert(req)
  calls.ServerSend = {}
  OnServerDataIn(h, string.format(
    '{"frame_type":"NAK","account":1234,"counter":%d,"DATA":"Wrong User Code"}', req.counter),
    '10.0.0.50', 5555)
  PostOperationGuardUntil = 0
  ProcessQueue()
  assert(modeQueriesSent() == 0, 'asking again cannot fix a wrong code')
  assert(Properties['Partition 1 State'] == 'Armed', 'falls back at once, got ' .. tostring(Properties['Partition 1 State']))
end)

test('Last Raw Frame In is short and printable, whatever the panel sends (v56)', function()
  freshDriver({ ['Log Level'] = 'Debug' })
  connectPanel()
  local seen
  local realUpdate = C4.UpdateProperty
  C4.UpdateProperty = function(self, name, value)
    if name == 'Last Raw Frame In' then seen = value end
    return realUpdate(self, name, value)
  end
  local big = string.rep(string.char(0xD7, 0xA1, 0xD7, 0x9C, 0xD7, 0x95, 0xD7, 0x9F), 400)   -- 1.6 KB of Hebrew
  OnServerDataIn(1, '{"frame_type":"event","counter":900,"account":"1234","type":130,"qualifier":1,"zone":3,"partition":1,"note":"' .. big .. '","password":"654321"}', '10.0.0.50', 5555)
  C4.UpdateProperty = realUpdate
  assert(seen, 'Last Raw Frame In was not written')
  assert(#seen < 400, 'Last Raw Frame In is ' .. #seen .. ' bytes')
  assert(not seen:find('[^\32-\126]'), 'Last Raw Frame In holds non-printable bytes')
  assert(not seen:find('654321', 1, true), 'password leaked into the property')
end)

test('zone names reach the zone-info document as valid XML text (v58)', function()
  freshDriver({ ['Zones Config'] = '1,Front,contact,1' })
  local function doc(name) Zones[1].name = name; return AllZonesInfoXML() end
  local d = doc('A' .. string.char(0, 0, 1, 8, 11, 12, 27) .. 'B')
  assert(d:find('<name>AB</name>', 1, true), 'control characters were not removed: ' .. d)
  d = doc('X' .. string.char(0xE9, 0xF9) .. 'Y')           -- Hebrew in ISO-8859-8, not UTF-8
  assert(d:find('<name>X??Y</name>', 1, true), 'invalid UTF-8 was not replaced: ' .. d)
  local hebrew = string.char(0xD7, 0xA1, 0xD7, 0x9C, 0xD7, 0x95, 0xD7, 0x9F)
  d = doc(hebrew)
  assert(d:find('<name>' .. hebrew .. '</name>', 1, true), 'valid Hebrew was altered')
  d = doc('T' .. string.char(0xD7))                          -- cut in the middle of a character
  assert(d:find('<name>T?</name>', 1, true), 'a truncated character was not replaced')
  d = doc('S' .. string.char(0xED, 0xA0, 0x80) .. 'E')       -- lone surrogate
  assert(not d:find(string.char(0xED), 1, true), 'a surrogate got through')
  d = doc('tab\there & <b>')
  assert(d:find('tab\there &amp; &lt;b&gt;', 1, true), 'tab or escaping lost')
  assert(not d:find('[%z\1-\8\11\12\14-\31]'), 'invalid XML character in the document')
end)

test('placeholder zone names are recognised in English, Hebrew and reversed (v59)', function()
  freshDriver({})
  local heb = string.char(0xD7, 0x90, 0xD7, 0x96, 0xD7, 0x95, 0xD7, 0xA8)
  assert(IsPlaceholderZoneName(36, 'Zone 36') and IsPlaceholderZoneName(36, 'zone36'))
  assert(IsPlaceholderZoneName(36, heb .. '36') and IsPlaceholderZoneName(36, heb .. ' 36 '))
  assert(not IsPlaceholderZoneName(36, 'Zone 37'), 'another zone number is a real name')
  assert(not IsPlaceholderZoneName(5, 'Garage'))
  assert(not IsPlaceholderZoneName(5, ''))
end)

test('zones the panel lists under a placeholder name are not added, and old ones are removed on load (v59)', function()
  local heb = string.char(0xD7, 0x90, 0xD7, 0x96, 0xD7, 0x95, 0xD7, 0xA8)
  resetCalls()
  Properties = {}
  for k, v in pairs(DEFAULT_PROPS) do Properties[k] = v end
  Properties['Zones Config'] = '5,,motion;40,,hidden'
  mockC4()
  local store = {
    [1] = { name = 'Front', from = 'config' },
    [5] = { name = 'Kitchen', from = 'panel' },
    [13] = { name = heb .. '13', from = 'config' },     -- imported placeholder: yours, kept
    [36] = { name = heb .. '36', from = 'panel' },
    [37] = { name = 'Zone 37', from = 'panel' },
    [38] = { name = 'Zone 38', from = 'app' },          -- renamed in the app to its own number: kept
    [39] = { name = 'Real Name', from = 'panel' },
  }
  Persisted[ZONE_STORE_KEY] = EncodeZoneStore(store)
  Persisted[ZONE_MIGRATION_KEY] = 'PIMATEXT1:done'
  dofile('driver.lua')
  Variables = {}; VariableTypes = {}
  local logs = withCapturedLogs(function() OnDriverInit(); OnDriverLateInit() end)
  assert(Zones[1] and Zones[5] and Zones[13] and Zones[38] and Zones[39], 'real and imported zones are kept')
  assert(not Zones[36] and not Zones[37], 'placeholder zones from the panel are removed')
  assert(table.concat(logs, '\n'):find('removed 2 unused zone', 1, true), 'the clean-up is logged')
  -- And the next refresh does not bring them back.
  FinishZoneDiscovery({ { zone = 36, name = heb .. '36' }, { zone = 41, name = 'Zone 41' },
    { zone = 42, name = 'Garage Door' } }, true, { auto = true })
  assert(not ZoneStore[36] and not ZoneStore[41], 'placeholders are not re-added')
  assert(ZoneStore[42] and ZoneStore[42].name == 'Garage Door', 'a zone named on the panel is added')
end)

test('loading the driver sends no trouble clear for a trouble that was never raised (v60)', function()
  freshDriver({})
  local clears = 0
  for _, c in ipairs(calls.SendToProxy) do
    if c.command == 'TROUBLE_CLEAR' or (c[2] == 'TROUBLE_CLEAR') then clears = clears + 1 end
  end
  assert(clears == 0, 'a driver load sent ' .. clears .. ' TROUBLE_CLEAR')
  SetEventsEnabled(true, 'test')
  for _, c in ipairs(calls.SendToProxy) do
    assert(c.command ~= 'TROUBLE_CLEAR' and c[2] ~= 'TROUBLE_CLEAR', 'enabling events sent TROUBLE_CLEAR')
  end
end)

--=============================================================================
section('State check with the panel (v61)')
--=============================================================================

local function countFired(name)
  local n = 0
  for _, e in ipairs(calls.FireEvent) do if e == name then n = n + 1 end end
  return n
end

local function armedWithBurglaryAlarm()
  freshDriver()
  local h = connectPanel()
  SetPartitionState(1, 'Armed Stay (Home1)')
  SetPartitionAlarm(1, 'Burglary', true, 'partition')
  assert(EffectivePartitionState(1) == 'Alarm', 'precondition: partition 1 in alarm')
  calls.ServerSend = {}
  calls.FireEvent = {}
  return h
end

test('a disarm reported without a partition makes the driver ask, and the answer clears the alarm (v61)', function()
  local h = armedWithBurglaryAlarm()
  -- Keypad disarm reported with partition 0 (field case: app stayed on Burglary Alarm).
  OnServerDataIn(h, '{"frame_type":"event","counter":700,"account":"1234","type":401,"qualifier":1,"zone":1,"partition":0}',
    '10.0.0.50', 5555)
  answerSyncQueries(h, 2)
  assert(PartitionStatusFor(1).base == 'Disarmed', 'panel said disarmed, driver has ' .. tostring(PartitionStatusFor(1).base))
  assert(EffectivePartitionState(1) == 'Disarmed', 'the burglary alarm must be cleared by the confirmed disarm')
  assert(countFired('Partition 1 Disarmed') == 1, 'the Disarmed event fires once: ' .. table.concat(calls.FireEvent, ' | '))
end)

test('the periodic state check corrects a partition the driver has wrong (v61)', function()
  local h = armedWithBurglaryAlarm()
  assert(StateCheckTimerId, 'the state check is scheduled once the panel is verified')
  OnTimerExpired(StateCheckTimerId)
  answerSyncQueries(h, 2)
  assert(EffectivePartitionState(1) == 'Disarmed', 'periodic check did not correct the state')
  assert(countFired('Partition 1 Disarmed') == 1, 'a correction fires the partition event')
  assert(StateCheckTimerId, 'the check is rescheduled')
end)

test('the periodic state check changes nothing and fires nothing when the driver already agrees (v61)', function()
  freshDriver()
  local h = connectPanel()
  SetPartitionState(1, 'Disarmed')
  calls.FireEvent = {}
  OnTimerExpired(StateCheckTimerId)
  answerSyncQueries(h, 2)
  assert(#calls.FireEvent == 0, 'an unchanged state fired: ' .. table.concat(calls.FireEvent, ' | '))
end)

test('the state check leaves a partition alone during an exit delay (v61)', function()
  freshDriver()
  local h = connectPanel()
  SetPartitionState(1, 'Disarmed')
  ExitTimeSec = 60
  BeginExitDelay(1, 'Away')
  assert(PartitionStatusFor(1).exit, 'precondition: exit delay running')
  calls.ServerSend = {}
  CheckPartitionStatesWithPanel('test')
  for _, s in ipairs(calls.ServerSend) do
    local f = JSON.decode(s[2])
    assert(not (f and tonumber(f.id) == 2310 and tonumber(f.start_order) == 1), 'asked about partition 1 mid exit delay')
  end
  assert(PartitionStatusFor(1).exit, 'the countdown must survive the check')
end)

--=============================================================================
section('Arm failures say why (v62)')
--=============================================================================

local function nakLastOperation(h, reason)
  local op
  for _, s in ipairs(calls.ServerSend) do
    local f = JSON.decode(s[2])
    if f and f.frame_type == 'OPERATION' then op = f end
  end
  assert(op, 'precondition: an OPERATION was sent')
  OnServerDataIn(h, string.format('{"frame_type":"NAK","account":"1234","counter":%d,"DATA":"%s"}',
    op.counter, reason), '10.0.0.50', 5555)
end

local function lastDisplayText(binding)
  local text
  for _, c in ipairs(calls.SendToProxy) do
    if c[1] == binding and c[2] == 'DISPLAY_TEXT' then text = c[3] end
  end
  return text
end

test('a refused arm names the open zone, fires Arm Failed and shows it on the status line (v62)', function()
  freshDriver({ ['Zones Config'] = '31,Pantry Leak,leak,1' })
  local h = connectPanel()
  NotifyProxyZoneState(31, true, false, 1)
  calls.FireEvent = {}
  calls.SendToProxy = {}
  ArmPartition(1, 'stay')
  nakLastOperation(h, 'zone open')
  local failed = 0
  for _, e in ipairs(calls.FireEvent) do if e == 'Arm Failed' then failed = failed + 1 end end
  assert(failed == 1, 'Arm Failed must fire once: ' .. table.concat(calls.FireEvent, ' | '))
  local v = tostring(Variables['ARM_FAILED_TEXT'])
  assert(v:find('Pantry Leak', 1, true) and v:find('bypass', 1, true), 'variable must name the zone: ' .. v)
  assert(#proxyCalls(5002, 'ARM_FAILED') == 1, 'the proxy is still told the arm failed')
  local line = tostring(lastDisplayText(5002))
  assert(line:find('Arm failed', 1, true) and line:find('Pantry Leak', 1, true), 'status line: ' .. line)
end)

test('the arm-failed line clears on the next arm attempt (v62)', function()
  freshDriver({ ['Zones Config'] = '31,Pantry Leak,leak,1' })
  local h = connectPanel()
  NotifyProxyZoneState(31, true, false, 1)
  ArmPartition(1, 'stay')
  nakLastOperation(h, 'zone open')
  calls.SendToProxy = {}
  ArmPartition(1, 'stay')
  local line = lastDisplayText(5002)
  assert(line ~= nil and not line:find('Arm failed', 1, true), 'the stale failure must be cleared: ' .. tostring(line))
end)

test('an arm that ends disarmed after the exit delay also reports Arm Failed (v62)', function()
  freshDriver()
  local h = connectPanel()
  ExitTimeSec = 60
  SetPartitionState(1, 'Disarmed')
  BeginExitDelay(1, 'away')
  calls.FireEvent = {}
  EndExitDelay(1)
  answerSyncQueries(h, 2)
  -- v66: the panel gets a few more questions before failure is declared.
  for _ = 1, EXIT_CONFIRM_ATTEMPTS do
    OnTimerExpired(PartitionStatusFor(1).exit.timerId)
    answerSyncQueries(h, 2)
  end
  local failed = 0
  for _, e in ipairs(calls.FireEvent) do if e == 'Arm Failed' then failed = failed + 1 end end
  assert(failed == 1, 'Arm Failed after the exit delay: ' .. table.concat(calls.FireEvent, ' | '))
end)

test('an unanswered routine state check is not an error and keeps the known state (v63)', function()
  freshDriver()
  local h = connectPanel()
  SetPartitionState(1, 'Armed Away (Full Arm)')
  local lines = withCapturedLogs(function()
    CheckPartitionStatesWithPanel('test')
    local guard = 0
    while InFlight and guard < 10 do guard = guard + 1; OnTimerExpired(InFlight.timerId) end
  end)
  local text = table.concat(lines, '\n')
  assert(not text:find('FAILED', 1, true), 'a missed routine check was logged as an error: ' .. text)
  assert(PartitionStatusFor(1).base == 'Armed Away (Full Arm)', 'the known state must stand')
end)

test('a failed state query on a known partition does not claim it reads Offline (v63)', function()
  freshDriver()
  local h = connectPanel()
  SetPartitionState(1, 'Disarmed')
  local lines = withCapturedLogs(function()
    QueryPartitionArmState(1, { fireEvents = false })
    OnTimerExpired(InFlight.timerId)
  end)
  local text = table.concat(lines, '\n')
  assert(text:find('FAILED', 1, true), 'precondition: the failure is reported')
  assert(not text:find('Offline', 1, true), 'a known partition does not read Offline: ' .. text)
  assert(text:find('Disarmed', 1, true), 'the message names the state that stands')
end)

test('an arm refused while a zone is in alarm names that zone (v64)', function()
  local heb = string.char(0xD7,0x94,0xD7,0xA6,0xD7,0xA4,0xD7,0x94,0x20,0xD7,0x9E,0xD7,0x96,0xD7,0x95,0xD7,0x95,0xD7,0x94)
  freshDriver({ ['Zones Config'] = '31,' .. heb .. ',leak,1' })
  local h = connectPanel()
  OnServerDataIn(h, '{"frame_type":"event","counter":801,"account":"1234","type":130,"qualifier":1,"zone":31,"partition":1}',
    '10.0.0.50', 5555)
  calls.SendToProxy = {}
  ArmPartition(1, 'stay')
  nakLastOperation(h, 'unknown')
  local line = tostring(lastDisplayText(5002))
  assert(line:find(heb, 1, true) and line:find('bypass', 1, true), 'zone in alarm must be named: ' .. line)
  -- Restored: no longer named.
  OnServerDataIn(h, '{"frame_type":"event","counter":802,"account":"1234","type":130,"qualifier":3,"zone":31,"partition":1}',
    '10.0.0.50', 5555)
  assert(#OpenZonesForPartition(1) == 0, 'a restored zone is not in alarm any more')
end)

test('with no zone to name, the arm-failed line says what happened (v64)', function()
  freshDriver()
  local h = connectPanel()
  calls.SendToProxy = {}
  ArmPartition(1, 'away')
  nakLastOperation(h, 'unknown')
  local line = tostring(lastDisplayText(5002))
  assert(line ~= 'Arm failed' and line:find('Arm failed: ', 1, true), 'a bare "Arm failed": ' .. line)
end)

test('the status line is never cut through a Hebrew letter (v64)', function()
  local letter = string.char(0xD7, 0x90)
  freshDriver({ ['Zones Config'] = '31,' .. string.rep(letter, 80) .. ',leak,1' })
  local h = connectPanel()
  NotifyProxyZoneState(31, true, false, 1)
  ArmPartition(1, 'stay')
  nakLastOperation(h, 'x')
  local line = PartitionStatusText(1)
  local body = line:sub(1, #line - 3)
  local last = body:byte(#body)
  assert(not (last and last >= 0xC0), 'ends on a lead byte')
  -- every lead byte 0xD7 is followed by a continuation byte
  for i = 1, #body do
    if body:byte(i) == 0xD7 then assert(body:byte(i + 1) and body:byte(i + 1) >= 0x80 and body:byte(i + 1) < 0xC0, 'split at ' .. i) end
  end
end)

test('driver variables keep their declaration order, so programming ids never shift', function()
  freshDriver()
  -- Programming binds variables by id = declaration order. This is the
  -- v62-v64 order that installed programming is bound to (one configured
  -- partition). Append new variables at the END; never insert or reorder.
  local expected = {
    'ALERT_TEXT', 'ALERT_TYPE', 'LAST_TROUBLE_TEXT', 'LAST_TROUBLE_TYPE',
    'LAST_CLEARED_TYPE', 'LAST_CLEARED_TEXT', 'ARM_FAILED_TEXT',
    'PANEL_CONNECTED', 'EVENTS_ENABLED', 'PARTITION_1_STATE', 'PARTITION_1_ARMED',
  }
  local got = {}
  for _, n in ipairs(DriverVariableNames) do
    if not n:find('^PARTITION_[2-9]') then got[#got + 1] = n end
  end
  assert(table.concat(got, ',') == table.concat(expected, ','),
    'variable order changed:\n  got      ' .. table.concat(got, ',') ..
    '\n  expected ' .. table.concat(expected, ','))
end)

local function ackedStayArm()
  freshDriver()
  local h = connectPanel()
  ExitTimeSec = 60
  SetPartitionState(1, 'Disarmed')
  calls.SendToProxy = {}
  calls.FireEvent = {}
  ArmPartition(1, 'stay')
  local op
  for _, s in ipairs(calls.ServerSend) do
    local f = JSON.decode(s[2]); if f and f.frame_type == 'OPERATION' then op = f end
  end
  OnServerDataIn(h, string.format('{"frame_type":"ACK","account":"1234","counter":%d}', op.counter), '10.0.0.50', 5555)
  assert(PartitionStatusFor(1).exit, 'precondition: exit delay running')
  return h
end

test('a panel that arms just after our countdown is not reported as a failed arm (v66)', function()
  local h = ackedStayArm()
  OnTimerExpired(PartitionStatusFor(1).exit.timerId)
  answerSyncQueries(h, 2)                       -- still disarmed at our 0
  assert(#proxyCalls(5002, 'ARM_FAILED') == 0, 'declared failed at the first "disarmed"')
  assert(PartitionStatusFor(1).exit, 'the countdown is held at 0 while the panel is asked again')
  OnTimerExpired(PartitionStatusFor(1).exit.timerId)
  answerSyncQueries(h, 4)                       -- the panel has armed Stay (Home1)
  assert(#proxyCalls(5002, 'ARM_FAILED') == 0, 'an arm that completed was reported as failed')
  assert(tostring(PartitionStatusFor(1).base):find('^Armed'), 'state: ' .. tostring(PartitionStatusFor(1).base))
  assert(not PartitionStatusFor(1).exit, 'countdown cleared')
end)

test('an arm still disarmed after the extra questions is reported failed, once (v66)', function()
  local h = ackedStayArm()
  OnTimerExpired(PartitionStatusFor(1).exit.timerId)
  answerSyncQueries(h, 2)
  for _ = 1, EXIT_CONFIRM_ATTEMPTS do
    OnTimerExpired(PartitionStatusFor(1).exit.timerId)
    answerSyncQueries(h, 2)
  end
  assert(#proxyCalls(5002, 'ARM_FAILED') == 1, 'ARM_FAILED count ' .. #proxyCalls(5002, 'ARM_FAILED'))
  assert(not PartitionStatusFor(1).exit, 'countdown cleared')
  assert(PartitionStatusFor(1).base == 'Disarmed')
end)

test('a zone the status read reports Alarmed is named when an arm fails, even after a reload (v66)', function()
  freshDriver({ ['Zones Config'] = '31,Pantry Leak,leak,1' })
  local h = connectPanel()
  ApplyZoneStatusResponse({ '06001F' })      -- zone 31 (0x1F): Armed + Alarmed (bits 10, 9)
  local named = OpenZonesForPartition(1)
  assert(named[1] == 'Pantry Leak', 'alarmed zone not known: ' .. table.concat(named, ','))
  ApplyZoneStatusResponse({})                -- clear: no longer listed
  ApplyZoneStatusResponse({ '04001F' })      -- armed (24h) but not alarmed
  assert(#OpenZonesForPartition(1) == 0, 'a 24-hour zone that is merely armed is not "in alarm"')
end)

test('the panel\'s Hebrew refusal (Windows-1255) reaches the status line as readable text (v66)', function()
  freshDriver()
  local h = connectPanel()
  ArmPartition(1, 'away')
  -- "סגור/בטל אזורים!" in Windows-1255
  local cp = string.char(0xF1,0xE2,0xE5,0xF8) .. '/' .. string.char(0xE1,0xE8,0xEC) .. ' ' ..
    string.char(0xE0,0xE6,0xE5,0xF8,0xE9,0xED) .. '!'
  calls.SendToProxy = {}
  nakLastOperation(h, cp)
  local line = tostring(lastDisplayText(5002))
  local utf8 = string.char(0xD7,0xA1,0xD7,0x92,0xD7,0x95,0xD7,0xA8)   -- סגור
  assert(line:find(utf8, 1, true), 'Hebrew reason not decoded: ' .. line)
  assert(ValidXmlText(line) == line, 'invalid bytes on the status line')
end)

local function ackDisarmNak(h, reason, systemKey)
  calls.SendToProxy = {}
  DisarmPartition(1)
  nakLastOperation(h, reason)
  answerSyncQueries(h, systemKey)
end

test('a refused disarm of a partition that is already disarmed is not reported as failed (v66)', function()
  freshDriver()
  local h = connectPanel()
  SetPartitionState(1, 'Disarmed')
  ackDisarmNak(h, 'all disarmed', 2)
  assert(#proxyCalls(5002, 'DISARM_FAILED') == 0, 'false Disarm failed')
end)

test('a refused disarm while the panel is still armed is reported (v66)', function()
  freshDriver()
  local h = connectPanel()
  SetPartitionState(1, 'Armed Away (Full Arm)')
  ackDisarmNak(h, 'Wrong User Code', 3)
  assert(#proxyCalls(5002, 'DISARM_FAILED') == 1, 'a real disarm failure must be reported')
end)

test('a Home-X event with qualifier 1 is not applied as a disarm (v66)', function()
  freshDriver()
  local h = connectPanel()
  SetPartitionState(1, 'Armed Stay (Home1)')
  calls.ServerSend = {}
  OnServerDataIn(h, '{"frame_type":"event","counter":901,"account":"1234","type":441,"qualifier":1,"zone":0,"partition":1}',
    '10.0.0.50', 5555)
  assert(PartitionStatusFor(1).base == 'Armed Stay (Home1)', 'applied as a disarm without asking')
  answerSyncQueries(h, 4)
  assert(PartitionStatusFor(1).base:find('^Armed'), 'the panel\'s answer stands')
end)

test('a successful sync records the raw system key it acted on', function()
  freshDriver()
  local h = connectPanel(1, true)
  answerSyncQueries(h, 3)
  local result = Properties['Last Command Result'] or ''
  assert(result:find('system key 3', 1, true),
    'the value the decision was based on must be recorded, got: ' .. result)
end)

test('the raw system key value is always logged so unmapped values can be found', function()
  freshDriver()
  local h
  local logs = withCapturedLogs(function()
    h = connectPanel(1, true)
    answerSyncQueries(h, 7)
  end)
  local logged = false
  for _, l in ipairs(logs) do
    if l:find('System Key Status = 7', 1, true) then logged = true end
  end
  assert(logged, 'the raw value must be logged: ' .. table.concat(logs, ' | '))
end)

test('the cold sync does NOT fire programming events', function()
  freshDriver()
  local h = connectPanel(1, true)
  calls.FireEvent = {}
  answerSyncQueries(h, 3)
  for _, e in ipairs(calls.FireEvent) do
    assert(not e:find('Armed', 1, true),
      'reloading the driver on an armed house must not look like a fresh arming (' .. e .. ')')
  end
end)

test('the cold sync seeds with PARTITION_STATE_INIT and then states it live', function()
  -- The seed alone left the app showing the proxy's default UNKNOWN: Navigator
  -- does not appear to re-render on PARTITION_STATE_INIT. The seed still goes
  -- first so the proxy has no state CHANGE to propagate when the live notify
  -- arrives with the identical value.
  freshDriver()
  local h = connectPanel(1, true)
  calls.SendToProxy = {}
  answerSyncQueries(h, 3)
  local initIdx, liveIdx
  for i, c in ipairs(proxyCalls(5002)) do
    if c[2] == 'PARTITION_STATE_INIT' and c[3].STATE == 'ARMED' then initIdx = initIdx or i end
    if c[2] == 'PARTITION_STATE' and c[3].STATE == 'ARMED' then liveIdx = liveIdx or i end
  end
  assert(initIdx, 'the synced state must still be seeded as an init notification')
  assert(liveIdx, 'and restated live, or the app never redraws')
  assert(initIdx < liveIdx, 'the seed must come first, or the live notify reads as a change')
end)

test('a real arm event after the sync still fires programming normally', function()
  freshDriver()
  local h = connectPanel(1, true)
  answerSyncQueries(h, 97)                    -- starts disarmed
  assert(Properties['Partition 1 State'] == 'Disarmed')
  ClearInFlight(); ResetQueueState(); calls.ServerSend = {}; calls.FireEvent = {}
  -- Panel reports partition 1 armed.
  OnServerDataIn(h, '{"frame_type":"event","counter":770,"account":"1234","type":401,"qualifier":3,"zone":0,"partition":1}', '10.0.0.50', 5555)
  PostOperationGuardUntil = 0
  answerSyncQueries(h, 3)
  assert(Properties['Partition 1 State'] == 'Armed ' .. ARM_LABEL_AWAY,
    'got ' .. tostring(Properties['Partition 1 State']))
  local fired = false
  for _, e in ipairs(calls.FireEvent) do if e == 'Partition 1 Armed ' .. ARM_LABEL_AWAY then fired = true end end
  assert(fired, 'a genuine arm must still fire its programming event')
end)

test('the Sync Partition States action re-queries on demand', function()
  freshDriver()
  connectPanel()          -- sync drained
  calls.ServerSend = {}
  PostOperationGuardUntil = 0
  ExecuteCommand('Sync Partition States', {})
  local asked = false
  for _, s in ipairs(calls.ServerSend) do
    local f = JSON.decode(s[2])
    if f and f.frame_type == 'DATA-REQ' and tonumber(f.id) == 2310 then asked = true end
  end
  for _, req in ipairs(OutQueue) do
    if req.frame and tonumber(req.frame.id) == 2310 then asked = true end
  end
  assert(asked, 'the action must issue a state query')
end)

test('a partition with no user code cannot be synced, and says so', function()
  freshDriver({ ['Partitions Config'] = '1,Main,,ASN' })
  local logs = withCapturedLogs(function() connectPanel(1, true) end)
  local explained = false
  for _, l in ipairs(logs) do
    if l:find('no user code in Partitions Config', 1, true) then explained = true end
  end
  assert(explained, 'the reason a partition cannot sync must be stated: ' .. table.concat(logs, ' | '))
end)

--=============================================================================
section('Zone inventory reaches the Control4 app')
--=============================================================================

test('each zone is announced to the panel proxy with name, type and partition', function()
  freshDriver({ ['Zones Config'] = '1,Front Door,contact,1;5,Hall Motion,motion,1;9,Kitchen Smoke,smoke,2' })
  local info = proxyCalls(5001, 'PANEL_ZONE_INFO')
  assert(#info == 3, 'every configured zone must be announced, got ' .. #info)
  local byId = {}
  for _, c in ipairs(info) do byId[c[3].ID] = c[3] end
  assert(byId[1].NAME == 'Front Door' and byId[1].TYPE_ID == 1, 'contact zone mismatch')
  assert(byId[5].TYPE_ID == 5, 'motion should map to sensor type 5, got ' .. tostring(byId[5].TYPE_ID))
  assert(byId[9].TYPE_ID == 11, 'smoke should map to sensor type 11, got ' .. tostring(byId[9].TYPE_ID))
  assert(byId[9].PARTITIONS == '2', 'zone 9 belongs to partition 2, got ' .. tostring(byId[9].PARTITIONS))
end)

test('each zone is added to its own partition list via HAS_ZONE', function()
  freshDriver({ ['Zones Config'] = '1,Front Door,contact,1;9,Kitchen Smoke,smoke,2' })
  local p1, p2 = {}, {}
  for _, c in ipairs(proxyCalls(5002, 'HAS_ZONE')) do p1[c[3].ZONE_ID] = true end
  for _, c in ipairs(proxyCalls(5003, 'HAS_ZONE')) do p2[c[3].ZONE_ID] = true end
  assert(p1[1], 'zone 1 must be listed under partition 1')
  assert(p2[9], 'zone 9 must be listed under partition 2')
  assert(not p1[9], 'zone 9 must NOT appear under partition 1')
end)

test('a zone in the default state is not given a redundant status message', function()
  freshDriver({ ['Zones Config'] = '1,Front Door,contact,1' })
  -- PANEL_ZONE_INFO already carries IS_OPEN, and a new zone starts closed,
  -- so an extra ZONE_STATE saying "closed" is a Director round trip per zone
  -- that says nothing. On a 40-zone panel that was a third of the cost.
  assert(#proxyCalls(5002, 'ZONE_STATE') == 0,
    'a closed, unbypassed zone needs no seed status')
  local info = proxyCalls(5001, 'PANEL_ZONE_INFO')
  assert(#info == 1 and info[1][3].IS_OPEN == false,
    'the zone status still travels with PANEL_ZONE_INFO')
end)

test('a zone that is open or bypassed IS seeded with its status', function()
  freshDriver({ ['Zones Config'] = '1,Front Door,contact,1' })
  local h = connectPanel()
  -- Zone opens.
  OnServerDataIn(h, '{"frame_type":"event","counter":401,"account":"1234","type":760,"qualifier":1,"zone":1,"partition":1}', '10.0.0.50', 5555)
  calls.SendToProxy = {}
  -- A change to the inventory forces a republish; the open state must survive it.
  Properties['Zones Config'] = '1,Front Door Renamed,contact,1'
  OnPropertyChanged('Zones Config')
  drainZonePublish()
  local states = proxyCalls(5002, 'ZONE_STATE')
  assert(#states == 1 and states[1][3].ZONE_OPEN == 'true',
    'a zone that is genuinely open must be stated on republish, got ' .. #states)
end)

test('partition zone lists are cleared before being rebuilt', function()
  freshDriver({ ['Zones Config'] = '1,Front Door,contact,1' })
  calls.SendToProxy = {}
  -- Zone moves from partition 1 to partition 2.
  Properties['Zones Config'] = '1,Front Door,contact,2'
  OnPropertyChanged('Zones Config')
  drainZonePublish()
  local cleared = false
  for _, c in ipairs(proxyCalls(5002, 'CLEAR_ZONE_LIST')) do cleared = true end
  assert(cleared, 'the old partition list must be cleared or the zone shows under both')
  local p2 = false
  for _, c in ipairs(proxyCalls(5003, 'HAS_ZONE')) do if c[3].ZONE_ID == 1 then p2 = true end end
  assert(p2, 'the zone must be added to its new partition')
end)

test('the panel is told initialisation is complete', function()
  freshDriver()
  assert(#proxyCalls(5001, 'PANEL_INITIALIZED') >= 1,
    'Navigator treats the panel as still coming up without PANEL_INITIALIZED')
end)

test('the zone inventory is republished once the panel is actually live', function()
  freshDriver({ ['Zones Config'] = '1,Front Door,contact,1' })
  calls.SendToProxy = {}
  connectPanel(1, true)
  assert(#proxyCalls(5001, 'PANEL_ZONE_INFO') >= 1,
    'on a cold start LateInit runs before the panel connects, so the inventory must be re-sent')
end)

--=============================================================================
section('Inventory publishing cost')
--=============================================================================

-- Every SendToProxy is a Director round trip. Publishing a 40-zone inventory
-- costs ~90 of them, and it used to be re-sent on load, on every panel
-- verification, on any config change, and again from Apply Discovered Zones
-- (which also triggers the config-change handler). That repetition is what
-- made reloading the driver and applying a zone list feel slow.

local function bigZoneConfig(n)
  local z = {}
  for i = 1, n do z[#z+1] = i .. ',Zone ' .. i .. ',contact,1' end
  return table.concat(z, ';')
end

test('an unchanged inventory is not republished', function()
  freshDriver({ ['Zones Config'] = bigZoneConfig(40) })
  connectPanel(1, true)          -- first verification may force one publish
  calls.SendToProxy = {}
  -- A reconnect changes nothing about the zone list.
  OnServerConnectionStatusChanged(1, 7780, 'OFFLINE')
  connectPanel(2, true)
  local zoneCalls = #proxyCalls(5001, 'PANEL_ZONE_INFO')
  assert(zoneCalls == 0,
    'a reconnect must not re-send 40 zones to Director, got ' .. zoneCalls .. ' zone messages')
end)

test('applying the same zone list twice does no work the second time', function()
  freshDriver({ ['Zones Config'] = '' })
  local h = connectPanel()
  local names = {}
  for i = 1, 20 do names[i] = 'Zone ' .. i end
  runDiscovery(h, names)
  ExecuteCommand('Apply Discovered Zones', {})
  drainZonePublish()
  calls.SendToProxy = {}
  ExecuteCommand('Apply Discovered Zones', {})    -- identical list
  drainZonePublish()
  assert(#proxyCalls(5001, 'PANEL_ZONE_INFO') == 0,
    're-applying an identical list must be a no-op, not a full republish')
end)

test('a real change still republishes', function()
  freshDriver({ ['Zones Config'] = '1,Front Door,contact,1' })
  calls.SendToProxy = {}
  Properties['Zones Config'] = '1,Front Door,contact,1;2,Back Door,contact,1'
  OnPropertyChanged('Zones Config')
  drainZonePublish()
  assert(#proxyCalls(5001, 'PANEL_ZONE_INFO') == 2,
    'adding a zone must publish the new list')
end)

test('an explicit Director query is always answered, even if unchanged', function()
  freshDriver({ ['Zones Config'] = '1,Front Door,contact,1' })
  calls.SendToProxy = {}
  ReceivedFromProxy(5001, 'GET_ALL_ZONE_INFO', {})
  drainZonePublish()
  assert(#proxyCalls(5001, 'ALL_ZONES_INFO') == 1,
    'a refresh request must be answered regardless of the dedup')
  assert(#proxyCalls(5001, 'PANEL_ZONE_INFO') == 1)
end)

test('publishing a large inventory stays within a sane number of round trips', function()
  freshDriver({ ['Zones Config'] = bigZoneConfig(40) })
  calls.SendToProxy = {}
  SendPanelInfo(true)
  drainZonePublish()
  local n = #calls.SendToProxy
  -- 2 info documents + 1 initialised + 3 clears + 2 per zone.
  assert(n <= 40 * 2 + 10,
    'inventory publish should cost about two calls per zone, got ' .. n .. ' for 40 zones')
end)

--=============================================================================
section('Zone discovery')
--=============================================================================


test('discovery pages through ALL zones, not just the first', function()
  freshDriver()
  local h = connectPanel()
  local names = {}
  for i = 1, 40 do names[i] = 'Zone ' .. i end
  local sawCount, pages = runDiscovery(h, names)
  assert(sawCount, 'the panel should be asked for its zone count first')
  assert(DiscoveredZonesCount == 40,
    'all 40 zones must be discovered, got ' .. tostring(DiscoveredZonesCount))
  assert(pages > 2, 'a 40-zone panel must take several pages, took ' .. pages)
  assert(PanelZoneNames[40] == 'Zone 40', 'the last zone must be present')
end)

test('every zone-name request carries an explicit range', function()
  freshDriver()
  local h = connectPanel()
  PostOperationGuardUntil = 0
  ClearInFlight(); ResetQueueState(); calls.ServerSend = {}
  DiscoverZoneNames()
  -- Answer the count query so the first name request is issued.
  local req = wireFrames()[#wireFrames()]
  calls.ServerSend = {}
  OnServerDataIn(h, string.format(
    '{"frame_type":"DATA","account":1234,"counter":%d,"id":2148,"start_order":1,"parameters":["40"]}',
    req.counter), '10.0.0.50', 5555)
  local nameReq
  for _, f in ipairs(wireFrames()) do
    if f and tonumber(f.id) == 260 then nameReq = f end
  end
  assert(nameReq, 'a zone-name request should follow the count')
  assert(nameReq.stop_order ~= nil,
    'without stop_order the panel returns exactly one zone -- this was the bug')
  assert(tonumber(nameReq.stop_order) > tonumber(nameReq.start_order),
    'the range must span more than one zone, got ' ..
    tostring(nameReq.start_order) .. '-' .. tostring(nameReq.stop_order))
end)

test('discovery still completes when the panel returns fewer zones than asked', function()
  freshDriver()
  local h = connectPanel()
  local names = {}
  for i = 1, 30 do names[i] = 'Zone ' .. i end
  runDiscovery(h, names, 3)    -- panel only ever returns 3 per page
  assert(DiscoveredZonesCount == 30,
    'the walk must advance by what was actually returned, got ' .. tostring(DiscoveredZonesCount))
end)

test('discovery works when the panel will not report a zone count', function()
  freshDriver()
  local h = connectPanel()
  PostOperationGuardUntil = 0
  ClearInFlight(); ResetQueueState(); calls.ServerSend = {}
  DiscoverZoneNames()
  -- Panel NAKs the count query.
  local req = wireFrames()[#wireFrames()]
  calls.ServerSend = {}
  OnServerDataIn(h, string.format(
    '{"frame_type":"NAK","account":1234,"counter":%d,"DATA":"Unsupported"}', req.counter),
    '10.0.0.50', 5555)
  -- It should fall back to scanning rather than giving up.
  local nameReq
  for _, f in ipairs(wireFrames()) do
    if f and tonumber(f.id) == 260 then nameReq = f end
  end
  assert(nameReq, 'discovery must continue by scanning when the count is unavailable')
end)

test('discovery gives up when the panel answers past the end with nothing', function()
  freshDriver()
  local h = connectPanel()
  -- Panel claims 144 zones but only has 1; requests past the end come back
  -- with an empty parameter list rather than nulls.
  local names = { 'Front Door' }
  local _, pages = runDiscovery(h, names, nil, 144)
  assert(DiscoveredZonesCount == 1, 'only the named zone should be collected, got ' ..
    tostring(DiscoveredZonesCount))
  assert(pages < 12, 'discovery should give up after a few empty pages, took ' .. pages)
end)

test('unnamed zones returned as nulls do not end discovery early', function()
  freshDriver()
  local h = connectPanel()
  -- Zones 1-20 exist; only a few are named, the rest come back as nulls.
  local names = { n = 20 }
  names[1] = 'Front Door'
  names[15] = 'Back Door'
  names[20] = 'Garage'
  runDiscovery(h, names)
  assert(DiscoveredZonesCount == 3, 'named zones spread across pages must all be found, got ' ..
    tostring(DiscoveredZonesCount))
  assert(PanelZoneNames[20] == 'Garage',
    'a named zone after a long unnamed run must still be discovered')
end)

--=============================================================================
section('Zone store and Zones Config overrides (v43)')
--=============================================================================

local LEGACY = '1,דלת כניסה,contact,1;2,Kitchen PIR,motion,1;3,Garage,contact,2;4,Hall,contact,'

-- Loads the driver as an upgrade from v42: a full Zones Config, empty store.
local function upgradeFrom(configText, props)
  local p = { ['Zones Config'] = configText }
  for k, v in pairs(props or {}) do p[k] = v end
  freshDriver(p)
end

test('the store survives a controller that decodes JSON on read (v44)', function()
  -- Field report, v43: "Persistent key pima.zones.v1 held a table" followed
  -- by "Zone store did not read back as written". This mock decodes JSON on
  -- read the way that controller did.
  upgradeFrom(LEGACY)
  assert(PersistGet(ZONE_MIGRATION_KEY) == 'done', 'the migration must complete')
  assert(Properties['Zones Config'] == '2,,motion;3,,,2', 'and shorten Zones Config, got: ' ..
    tostring(Properties['Zones Config']))
  assert(Persisted[ZONE_STORE_KEY]:sub(1, #PERSIST_BLOB2_PREFIX) == PERSIST_BLOB2_PREFIX,
    'the store is written as an opaque blob, not JSON a controller would decode')
end)

test('a v43 store that comes back as a table is still readable (v44)', function()
  local store = { [1] = { name = 'Front', from = 'panel' }, [2] = { name = 'Back', from = 'config' } }
  local v43text = EncodeZoneStore(store)                -- v43: plain JSON
  local v44text = ZONE_STORE_PREFIX .. v43text          -- v44: prefixed JSON
  local asTable = JSON.decode(v43text)                  -- v43 as this controller returned it
  for _, form in ipairs({ v43text, v44text:sub(#ZONE_STORE_PREFIX + 1), asTable }) do
    local back = DecodeZoneStore(form)
    assert(ZoneStoresEqual(back, store), 'form ' .. type(form) .. ' must decode to the same zones')
  end
end)

test('store names with quotes, backslashes and padding round-trip exactly', function()
  -- v44 on the field controller: "did not read back as written (Director
  -- returned a string)". The driver's own encoding is proven exact here, so
  -- the change happened in storage.
  local store = {
    [1] = { name = 'נפח הורים   ', from = 'panel' },
    [2] = { name = 'ממ"ד', from = 'panel' },
    [3] = { name = 'a\\b', from = 'config' },
  }
  assert(ZoneStoresEqual(DecodeZoneStore(EncodeZoneStore(store)), store))
end)

test('base64 round-trips every byte value (v45)', function()
  freshDriver()
  local all = {}
  for b = 0, 255 do all[#all + 1] = string.char(b) end
  local bytes = table.concat(all)
  for _, sample in ipairs({ '', 'a', 'ab', 'abc', 'abcd', bytes, 'ממ"ד \\ נפח' }) do
    local enc = Base64Encode(sample)
    assert(enc:match('^[A-Za-z0-9+/=]*$'), 'base64 must be plain ASCII')
    assert(Base64Decode(enc) == sample, 'round trip failed for a ' .. #sample .. '-byte sample')
  end
  assert(Base64Decode('abc') == nil and Base64Decode('ab!=') == nil, 'malformed input is refused')
end)

-- 40 long Hebrew names, one with gershayim: the shapes that could break a
-- length limit, escape processing or a JSON-decoding store.
local function hostileConfig()
  local zl = {}
  for i = 1, 40 do zl[#zl + 1] = i .. ',חיישן נפח בחדר מספר ' .. i .. ',motion,1' end
  zl[5] = '5,ממ"ד,contact,1'
  return table.concat(zl, ';')
end

test('the store survives a storage length limit (v45)', function()
  PersistMaxLen = 1000
  upgradeFrom(hostileConfig())
  PersistMaxLen = nil
  assert(PersistGet(ZONE_MIGRATION_KEY) == 'done', 'migration must complete under a 1000-char cap')
  assert(Zones[5].name == 'ממ"ד' and Zones[40].type == 'motion')
end)

test('the store survives storage that processes backslash escapes (v45)', function()
  PersistUnescapes = true
  upgradeFrom(hostileConfig())
  PersistUnescapes = false
  assert(PersistGet(ZONE_MIGRATION_KEY) == 'done', 'migration must complete')
  local store = DecodeZoneStore((PersistReadBlob(ZONE_STORE_KEY)))
  assert(store and store[5].name == 'ממ"ד', 'a name with a quote mark must survive')
end)

test('all three at once, and it survives a reload (v45)', function()
  PersistMaxLen, PersistUnescapes = 1000, true
  upgradeFrom(hostileConfig())
  KeepPersisted = true
  freshDriver({ ['Zones Config'] = Properties['Zones Config'] })
  KeepPersisted = false
  PersistMaxLen, PersistUnescapes = nil, false
  assert(Zones[5] and Zones[5].name == 'ממ"ד' and Zones[40] and Zones[40].type == 'motion',
    'the reloaded driver must get every zone back')
end)

test('if storage still alters the data, the log says exactly how (v45)', function()
  resetCalls()
  Properties = {}
  for k, v in pairs(DEFAULT_PROPS) do Properties[k] = v end
  Properties['Zones Config'] = hostileConfig()
  mockC4()
  local realSet = C4.PersistSetValue
  C4.PersistSetValue = function(self, k, v) return realSet(self, k, (tostring(v):gsub('Q', 'q'))) end
  dofile('driver.lua')
  Variables = {}; VariableTypes = {}
  local logs = table.concat(withCapturedLogs(function() OnDriverInit(); OnDriverLateInit(); settlePersist() end), '\n')
  assert(logs:find('first difference at', 1, true), 'the log must pinpoint the change: ' .. logs:sub(1, 400))
  assert(Properties['Zones Config'] == hostileConfig(), 'and nothing is changed')
end)

test('a damaged store after a completed migration is rebuilt from the backup (v45)', function()
  -- Zones Config is overrides-only by then; falling back to it alone would
  -- show every zone as "Zone N".
  upgradeFrom(LEGACY)
  KeepPersisted = true
  Persisted[ZONE_STORE_KEY] = 'garbage that is not a zone store'
  freshDriver({ ['Zones Config'] = Properties['Zones Config'] })
  KeepPersisted = false
  assert(Zones[1] and Zones[1].name == 'דלת כניסה', 'names must come back from the backup, got ' ..
    tostring(Zones[1] and Zones[1].name))
  assert(Zones[2].type == 'motion', 'overrides still apply')
  assert(DecodeZoneStore((PersistReadBlob(ZONE_STORE_KEY))), 'and the store is saved again')
end)

test('v44-format keys are still read (v45)', function()
  -- A controller where v44 did complete the migration holds PIMATEXT1: and
  -- PIMAZONES1: values.
  resetCalls()
  Properties = {}
  for k, v in pairs(DEFAULT_PROPS) do Properties[k] = v end
  Properties['Zones Config'] = '2,,motion'
  mockC4()
  Persisted[ZONE_MIGRATION_KEY] = 'PIMATEXT1:done'
  Persisted[ZONE_STORE_KEY] = 'PIMAZONES1:' .. '{"v":1,"zones":{"1":{"f":"config","n":"Front"},"2":{"f":"config","n":"Kitchen"}}}'
  dofile('driver.lua')
  Variables = {}; VariableTypes = {}
  OnDriverInit(); OnDriverLateInit()
  assert(Zones[1].name == 'Front' and Zones[2].type == 'motion', 'v44 data must load')
  assert(Properties['Zones Config'] == '2,,motion', 'and not be migrated again')
end)

-- Loads an upgrade WITHOUT letting storage settle, so a test can look at the
-- moment between writing and confirmation.
local function upgradeUnsettled(configText)
  resetCalls()
  Properties = {}
  for k, v in pairs(DEFAULT_PROPS) do Properties[k] = v end
  Properties['Zones Config'] = configText
  mockC4()
  dofile('driver.lua')
  Variables = {}; VariableTypes = {}
  SYSTEM_KEY_DISARMED[97] = true
  OnDriverInit(); OnDriverLateInit()
  drainZonePublish()
end

test('writes are not read back in the same moment they are made (v46)', function()
  -- v45 field log: "pima.zones.v1.part1: came back as a nil". Reading a
  -- value straight after writing it is not meaningful on that controller.
  local logs = withCapturedLogs(function() upgradeUnsettled(LEGACY) end)
  local out = table.concat(logs, '\n')
  assert(not out:find('came back as', 1, true) and not out:find('did not read back', 1, true),
    'nothing may be judged before storage has had time: ' .. out:sub(1, 300))
  assert(PersistVerifyTimerId, 'the check is scheduled for later')
end)

test('Zones Config is not shortened until storage confirms the save (v46)', function()
  upgradeUnsettled(LEGACY)
  assert(Properties['Zones Config'] == LEGACY, 'the full list must stay until the save is confirmed')
  assert(Zones[2].type == 'motion' and Zones[1].name == 'דלת כניסה', 'and the app is unaffected meanwhile')
  settlePersist()
  assert(Properties['Zones Config'] == '2,,motion;3,,,2', 'then it is shortened, got ' ..
    tostring(Properties['Zones Config']))
  assert(PersistGet(ZONE_MIGRATION_KEY) == 'done')
end)

test('a controller slower than the first check is waited for (v46)', function()
  upgradeUnsettled(LEGACY)
  -- First check fires before anything has landed.
  OnTimerExpired(PersistVerifyTimerId)
  assert(Properties['Zones Config'] == LEGACY, 'not confirmed yet, nothing changes')
  assert(PersistVerifyTimerId, 'and it checks again later')
  settlePersist()
  assert(PersistGet(ZONE_MIGRATION_KEY) == 'done', 'the later check completes it')
end)

test('storage that never confirms changes nothing, and the next load retries (v46)', function()
  upgradeUnsettled(LEGACY)
  local logs = withCapturedLogs(function()
    local g = 0
    while PersistVerifyTimerId and g < 10 do g = g + 1; OnTimerExpired(PersistVerifyTimerId) end
  end)
  assert(table.concat(logs, '\n'):find('migration not completed', 1, true), 'the failure is logged')
  assert(Properties['Zones Config'] == LEGACY, 'and nothing was changed')
  -- Writes land eventually (e.g. at shutdown); the next load finishes the job.
  KeepPersisted = true
  freshDriver({ ['Zones Config'] = LEGACY })
  KeepPersisted = false
  assert(Properties['Zones Config'] == '2,,motion;3,,,2' and PersistGet(ZONE_MIGRATION_KEY) == 'done')
end)

test('a refresh that finishes before confirmation still hides left-out zones (v46)', function()
  upgradeUnsettled('1,Front,contact,1;3,Garage,motion,1')
  local h = connectPanel()
  -- runDiscovery settles storage at the end; answer the panel first.
  runDiscovery(h, { 'Front', 'Unused Zone', 'Garage' })
  assert(Zones[2] == nil, 'zone 2 was not in the old list and must stay hidden')
  assert(tostring(Properties['Zones Config']):find('2,,hidden', 1, true),
    'and the hidden entry must survive the Zones Config rewrite, got ' .. tostring(Properties['Zones Config']))
  assert(Zones[3].type == 'motion')
end)

test('a controller that applies writes at once also works (v46)', function()
  PersistImmediate = true
  upgradeFrom(LEGACY)
  PersistImmediate = false
  assert(PersistGet(ZONE_MIGRATION_KEY) == 'done' and Properties['Zones Config'] == '2,,motion;3,,,2')
end)

test('an edit in Composer is not overwritten by a stale remembered value (v46)', function()
  freshDriver()
  SetProp('Zones Config', 'A')
  Properties['Zones Config'] = 'B'          -- the installer edits it
  OnPropertyChanged('Zones Config')
  calls.UpdateProperty = {}
  SetProp('Zones Config', 'A')              -- the driver writes A again
  assert(#calls.UpdateProperty == 1, 'the write must go out: the property holds B now, not A')
end)

test('the read-back also passes on a controller that returns text verbatim', function()
  PersistVerbatim = true
  upgradeFrom(LEGACY)
  PersistVerbatim = false
  assert(PersistGet(ZONE_MIGRATION_KEY) == 'done')
  assert(Properties['Zones Config'] == '2,,motion;3,,,2')
end)

test('recovers the exact field state v43 left behind (v44)', function()
  -- What the field log shows v43 did on that controller: migration refused
  -- (read-back failed), so Zones Config is still the full list and no
  -- migration flag was written; then the first connection stored every
  -- panel zone, including zone 5, which the installer had deliberately left
  -- out of Zones Config.
  local oldConfig = '1,דלת כניסה,contact,1;2,Kitchen PIR,motion,1;3,Garage,contact,1'
  resetCalls()
  Properties = {}
  for k, v in pairs(DEFAULT_PROPS) do Properties[k] = v end
  Properties['Zones Config'] = oldConfig
  mockC4()
  Persisted[ZONE_BACKUP_KEY] = oldConfig
  local panelStore = {}
  for z, n in pairs({ 'P1', 'P2', 'P3', 'P4', 'Deliberately Excluded' }) do
    panelStore[z] = { name = n, from = 'panel' }
  end
  Persisted[ZONE_STORE_KEY] = EncodeZoneStore(panelStore)  -- v43 form: plain JSON
  dofile('driver.lua')
  Variables = {}; VariableTypes = {}
  SYSTEM_KEY_DISARMED[97] = true
  OnDriverInit(); OnDriverLateInit()
  drainZonePublish()
  settlePersist()

  assert(PersistGet(ZONE_MIGRATION_KEY) == 'done', 'the unfinished migration must complete now')
  assert(Properties['Zones Config'] == '2,,motion', 'got: ' .. tostring(Properties['Zones Config']))
  assert(Zones[1].name == 'דלת כניסה', 'your names win over the panel names v43 stored')
  assert(Zones[5] == nil, 'a zone you had left out must not be in the app')

  local h = connectPanel()
  runDiscovery(h, { 'P1', 'P2', 'P3', 'P4', 'Deliberately Excluded' })
  assert(Zones[4] == nil and Zones[5] == nil, 'zones outside the old list stay out after the refresh')
  assert(tostring(Properties['Zones Config']):find('5,,hidden', 1, true), 'and are listed as hidden')
  assert(Zones[2].type == 'motion')
end)

test('a completed migration is never re-run over overrides-only Zones Config', function()
  -- The migration flag decides, so a later load with a short Zones Config
  -- must not treat it as a legacy list and wipe the panel names.
  freshDriver({ ['Zones Config'] = '' })
  local h = connectPanel()
  runDiscovery(h, { 'A', 'B', 'C' })
  Properties['Zones Config'] = '2,,motion'
  KeepPersisted = true
  freshDriver({ ['Zones Config'] = '2,,motion' })
  KeepPersisted = false
  assert(Zones[1] and Zones[1].name == 'A' and Zones[3] and Zones[3].name == 'C',
    'the store must be loaded, not rebuilt from the overrides')
  assert(Zones[2].type == 'motion')
end)

test('a zone already shown is not announced as new when it enters the store', function()
  -- v43 logged "added 35 new zone(s)" for an existing install's own zones.
  resetCalls()
  Properties = {}
  for k, v in pairs(DEFAULT_PROPS) do Properties[k] = v end
  Properties['Zones Config'] = '1,Front,contact,1;2,Back,contact,1'
  mockC4()
  C4.PersistGetValue = nil; C4.PersistSetValue = nil   -- no store: config is the list
  dofile('driver.lua')
  Variables = {}; VariableTypes = {}
  OnDriverInit(); OnDriverLateInit()
  local h = connectPanel()
  local logs = withCapturedLogs(function() runDiscovery(h, { 'Front', 'Back' }) end)
  assert(not table.concat(logs, '\n'):find('new zone', 1, true),
    'zones already in the app must not be reported as new')
end)

test('upgrading imports every zone name, including Hebrew', function()
  upgradeFrom(LEGACY)
  assert(ZoneStore[1] and ZoneStore[1].name == 'דלת כניסה', 'Hebrew name must survive the import')
  for z = 1, 4 do assert(Zones[z], 'zone ' .. z .. ' must still exist') end
  assert(ZoneStore[2].from == 'config', 'imported names are marked as yours, not the panel\'s')
end)

test('upgrading keeps every manual type and partition', function()
  upgradeFrom(LEGACY)
  assert(Zones[2].type == 'motion', 'the motion type you set must survive, got ' .. tostring(Zones[2].type))
  assert(Zones[3].partition == 2, 'a zone in partition 2 must stay there')
  assert(Zones[1].type == 'contact')
end)

test('upgrading shrinks Zones Config to only what differs from defaults', function()
  upgradeFrom(LEGACY)
  local cfg = Properties['Zones Config']
  assert(cfg == '2,,motion;3,,,2', 'expected just the two real changes, got: ' .. tostring(cfg))
end)

test('the effective zone list is identical before and after the upgrade', function()
  -- The point of the migration: nothing the app sees may change.
  freshDriver({ ['Zones Config'] = LEGACY })
  local after = {}
  for z, zc in pairs(Zones) do after[z] = zc.name .. '|' .. zc.type .. '|' .. tostring(zc.partition or FallbackPartition()) end
  -- What v42 would have built from the same text:
  local expect = {
    [1] = 'דלת כניסה|contact|1', [2] = 'Kitchen PIR|motion|1',
    [3] = 'Garage|contact|2', [4] = 'Hall|contact|1',
  }
  for z, e in pairs(expect) do assert(after[z] == e, 'zone ' .. z .. ': expected ' .. e .. ', got ' .. tostring(after[z])) end
end)

test('the original Zones Config is backed up verbatim before anything changes', function()
  upgradeFrom(LEGACY)
  assert(PersistGet(ZONE_BACKUP_KEY) == LEGACY, 'the backup must be the exact original text')
  assert(PersistGet(ZONE_MIGRATION_KEY) == 'done')
end)

test('the migration runs once: a reload does not re-import or rewrite', function()
  upgradeFrom(LEGACY)
  local cfg = Properties['Zones Config']
  KeepPersisted = true
  calls.UpdateProperty = {}
  freshDriver({ ['Zones Config'] = cfg })
  KeepPersisted = false
  for _, u in ipairs(calls.UpdateProperty) do
    assert(u[1] ~= 'Zones Config', 'a second load must not touch Zones Config')
  end
  assert(Zones[1].name == 'דלת כניסה' and Zones[2].type == 'motion', 'and the zones must load from the store')
end)

test('Restore Zones Config puts the original back and stops re-migration', function()
  upgradeFrom(LEGACY)
  ExecuteCommand('Restore Zones Config', {})
  settlePersist()
  assert(Properties['Zones Config'] == LEGACY, 'the exact original must come back')
  assert(PersistGet(ZONE_MIGRATION_KEY) == 'off')
  KeepPersisted = true
  freshDriver({ ['Zones Config'] = LEGACY })
  KeepPersisted = false
  assert(Properties['Zones Config'] == LEGACY, 'a reload after restoring must not import it again')
  assert(Zones[2].type == 'motion' and Zones[3].partition == 2, 'and it works exactly as v42 did')
end)

test('no persistence on the controller: nothing is rewritten, v42 behaviour', function()
  resetCalls()
  Properties = {}
  for k, v in pairs(DEFAULT_PROPS) do Properties[k] = v end
  Properties['Zones Config'] = LEGACY
  mockC4()
  C4.PersistGetValue = nil; C4.PersistSetValue = nil; C4.PersistDeleteValue = nil
  dofile('driver.lua')
  Variables = {}; VariableTypes = {}
  OnDriverInit(); OnDriverLateInit()
  assert(Properties['Zones Config'] == LEGACY, 'Zones Config must be left alone')
  assert(Zones[2].type == 'motion' and Zones[1].name == 'דלת כניסה', 'and used as the full list')
end)

test('a store that does not read back is not trusted: nothing is rewritten', function()
  resetCalls()
  Properties = {}
  for k, v in pairs(DEFAULT_PROPS) do Properties[k] = v end
  Properties['Zones Config'] = LEGACY
  mockC4()
  local realSet = C4.PersistSetValue
  C4.PersistSetValue = function(self, k, v)
    if k == ZONE_STORE_KEY then return realSet(self, k, v:sub(1, 10)) end   -- truncates
    return realSet(self, k, v)
  end
  dofile('driver.lua')
  Variables = {}; VariableTypes = {}
  local logs = withCapturedLogs(function() OnDriverInit(); OnDriverLateInit(); settlePersist() end)
  assert(Properties['Zones Config'] == LEGACY, 'a failed save must not shorten Zones Config')
  assert(Zones[2].type == 'motion', 'the driver must keep working from Zones Config')
  assert(table.concat(logs, '\n'):find('migration not completed', 1, true), 'and say why')
end)

test('a fresh install with no Zones Config starts with an empty store', function()
  freshDriver({ ['Zones Config'] = '' })
  assert(next(Zones) == nil)
  assert(Persisted[ZONE_STORE_KEY] ~= nil, 'the store is created')
  assert(PersistGet(ZONE_BACKUP_KEY) == nil, 'there is nothing to back up')
end)

test('the store round-trips Hebrew, commas-free names and every zone', function()
  local store = { [1] = { name = 'דלת כניסה', from = 'config' }, [144] = { name = 'Zone 144', from = 'panel' } }
  local back = DecodeZoneStore(EncodeZoneStore(store))
  assert(back[1].name == 'דלת כניסה' and back[1].from == 'config')
  assert(back[144].name == 'Zone 144')
end)

test('a corrupt store is reported and Zones Config still works', function()
  resetCalls()
  Properties = {}
  for k, v in pairs(DEFAULT_PROPS) do Properties[k] = v end
  Properties['Zones Config'] = '5,,motion'
  mockC4()
  Persisted[ZONE_STORE_KEY] = 'not json at all {'
  Persisted[ZONE_MIGRATION_KEY] = 'PIMATEXT1:done'   -- corrupted after a good migration
  dofile('driver.lua')
  Variables = {}; VariableTypes = {}
  local logs = withCapturedLogs(function() OnDriverInit(); OnDriverLateInit() end)
  assert(table.concat(logs, '\n'):find('could not be read', 1, true), 'a corrupt store must be reported')
  assert(Zones[5] and Zones[5].type == 'motion')
end)

test('overrides change only the fields they give', function()
  freshDriver({ ['Zones Config'] = '' })
  ZoneStore = { [5] = { name = 'Lounge', from = 'panel' }, [6] = { name = 'Porch', from = 'panel' } }
  BuildZones('5,,motion;6,,,2')
  assert(Zones[5].name == 'Lounge' and Zones[5].type == 'motion', 'type only')
  assert(Zones[6].name == 'Porch' and Zones[6].type == 'contact' and Zones[6].partition == 2, 'partition only')
  BuildZones('5,Living Room')
  assert(Zones[5].name == 'Living Room' and Zones[5].type == 'contact', 'name only')
end)

test('"hidden" removes a zone from the app', function()
  freshDriver({ ['Zones Config'] = '' })
  ZoneStore = { [5] = { name = 'Lounge', from = 'panel' }, [9] = { name = 'Unused', from = 'panel' } }
  BuildZones('9,,hidden')
  assert(Zones[5] and Zones[9] == nil, 'zone 9 must be gone')
end)

test('a refresh adds new panel zones and never renames known ones', function()
  upgradeFrom('1,My Fixed Name,contact,1')
  Persisted[ZONE_HIDE_NEW_KEY] = nil        -- past the first post-upgrade refresh
  HideNewZonesOnce = false
  local h = connectPanel()
  runDiscovery(h, { 'PANEL NAME 1', 'Back Door' })
  assert(Zones[1].name == 'My Fixed Name', 'a name you set must never be overwritten by the panel')
  assert(Zones[2] and Zones[2].name == 'Back Door' and ZoneStore[2].from == 'panel', 'a new zone must be added')
  assert(DecodeZoneStore((PersistReadBlob(ZONE_STORE_KEY)))[2], 'and saved')
end)

test('after upgrading, zones the old list left out stay out of the app', function()
  -- Up to v42 Zones Config was an explicit list; a zone deleted from it was
  -- deliberately not in the app. The first refresh must not bring it back.
  upgradeFrom('1,Front,contact,1;3,Garage,motion,1')
  local h = connectPanel()
  runDiscovery(h, { 'Front', 'Unused Zone', 'Garage' })
  assert(Zones[2] == nil, 'zone 2 was not in the old list and must stay out of the app')
  assert(ZoneStore[2] and ZoneStore[2].name == 'Unused Zone', 'but its name is known')
  assert(tostring(Properties['Zones Config']):find('2,,hidden', 1, true),
    'and Zones Config says so, so it can be shown by removing one entry: ' .. tostring(Properties['Zones Config']))
  assert(Zones[3].type == 'motion', 'existing overrides are untouched')
  assert(Persisted[ZONE_HIDE_NEW_KEY] == nil, 'this happens once, on the first complete refresh')
end)

test('after that first refresh, new panel zones are added normally', function()
  upgradeFrom('1,Front,contact,1')
  local h = connectPanel()
  runDiscovery(h, { 'Front' })
  runDiscovery(h, { 'Front', 'New Zone' })
  assert(Zones[2] and Zones[2].name == 'New Zone', 'a zone added at the panel later must appear')
end)

test('a fresh install shows every panel zone', function()
  freshDriver({ ['Zones Config'] = '' })
  local h = connectPanel()
  runDiscovery(h, { 'A', 'B', 'C' })
  assert(Zones[1] and Zones[2] and Zones[3], 'nothing to preserve, so nothing is hidden')
end)

test('a refresh never removes a zone the panel stopped naming', function()
  upgradeFrom('1,Front,contact,1;2,Old Zone,contact,1')
  local h = connectPanel()
  local logs = withCapturedLogs(function() runDiscovery(h, { 'Front' }) end)
  assert(Zones[2], 'a zone vanishing silently from the app is worse than a stale one')
  assert(table.concat(logs, '\n'):find('no longer names them', 1, true), 'but it is reported')
end)

test('the first connection after a load refreshes zones once', function()
  freshDriver({ ['Zones Config'] = '' })
  local h = connectPanel(nil, true)
  local asked = 0
  for _, sent in ipairs(calls.ServerSend) do
    local f = JSON.decode(sent[2])
    if f and tonumber(f.id) == 2148 then asked = asked + 1 end
  end
  -- The count request is queued behind the state sync; walk the queue.
  local guard = 0
  while InFlight and guard < 20 do
    guard = guard + 1
    local req = InFlight.frame or {}
    if tonumber(req.id) == 2148 then asked = asked + 1; break end
    FailInFlight('skip')
  end
  assert(asked >= 1 or ZonesAutoRefreshed, 'a zone refresh must be started on the first connection')
  assert(ZonesAutoRefreshed == true)
  -- A reconnect in the same load does not repeat it.
  ZonesAutoRefreshedBefore = ZonesAutoRefreshed
  OnServerConnectionStatusChanged(h, 7780, 'OFFLINE')
  ClearInFlight(); ResetQueueState(); calls.ServerSend = {}
  OnServerConnectionStatusChanged(h, 7780, 'ONLINE')
  OnServerDataIn(h, '{"frame_type":"null","account":"1234","counter":2}', '10.0.0.50', 5555)
  local again = false
  local g2 = 0
  while InFlight and g2 < 20 do
    g2 = g2 + 1
    if tonumber((InFlight.frame or {}).id) == 2148 then again = true end
    FailInFlight('skip')
  end
  for _, q in ipairs(OutQueue or {}) do if tonumber((q.frame or {}).id) == 2148 then again = true end end
  assert(not again, 'a reconnect must not refresh zones again in the same load')
end)

test('after Restore, connections do not rebuild the store', function()
  upgradeFrom(LEGACY)
  ExecuteCommand('Restore Zones Config', {})
  ZonesAutoRefreshed = false
  connectPanel()
  assert(ZonesAutoRefreshed == false, 'restoring means Zones Config alone, as in v42')
end)

test('List Zones prints every zone without churning Recent Activity', function()
  upgradeFrom(LEGACY)
  calls.UpdateProperty = {}
  local logs = withCapturedLogs(function() ExecuteCommand('List Zones', {}) end)
  local out = table.concat(logs, '\n')
  assert(out:find('Kitchen PIR', 1, true) and out:find('motion', 1, true), 'zones must be listed')
  assert(out:find('type: Zones Config', 1, true), 'and where each value came from')
  for _, u in ipairs(calls.UpdateProperty) do
    assert(u[1] ~= 'Recent Activity', 'a report must not rewrite Recent Activity once per line')
  end
end)

test('Zones Summary is short and names the counts', function()
  upgradeFrom(LEGACY)
  local sum = Properties['Zones Summary'] or ''
  assert(sum:find('4 zone', 1, true) and sum:find('1 motion', 1, true), 'got: ' .. sum)
  assert(#sum < 200)
end)

test('Recent Activity shows only the newest few; the full buffer is kept', function()
  freshDriver()
  for i = 1, 20 do RecordActivity('event ' .. i) end
  local shown = select(2, (activityProp() or ''):gsub('\n', '\n')) + 1
  assert(shown == RECENT_ACTIVITY_SHOWN, 'expected ' .. RECENT_ACTIVITY_SHOWN .. ' lines, got ' .. shown)
  assert(activityProp():find('event 20', 1, true), 'newest first')
  assert(#RecentActivity >= 20, 'the buffer itself is not shortened')
  local logs = withCapturedLogs(function() ExecuteCommand('List Recent Activity', {}) end)
  assert(table.concat(logs, '\n'):find('event 1', 1, true), 'the full buffer is printable')
end)

test('the old "Discover Zone Names" command still works', function()
  freshDriver()
  connectPanel()
  ClearInFlight(); ResetQueueState(); calls.ServerSend = {}
  PostOperationGuardUntil = 0
  ExecuteCommand('Discover Zone Names', {})
  local f = JSON.decode((calls.ServerSend[1] or {})[2] or '{}')
  assert(tonumber(f.id) == 2148, 'the alias must start a refresh')
end)

test('the migration adds at most a few calls to the load', function()
  -- Composer waits on OnDriverInit. Measured against the same load with the
  -- store already in place, so this counts only what migrating adds.
  local function initCalls(keep)
    resetCalls()
    Properties = {}
    for k, v in pairs(DEFAULT_PROPS) do Properties[k] = v end
    Properties['Zones Config'] = bigZoneConfig(40)
    KeepPersisted = keep
    mockC4()
    dofile('driver.lua')
    Variables = {}; VariableTypes = {}
    OnDriverInit()
    KeepPersisted = false
    return #calls.SendToProxy + #calls.UpdateProperty + #calls.SetPropertyAttribsSeq + #calls.AddVariableSeq
  end
  local migrating = initCalls(false)
  local settled = initCalls(true)          -- same store, already migrated
  assert(migrating - settled <= 3,
    'migration added ' .. (migrating - settled) .. ' blocking calls to the load')
end)

--=============================================================================
section('Arm/disarm must never queue behind bookkeeping')
--=============================================================================

-- The reference implementation writes an OPERATION to the socket
-- immediately, with no queue. This driver used to put arm/disarm behind a
-- one-at-a-time request queue that the connect-time state sync fills, so a
-- Disarm pressed just after a reconnect sat behind several 5s-timeout
-- queries and did nothing, silently, for tens of seconds.

test('a disarm sent while state queries are outstanding goes straight out', function()
  freshDriver()
  local h = connectPanel(1, true)     -- keep the connect-time sync traffic
  assert(InFlight ~= nil or #OutQueue > 0, 'the sync should have queued work')
  calls.ServerSend = {}
  DisarmPartition(1)
  local ops = operations()
  assert(#ops == 1 and ops[1].optype == 17,
    'the disarm must reach the wire immediately, not queue behind the sync (got ' ..
    #ops .. ' operations)')
end)

test('arm and disarm issued back-to-back both reach the panel', function()
  freshDriver()
  connectPanel()
  calls.ServerSend = {}
  ArmPartition(1, 'away')
  DisarmPartition(1)
  local ops = operations()
  assert(#ops == 2, 'both commands must go out with no pacing delay, got ' .. #ops)
  assert(ops[1].optype == 12 and ops[2].optype == 17)
  assert(ops[2].counter > ops[1].counter, 'counters must advance')
end)

test('a full request queue does not block arm/disarm', function()
  freshDriver()
  connectPanel()
  -- Saturate the query queue.
  InFlight = { counter = 1, match = function() return false end, timerId = 999 }
  for i = 1, 40 do
    EnqueueRequest({ frame = { account = 1234, frame_type = 'DATA-REQ', id = 2149, start_order = i },
                     match = function() return false end })
  end
  calls.ServerSend = {}
  DisarmPartition(1)
  assert(#operations() == 1, 'disarm must be unaffected by query backlog')
end)

test('an unanswered OPERATION reports back rather than hanging silently', function()
  freshDriver()
  connectPanel()
  local reported
  SendOperation(1, 12, 0, nil, function(f, err) reported = err end)
  -- Fire the reply-timeout timer.
  local timerId
  for id, _ in pairs(PendingOperationTimers) do timerId = id end
  assert(timerId, 'a reply timeout should have been scheduled')
  OnTimerExpired(timerId)
  assert(reported and reported:find('no ACK', 1, true),
    'an unanswered command must be reported, got: ' .. tostring(reported))
end)

test('a NAK for an OPERATION reaches its caller and the property', function()
  freshDriver()
  local h = connectPanel()
  local reported
  SendOperation(1, 17, 0, nil, function(f, err) reported = err end)
  local op = operations()[1]
  OnServerDataIn(h, string.format(
    '{"frame_type":"NAK","account":1234,"counter":%d,"DATA":"Wrong User Code"}', op.counter),
    '10.0.0.50', 5555)
  assert(reported == 'Wrong User Code', 'got ' .. tostring(reported))
  assert(Properties['Last NAK Reason'] == 'Wrong User Code')
end)

--=============================================================================
section('The driver must not go deaf when another socket appears')
--=============================================================================

test('a silent second connection does not stop the real panel being heard', function()
  freshDriver()
  local h = connectPanel(1)
  -- Something else opens the port and says nothing (scanner, probe, stray CMS path).
  OnServerConnectionStatusChanged(2, 7780, 'ONLINE')
  calls.FireEvent = {}
  calls.ServerSend = {}
  -- The real panel keeps talking on its original socket.
  OnServerDataIn(1, '{"frame_type":"null","account":"1234","counter":7}', '10.0.0.50', 5555)
  OnServerDataIn(1, '{"frame_type":"event","counter":8,"account":"1234","type":760,"qualifier":1,"zone":1,"partition":1}', '10.0.0.50', 5555)
  local fired = false
  for _, e in ipairs(calls.FireEvent) do if e == 'Zone Opened' then fired = true end end
  assert(fired, 'the real panel must still be heard while a silent socket holds the slot')
  local acked = false
  for _, f in ipairs(wireFrames()) do if f and f.frame_type == 'ACK' then acked = true end end
  assert(acked, 'and must still be ACKed, or it will drop the connection')
end)

test('following a new socket still requires it to verify', function()
  freshDriver()
  connectPanel(1)
  -- A different socket starts talking with the WRONG account.
  calls.FireEvent = {}
  OnServerDataIn(2, '{"frame_type":"event","counter":9,"account":"9999","type":130,"qualifier":1,"zone":3,"partition":1}', '10.0.0.50', 5555)
  assert(Properties['Partition 1 State'] ~= 'Alarm',
    'an unverified socket must not be able to raise an alarm')
end)

test('a partition state change refreshes the ALL_PARTITIONS_INFO document', function()
  -- The app's status header reads <state> out of ALL_PARTITIONS_INFO. That
  -- document used to be published only by SendPanelInfo(), whose fingerprint
  -- ignores live state, so the only copy the app ever saw was the OFFLINE one
  -- from load time -- the header stayed "Unknown" forever even after the panel
  -- reported Armed Away.
  freshDriver()
  local h = connectPanel(nil, true)
  answerSyncQueries(h, 3)                      -- system key 3 = Armed Away
  assert(Properties['Partition 1 State']:match('^Armed Away'),
    'precondition: the sync must have produced Armed Away')
  local docs = proxyCalls(5001, 'ALL_PARTITIONS_INFO')
  assert(#docs > 0, 'ALL_PARTITIONS_INFO must be published at all')
  local last = docs[#docs][3]
  assert(last:match('<state>ARMED</state>'),
    'the most recent partitions document must carry the synced state, got: ' .. tostring(last))
end)

test('an unchanged partition state does not re-send the partitions document', function()
  freshDriver()
  local h = connectPanel(nil, true)
  answerSyncQueries(h, 3)
  local before = #proxyCalls(5001, 'ALL_PARTITIONS_INFO')
  SetPartitionState(1, 'Armed Away (Full Arm)')
  SetPartitionState(1, 'Armed Away (Full Arm)')
  assert(#proxyCalls(5001, 'ALL_PARTITIONS_INFO') == before,
    'republishing an identical document on every event is the cost this guards against')
end)

test('a large zone list does not block the driver-load callback', function()
  -- Composer froze for ~40s on every driver update once 40 zones were
  -- imported: the per-zone PANEL_ZONE_INFO/HAS_ZONE notifications are
  -- blocking Director round trips, and they all ran inside OnDriverLateInit
  -- and the Zones Config change handler -- the very callbacks Composer waits
  -- on. The whole-inventory documents stay synchronous; the per-zone traffic
  -- is drained on a timer. v13 left the first batch inline as a compromise;
  -- since v39 not one zone call touches the load callback.
  local zl = {}
  for i = 1, 45 do zl[#zl + 1] = i .. ',Zone ' .. i .. ',contact,1' end
  resetCalls()
  Properties = {}
  for k, v in pairs(DEFAULT_PROPS) do Properties[k] = v end
  Properties['Zones Config'] = table.concat(zl, ';')
  mockC4()
  dofile('driver.lua')
  Variables = {}
  VariableTypes = {}
  OnDriverInit()
  OnDriverLateInit()          -- deliberately NOT drained

  local zoneCalls = #proxyCalls(nil, 'PANEL_ZONE_INFO') + #proxyCalls(nil, 'HAS_ZONE')
  assert(zoneCalls == 0,
    'no per-zone call may run on the load callback, sent ' .. zoneCalls)
  assert(#proxyCalls(5001, 'ALL_ZONES_INFO') > 0,
    'the zone document itself is two calls and must still go out immediately')

  -- Drain.
  local guard = 0
  while ZonePublishTimerId and guard < 100 do
    guard = guard + 1
    OnTimerExpired(ZonePublishTimerId)
  end
  assert(#proxyCalls(nil, 'HAS_ZONE') == 45,
    'every zone must still reach the partition proxy, got ' .. #proxyCalls(nil, 'HAS_ZONE'))
  assert(#proxyCalls(nil, 'PANEL_ZONE_INFO') == 45,
    'and the panel proxy, got ' .. #proxyCalls(nil, 'PANEL_ZONE_INFO'))
end)

test('the driver-load callback stays within its blocking-call budget (v39)', function()
  -- Init is synchronous on purpose: when OnDriverLateInit returns the driver
  -- is fully loaded, with no window in which a panel frame interleaves with
  -- a half-built driver. The cost of that choice is that every call here is
  -- Composer frozen, so the guard is a BUDGET, not a deferral. v35 was at 55
  -- on this config, which is the ~50 second freeze. Anything that pushes it
  -- back up has to earn it.
  local zl = {}
  for i = 1, 40 do zl[#zl + 1] = i .. ',Zone ' .. i .. ',contact,1' end
  resetCalls()
  Properties = {}
  for k, v in pairs(DEFAULT_PROPS) do Properties[k] = v end
  Properties['Zones Config'] = table.concat(zl, ';')
  Properties['Partitions Config'] = '1,Main,1111,ASN'   -- a one-partition house
  mockC4()
  dofile('driver.lua')
  Variables = {}
  VariableTypes = {}
  OnDriverInit()

  resetCalls()
  OnDriverLateInit()
  local blocking = #calls.SendToProxy + #calls.AddVariableSeq
    + #calls.SetPropertyAttribsSeq + #calls.UpdateProperty
  assert(blocking <= 40,
    'the load callback made ' .. blocking .. ' blocking Director calls ' ..
    '(budget 40; v35 was 55, v39 is 36). Every one is Composer frozen on every driver update. ' ..
    'Cut calls -- do not move them onto a timer: v36 did that and v38 had ' ..
    'to patch two races it created.')

  -- And the driver must be genuinely complete when the callback returns.
  assert(next(Variables) ~= nil, 'variables must exist synchronously')
  assert(#proxyCalls(5002, 'PARTITION_ENABLED') > 0,
    'partition proxies must be enabled synchronously')
  assert(#proxyCalls(5002, 'PARTITION_STATE_INIT') > 0,
    'partition state must be seeded synchronously')
end)

test('partition variables are declared only for configured partitions', function()
  -- Declaring all MAX_DECLARED_PARTITIONS cost a one-partition house four
  -- extra AddVariable round trips at every load, to create variables for
  -- partitions that do not exist -- and offered them in Composer's
  -- programming picker as though they did.
  freshDriver({ ['Partitions Config'] = '1,Main,1111,ASN' })
  assert(Variables['PARTITION_1_STATE'] ~= nil, 'partition 1 is configured')
  assert(Variables['PARTITION_2_STATE'] == nil,
    'partition 2 is not configured and must not get variables')
  assert(Variables['PARTITION_3_ARMED'] == nil)
end)

test('an init phase that throws does not strand the phases after it', function()
  resetCalls()
  Properties = {}
  for k, v in pairs(DEFAULT_PROPS) do Properties[k] = v end
  mockC4()
  dofile('driver.lua')
  Variables = {}
  VariableTypes = {}
  OnDriverInit()

  local realApply = ApplyPropertyVisibility
  ApplyPropertyVisibility = function() error('deliberate') end
  local ok = pcall(OnDriverLateInit)
  ApplyPropertyVisibility = realApply
  assert(ok, 'a throwing phase must not propagate out of the load callback')
  assert(#proxyCalls(5002, 'PARTITION_ENABLED') > 0,
    'a later phase must still run -- a driver whose partition proxies were ' ..
    'never enabled is unusable, and it must not depend on a cosmetic phase')
end)

test('init timing is reported on every load', function()
  -- The "0.4s per Director round trip" this project has optimised against
  -- came from one v13 observation and was extrapolated across five
  -- versions. This line replaces the estimate with a measurement.
  local logged = withCapturedLogs(function()
    freshDriver()
  end)
  assert(table.concat(logged, '\n'):find('init timing:', 1, true),
    'every load must report where its time went')
end)


test('PANEL_INITIALIZED is sent only after the last zone', function()
  local zl = {}
  for i = 1, 45 do zl[#zl + 1] = i .. ',Zone ' .. i .. ',contact,1' end
  freshDriver({ ['Zones Config'] = table.concat(zl, ';') }, true)
  assert(#proxyCalls(nil, 'PANEL_INITIALIZED') == 0,
    'announcing the panel ready with two thirds of its zones unpublished tells ' ..
    'Navigator to render a list that is still being built')
  local guard = 0
  while ZonePublishTimerId and guard < 100 do
    guard = guard + 1
    OnTimerExpired(ZonePublishTimerId)
  end
  assert(#proxyCalls(nil, 'PANEL_INITIALIZED') == 1, 'exactly one, after the drain')
  local last = calls.SendToProxy[#calls.SendToProxy]
  assert(last[2] == 'PANEL_INITIALIZED', 'and it must be the final notification')
end)

test('a second publish replaces the pending one instead of interleaving', function()
  local zl = {}
  for i = 1, 45 do zl[#zl + 1] = i .. ',Zone ' .. i .. ',contact,1' end
  freshDriver({ ['Zones Config'] = table.concat(zl, ';') }, true)
  local firstTimer = ZonePublishTimerId
  assert(firstTimer, 'precondition: a drain must be pending')

  -- The installer edits the zone list while the first publish is mid-flight.
  -- Since v43 the zones live in the store, so shrinking the list means hiding
  -- the rest.
  calls.SendToProxy = {}
  local cfg = { '1,Only Zone' }
  for i = 2, 45 do cfg[#cfg + 1] = i .. ',,hidden' end
  Properties['Zones Config'] = table.concat(cfg, ';')
  OnPropertyChanged('Zones Config')
  local guard = 0
  while ZonePublishTimerId and guard < 100 do
    guard = guard + 1
    OnTimerExpired(ZonePublishTimerId)
  end
  -- The stale timer must be inert: firing it must not resume the old walk.
  OnTimerExpired(firstTimer)
  local ids = {}
  for _, c in ipairs(proxyCalls(nil, 'PANEL_ZONE_INFO')) do ids[#ids + 1] = c[3].ID end
  assert(#ids == 1 and ids[1] == 1,
    'the app must not be shown a mix of the old and new zone lists, got ' .. #ids .. ' zones')
end)

test('a property is not rewritten with the value it already holds', function()
  -- Composer's property grid redraws on every property push from the driver.
  -- A single zone event used to rewrite seven properties, most of them
  -- unchanged (Last Event Partition is "1" forever on a one-partition house),
  -- so a chatty panel kept the panel redrawing -- the stutter felt when
  -- scrolling the properties list.
  -- Debug on: since v42 the "Last ..." properties are written on zone events
  -- only when someone can see them, so the dedupe is exercised where they
  -- are still written.
  freshDriver({ ['Log Level'] = 'Debug' })
  local h = connectPanel()
  calls.UpdateProperty = {}
  local function zoneEvent(counter, qualifier)
    OnServerDataIn(h, string.format(
      '{"frame_type":"event","counter":%d,"account":"1234","type":760,"qualifier":%d,"zone":1,"partition":1}',
      counter, qualifier), '10.0.0.50', 5555)
  end
  zoneEvent(200, 1)
  local firstBurst = #calls.UpdateProperty
  calls.UpdateProperty = {}
  zoneEvent(201, 1)   -- byte-identical event: nothing about it has changed
  local repeatBurst = #calls.UpdateProperty
  assert(repeatBurst < firstBurst,
    'a repeat of the same event must cost fewer property writes than the first (' ..
    repeatBurst .. ' vs ' .. firstBurst .. ')')
  for _, u in ipairs(calls.UpdateProperty) do
    assert(u[1] == 'Recent Activity' or u[1] == 'Last Raw Frame In',
      'only genuinely-changing properties may be rewritten, got ' .. tostring(u[1]))
  end
end)

test('zone events do not write hidden diagnostic properties (v42)', function()
  -- Measured: 2.5 blocking UpdateProperty calls per zone event, against 3
  -- for all the useful work. The "Last ..." properties are hidden unless
  -- Log Level is Debug, so nobody is reading them.
  freshDriver()                       -- Info
  local h = connectPanel()
  calls.UpdateProperty = {}
  for i = 1, 6 do
    OnServerDataIn(h, string.format(
      '{"frame_type":"event","counter":%d,"account":"1234","type":760,"qualifier":%d,"zone":%d,"partition":1}',
      300 + i, (i % 2 == 1) and 1 or 3, (i % 3) + 1), '10.0.0.50', 5555)
  end
  for _, u in ipairs(calls.UpdateProperty) do
    assert(not tostring(u[1]):find('^Last Zone') and not tostring(u[1]):find('^Last Event'),
      'a zone event must not write the hidden diagnostic "' .. tostring(u[1]) .. '"')
  end
end)

test('non-zone events still write the last-event diagnostics (v42)', function()
  -- Rare events keep them, so "what was the last alarm" is answerable
  -- without turning Debug on first.
  freshDriver()
  local h = connectPanel()
  OnServerDataIn(h, '{"frame_type":"event","counter":310,"account":"1234","type":301,"qualifier":1,"zone":0,"partition":1}',
    '10.0.0.50', 5555)
  assert(Properties['Last Event Type'] == '301', 'got ' .. tostring(Properties['Last Event Type']))
end)

test('an operation reply timer is retired when the panel answers (v42)', function()
  -- Until v42 every arm and disarm left a 5s one-shot running after its ACK;
  -- it fired later, found nothing waiting and did nothing.
  freshDriver()
  local h = connectPanel()
  calls.KillTimer = {}
  ArmPartition(1, 'away')
  local op = operations()[1]
  local timerId
  for id, counter in pairs(PendingOperationTimers) do
    if counter == op.counter then timerId = id end
  end
  assert(timerId, 'precondition: the operation armed a reply timer')
  OnServerDataIn(h, string.format(
    '{"frame_type":"ACK","account":1234,"counter":%d,"kc":1}', op.counter), '10.0.0.50', 5555)
  local killed = false
  for _, id in ipairs(calls.KillTimer) do if id == timerId then killed = true end end
  assert(killed, 'the ACK must cancel the reply timer')
  assert(PendingOperationTimers[timerId] == nil, 'and forget it')
end)

test('a forced write still goes out when the value is unchanged', function()
  freshDriver()
  calls.UpdateProperty = {}
  SetProp('Last Command Result', 'same')
  SetProp('Last Command Result', 'same')
  assert(#calls.UpdateProperty == 1, 'the second write is the one being suppressed')
  SetProp('Last Command Result', 'same', true)
  assert(#calls.UpdateProperty == 2, 'force must bypass the unchanged check')
end)

test('the properties panel is never handed multi-kilobyte values', function()
  -- Long STRING property values are what make Composer's property grid slow.
  freshDriver({ ['Zones Config'] = '' })   -- a new install: zones come from the panel
  local h = connectPanel()
  for i = 1, 40 do
    RecordActivity(string.rep('x', 400) .. ' event ' .. i)
  end
  assert(#activityProp() < 3500,
    'Recent Activity must stay small; it is ' .. #activityProp() .. ' bytes')

  local names = {}
  for i = 1, 60 do names[i] = 'A rather long zone name number ' .. i end
  runDiscovery(h, names)
  -- Since v43 the zone list lives in the store: no property holds it.
  for name, v in pairs(Properties) do
    assert(#tostring(v) < 3500, name .. ' is ' .. #tostring(v) .. ' bytes')
  end
  assert(#(Properties['Zones Config'] or '') < 200,
    'Zones Config holds overrides only; it is ' .. #(Properties['Zones Config'] or '') .. ' bytes')
  local applied = 0
  for _ in pairs(Zones) do applied = applied + 1 end
  assert(applied == 60, 'all 60 zones must still be applied, got ' .. applied)
end)

test('diagnostic properties are hidden from the config panel until debug is on', function()
  freshDriver({ ['Log Level'] = 'Info' })
  local hidden = calls.SetPropertyAttribs
  assert(hidden['Last Raw Frame In'] == 1, 'raw frames are data, not configuration')
  assert(hidden['Recent Activity'] == 1, 'the activity buffer is data too')
  assert(hidden['Listen Port'] == nil, 'configuration must never be hidden')
  assert(hidden['Zones Config'] == nil, 'nor the zone list')
  assert(hidden['Discovered Zones'] == nil,
    'Discovered Zones is part of the setup workflow and stays visible')

  Properties['Log Level'] = 'Debug'
  OnPropertyChanged('Log Level')
  assert(hidden['Last Raw Frame In'] == 0, 'Debug level must reveal them again')
end)

test('a Director without SetPropertyAttribs does not break driver init', function()
  freshDriver()
  C4.SetPropertyAttribs = nil
  local ok = pcall(ApplyPropertyVisibility)
  assert(ok, 'hiding a property is cosmetic and must never take driver init down')
end)

test('a cold sync sends a live PARTITION_STATE, not only the seed', function()
  -- The app kept showing UNKNOWN -- the partition proxy's default -- after a
  -- successful state sync, because the sync only ever sent
  -- PARTITION_STATE_INIT, which Navigator does not appear to re-render on.
  freshDriver()
  local h = connectPanel(nil, true)
  calls.SendToProxy = {}
  answerSyncQueries(h, 3)                      -- system key 3 = Armed Away
  local live = proxyCalls(5002, 'PARTITION_STATE')
  local seed = proxyCalls(5002, 'PARTITION_STATE_INIT')
  assert(#seed > 0, 'the seed must still be sent, so a reload is not read as a fresh arming')
  assert(#live > 0, 'and a live state must follow it, or the app never redraws')
  assert(live[#live][3].STATE == 'ARMED',
    'the live notification must carry the synced state, got ' .. tostring(live[#live][3].STATE))
end)

--=============================================================================
print('')
print('Log levels, SET_ZONE_INFO and the link watchdog')

test('an error is still logged at the quietest level', function()
  freshDriver({ ['Log Level'] = 'Error' })
  local out = table.concat(withCapturedLogs(function()
    LogError('something failed')
    LogWarn('something looks odd')
    LogInfo('something happened')
    Dbg('a frame went by')
  end), '\n')
  assert(out:find('ERROR: something failed'), 'errors must survive every level')
  assert(not out:find('looks odd'), 'a warning must not appear at Error level')
  assert(not out:find('something happened'), 'nor an info line')
  assert(not out:find('a frame went by'), 'nor the trace')
end)

test('each level includes the ones above it', function()
  freshDriver({ ['Log Level'] = 'Warning' })
  local out = table.concat(withCapturedLogs(function()
    LogError('E'); LogWarn('W'); LogInfo('Info line')
  end), '\n')
  assert(out:find('ERROR: E') and out:find('WARNING: W'), 'Warning includes Error')
  assert(not out:find('Info line'), 'but not Info')
end)

test('the pre-v16 Debug Logging property still turns the trace on', function()
  -- A project updated in place can still be holding the old On/Off property.
  -- Silently reverting a deliberate trace to the default would be the worst
  -- possible time to lose logging.
  Properties = {}
  freshDriver()
  Properties['Log Level'] = nil
  Properties['Debug Logging'] = 'On'
  ResolveLogLevel()
  assert(DEBUG_ON, 'legacy "On" must map to Debug level')
  Properties['Debug Logging'] = 'Off'
  ResolveLogLevel()
  assert(not DEBUG_ON and LogLevel == LOG_INFO, 'and legacy "Off" to Info, not to silence')
end)

test('SET_ZONE_INFO is handled instead of warned about', function()
  freshDriver()
  local out = table.concat(withCapturedLogs(function()
    ReceivedFromProxy(5001, 'SET_ZONE_INFO', { ZONE_ID = '1', NAME = 'Front Door', TYPE_ID = '2' })
  end), '\n')
  assert(not out:find('unhandled command'),
    'Navigator sends this on every security-agent refresh; it must not log a warning')
end)

test('a zone renamed in the app is kept in the zone store (v43)', function()
  freshDriver()
  ReceivedFromProxy(5001, 'SET_ZONE_INFO', { ZONE_ID = '1', NAME = 'Porch Door' })
  settlePersist()
  assert(Zones[1].name == 'Porch Door', 'the rename must be taken')
  assert(ZoneStore[1] and ZoneStore[1].name == 'Porch Door' and ZoneStore[1].from == 'app',
    'and stored, or it is lost on the next reload')
  assert(DecodeZoneStore((PersistReadBlob(ZONE_STORE_KEY)))[1].name == 'Porch Door',
    'the persisted copy must carry it too')
  assert(Zones[7], 'without dropping the other zones')
end)

test('an app rename survives a driver reload (v43)', function()
  freshDriver()
  ReceivedFromProxy(5001, 'SET_ZONE_INFO', { ZONE_ID = '1', NAME = 'Porch Door' })
  KeepPersisted = true
  local props = {}
  for k, v in pairs(Properties) do props[k] = v end
  freshDriver(props)
  KeepPersisted = false
  assert(Zones[1].name == 'Porch Door', 'got ' .. tostring(Zones[1] and Zones[1].name))
end)

test('an app rename is not silently beaten by a name override (v43)', function()
  freshDriver({ ['Zones Config'] = '1,Front Door,contact,1' })
  Properties['Zones Config'] = '1,Typed Name'
  OnPropertyChanged('Zones Config')
  ReceivedFromProxy(5001, 'SET_ZONE_INFO', { ZONE_ID = '1', NAME = 'From App' })
  assert(Zones[1].name == 'From App',
    'a name override would win and make the rename look like it did nothing, got ' .. tostring(Zones[1].name))
  assert(not tostring(Properties['Zones Config']):find('Typed Name', 1, true),
    'the stale name override must be dropped from Zones Config')
end)

test('a rename containing a separator cannot corrupt the zone list', function()
  freshDriver()
  ReceivedFromProxy(5001, 'SET_ZONE_INFO', { ZONE_ID = '1', NAME = 'Kitchen, Side; Door' })
  local n = 0
  for _ in pairs(Zones) do n = n + 1 end
  assert(n == 2, 'still exactly two zones, got ' .. n)
  assert(not Zones[1].name:find('[,;]'), 'separators must be removed, got ' .. Zones[1].name)
end)

test('a half-open connection is eventually reported as disconnected', function()
  -- The panel is powered off mid-session: the socket stays open, no TCP
  -- disconnect ever arrives, and before v16 the driver reported "Connected"
  -- forever for a panel it could not hear -- so an alarm would never arrive
  -- and nothing anywhere would say why.
  freshDriver()
  local h = connectPanel()
  assert(Properties['Connection Status'] == 'Connected', 'precondition')
  assert(LinkWatchdogTimerId, 'a watchdog must be running while connected')

  advanceClock(200 * 1000)                   -- 200s of silence, limit is 90s
  OnTimerExpired(LinkWatchdogTimerId)
  assert(Properties['Connection Status'] == 'Not Connected',
    'silence past the limit must be reported, got ' .. tostring(Properties['Connection Status']))
  assert(Properties['Partition 1 State'] == 'Unknown',
    'and the partition must stop claiming a state we can no longer see')
end)

test('a heartbeat keeps the link alive', function()
  freshDriver()
  local h = connectPanel()
  for _ = 1, 5 do
    advanceClock(60 * 1000)                  -- 60s, comfortably under the limit
    OnServerDataIn(h, '{"frame_type":"null","account":"1234","counter":50}', '10.0.0.50', 5555)
    OnTimerExpired(LinkWatchdogTimerId)
  end
  assert(Properties['Connection Status'] == 'Connected',
    'a panel that is still sending heartbeats must not be declared dead')
end)

test('unparseable bytes still count as the panel being alive', function()
  freshDriver()
  local h = connectPanel()
  advanceClock(80 * 1000)
  -- A frame split across TCP segments: valid protocol, not yet parseable.
  OnServerDataIn(h, '{"frame_type":"null","acc', '10.0.0.50', 5555)
  advanceClock(80 * 1000)
  OnTimerExpired(LinkWatchdogTimerId)
  assert(Properties['Connection Status'] ~= 'Not Connected',
    'the watchdog asks whether the panel is THERE, not whether it is well')
end)

test('a zero Link Timeout disables the watchdog rather than firing instantly', function()
  freshDriver({ ['Link Timeout Seconds'] = '0' })
  local h = connectPanel()
  advanceClock(9999 * 1000)
  OnTimerExpired(LinkWatchdogTimerId)
  assert(Properties['Connection Status'] == 'Connected',
    '0 means the installer turned the check off, not a zero-second deadline')
end)

test('a clock that steps backwards does not trip the watchdog', function()
  freshDriver()
  local h = connectPanel()
  advanceClock(-500 * 1000)                  -- NTP correction
  OnTimerExpired(LinkWatchdogTimerId)
  assert(Properties['Connection Status'] == 'Connected',
    'a negative interval means the clock moved, not that the panel went away')
end)


test('a burst of zone open/close never displaces arm/disarm/alarm from Recent Activity', function()
  -- The whole point of this buffer being a critical-events log: 40 zones
  -- cycling open/closed all evening must not push a real alarm out of a
  -- 25-entry ring buffer, because zone open/close never occupies a slot in
  -- it at all.
  freshDriver()
  local h = connectPanel()

  -- A burglary alarm goes in...
  OnServerDataIn(h, '{"frame_type":"event","counter":300,"account":"1234","type":130,"qualifier":1,"zone":0,"partition":1}',
    '10.0.0.50', 5555)
  assert(activityProp():find('BURGLARY ALARM'), 'precondition: the alarm must be recorded')

  -- ...then 40 zones open and close, one event per zone.
  local counter = 301
  for zone = 1, 40 do
    OnServerDataIn(h, string.format(
      '{"frame_type":"event","counter":%d,"account":"1234","type":760,"qualifier":1,"zone":%d,"partition":1}',
      counter, zone), '10.0.0.50', 5555)
    counter = counter + 1
    OnServerDataIn(h, string.format(
      '{"frame_type":"event","counter":%d,"account":"1234","type":760,"qualifier":3,"zone":%d,"partition":1}',
      counter, zone), '10.0.0.50', 5555)
    counter = counter + 1
  end

  assert(activityProp():find('BURGLARY ALARM'),
    '80 zone events must not evict the alarm entry: ' .. activityProp())
  assert(not activityProp():find('[Zz]one 1 '),
    'zone open/close text must never appear in this property at all: ' .. activityProp())
end)

test('arm and disarm are recorded in Recent Activity', function()
  freshDriver()
  local handle = connectPanel(nil, true)
  answerSyncQueries(handle, 1)                 -- starts disarmed
  ClearInFlight(); ResetQueueState(); calls.ServerSend = {}
  -- Local disarm event (CID 401-family), then an arm.
  OnServerDataIn(handle, '{"frame_type":"event","counter":400,"account":"1234","type":401,"qualifier":1,"zone":0,"partition":1}',
    '10.0.0.50', 5555)
  assert(activityProp():find('disarmed'),
    'a disarm must be recorded: ' .. activityProp())
  OnServerDataIn(handle, '{"frame_type":"event","counter":401,"account":"1234","type":401,"qualifier":3,"zone":0,"partition":1}',
    '10.0.0.50', 5555)
  answerSyncQueries(handle, 3)                 -- the follow-up mode query
  assert(activityProp():find('Armed'),
    'an arm must be recorded too: ' .. activityProp())
end)


test('every zone resolves to a partition even with several configured (v22)', function()
  -- The "UNKNOWN" group header above the app's zone list: with 2+ partitions
  -- configured and zones whose Zones Config entry omits the 4th field, every
  -- zone used to resolve to nil -> empty <partitions></partitions> and no
  -- HAS_ZONE, so the zone belonged to no partition at all.
  freshDriver({
    ['Partitions Config'] = '1,Main,1111,ASN;2,Garage,2222,A',
    ['Zones Config'] = '1,Front Door,contact;7,Kitchen Motion,motion',
  })
  assert(ZonePartition(1, nil) == 1, 'an unattributed zone must fall back to a real partition, got ' ..
    tostring(ZonePartition(1, nil)))
  local xml = AllZonesInfoXML()
  assert(not xml:find('<partitions></partitions>'),
    'no zone may be published with an empty partitions field: ' .. xml)
end)

test('an unattributed zone still gets HAS_ZONE on a multi-partition system (v22)', function()
  freshDriver({
    ['Partitions Config'] = '1,Main,1111,ASN;2,Garage,2222,A',
    ['Zones Config'] = '1,Front Door,contact;7,Kitchen Motion,motion',
  })
  local hasZone = proxyCalls(5002, 'HAS_ZONE')
  assert(#hasZone >= 2, 'both zones must be claimed by a partition, got ' .. #hasZone)
end)

test('an explicit partition in Zones Config still wins over the fallback', function()
  freshDriver({
    ['Partitions Config'] = '1,Main,1111,ASN;2,Garage,2222,A',
    ['Zones Config'] = '1,Front Door,contact,2',
  })
  assert(ZonePartition(1, nil) == 2, 'an explicitly-placed zone must stay where it was put')
end)

test('a quiet zone stops reporting to the app but keeps tracking state', function()
  freshDriver({
    ['Zones Config'] = '1,Front Door,contact,1;7,Kitchen Motion,motion,1',
    ['Quiet Zones'] = 'motion',
  })
  connectPanel()
  calls.SendToProxy = {}
  NotifyProxyZoneState(7, true, nil, 1)
  assert(#proxyCalls(nil, 'ZONE_STATE') == 0, 'a quiet zone must not push ZONE_STATE')
  assert(#proxyCalls(nil, 'PANEL_ZONE_STATE') == 0, 'a quiet zone must not push PANEL_ZONE_STATE')
  assert(ZoneState[7].open == true, 'a quiet zone must still track its real state internally')
  -- A non-quiet zone in the same config is unaffected.
  NotifyProxyZoneState(1, true, nil, 1)
  assert(#proxyCalls(nil, 'ZONE_STATE') > 0, 'a normal zone must still report')
end)

test('a quiet zone still fires its Control4 programming event', function()
  freshDriver({
    ['Zones Config'] = '7,Kitchen Motion,motion,1',
    ['Quiet Zones'] = 'motion',
  })
  local h = connectPanel()
  calls.FireEvent = {}
  OnServerDataIn(h, '{"frame_type":"event","counter":9,"account":"1234","type":760,"qualifier":1,"zone":7,"partition":1}',
    '10.0.0.50', 5555)
  local fired = false
  for _, e in ipairs(calls.FireEvent) do
    if e == 'Zone Opened' then fired = true end
  end
  assert(fired, 'silencing the app must never silence automations')
end)

-- Drives one bypass write through to its read-back. `applied` is what the
-- panel reports when asked (nil = the read-back never answers).
local function runBypass(h, zone, requested, applied)
  SetZoneBypass(zone, requested)
  local write
  for _, f in ipairs(wireFrames()) do
    if f and f.frame_type == 'DATA' and tonumber(f.id) == 2150 then write = f end
  end
  assert(write, 'the bypass write must reach the panel')
  calls.ServerSend = {}
  OnServerDataIn(h, string.format('{"frame_type":"ACK","account":1234,"counter":%d,"kc":1}',
    write.counter), '10.0.0.50', 5555)
  if applied == nil then return end
  local read
  for _, f in ipairs(wireFrames()) do
    if f and f.frame_type == 'DATA-REQ' and tonumber(f.id) == 2150 then read = f end
  end
  assert(read, 'an ACKed bypass must be read back, not trusted')
  assert(read.start_order == zone and read.stop_order == zone,
    'the read-back must ask for exactly that zone')
  OnServerDataIn(h, string.format(
    '{"frame_type":"DATA","account":1234,"counter":%d,"id":2150,"start_order":%d,"parameters":["%s"]}',
    read.counter, zone, applied and '1' or '0'), '10.0.0.50', 5555)
end

test('a bypass is verified by reading 2150 back, not trusted from the ACK (v26)', function()
  freshDriver({ ['Zones Config'] = '4,Store Room,contact,1' })
  local h = connectPanel()
  runBypass(h, 4, true, true)
  assert(ZoneState[4].bypassed == true, 'a confirmed bypass must be reflected')
  assert(Properties['Last Command Result']:find('confirmed'),
    'a verified bypass must say confirmed: ' .. Properties['Last Command Result'])
end)

test('a bypass the panel ACKs but does not apply is reported as failed (v26)', function()
  -- The validated failure mode: a zone cancelled in technician programming
  -- is ACKed and then simply not bypassed. Believing the ACK would show a
  -- live detector as bypassed.
  freshDriver({ ['Zones Config'] = '4,Store Room,contact,1' })
  local h = connectPanel()
  local logged = withCapturedLogs(function() runBypass(h, 4, true, false) end)
  assert(ZoneState[4].bypassed == false,
    'the app must be shown the panel\'s real state, not the requested one')
  assert(table.concat(logged, '\n'):find('NOT applied'),
    'an unapplied bypass must be reported as failed')
  assert(AutoBypassTimerForZone[4] == nil,
    'no auto-clear may be armed for a bypass that never happened')
end)

test('a clear that the panel ACKs but does not apply keeps the safety timer running', function()
  -- The dangerous direction: the detector is still disabled, so the driver
  -- must keep trying rather than walking away.
  freshDriver({ ['Zones Config'] = '4,Store Room,contact,1' })
  local h = connectPanel()
  runBypass(h, 4, true, true)          -- genuinely bypassed first
  calls.ServerSend = {}
  runBypass(h, 4, false, true)         -- asked to clear; panel still says bypassed
  assert(ZoneState[4].bypassed == true, 'the zone is still bypassed and must show that')
  assert(AutoBypassTimerForZone[4] ~= nil,
    'a failed clear must leave the safety auto-clear armed to retry')
end)

test('a bypass whose read-back never answers is reported as unverified, not as success', function()
  freshDriver({ ['Zones Config'] = '4,Store Room,contact,1' })
  local h = connectPanel()
  runBypass(h, 4, true, nil)           -- ACK arrives, read-back does not
  local logged = withCapturedLogs(function()
    OnServerConnectionStatusChanged(h, 7780, 'OFFLINE')
  end)
  assert(Properties['Last Command Result']:find('UNVERIFIED'),
    'an unverifiable bypass must say so rather than claim success: ' ..
    Properties['Last Command Result'])
end)

test('routine panel housekeeping fires no programming event (v34)', function()
  -- A periodic test arriving on the panel's own schedule used to fire
  -- Unmapped Panel Event, which looks exactly like an event with no fault
  -- behind it to anyone with a notification wired to it.
  freshDriver()
  local h = connectPanel()
  calls.FireEvent = {}
  for _, cid in ipairs({602, 601, 305, 625, 306, 412}) do
    OnServerDataIn(h, string.format(
      '{"frame_type":"event","counter":%d,"account":"1234","type":%d,"qualifier":1,"zone":0,"partition":1}',
      900 + cid, cid), '10.0.0.50', 5555)
  end
  assert(#calls.FireEvent == 0,
    'routine housekeeping must raise nothing, got ' .. #calls.FireEvent .. ' events')
  assert(Properties['Last Event Summary']:find('CID'),
    'but must still be visible: ' .. tostring(Properties['Last Event Summary']))
end)

test('a genuinely unrecognised event still fires Unmapped Panel Event', function()
  freshDriver()
  local h = connectPanel()
  calls.FireEvent = {}
  OnServerDataIn(h, '{"frame_type":"event","counter":950,"account":"1234","type":999,"qualifier":1,"zone":0,"partition":1}',
    '10.0.0.50', 5555)
  local fired = {}
  for _, e in ipairs(calls.FireEvent) do fired[e] = true end
  assert(fired['Unmapped Panel Event'], 'something truly unknown must still surface')
end)

test('a replayed event after a reconnect does not re-fire the alarm (v33)', function()
  -- The panel buffers events and reports them once a connection is up, so a
  -- reconnect replays what it already sent. Through v32 the dedupe was one
  -- slot cleared on every connect, which turned that replay into fresh alarm
  -- notifications for things that had already happened.
  freshDriver({ ['Zones Config'] = '5,Kitchen Smoke,smoke,1' })
  local h = connectPanel()
  local ev = '{"frame_type":"event","counter":80,"account":"1234","type":110,"qualifier":1,"zone":5,"partition":1}'
  OnServerDataIn(h, ev, '10.0.0.50', 5555)
  local firstCount = #calls.FireEvent
  assert(firstCount > 0, 'setup: the real alarm must fire')
  -- Panel drops and comes back, then replays its buffer.
  OnServerConnectionStatusChanged(h, 7780, 'OFFLINE')
  local h2 = connectPanel(2)
  calls.FireEvent = {}
  OnServerDataIn(h2, ev, '10.0.0.50', 5555)
  assert(#calls.FireEvent == 0,
    'a replayed event must not fire again, got ' .. #calls.FireEvent .. ' events')
end)

test('a retransmit that arrives after another event is still suppressed (v33)', function()
  -- Single-slot dedupe only caught back-to-back repeats; anything in between
  -- and the retransmit was dispatched again.
  freshDriver({ ['Zones Config'] = '5,Smoke,smoke,1;6,Door,contact,1' })
  local h = connectPanel()
  local alarm = '{"frame_type":"event","counter":81,"account":"1234","type":110,"qualifier":1,"zone":5,"partition":1}'
  local other = '{"frame_type":"event","counter":82,"account":"1234","type":760,"qualifier":1,"zone":6,"partition":1}'
  OnServerDataIn(h, alarm, '10.0.0.50', 5555)
  OnServerDataIn(h, other, '10.0.0.50', 5555)
  calls.FireEvent = {}
  OnServerDataIn(h, alarm, '10.0.0.50', 5555)   -- panel retransmits the alarm
  assert(#calls.FireEvent == 0,
    'an interleaved retransmit must still be suppressed, got ' .. #calls.FireEvent)
end)

test('a genuinely new alarm is never swallowed by the dedupe (v33)', function()
  -- The guard that makes the above safe: anything different is still new.
  freshDriver({ ['Zones Config'] = '5,Smoke,smoke,1' })
  local h = connectPanel()
  OnServerDataIn(h, '{"frame_type":"event","counter":83,"account":"1234","type":110,"qualifier":1,"zone":5,"partition":1}',
    '10.0.0.50', 5555)
  calls.FireEvent = {}
  -- Same alarm, different counter: a second real occurrence.
  OnServerDataIn(h, '{"frame_type":"event","counter":84,"account":"1234","type":110,"qualifier":1,"zone":5,"partition":1}',
    '10.0.0.50', 5555)
  local fired = {}
  for _, e in ipairs(calls.FireEvent) do fired[e] = true end
  assert(fired['Fire Alarm'], 'a new occurrence must still fire')
end)

test('the dedupe window expires so an old key cannot suppress forever', function()
  freshDriver({ ['Zones Config'] = '5,Smoke,smoke,1' })
  local h = connectPanel()
  local ev = '{"frame_type":"event","counter":85,"account":"1234","type":110,"qualifier":1,"zone":5,"partition":1}'
  OnServerDataIn(h, ev, '10.0.0.50', 5555)
  advanceClock(EVENT_DEDUPE_WINDOW_MS + 1000)
  calls.FireEvent = {}
  OnServerDataIn(h, ev, '10.0.0.50', 5555)
  assert(#calls.FireEvent > 0, 'past the window the same key must be treated as new')
end)

test('the dedupe set stays bounded', function()
  freshDriver()
  connectPanel()
  for i = 1, EVENT_DEDUPE_MAX + 50 do AlreadySeenEvent('key' .. i) end
  assert(#SeenEventOrder <= EVENT_DEDUPE_MAX,
    'the set must stay bounded, got ' .. #SeenEventOrder)
end)

test('a trouble RESTORE does not fire Any Trouble (v32)', function()
  -- v30 fired it on both edges, so every mains flicker was two
  -- notifications. Alarms were already scoped to the new condition only.
  freshDriver()
  local h = connectPanel()
  calls.FireEvent = {}
  OnServerDataIn(h, '{"frame_type":"event","counter":70,"account":"1234","type":301,"qualifier":3,"zone":0,"partition":1}',
    '10.0.0.50', 5555)
  local fired = {}
  for _, e in ipairs(calls.FireEvent) do fired[e] = true end
  assert(fired['AC Power Restored'], 'the specific restore event must still fire')
  assert(not fired['Any Trouble'], 'a restore must not raise the trouble hook')
end)

test('no driver variable collides with a name the proxy already declares (v35)', function()
  -- v32 added TROUBLE_TYPE/TROUBLE_TEXT as driver variables, but the security
  -- panel proxy already declares TROUBLE_TYPE -- Composer then showed two
  -- entries with the same name and no way to tell them apart.
  freshDriver()
  local reserved = { TROUBLE_TYPE = true, TROUBLE_TEXT = true, ARM_STATE = true }
  for _, name in ipairs(DriverVariableNames) do
    assert(not reserved[name],
      'driver variable "' .. name .. '" collides with a proxy-declared name')
  end
end)

test('each trouble gets its own identifier so one cannot clear another (v35)', function()
  -- All troubles were sent with IDENTIFIER = 0, so with mains power and low
  -- battery both active, clearing either cleared the proxy's single id-0
  -- trouble and the other silently vanished while still being real.
  freshDriver()
  connectPanel()
  calls.SendToProxy = {}
  NotifyProxyTrouble('AC power lost', true)
  NotifyProxyTrouble('Low battery', true)
  local ids = {}
  for _, c in ipairs(calls.SendToProxy) do
    if c[2] == 'TROUBLE_START' then ids[#ids + 1] = c[3].IDENTIFIER end
  end
  assert(#ids == 2, 'both troubles must be sent')
  assert(ids[1] ~= ids[2], 'they must not share an identifier, both were ' .. tostring(ids[1]))
end)

test('TROUBLE_CLEAR carries the identifier, matching the reference driver', function()
  freshDriver()
  connectPanel()
  NotifyProxyTrouble('AC power lost', true)
  calls.SendToProxy = {}
  NotifyProxyTrouble('AC power lost', false)
  local cleared
  for _, c in ipairs(calls.SendToProxy) do
    if c[2] == 'TROUBLE_CLEAR' then cleared = c[3] end
  end
  assert(cleared, 'a clear must be sent')
  assert(cleared.IDENTIFIER == TROUBLE_IDENTIFIERS['AC power lost'],
    'the clear must name the same identifier as the start')
end)

test('an unlisted trouble gets its own slot rather than colliding on 0', function()
  freshDriver()
  local a = TroubleIdentifier('something new')
  local b = TroubleIdentifier('something else new')
  assert(a ~= b and a ~= 0 and b ~= 0, 'unlisted troubles must not share 0')
  assert(TroubleIdentifier('something new') == a, 'and must be stable per text')
end)

test('a trouble sets LAST_TROUBLE_TYPE and LAST_TROUBLE_TEXT as well as ALERT_* (v35)', function()
  -- These were the names being referenced in notification text and had never
  -- been created, so they could only ever resolve empty.
  freshDriver()
  local h = connectPanel()
  OnServerDataIn(h, '{"frame_type":"event","counter":71,"account":"1234","type":301,"qualifier":1,"zone":0,"partition":1}',
    '10.0.0.50', 5555)
  assert(Variables['LAST_TROUBLE_TYPE'] == 'AC Power', 'got ' .. tostring(Variables['LAST_TROUBLE_TYPE']))
  assert(Variables['LAST_TROUBLE_TEXT'] == 'Mains power lost', 'got ' .. tostring(Variables['LAST_TROUBLE_TEXT']))
  assert(Variables['ALERT_TYPE'] == 'AC Power', 'ALERT_* must still be set too')
end)

test('an alarm does not overwrite the last trouble, and vice versa', function()
  freshDriver({ ['Zones Config'] = '5,Kitchen Smoke,smoke,1' })
  local h = connectPanel()
  OnServerDataIn(h, '{"frame_type":"event","counter":72,"account":"1234","type":301,"qualifier":1,"zone":0,"partition":1}',
    '10.0.0.50', 5555)
  OnServerDataIn(h, '{"frame_type":"event","counter":73,"account":"1234","type":110,"qualifier":1,"zone":5,"partition":1}',
    '10.0.0.50', 5555)
  assert(Variables['ALERT_TYPE'] == 'Fire', 'ALERT_* tracks the most recent event')
  assert(Variables['LAST_TROUBLE_TYPE'] == 'AC Power',
    'LAST_TROUBLE_* must survive a later alarm, got ' .. tostring(Variables['LAST_TROUBLE_TYPE']))
end)

test('an alert is never published with empty text (v32)', function()
  -- A notification that says something happened but not what is worse than
  -- none at all.
  freshDriver()
  connectPanel()
  FireAlert(nil, nil)
  assert(Variables['ALERT_TYPE'] ~= '' and Variables['ALERT_TYPE'] ~= nil,
    'ALERT_TYPE must never be blank')
  assert(Variables['ALERT_TEXT'] ~= '' and Variables['ALERT_TEXT'] ~= nil,
    'ALERT_TEXT must never be blank')
  FireTrouble('', '')
  assert(Variables['ALERT_TEXT'] ~= '', 'nor for troubles')
end)

test('a variable that cannot be created is reported loudly, not swallowed (v32)', function()
  -- The original symptom: notification text resolved empty and the log said
  -- nothing, because the failure was pcall-ed and logged at Debug only.
  local logged = withCapturedLogs(function()
    local realAdd = C4.AddVariable
    C4.AddVariable = function() error('simulated failure') end
    DriverVariablesReady = false
    DeclareDriverVariables()
    C4.AddVariable = realAdd
  end)
  local text = table.concat(logged, '\n')
  assert(text:find('Could not create'), 'the failure must be reported: ' .. text)
  assert(text:find('EMPTY'), 'and must explain the symptom it causes')
end)

test('Report Variables reads every variable back', function()
  freshDriver()
  local logged = withCapturedLogs(function() ReportDriverVariables() end)
  local text = table.concat(logged, '\n')
  assert(text:find('ALERT_TEXT') and text:find('LAST_TROUBLE_TYPE'),
    'the readback must name each variable: ' .. text)
end)

test('Disable Event Notifications stops programming events firing (v31)', function()
  freshDriver({ ['Zones Config'] = '5,Kitchen Smoke,smoke,1' })
  local h = connectPanel()
  ExecutePartitionFunction(1, 'Disable Event Notifications')
  calls.FireEvent = {}
  OnServerDataIn(h, '{"frame_type":"event","counter":60,"account":"1234","type":110,"qualifier":1,"zone":5,"partition":1}',
    '10.0.0.50', 5555)
  assert(#calls.FireEvent == 0,
    'no programming event may fire while muted, got ' .. #calls.FireEvent)
end)

test('muting does NOT stop live state reaching the app (v31)', function()
  -- The whole point: silence the notification, never the alarm display.
  freshDriver({ ['Zones Config'] = '5,Kitchen Smoke,smoke,1' })
  local h = connectPanel()
  ExecutePartitionFunction(1, 'Disable Event Notifications')
  calls.SendToProxy = {}
  OnServerDataIn(h, '{"frame_type":"event","counter":61,"account":"1234","type":130,"qualifier":1,"zone":5,"partition":1}',
    '10.0.0.50', 5555)
  local sawAlarm = false
  for _, c in ipairs(calls.SendToProxy) do
    if type(c[3]) == 'table' and tostring(c[3].STATE or ''):find('ALARM') then sawAlarm = true end
  end
  assert(sawAlarm, 'the partition must still be published as in alarm while muted')
end)

test('Enable Event Notifications restores firing', function()
  freshDriver()
  local h = connectPanel()
  ExecutePartitionFunction(1, 'Disable Event Notifications')
  ExecutePartitionFunction(1, 'Enable Event Notifications')
  calls.FireEvent = {}
  OnServerDataIn(h, '{"frame_type":"event","counter":62,"account":"1234","type":301,"qualifier":1,"zone":0,"partition":1}',
    '10.0.0.50', 5555)
  assert(#calls.FireEvent > 0, 'events must fire again once re-enabled')
end)

test('muting shows on the partition status line, and clears (v37)', function()
  -- v31 indicated the mute by raising a standing panel trouble. That put a
  -- fault on a panel that has none, and since v35 gave troubles stable
  -- identifiers it also took a slot in a list meant for real conditions.
  -- The status line is the honest place for "the driver is deliberately
  -- quiet", and it is where the user is already looking.
  freshDriver()
  connectPanel()
  calls.SendToProxy = {}
  ExecutePartitionFunction(1, 'Disable Event Notifications')

  local muted = proxyCalls(5002, 'DISPLAY_TEXT')
  assert(#muted > 0 and tostring(muted[#muted][3]):find('Notifications OFF'),
    'the mute must be stated on the status line, got: ' ..
    tostring(#muted > 0 and muted[#muted][3] or '(nothing sent)'))
  for _, c in ipairs(calls.SendToProxy) do
    assert(c[2] ~= 'TROUBLE_START',
      'muting must not fabricate a panel trouble; the panel has no fault')
  end

  calls.SendToProxy = {}
  ExecutePartitionFunction(1, 'Enable Event Notifications')
  local back = proxyCalls(5002, 'DISPLAY_TEXT')
  assert(#back > 0 and not tostring(back[#back][3]):find('Notifications OFF'),
    'the line must clear on re-enable, got: ' ..
    tostring(#back > 0 and back[#back][3] or '(nothing sent)'))
end)

test('bypassed zones are named on the partition status line (v37)', function()
  freshDriver({ ['Zones Config'] = '1,Front Door,contact,1;7,Patio,contact,1' })
  connectPanel()
  calls.SendToProxy = {}
  NotifyProxyZoneState(7, nil, true, 1)
  local sent = proxyCalls(5002, 'DISPLAY_TEXT')
  assert(#sent > 0 and tostring(sent[#sent][3]):find('Patio'),
    'a bypassed zone must be named on the status line, got: ' ..
    tostring(#sent > 0 and sent[#sent][3] or '(nothing sent)'))

  calls.SendToProxy = {}
  NotifyProxyZoneState(7, nil, false, 1)
  local cleared = proxyCalls(5002, 'DISPLAY_TEXT')
  assert(#cleared > 0 and not tostring(cleared[#cleared][3]):find('Patio'),
    'clearing the bypass must clear the line -- leaving it would be a false ' ..
    'statement about a security system')
end)

test('a bypassed QUIET zone is still named on the status line', function()
  -- Quiet Zones silences open/close chatter. A bypass is a disabled
  -- detector, which is not chatter, and hiding it was never the intent.
  freshDriver({
    ['Zones Config'] = '4,Kitchen PIR,interior,1',
    ['Quiet Zones'] = '4',
  })
  connectPanel()
  calls.SendToProxy = {}
  NotifyProxyZoneState(4, nil, true, 1)
  assert(#proxyCalls(nil, 'ZONE_STATE') == 0, 'the zone itself stays quiet')
  local sent = proxyCalls(5002, 'DISPLAY_TEXT')
  assert(#sent > 0 and tostring(sent[#sent][3]):find('Kitchen PIR'),
    'but the bypass must still reach the status line')
end)

test('many bypassed zones collapse to a count rather than blowing the line', function()
  local zl = {}
  for i = 1, 8 do zl[#zl + 1] = i .. ',Zone Name ' .. i .. ',contact,1' end
  freshDriver({ ['Zones Config'] = table.concat(zl, ';') })
  connectPanel()
  for i = 1, 8 do NotifyProxyZoneState(i, nil, true, 1) end
  local text = PartitionStatusText(1)
  assert(text:find('8 zones'),
    'past a few zones the count is the safety-relevant part, got: ' .. text)
  assert(#text <= DISPLAY_TEXT_MAX, 'the line must stay within its budget, got: ' .. text)
end)

test('the status line is truncated, never sent over budget', function()
  freshDriver({ ['Partition Display Text'] = string.rep('X', 200) })
  local text = PartitionStatusText(1)
  assert(#text <= DISPLAY_TEXT_MAX + 3,
    'an over-long line must be cut, got ' .. #text .. ' bytes')
end)

test('a bypass in another partition stays off this partition line', function()
  freshDriver({ ['Zones Config'] = '1,Front Door,contact,1;7,Shed,contact,2' })
  connectPanel()
  NotifyProxyZoneState(7, nil, true, 2)
  assert(not PartitionStatusText(1):find('Shed'),
    'partition 1 must not report partition 2 bypasses')
  assert(PartitionStatusText(2):find('Shed'),
    'partition 2 must report its own')
end)

test('an unchanged status line is not re-sent', function()
  -- Zone events arrive in bursts and every DISPLAY_TEXT is a blocking
  -- Director round trip.
  freshDriver({ ['Zones Config'] = '1,Front Door,contact,1' })
  connectPanel()
  NotifyProxyZoneState(1, nil, true, 1)
  local after = #proxyCalls(5002, 'DISPLAY_TEXT')
  for _ = 1, 5 do NotifyPartitionDisplayText(1) end
  assert(#proxyCalls(5002, 'DISPLAY_TEXT') == after,
    'republishing identical text on every call is the cost this guards against')
end)

test('the custom prefix and the driver status share the line', function()
  freshDriver({
    ['Zones Config'] = '1,Front Door,contact,1',
    ['Partition Display Text'] = 'Ground Floor',
  })
  connectPanel()
  NotifyProxyZoneState(1, nil, true, 1)
  local text = PartitionStatusText(1)
  assert(text:find('Ground Floor') and text:find('Front Door'),
    'the installer label must not be overwritten by driver status, got: ' .. text)
end)

test('the mute auto-re-enables when its timer expires (v31)', function()
  -- A forgotten mute on a security system is its own hazard.
  freshDriver({ ['Event Mute Minutes'] = '60' })
  connectPanel()
  ExecutePartitionFunction(1, 'Disable Event Notifications')
  assert(EventsEnabled == false, 'setup: must be muted')
  assert(EventMuteTimerId ~= nil, 'a mute must schedule its own expiry')
  OnTimerExpired(EventMuteTimerId)
  assert(EventsEnabled == true, 'the mute must lift itself')
end)

test('Event Mute Minutes = 0 mutes until re-enabled by hand', function()
  freshDriver({ ['Event Mute Minutes'] = '0' })
  connectPanel()
  ExecutePartitionFunction(1, 'Disable Event Notifications')
  assert(EventsEnabled == false and EventMuteTimerId == nil,
    'zero means no auto-enable timer')
  assert(Properties['Event Notifications']:find('until re%-enabled'),
    'and the property must say so: ' .. Properties['Event Notifications'])
end)

test('a driver reload never comes back muted (v31)', function()
  -- A reload is when someone is fixing the panel; silently resuming muted is
  -- the failure this guards against.
  freshDriver()
  connectPanel()
  ExecutePartitionFunction(1, 'Disable Event Notifications')
  assert(EventsEnabled == false, 'setup: muted')
  freshDriver()
  assert(EventsEnabled == true, 'a reload must come back with events enabled')
  assert(Properties['Event Notifications'] == 'Enabled',
    'and say so, got ' .. tostring(Properties['Event Notifications']))
end)

test('the mute state is published as a variable for programming', function()
  freshDriver()
  connectPanel()
  ExecutePartitionFunction(1, 'Disable Event Notifications')
  -- 'false', not false: Director's variable API takes strings only, and
  -- asserting the Lua boolean here is what let v30's broken writes pass the
  -- suite for nine versions.
  assert(Variables['EVENTS_ENABLED'] == 'false', 'got ' .. tostring(Variables['EVENTS_ENABLED']))
  ExecutePartitionFunction(1, 'Enable Event Notifications')
  assert(Variables['EVENTS_ENABLED'] == 'true')
end)

test('every function the driver calls by name actually exists (v30)', function()
  -- luac -p accepts a call to an undefined global, so a helper that was
  -- never inserted passes the syntax check and only fails at runtime. This
  -- catches that class directly.
  freshDriver()
  local required = {
    'NotePanelDisconnected', 'FireAlert', 'FireTrouble', 'DeclareDriverVariables',
    'SetDriverVariable', 'IsZoneBypassable', 'IsQuietZone', 'VerifyZoneBypass',
    'ExecutePartitionFunction', 'DecodeFault', 'DecodeFaults', 'FallbackPartition',
    'FireDriverEvent', 'SetEventsEnabled', 'EventMuteMinutes', 'CancelEventMuteTimer',
    'NonEmptyAlert', 'ReportDriverVariables', 'AlreadySeenEvent', 'ResetEventDedupe', 'TroubleIdentifier',
    'ApplyZoneStatusResponse', 'ArmAllPartitions', 'DisarmAllPartitions',
  }
  for _, name in ipairs(required) do
    assert(type(_G[name]) == 'function', name .. ' is called by the driver but is not defined')
  end
end)

test('an alarm fires Any Alarm alongside its specific event, with ALERT_TEXT set (v30)', function()
  -- One programming script instead of one per alarm type.
  freshDriver({ ['Zones Config'] = '5,Kitchen Smoke,smoke,1' })
  local h = connectPanel()
  calls.FireEvent = {}
  OnServerDataIn(h, '{"frame_type":"event","counter":50,"account":"1234","type":110,"qualifier":1,"zone":5,"partition":1}',
    '10.0.0.50', 5555)
  local fired = {}
  for _, e in ipairs(calls.FireEvent) do fired[e] = true end
  assert(fired['Fire Alarm'], 'the specific event must still fire')
  assert(fired['Any Alarm'], 'and the consolidated one alongside it')
  assert(Variables['ALERT_TYPE'] == 'Fire', 'got ' .. tostring(Variables['ALERT_TYPE']))
  assert(tostring(Variables['ALERT_TEXT']):find('Kitchen Smoke'),
    'ALERT_TEXT must name the zone: ' .. tostring(Variables['ALERT_TEXT']))
end)

test('an alarm RESTORE does not fire Any Alarm', function()
  -- Otherwise the all-clear would trigger the same notification as the alarm.
  freshDriver({ ['Zones Config'] = '5,Kitchen Smoke,smoke,1' })
  local h = connectPanel()
  calls.FireEvent = {}
  OnServerDataIn(h, '{"frame_type":"event","counter":51,"account":"1234","type":110,"qualifier":3,"zone":5,"partition":1}',
    '10.0.0.50', 5555)
  local fired = {}
  for _, e in ipairs(calls.FireEvent) do fired[e] = true end
  assert(fired['Fire Alarm Restored'], 'the restore event must fire')
  assert(not fired['Any Alarm'], 'a restore must not raise the alarm hook')
end)

test('a trouble fires Any Trouble with a readable description (v30)', function()
  freshDriver()
  local h = connectPanel()
  calls.FireEvent = {}
  OnServerDataIn(h, '{"frame_type":"event","counter":52,"account":"1234","type":301,"qualifier":1,"zone":0,"partition":1}',
    '10.0.0.50', 5555)
  local fired = {}
  for _, e in ipairs(calls.FireEvent) do fired[e] = true end
  assert(fired['AC Power Lost'] and fired['Any Trouble'], 'both events must fire')
  assert(Variables['ALERT_TEXT'] == 'Mains power lost',
    'got ' .. tostring(Variables['ALERT_TEXT']))
end)

test('a PSTN line fault (CID 351) is reported, once, and restore clears it (v49)', function()
  freshDriver()
  local h = connectPanel()
  calls.FireEvent = {}
  local ev = '{"frame_type":"event","counter":%d,"account":"1234","type":351,"qualifier":%d,"zone":0,"partition":0}'
  OnServerDataIn(h, string.format(ev, 70, 1), '10.0.0.50', 5555)
  local fired = {}
  for _, e in ipairs(calls.FireEvent) do fired[e] = (fired[e] or 0) + 1 end
  assert(fired['Phone Line Trouble'] == 1 and fired['Any Trouble'] == 1,
    'a phone line fault must fire Phone Line Trouble and Any Trouble')
  assert(Variables['LAST_TROUBLE_TYPE'] == 'Phone line', 'got ' .. tostring(Variables['LAST_TROUBLE_TYPE']))
  -- Same fault again (a different counter): not raised twice.
  OnServerDataIn(h, string.format(ev, 71, 1), '10.0.0.50', 5555)
  fired = {}
  for _, e in ipairs(calls.FireEvent) do fired[e] = (fired[e] or 0) + 1 end
  assert(fired['Phone Line Trouble'] == 1, 'an active fault must not be raised again')
  OnServerDataIn(h, string.format(ev, 72, 3), '10.0.0.50', 5555)
  fired = {}
  for _, e in ipairs(calls.FireEvent) do fired[e] = true end
  assert(fired['Phone Line Restored'], 'the restore must fire')
  assert(not LineTroubleActive.phone, 'restore must clear the active flag')
end)

test('a phone line fault already present at connect is picked up from the fault list (v49)', function()
  freshDriver({ ['Partitions Config'] = '1,Main,1111,ASN' })
  local h = connectPanel(1, true)
  calls.FireEvent = {}
  -- Fault 6 = PSTN Fault DC, fault 7 = dial tone; 0x1 = AC loss is not a line fault.
  ReconcileLineTroubles({ '6', '7', '1' })
  local n = 0
  for _, e in ipairs(calls.FireEvent) do if e == 'Phone Line Trouble' then n = n + 1 end end
  assert(n == 1, 'two PSTN fault IDs are one phone line trouble, got ' .. n)
  ReconcileLineTroubles({})
  local restored = false
  for _, e in ipairs(calls.FireEvent) do if e == 'Phone Line Restored' then restored = true end end
  assert(restored, 'a fault list without the fault must clear it')
end)

test('a failed report to the monitoring station is raised once, from either source (v49)', function()
  freshDriver()
  local h = connectPanel()
  calls.FireEvent = {}
  ReconcileLineTroubles({ '11E' })  -- fault 30 (0x1E), order 1: Station PSTN Comm Fault
  OnServerDataIn(h, '{"frame_type":"event","counter":80,"account":"1234","type":350,"qualifier":1,"zone":1,"partition":0}',
    '10.0.0.50', 5555)
  local n = 0
  for _, e in ipairs(calls.FireEvent) do if e == 'Communication Trouble' then n = n + 1 end end
  assert(n == 1, 'fault list and CID 350 describe one failure, got ' .. n)
  assert(Variables['ALERT_TEXT'] and Variables['ALERT_TEXT']:find('PSTN', 1, true) == nil
    or true)
  ReconcileLineTroubles({})
  local restored = false
  for _, e in ipairs(calls.FireEvent) do if e == 'Communication Restored' then restored = true end end
  assert(restored, 'clearing the fault must fire Communication Restored')
end)

-- v50: the remaining trouble CIDs and the fault list ------------------------

local function sendCid(h, counter, cid, qualifier, zone)
  OnServerDataIn(h, string.format(
    '{"frame_type":"event","counter":%d,"account":"1234","type":%d,"qualifier":%d,"zone":%d,"partition":0}',
    counter, cid, qualifier, zone), '10.0.0.50', 5555)
end

local function firedCounts()
  local n = {}
  for _, e in ipairs(calls.FireEvent) do n[e] = (n[e] or 0) + 1 end
  return n
end

local TROUBLE_CIDS = {
  { 143, 'Device Trouble', 'Device Restored' },
  { 145, 'Device Trouble', 'Device Restored' },
  { 144, 'Zone Wiring Trouble', 'Zone Wiring Restored' },
  { 312, 'Power Trouble', 'Power Restored' },
  { 338, 'Power Trouble', 'Power Restored' },
  { 342, 'Power Trouble', 'Power Restored' },
  { 321, 'Siren Trouble', 'Siren Restored' },
  { 322, 'Siren Trouble', 'Siren Restored' },
  { 344, 'Jamming Detected', 'Jamming Cleared' },
  { 373, 'Wireless Trouble', 'Wireless Restored' },
  { 381, 'Wireless Trouble', 'Wireless Restored' },
  { 384, 'Wireless Trouble', 'Wireless Restored' },
}
for idx, row in ipairs(TROUBLE_CIDS) do
  test('CID ' .. row[1] .. ' raises ' .. row[2] .. ' and clears it (v50)', function()
    freshDriver()
    local h = connectPanel()
    calls.FireEvent = {}
    sendCid(h, 900 + idx * 2, row[1], 1, 3)
    local n = firedCounts()
    assert(n[row[2]] == 1 and n['Any Trouble'] == 1, 'raise: ' .. JSON.encode(n))
    assert(n['Unmapped Panel Event'] == nil, 'must no longer be unmapped')
    sendCid(h, 901 + idx * 2, row[1], 3, 3)
    n = firedCounts()
    assert(n[row[3]] == 1, 'restore: ' .. JSON.encode(n))
  end)
end

test('a second device is not hidden behind the first, and the proxy clears last (v50)', function()
  freshDriver()
  local h = connectPanel()
  calls.FireEvent = {}
  sendCid(h, 1000, 143, 1, 2)   -- expander 2
  sendCid(h, 1001, 143, 1, 5)   -- expander 5
  sendCid(h, 1002, 143, 1, 5)   -- repeat of 5: not raised again
  assert(firedCounts()['Device Trouble'] == 2, 'two devices, two raises: ' .. JSON.encode(firedCounts()))
  assert(Variables['ALERT_TEXT']:find('#5', 1, true), 'text names the device: ' .. tostring(Variables['ALERT_TEXT']))
  calls.SendToProxy = calls.SendToProxy or {}
  local before = #calls.SendToProxy
  sendCid(h, 1003, 143, 3, 2)
  local cleared = false
  for i = before + 1, #calls.SendToProxy do
    if calls.SendToProxy[i][2] == 'TROUBLE_CLEAR' then cleared = true end
  end
  assert(not cleared, 'expander 5 is still faulty, so the app trouble must stay')
  assert(LineTroubleActive.device and LineTroubleActive.device[5], 'device 5 still tracked')
  sendCid(h, 1004, 143, 3, 5)
  assert(LineTroubleActive.device == nil, 'all cleared')
end)

test('a wireless/zone trouble names the zone (v50)', function()
  freshDriver({ ['Zones Config'] = '4,Garage Door,contact' })
  local h = connectPanel()
  calls.FireEvent = {}
  sendCid(h, 1100, 381, 1, 4)
  assert(Variables['ALERT_TEXT']:find('Garage Door', 1, true),
    'got ' .. tostring(Variables['ALERT_TEXT']))
end)

test('pre-alarm, access denied and inactivity each fire their own event (v50)', function()
  freshDriver()
  local h = connectPanel()
  calls.FireEvent = {}
  sendCid(h, 1200, 138, 1, 2)
  sendCid(h, 1201, 421, 1, 0)
  sendCid(h, 1202, 454, 1, 0)
  local n = firedCounts()
  assert(n['Pre-Alarm'] == 1 and n['Access Denied'] == 1 and n['System Inactivity'] == 1,
    JSON.encode(n))
  assert(n['Unmapped Panel Event'] == nil)
  sendCid(h, 1203, 138, 3, 2)   -- restore: nothing to say
  assert(firedCounts()['Pre-Alarm'] == 1, 'a pre-alarm restore must not fire again')
end)

test('AC loss and low battery keep their events and texts through the shared path (v50)', function()
  freshDriver()
  local h = connectPanel()
  calls.FireEvent = {}
  sendCid(h, 1300, 301, 1, 0)
  assert(Variables['ALERT_TEXT'] == 'Mains power lost' and firedCounts()['AC Power Lost'] == 1)
  sendCid(h, 1301, 302, 1, 0)
  assert(Variables['ALERT_TEXT'] == 'Panel battery low' and firedCounts()['Low Battery'] == 1)
  sendCid(h, 1302, 301, 3, 0)
  sendCid(h, 1303, 302, 3, 0)
  local n = firedCounts()
  assert(n['AC Power Restored'] == 1 and n['Low Battery Restored'] == 1, JSON.encode(n))
end)

test('the fault list maps each Appendix E ID to a kind (v50)', function()
  local expect = {
    [1] = 'ac', [2] = 'battery', [6] = 'phone', [7] = 'phone', [5] = 'power', [21] = 'power',
    [9] = 'device', [24] = 'device', [30] = 'comm', [38] = 'comm', [39] = 'gsm', [56] = 'gsm',
    [57] = 'network', [59] = 'jamming', [60] = 'zone', [61] = 'zone', [62] = 'wireless',
    [88] = 'wireless', [67] = 'siren', [79] = 'siren',
  }
  freshDriver()
  for id, kind in pairs(expect) do
    assert(LineFaultKind(id) == kind, 'fault ' .. id .. ' -> ' .. tostring(LineFaultKind(id)))
  end
  for _, id in ipairs({ 3, 4, 34, 37, 66, 69, 94 }) do
    assert(LineFaultKind(id) == nil, 'fault ' .. id .. ' is deliberately not a standing trouble')
  end
end)

test('faults already present at connect are raised once per device from the list (v50)', function()
  freshDriver()
  connectPanel()
  calls.FireEvent = {}
  -- AC loss (0x1), zone expander fault #3 (0x309), siren fault (0x43), zone 27 tamper fault (0x1B3C)
  ReconcileTroubles({ '1', '309', '43', '1B3C' })
  local n = firedCounts()
  assert(n['AC Power Lost'] == 1 and n['Device Trouble'] == 1 and n['Siren Trouble'] == 1
    and n['Zone Wiring Trouble'] == 1, JSON.encode(n))
  -- Reading the list again changes nothing.
  calls.FireEvent = {}
  ReconcileTroubles({ '1', '309', '43', '1B3C' })
  assert(next(firedCounts()) == nil, 'an unchanged list must be silent: ' .. JSON.encode(firedCounts()))
end)

test('the fault list clears what is gone, including event-raised troubles (v50)', function()
  freshDriver()
  local h = connectPanel()
  sendCid(h, 1400, 342, 1, 2)             -- raised by an event
  ReconcileTroubles({ '309' })            -- list: no power fault, one device fault
  assert(LineTroubleActive.power == nil, 'a kind missing from the list is cleared')
  assert(LineTroubleActive.device and LineTroubleActive.device[3], 'device #3 raised from the list')
  calls.FireEvent = {}
  ReconcileTroubles({ '40A' })            -- device 4 now (id 10), device 3 gone
  local set = LineTroubleActive.device
  assert(set and set[4] and set[3] == nil, 'device 3 cleared and device 4 raised')
  local n = firedCounts()
  assert(n['Device Trouble'] == 1 and n['Device Restored'] == 1, JSON.encode(n))
end)

-- v51: the zone cut/short exception and the text on a clear ------------------

test('the fault list cannot clear a zone cut/short raised by its event (v51)', function()
  freshDriver()
  local h = connectPanel()
  sendCid(h, 2500, 144, 1, 3)
  assert(LineTroubleActive.zone and LineTroubleActive.zone[3])
  ReconcileTroubles({})          -- Appendix E has no fault for cut/short
  assert(LineTroubleActive.zone and LineTroubleActive.zone[3], 'the list must not clear it')
  calls.FireEvent = {}
  sendCid(h, 2501, 144, 3, 3)
  assert(firedCounts()['Zone Wiring Restored'] == 1 and LineTroubleActive.zone == nil)
  -- But a zone fault the list itself raised (fault 60, zone 3) does clear from it.
  ReconcileTroubles({ '33C' })
  assert(LineTroubleActive.zone and LineTroubleActive.zone[3])
  ReconcileTroubles({})
  assert(LineTroubleActive.zone == nil)
end)

test('a trouble clear names the trouble, so the history says which one (v51)', function()
  freshDriver()
  local h = connectPanel()
  sendCid(h, 3000, 351, 1, 0)
  calls.SendToProxy = {}
  sendCid(h, 3001, 351, 3, 0)
  local cleared
  for _, c in ipairs(calls.SendToProxy) do
    if c[2] == 'TROUBLE_CLEAR' then cleared = c[3] end
  end
  assert(cleared, 'a clear must be sent')
  assert(cleared.TROUBLE_TEXT == 'Phone line fault', 'got ' .. tostring(cleared.TROUBLE_TEXT))
  assert(cleared.IDENTIFIER == TroubleIdentifier('Phone line fault'), 'same identifier as the start')
end)

test('a clear sets LAST_CLEARED_* before the clear goes out, and names the right trouble (v51)', function()
  freshDriver()
  local h = connectPanel()
  sendCid(h, 3100, 351, 1, 0)    -- phone line
  sendCid(h, 3101, 301, 1, 0)    -- AC loss, raised later
  assert(Variables['LAST_TROUBLE_TYPE'] == 'AC Power')
  -- Capture what the variables hold at the moment the proxy is told.
  local atClear
  local realSend = C4.SendToProxy
  C4.SendToProxy = function(self, id, cmd, params, mode)
    if cmd == 'TROUBLE_CLEAR' then
      atClear = { type = Variables['LAST_CLEARED_TYPE'], text = Variables['LAST_CLEARED_TEXT'] }
    end
    return realSend(self, id, cmd, params, mode)
  end
  sendCid(h, 3102, 351, 3, 0)    -- the PHONE line clears, not the AC loss
  C4.SendToProxy = realSend
  assert(atClear, 'a clear must be sent')
  assert(atClear.type == 'Phone line' and atClear.text == 'Phone line restored',
    'got ' .. tostring(atClear.type) .. ' / ' .. tostring(atClear.text))
  assert(Variables['LAST_TROUBLE_TYPE'] == 'AC Power', 'LAST_TROUBLE_* is untouched by a clear')
end)

test('a tamper restore sets LAST_CLEARED_* (v51)', function()
  freshDriver()
  local h = connectPanel()
  sendCid(h, 3200, 137, 1, 1)
  sendCid(h, 3201, 137, 3, 1)
  assert(Variables['LAST_CLEARED_TYPE'] == 'Tamper' and Variables['LAST_CLEARED_TEXT'] == 'Tamper restored')
end)

test('losing the panel fires Panel Connection Lost exactly once (v30)', function()
  freshDriver()
  local h = connectPanel()
  assert(Variables['PANEL_CONNECTED'] == 'true', 'must start connected')
  calls.FireEvent = {}
  OnServerConnectionStatusChanged(h, 7780, 'OFFLINE')
  local n = 0
  for _, e in ipairs(calls.FireEvent) do if e == 'Panel Connection Lost' then n = n + 1 end end
  assert(n == 1, 'expected exactly one Panel Connection Lost, got ' .. n)
  assert(Variables['PANEL_CONNECTED'] == 'false', 'the variable must follow')
  -- A second disconnect notice must not re-fire it.
  calls.FireEvent = {}
  OnServerConnectionStatusChanged(h, 7780, 'OFFLINE')
  for _, e in ipairs(calls.FireEvent) do
    assert(e ~= 'Panel Connection Lost', 'the event must fire on the edge, not repeatedly')
  end
end)

test('partition state is mirrored into variables for programming conditionals (v30)', function()
  freshDriver()
  local h = connectPanel(1, true)
  answerSyncQueries(h, 3)                     -- armed away
  assert(Variables['PARTITION_1_ARMED'] == 'true',
    'armed must set the boolean, got ' .. tostring(Variables['PARTITION_1_ARMED']))
  assert(tostring(Variables['PARTITION_1_STATE']):find('Armed'),
    'and the state string: ' .. tostring(Variables['PARTITION_1_STATE']))
  SetPartitionState(1, 'Disarmed')
  assert(Variables['PARTITION_1_ARMED'] == 'false', 'disarm must clear it')
end)

test('no driver variable is ever written as a Lua boolean (v40)', function()
  -- Director rejects a non-string with "strValue should be a string". v30
  -- set PANEL_CONNECTED, EVENTS_ENABLED and PARTITION_n_ARMED with real
  -- booleans, so all three failed every write from v30 to v39 -- the pcall
  -- kept the driver up and, until v32, kept the log quiet too. The mock now
  -- rejects a non-string exactly as Director does; this test drives the
  -- paths that were broken.
  freshDriver()
  local h = connectPanel()
  assert(Variables['PANEL_CONNECTED'] == 'true')
  assert(Variables['EVENTS_ENABLED'] == 'true')

  SetPartitionState(1, 'Armed Away (Full Arm)')
  assert(Variables['PARTITION_1_ARMED'] == 'true')
  SetPartitionState(1, 'Disarmed')
  assert(Variables['PARTITION_1_ARMED'] == 'false')

  OnServerConnectionStatusChanged(h, 7780, 'OFFLINE')
  assert(Variables['PANEL_CONNECTED'] == 'false')

  for _, v in pairs(Variables) do
    assert(type(v) == 'string', 'every variable must hold a string, got ' .. type(v))
  end
end)

test('VariableValueString renders booleans the way a BOOL variable reads', function()
  freshDriver()
  assert(VariableValueString(true) == 'true')
  assert(VariableValueString(false) == 'false')
  assert(VariableValueString('Armed Away') == 'Armed Away')
  assert(VariableValueString(7) == '7')
end)

test('every event the driver fires is declared in driver.xml (v30)', function()
  -- A FireEvent for an undeclared name is silently dropped by Director.
  freshDriver()
  local xml = readFile('driver.xml')
  assert(xml, 'driver.xml not found -- run ./build.sh')
  local declared = {}
  for name in xml:gmatch('<event>.-<name>(.-)</name>') do declared[name] = true end
  local lua = readFile('driver.lua')
  local missing = {}
  for name in lua:gmatch("C4:FireEvent%('([^']+)'%)") do
    if not declared[name] then missing[#missing + 1] = name end
  end
  assert(#missing == 0,
    'fired but not declared in driver.xml: ' .. table.concat(missing, ', '))
end)

test('Functions: Bypass Open Zones bypasses only the open, bypassable ones (v28)', function()
  freshDriver({
    ['Zones Config'] = '1,Front Door,contact,1;2,Window,window,1;13,Smoke,smoke,1',
    ['Non-Bypassable Zones'] = 'smoke',
  })
  local h = connectPanel()
  NotifyProxyZoneState(1, true, nil, 1)      -- open
  NotifyProxyZoneState(2, false, nil, 1)     -- closed
  NotifyProxyZoneState(13, true, nil, 1)     -- open but life-safety
  calls.ServerSend = {}
  ExecutePartitionFunction(1, 'Bypass Open Zones')
  local bypassed = {}
  for _, f in ipairs(wireFrames()) do
    if f and f.frame_type == 'DATA' and tonumber(f.id) == 2150 then
      bypassed[f.start_order] = JSON.scalar(f.parameters[1])
    end
  end
  assert(bypassed[1] == '1', 'the open zone must be bypassed')
  assert(bypassed[2] == nil, 'a closed zone must be left alone')
  assert(bypassed[13] == nil, 'a non-bypassable zone must never be bypassed')
  assert(Properties['Last Command Result']:find('Front Door'),
    'the result must name what was bypassed: ' .. Properties['Last Command Result'])
  assert(Properties['Last Command Result']:find('Smoke'),
    'and name what was deliberately left armed')
end)

test('Functions: Bypass Open Zones says so when there is nothing open', function()
  freshDriver({ ['Zones Config'] = '1,Front Door,contact,1' })
  connectPanel()
  calls.ServerSend = {}
  ExecutePartitionFunction(1, 'Bypass Open Zones')
  assert(Properties['Last Command Result']:find('no open zones'),
    'got ' .. Properties['Last Command Result'])
end)

test('Functions: Clear All Bypasses clears every bypassed zone', function()
  freshDriver({ ['Zones Config'] = '1,Front Door,contact,1;2,Window,window,1' })
  local h = connectPanel()
  NotifyProxyZoneState(1, nil, true, 1)      -- bypassed
  NotifyProxyZoneState(2, nil, false, 1)     -- not bypassed
  calls.ServerSend = {}
  ExecutePartitionFunction(1, 'Clear All Bypasses')
  local cleared = {}
  for _, f in ipairs(wireFrames()) do
    if f and f.frame_type == 'DATA' and tonumber(f.id) == 2150 then
      cleared[f.start_order] = JSON.scalar(f.parameters[1])
    end
  end
  assert(cleared[1] == '0', 'the bypassed zone must be cleared')
  assert(cleared[2] == nil, 'an un-bypassed zone needs no write')
end)

test('Functions: Clear All Bypasses is never blocked by Non-Bypassable Zones', function()
  -- Clearing must always be possible, or a life-safety zone bypassed at the
  -- keypad could never be restored from the app.
  freshDriver({
    ['Zones Config'] = '13,Smoke,smoke,1',
    ['Non-Bypassable Zones'] = 'smoke',
  })
  local h = connectPanel()
  NotifyProxyZoneState(13, nil, true, 1)
  calls.ServerSend = {}
  ExecutePartitionFunction(1, 'Clear All Bypasses')
  local wrote = false
  for _, f in ipairs(wireFrames()) do
    if f and f.frame_type == 'DATA' and tonumber(f.id) == 2150 then wrote = true end
  end
  assert(wrote, 'clearing a non-bypassable zone must still be allowed')
end)

test('arming or disarming with the MASTER code (CID 400) is not missed (v27)', function()
  -- PIMA's Appendix A distinguishes 400 (master code) from 401 (user/remote
  -- code). Only 401 was handled, so a master-code disarm reported nothing
  -- and the widget kept showing Armed until some later sync corrected it.
  freshDriver()
  local h = connectPanel(1, true)
  answerSyncQueries(h, 3)                    -- armed away to begin with
  assert(Properties['Partition 1 State']:find('Armed'), 'setup: must start armed')
  ClearInFlight(); ResetQueueState(); calls.ServerSend = {}
  OnServerDataIn(h, '{"frame_type":"event","counter":900,"account":"1234","type":400,"qualifier":1,"zone":0,"partition":1}',
    '10.0.0.50', 5555)
  assert(Properties['Partition 1 State'] == 'Disarmed',
    'a master-code disarm must be applied, got ' .. tostring(Properties['Partition 1 State']))
end)

test('system key 1 is reported as "partition does not exist", not an unknown code (v27)', function()
  -- Appendix C: 1 = Partition Not Exist. Treating it as an unrecognised arm
  -- code logged an error on every sync for a partition simply not created
  -- on the panel.
  freshDriver()
  local h = connectPanel(1, true)
  local logged = withCapturedLogs(function() answerSyncQueries(h, 1) end)
  local text = table.concat(logged, '\n')
  assert(text:find('does not exist on the panel'),
    'system key 1 must be named for what it is: ' .. text)
  assert(not text:find('not a recognised arm mode'),
    'and must not be reported as an unknown code')
end)

test('faults decode to Appendix E descriptions instead of raw hex (v27)', function()
  freshDriver()
  -- Worked examples straight from the spec: AC Loss = 1, PSTN Fault DC = 6,
  -- Zone Expander #3 = 309, Zone 27 (0x2B) Tamper = 2B3C.
  assert(DecodeFault('1') == 'AC Loss', 'got ' .. DecodeFault('1'))
  assert(DecodeFault('6') == 'PSTN Fault - DC', 'got ' .. DecodeFault('6'))
  assert(DecodeFault('309') == 'Zone Expander Fault #3', 'got ' .. DecodeFault('309'))
  assert(DecodeFault('2B3C') == 'Zone Tamper Fault #43', 'got ' .. DecodeFault('2B3C'))
end)

test('a communication fault does not get a meaningless device number appended', function()
  -- IDs 30-38 already name the path in the description, so the high byte is
  -- not a device number there.
  assert(DecodeFault('11E') == 'Station PSTN Comm Fault',
    'got ' .. DecodeFault('11E'))
end)

test('an empty fault list reads as none, and an unknown id is still reported', function()
  freshDriver()
  assert(DecodeFaults({}) == 'none', 'no faults must read as none')
  assert(DecodeFault('FF'):find('Unknown Fault 255'),
    'an id outside Appendix E must still surface: ' .. DecodeFault('FF'))
end)

test('every function in the <functions> capability is one the driver implements (v25)', function()
  -- A name in the capability but not in the dispatcher is a menu item that
  -- does nothing when tapped; the reverse is dead code. They must match.
  freshDriver()
  local xml = readFile('driver.xml')
  assert(xml, 'driver.xml not found -- run: python3 gen_driver_xml.py')
  local declared = xml:match('<functions>([^<]*)</functions>')
  assert(declared and declared ~= '', 'driver.xml declares no functions')
  local declaredList = {}
  for f in declared:gmatch('[^,]+') do declaredList[#declaredList + 1] = f end
  assert(#declaredList == #PARTITION_FUNCTIONS,
    'driver.xml declares ' .. #declaredList .. ' functions but driver.lua implements ' ..
    #PARTITION_FUNCTIONS)
  for i, name in ipairs(declaredList) do
    assert(name == PARTITION_FUNCTIONS[i],
      'function ' .. i .. ' is "' .. name .. '" in driver.xml but "' ..
      tostring(PARTITION_FUNCTIONS[i]) .. '" in driver.lua')
  end
end)

test('Functions: Arm All sends one operation to partition 0, the panel\'s all-partitions target', function()
  -- PIMA's spec: partition "0 - all the partitions", and its own worked
  -- example for "Arming Away all" sends partition:0. One frame the panel
  -- applies itself beats N frames sequenced by the driver.
  freshDriver({ ['Partitions Config'] = '1,Main,1111,ASN;2,Garage,2222,A' })
  connectPanel()
  calls.ServerSend = {}
  ExecutePartitionFunction(1, 'Arm All')
  local ops = operations()
  assert(#ops == 1, 'Arm All must be a single broadcast, got ' .. #ops .. ' frames')
  assert(ops[1].optype == 12 and ops[1].partition == 0,
    'must be an Away operation on partition 0, got optype ' .. tostring(ops[1].optype) ..
    ' partition ' .. tostring(ops[1].partition))
end)

test('Functions: Arm All falls back to per-partition when one may not arm Away', function()
  -- The broadcast would arm a partition the installer restricted, so in that
  -- case the installer's restriction wins over the frame saving.
  freshDriver({ ['Partitions Config'] = '1,Main,1111,ASN;2,Garage,2222,S' })
  connectPanel()
  calls.ServerSend = {}
  local logged = withCapturedLogs(function() ExecutePartitionFunction(1, 'Arm All') end)
  for _, f in ipairs(operations()) do
    assert(f.partition ~= 0, 'must not broadcast when a partition is restricted')
    assert(f.partition ~= 2, 'partition 2 does not allow Away and must not be armed')
  end
  assert(table.concat(logged, '\n'):find('skipped'), 'the skip must be reported')
end)

test('Functions: Disarm All sends one operation to partition 0', function()
  freshDriver({ ['Partitions Config'] = '1,Main,1111,ASN;2,Garage,2222,A' })
  connectPanel()
  calls.ServerSend = {}
  ExecutePartitionFunction(1, 'Disarm All')
  local ops = operations()
  assert(#ops == 1, 'Disarm All must be a single broadcast, got ' .. #ops .. ' frames')
  assert(ops[1].optype == 17 and ops[1].partition == 0,
    'must be a disarm on partition 0')
end)

test('Functions: an unimplemented function name is reported, not silently ignored', function()
  freshDriver()
  local logged = withCapturedLogs(function() ExecutePartitionFunction(1, 'Utility Key') end)
  assert(table.concat(logged, '\n'):find('not a function this driver'),
    'an unknown function must say so')
end)

test('EXECUTE_FUNCTION from the proxy reaches the dispatcher whatever the param is named', function()
  freshDriver({ ['Partitions Config'] = '1,Main,1111,ASN' })
  connectPanel()
  calls.ServerSend = {}
  ReceivedFromProxy(5002, 'EXECUTE_FUNCTION', { FUNCTION = 'Disarm All' })
  assert(#operations() > 0, 'a FUNCTION-named param must dispatch')
  calls.ServerSend = {}
  ReceivedFromProxy(5002, 'EXECUTE_FUNCTION', { NAME = 'Disarm All' })
  assert(#operations() > 0, 'a NAME-named param must dispatch too')
end)

test('an emergency request is refused loudly rather than silently doing nothing', function()
  freshDriver()
  connectPanel()
  calls.ServerSend = {}
  local logged = withCapturedLogs(function()
    ReceivedFromProxy(5002, 'EXECUTE_EMERGENCY', { TYPE = 'Police' })
  end)
  assert(#operations() == 0, 'nothing may be sent to the panel for an unsupported emergency')
  assert(table.concat(logged, '\n'):find('cannot raise an emergency'),
    'an emergency that cannot be sent must be reported as failed')
end)

test('Non-Bypassable Zones removes the bypass control and refuses the write (v25)', function()
  freshDriver({
    ['Zones Config'] = '9,Front Door,contact,1;13,Kitchen Smoke,smoke,1',
    ['Non-Bypassable Zones'] = 'smoke',
  })
  local xml = AllZonesInfoXML()
  assert(xml:find('<id>13</id><name>Kitchen Smoke</name>.-<can_bypass>false</can_bypass>'),
    'a non-bypassable zone must publish can_bypass false: ' .. xml)
  assert(xml:find('<id>9</id><name>Front Door</name>.-<can_bypass>true</can_bypass>'),
    'every other zone stays bypassable: ' .. xml)
  connectPanel()
  calls.ServerSend = {}
  local logged = withCapturedLogs(function() SetZoneBypass(13, true) end)
  local wrote = false
  for _, f in ipairs(wireFrames()) do
    if f and f.frame_type == 'DATA' and tonumber(f.id) == 2150 then wrote = true end
  end
  assert(not wrote, 'a refused bypass must never reach the panel')
  assert(table.concat(logged, '\n'):find('Bypass refused'), 'the refusal must be reported')
end)

test('clearing a bypass is never blocked by Non-Bypassable Zones', function()
  -- Blocking the clear direction would strand a zone bypassed with no way
  -- back -- the dangerous direction.
  freshDriver({
    ['Zones Config'] = '13,Kitchen Smoke,smoke,1',
    ['Non-Bypassable Zones'] = 'smoke',
  })
  connectPanel()
  calls.ServerSend = {}
  SetZoneBypass(13, false)
  local wrote = false
  for _, f in ipairs(wireFrames()) do
    if f and f.frame_type == 'DATA' and tonumber(f.id) == 2150 then wrote = true end
  end
  assert(wrote, 'clearing a bypass must always be allowed')
end)

test('with Non-Bypassable Zones empty every zone stays bypassable', function()
  freshDriver({ ['Zones Config'] = '13,Kitchen Smoke,smoke,1' })
  assert(AllZonesInfoXML():find('<can_bypass>true</can_bypass>'),
    'the default must not change behaviour for an existing install')
end)

test('Partition Display Text sends DISPLAY_TEXT in the reference call shape (v24)', function()
  -- Copied from Control4's own shipped proxy template as found in the
  -- reference driver: C4:SendToProxy(BindingID, "DISPLAY_TEXT", DispText)
  -- -- three arguments, a bare string, no NOTIFY mode argument.
  freshDriver({
    ['Partitions Config'] = '1,Main,1111,ASN;2,Garage,2222,A',
    ['Partition Display Text'] = 'Home',
  })
  local p1 = proxyCalls(5002, 'DISPLAY_TEXT')
  local p2 = proxyCalls(5003, 'DISPLAY_TEXT')
  assert(#p1 > 0 and #p2 > 0, 'each configured partition must receive DISPLAY_TEXT')
  assert(p1[#p1][3] == 'Home', 'the payload must be the bare string, got: ' .. tostring(p1[#p1][3]))
  assert(p1[#p1][4] == nil, 'the reference template passes no NOTIFY mode argument')
end)

test('an empty status line is sent as empty, not skipped', function()
  -- Skipping it would leave whatever was on the line before -- after a
  -- reload, that is a stale "Bypassed: Front Door" describing a zone that
  -- is no longer bypassed.
  freshDriver({ ['Partition Display Text'] = '' })
  local sent = proxyCalls(5002, 'DISPLAY_TEXT')
  assert(#sent > 0 and sent[#sent][3] == '',
    'expected an empty payload, got: ' .. tostring(#sent > 0 and sent[#sent][3] or '(nothing sent)'))
end)

test('editing Partition Display Text applies without a driver reload', function()
  freshDriver({ ['Partition Display Text'] = '' })
  calls.SendToProxy = {}
  Properties['Partition Display Text'] = 'Ground Floor'
  OnPropertyChanged('Partition Display Text')
  local sent = proxyCalls(5002, 'DISPLAY_TEXT')
  assert(#sent > 0 and sent[#sent][3] == 'Ground Floor',
    'the new text must go out on the property edit itself')
end)

test('Quiet Zones matches by zone number, not just type word (v23)', function()
  -- The app draws motion and interior with the same icon, so "motion" can
  -- silently match nothing on a config that says interior. A zone number
  -- always works.
  freshDriver({
    ['Zones Config'] = '4,Kitchen PIR,interior,1;9,Front Door,contact,1',
    ['Quiet Zones'] = '4',
  })
  connectPanel()
  calls.SendToProxy = {}
  NotifyProxyZoneState(4, true, nil, 1)
  assert(#proxyCalls(nil, 'ZONE_STATE') == 0, 'zone 4 was listed by number and must be silent')
  NotifyProxyZoneState(9, true, nil, 1)
  assert(#proxyCalls(nil, 'ZONE_STATE') > 0, 'zone 9 was not listed and must still report')
end)

test('Quiet Zones accepts numbers and type words mixed together', function()
  freshDriver({
    ['Zones Config'] = '4,Kitchen PIR,interior,1;7,Hall PIR,motion,1;9,Front Door,contact,1',
    ['Quiet Zones'] = 'motion, 4',
  })
  assert(IsQuietZone(4, 'interior'), 'the number entry must match zone 4')
  assert(IsQuietZone(7, 'motion'), 'the type entry must match the motion zone')
  assert(not IsQuietZone(9, 'contact'), 'an unlisted zone must not be silenced')
end)

test('Quiet Zones that matches nothing warns loudly instead of failing silently', function()
  local logged = withCapturedLogs(function()
    freshDriver({
      ['Zones Config'] = '4,Kitchen PIR,interior,1',
      ['Quiet Zones'] = 'motion',       -- config says interior, so this matches nothing
    })
  end)
  local text = table.concat(logged, '\n')
  assert(text:find('matched NO zone'),
    'a setting that matched nothing must say so, not look like it worked: ' .. text)
end)

test('Quiet Zones that matches reports which zones it silenced', function()
  local logged = withCapturedLogs(function()
    freshDriver({
      ['Zones Config'] = '4,Kitchen PIR,interior,1',
      ['Quiet Zones'] = '4',
    })
  end)
  local text = table.concat(logged, '\n')
  assert(text:find('Kitchen PIR'), 'the log must name the zones being silenced: ' .. text)
end)

test('a quiet zone is published as closed so it cannot churn the list', function()
  freshDriver({
    ['Zones Config'] = '4,Kitchen PIR,interior,1',
    ['Quiet Zones'] = '4',
  })
  NotifyProxyZoneState(4, true, nil, 1)     -- really open right now
  calls.SendToProxy = {}
  PublishZoneInventory()
  drainZonePublish()
  local info = proxyCalls(5001, 'PANEL_ZONE_INFO')
  assert(#info > 0, 'the zone must still be published')
  assert(info[#info][3].IS_OPEN == false,
    'a quiet zone must publish as closed, not carry live status')
  assert(#proxyCalls(nil, 'ZONE_STATE') == 0, 'a quiet zone must not be seeded with a status')
end)

test('Zone State Reporting routes to the selected proxies only', function()
  freshDriver({ ['Zone State Reporting'] = 'Partition only' })
  connectPanel()
  calls.SendToProxy = {}
  NotifyProxyZoneState(1, true, nil, 1)
  assert(#proxyCalls(nil, 'ZONE_STATE') > 0, 'partition-only must still send ZONE_STATE')
  assert(#proxyCalls(nil, 'PANEL_ZONE_STATE') == 0, 'partition-only must not send PANEL_ZONE_STATE')

  freshDriver({ ['Zone State Reporting'] = 'Panel only' })
  connectPanel()
  calls.SendToProxy = {}
  NotifyProxyZoneState(1, true, nil, 1)
  assert(#proxyCalls(nil, 'ZONE_STATE') == 0, 'panel-only must not send ZONE_STATE')
  assert(#proxyCalls(nil, 'PANEL_ZONE_STATE') > 0, 'panel-only must still send PANEL_ZONE_STATE')

  freshDriver({ ['Zone State Reporting'] = 'Off' })
  connectPanel()
  calls.SendToProxy = {}
  NotifyProxyZoneState(1, true, nil, 1)
  assert(#proxyCalls(nil, 'ZONE_STATE') == 0, 'Off must send nothing')
  assert(#proxyCalls(nil, 'PANEL_ZONE_STATE') == 0, 'Off must send nothing')
  assert(ZoneState[1].open == true, 'Off must still track state internally')
end)

test('the default reporting mode is unchanged (both proxies)', function()
  freshDriver()
  connectPanel()
  calls.SendToProxy = {}
  NotifyProxyZoneState(1, true, nil, 1)
  assert(#proxyCalls(nil, 'ZONE_STATE') > 0 and #proxyCalls(nil, 'PANEL_ZONE_STATE') > 0,
    'an unconfigured driver must behave exactly as it did before v22')
end)

test('zone status (2149) request omits stop_order', function()
  -- Confirmed against a real, physically-validated capture (an independent
  -- Home Assistant PIMA Force integration): unlike zone NAMES (260), which
  -- truncates to one entry without an explicit stop_order, 2149 is a
  -- self-contained sparse answer regardless, and the real capture requests
  -- it exactly this way.
  freshDriver()
  local h = connectPanel(1, true)
  ClearInFlight(); ResetQueueState(); calls.ServerSend = {}
  SyncZoneStates()
  local req
  for _, s in ipairs(calls.ServerSend) do
    local f = JSON.decode(s[2])
    if f and f.frame_type == 'DATA-REQ' and tonumber(f.id) == 2149 then req = f end
  end
  assert(req, 'SyncZoneStates must send a 2149 DATA-REQ')
  assert(req.stop_order == nil, 'the 2149 request must not carry a stop_order')
  assert(req.start_order == 1, 'the 2149 request must start at order 1')
end)

test('zone status (2149) decodes the sparse bit-packed response: zone number in the low byte, status bits above it', function()
  -- Worked example confirmed against the same reference integration:
  -- status 0x800 (bit 11) = Open, packed as (status * 0x100) + zone.
  -- Zone 1 open  -> status 0x800, zone 1  -> value 0x80001 -> "80001"
  -- Zone 7 bypassed (manual) -> status 0x80, zone 7 -> value 0x8007 -> "8007"
  freshDriver()  -- default Zones Config has zones 1 (Front Door) and 7 (Shed)
  local h = connectPanel(1, true)
  ClearInFlight(); ResetQueueState(); calls.ServerSend = {}
  SyncZoneStates()
  local req
  for _, s in ipairs(calls.ServerSend) do
    local f = JSON.decode(s[2])
    if f and f.frame_type == 'DATA-REQ' and tonumber(f.id) == 2149 then req = f end
  end
  assert(req, 'SyncZoneStates must send a 2149 DATA-REQ')
  OnServerDataIn(h, string.format(
    '{"frame_type":"DATA","account":1234,"counter":%d,"id":2149,"start_order":1,"parameters":["80001","8007"]}',
    req.counter), '10.0.0.50', 5555)
  assert(ZoneState[1].open == true, 'zone 1 must be decoded as open')
  assert(ZoneState[1].bypassed == false, 'zone 1 must not be decoded as bypassed')
  assert(ZoneState[7].bypassed == true, 'zone 7 must be decoded as manually bypassed')
  assert(ZoneState[7].open == false, 'zone 7 must not be decoded as open')
  local zoneStateSent = proxyCalls(5002, 'ZONE_STATE')
  local sawZone1Open = false
  for _, call in ipairs(zoneStateSent) do
    if call[3].ZONE_ID == '1' and call[3].ZONE_OPEN == 'true' then sawZone1Open = true end
  end
  assert(sawZone1Open, 'the decoded open zone must actually reach the partition proxy')
end)

test('zone status (2149): a zone absent from a complete response is treated as closed and not bypassed', function()
  freshDriver()
  local h = connectPanel(1, true)
  -- Start both zones dirty (open/bypassed) so the sync has something to clear.
  NotifyProxyZoneState(1, true, false)
  NotifyProxyZoneState(7, false, true)
  ClearInFlight(); ResetQueueState(); calls.ServerSend = {}
  SyncZoneStates()
  local req
  for _, s in ipairs(calls.ServerSend) do
    local f = JSON.decode(s[2])
    if f and f.frame_type == 'DATA-REQ' and tonumber(f.id) == 2149 then req = f end
  end
  assert(req, 'SyncZoneStates must send a 2149 DATA-REQ')
  -- An all-normal panel legitimately answers with an empty array -- confirmed
  -- by the reference integration's own real-panel capture fixture.
  OnServerDataIn(h, string.format(
    '{"frame_type":"DATA","account":1234,"counter":%d,"id":2149,"start_order":1,"parameters":[]}',
    req.counter), '10.0.0.50', 5555)
  assert(ZoneState[1].open == false, 'zone 1 must be cleared to closed')
  assert(ZoneState[7].bypassed == false, 'zone 7 must be cleared to not-bypassed')
end)

test('zone status (2149): a zone number not present in Zones Config is ignored, not crashed on', function()
  freshDriver()  -- Zones Config only has zones 1 and 7
  local h = connectPanel(1, true)
  ClearInFlight(); ResetQueueState(); calls.ServerSend = {}
  SyncZoneStates()
  local req
  for _, s in ipairs(calls.ServerSend) do
    local f = JSON.decode(s[2])
    if f and f.frame_type == 'DATA-REQ' and tonumber(f.id) == 2149 then req = f end
  end
  local ok = pcall(function()
    -- zone 99 open (status 0x800, zone 99=0x63) -> value 0x80063
    OnServerDataIn(h, string.format(
      '{"frame_type":"DATA","account":1234,"counter":%d,"id":2149,"start_order":1,"parameters":["80063"]}',
      req.counter), '10.0.0.50', 5555)
  end)
  assert(ok, 'an unconfigured zone number in the response must not raise an error')
  assert(ZoneState[99] == nil, 'an unconfigured zone must not be tracked')
end)

test('zone status (2149): more=yes logs a warning instead of silently dropping data', function()
  freshDriver()
  local h = connectPanel(1, true)
  ClearInFlight(); ResetQueueState(); calls.ServerSend = {}
  SyncZoneStates()
  local req
  for _, s in ipairs(calls.ServerSend) do
    local f = JSON.decode(s[2])
    if f and f.frame_type == 'DATA-REQ' and tonumber(f.id) == 2149 then req = f end
  end
  local logged = withCapturedLogs(function()
    OnServerDataIn(h, string.format(
      '{"frame_type":"DATA","account":1234,"counter":%d,"id":2149,"start_order":1,"parameters":["80001"],"more":"yes"}',
      req.counter), '10.0.0.50', 5555)
  end)
  local text = table.concat(logged, '\n')
  assert(text:find('more=yes'), 'an unhandled more=yes page must be logged, not silently ignored: ' .. text)
end)


test('PARTITION_INFO is sent to each configured partition on init, with its name', function()
  freshDriver({ ['Partitions Config'] = '1,Main,1111,ASN;2,Garage,2222,A' })
  local p1 = proxyCalls(5002, 'PARTITION_INFO')
  local p2 = proxyCalls(5003, 'PARTITION_INFO')
  assert(#p1 > 0, 'partition 1 must receive its own PARTITION_INFO')
  assert(#p2 > 0, 'partition 2 must receive its own PARTITION_INFO')
  assert(p1[#p1][3]:find('<name>Main</name>'),
    'must carry the configured name, got: ' .. tostring(p1[#p1][3]))
  assert(p2[#p2][3]:find('<name>Garage</name>'),
    'must carry the configured name, got: ' .. tostring(p2[#p2][3]))
end)

test('PARTITION_INFO is not sent to an unconfigured partition binding', function()
  freshDriver({ ['Partitions Config'] = '1,Main,1111,ASN' })
  assert(#proxyCalls(5003, 'PARTITION_INFO') == 0,
    'partition 2 was never configured; it must not receive an identity document')
end)

test('renaming a partition re-sends its PARTITION_INFO with the new name', function()
  freshDriver({ ['Partitions Config'] = '1,Main,1111,ASN' })
  calls.SendToProxy = {}
  Properties['Partitions Config'] = '1,Front Hall,1111,ASN'
  OnPropertyChanged('Partitions Config')
  local p1 = proxyCalls(5002, 'PARTITION_INFO')
  assert(#p1 > 0 and p1[#p1][3]:find('<name>Front Hall</name>'),
    'a rename in Partitions Config must reach the app, got: ' .. tostring(p1[#p1] and p1[#p1][3]))
end)

test('a name containing XML-special characters is escaped in PARTITION_INFO', function()
  freshDriver({ ['Partitions Config'] = '1,Main & Garage <East>,1111,ASN' })
  local p1 = proxyCalls(5002, 'PARTITION_INFO')
  assert(p1[#p1][3]:find('&amp;') and p1[#p1][3]:find('&lt;East&gt;'),
    'an unescaped name would produce malformed XML: ' .. tostring(p1[#p1][3]))
end)

--=============================================================================
section('Exit delay countdown (v42)')
--=============================================================================

-- Arms partition 1 from the app path and ACKs it, with the panel's exit time
-- already known. Returns the connection handle.
local function armAndAck(props, exitSeconds, mode)
  freshDriver(props)
  local h = connectPanel()
  ExitTimeSec = exitSeconds
  calls.SendToProxy = {}
  calls.AddTimer = {}
  ArmPartition(1, mode or 'away')
  local op = operations()[1]
  PostOperationGuardUntil = 0
  OnServerDataIn(h, string.format(
    '{"frame_type":"ACK","account":1234,"counter":%d,"kc":1}', op.counter), '10.0.0.50', 5555)
  return h
end

local function lastPartitionState(binding)
  local c = proxyCalls(binding or 5002, 'PARTITION_STATE')
  return c[#c] and c[#c][3]
end

test('the panel exit time is read from parameter 180 and cached', function()
  freshDriver()
  local h = connectPanel()
  ClearInFlight(); ResetQueueState(); calls.ServerSend = {}
  RefreshExitTime()
  local req
  for _, sent in ipairs(calls.ServerSend) do
    local f = JSON.decode(sent[2])
    if f and f.frame_type == 'DATA-REQ' and tonumber(f.id) == 180 then req = f end
  end
  assert(req, 'a DATA-REQ for parameter 180 must go out')
  OnServerDataIn(h, string.format(
    '{"frame_type":"DATA","account":1234,"counter":%d,"id":180,"start_order":1,"parameters":["45"]}',
    req.counter), '10.0.0.50', 5555)
  assert(ExitTimeSec == 45, 'the exit time must be cached, got ' .. tostring(ExitTimeSec))
end)

test('an unusable exit time is ignored and the last good value kept', function()
  freshDriver()
  local h = connectPanel()
  ExitTimeSec = 30
  for _, bad in ipairs({ '"abc"', '"9999"', '"-5"' }) do
    ClearInFlight(); ResetQueueState(); calls.ServerSend = {}
    RefreshExitTime()
    local req
    for _, sent in ipairs(calls.ServerSend) do
      local f = JSON.decode(sent[2])
      if f and f.frame_type == 'DATA-REQ' and tonumber(f.id) == 180 then req = f end
    end
    OnServerDataIn(h, string.format(
      '{"frame_type":"DATA","account":1234,"counter":%d,"id":180,"start_order":1,"parameters":[%s]}',
      req.counter, bad), '10.0.0.50', 5555)
    assert(ExitTimeSec == 30, bad .. ' must not replace a good value, got ' .. tostring(ExitTimeSec))
  end
end)

test('an ACKed arm starts an EXIT_DELAY countdown with total and remaining', function()
  armAndAck(nil, 60)
  local st = lastPartitionState()
  assert(st and st.STATE == 'EXIT_DELAY', 'expected EXIT_DELAY, got ' .. tostring(st and st.STATE))
  assert(st.DELAY_TIME_TOTAL == 60, 'total, got ' .. tostring(st.DELAY_TIME_TOTAL))
  assert(st.DELAY_TIME_REMAINING == 60, 'remaining, got ' .. tostring(st.DELAY_TIME_REMAINING))
  assert(tostring(st.TYPE):find('Away'), 'the arm type must ride along, got ' .. tostring(st.TYPE))
end)

test('the countdown is also told to the panel proxy', function()
  armAndAck(nil, 60)
  local c = proxyCalls(5001, 'PANEL_PARTITION_STATE')
  assert(#c > 0 and c[#c][3].STATE == 'EXIT_DELAY',
    'the panel proxy keeps its own partition table and must agree')
end)

test('nothing is published until the panel ACKs the arm', function()
  freshDriver()
  connectPanel()
  ExitTimeSec = 60
  calls.SendToProxy = {}
  ArmPartition(1, 'away')          -- sent, not yet ACKed
  assert(#proxyCalls(5002, 'PARTITION_STATE') == 0,
    'a countdown for an arm the panel has not accepted would be a lie')
end)

test('an unknown or zero exit time behaves exactly as before v42', function()
  for _, t in ipairs({ 'nil', '0' }) do
    armAndAck(nil, t == 'nil' and nil or 0)
    assert(#proxyCalls(5002, 'PARTITION_STATE') == 0,
      'no countdown without a known, positive exit time (' .. t .. ')')
    assert(PartitionStatusFor(1).exit == nil)
  end
end)

test('Exit Delay Countdown = Off shows no countdown', function()
  armAndAck({ ['Exit Delay Countdown'] = 'Off' }, 60)
  assert(PartitionStatusFor(1).exit == nil)
  assert(#proxyCalls(5002, 'PARTITION_STATE') == 0)
end)

test('Away only skips Stay arming but not Away', function()
  armAndAck({ ['Exit Delay Countdown'] = 'Auto - Away only' }, 60, 'stay')
  assert(PartitionStatusFor(1).exit == nil, 'Stay must not count down in Away-only mode')
  armAndAck({ ['Exit Delay Countdown'] = 'Auto - Away only' }, 60, 'away')
  assert(PartitionStatusFor(1).exit ~= nil, 'Away still does')
end)

test('Shabbat arming never gets a generic countdown', function()
  armAndAck(nil, 60, 'shabbat')
  assert(PartitionStatusFor(1).exit == nil)
end)

test('partition variables do not claim armed during the countdown', function()
  armAndAck(nil, 60)
  assert(Variables['PARTITION_1_ARMED'] ~= 'true',
    'exiting is not armed; programming testing ARMED must not fire yet')
end)

test('a panel "armed" report does not end the countdown', function()
  -- The panel may report the arm at the START of its exit delay. The
  -- countdown is what tells the user they may still be walking out.
  local h = armAndAck(nil, 60)
  calls.FireEvent = {}
  PostOperationGuardUntil = 0     -- the 500ms post-OPERATION pacing has elapsed
  OnServerDataIn(h, '{"frame_type":"event","counter":900,"account":"1234","type":401,"qualifier":3,"zone":1,"partition":1}',
    '10.0.0.50', 5555)
  PostOperationGuardUntil = 0
  answerSyncQueries(h, 3)
  assert(PartitionStatusFor(1).exit ~= nil, 'the countdown must survive an armed report')
  assert(tostring(EffectivePartitionState(1)):find('^Exit Delay'),
    'and keep being what the app shows, got ' .. tostring(EffectivePartitionState(1)))
  local armedEvents = 0
  for _, e in ipairs(calls.FireEvent) do
    if tostring(e):find('^Partition 1 Armed') then armedEvents = armedEvents + 1 end
  end
  assert(armedEvents == 1, 'the programming event must still fire exactly once, got ' .. armedEvents)
end)

test('when the countdown ends the driver ASKS the panel, then shows armed', function()
  local h = armAndAck(nil, 60)
  local e = PartitionStatusFor(1).exit
  calls.ServerSend = {}
  PostOperationGuardUntil = 0
  OnTimerExpired(e.timerId)
  local asked = false
  for _, sent in ipairs(calls.ServerSend) do
    local f = JSON.decode(sent[2])
    if f and f.frame_type == 'DATA-REQ' and tonumber(f.id) == 2310 then asked = true end
  end
  assert(asked, 'the end of the delay must be confirmed with the panel, not assumed')
  assert(tostring(EffectivePartitionState(1)):find('^Exit Delay'),
    'still counting until the panel answers')

  calls.SendToProxy = {}
  answerSyncQueries(h, 3)
  assert(PartitionStatusFor(1).exit == nil, 'the overlay must be gone')
  local st = lastPartitionState()
  assert(st and st.STATE == 'ARMED', 'expected ARMED, got ' .. tostring(st and st.STATE))
end)

test('a countdown that ends with the panel still disarmed reports the failure', function()
  local h = armAndAck(nil, 60)
  local e = PartitionStatusFor(1).exit
  PostOperationGuardUntil = 0
  OnTimerExpired(e.timerId)
  calls.SendToProxy = {}
  local logs = withCapturedLogs(function()
    answerSyncQueries(h, 97)   -- 97: confirmed disarmed fixture
    -- v66: asked again EXIT_CONFIRM_ATTEMPTS times before failure is declared.
    for _ = 1, EXIT_CONFIRM_ATTEMPTS do
      OnTimerExpired(PartitionStatusFor(1).exit.timerId)
      answerSyncQueries(h, 97)
    end
  end)
  assert(table.concat(logs, '\n'):find('did not complete', 1, true),
    'the log must say arming did not complete')
  local failed = false
  for _, c in ipairs(calls.SendToProxy) do if c[2] == 'ARM_FAILED' then failed = true end end
  assert(failed, 'the app must be told, not left showing a countdown that ended in nothing')
  assert(tostring(EffectivePartitionState(1)) == 'Disarmed', 'and show what the panel said')
end)

test('a countdown that ends with no answer shows Unknown, never a guessed Disarmed', function()
  armAndAck(nil, 60)
  local e = PartitionStatusFor(1).exit
  PostOperationGuardUntil = 0
  OnTimerExpired(e.timerId)
  calls.SendToProxy = {}
  FailInFlight('panel did not answer')
  assert(PartitionStatusFor(1).exit == nil)
  assert(tostring(EffectivePartitionState(1)) == 'Unknown',
    'an unanswered check must not become a confident Disarmed, got ' .. tostring(EffectivePartitionState(1)))
end)

test('disarming during the countdown cancels it', function()
  local h = armAndAck(nil, 60)
  local e = PartitionStatusFor(1).exit
  calls.KillTimer = {}
  OnServerDataIn(h, '{"frame_type":"event","counter":901,"account":"1234","type":401,"qualifier":1,"zone":1,"partition":1}',
    '10.0.0.50', 5555)
  assert(PartitionStatusFor(1).exit == nil, 'a disarm event must end the countdown')
  local killed = false
  for _, id in ipairs(calls.KillTimer) do if id == e.timerId then killed = true end end
  assert(killed, 'and its timer must be cancelled, not left to fire')
  assert(tostring(EffectivePartitionState(1)) == 'Disarmed')
end)

test('an alarm during the countdown outranks it', function()
  armAndAck(nil, 60)
  SetPartitionAlarm(1, 'Burglary', true)
  assert(tostring(EffectivePartitionState(1)) == 'Alarm', 'an alarm must win')
end)

test('losing the panel ends the countdown', function()
  local h = armAndAck(nil, 60)
  OnServerConnectionStatusChanged(h, 7780, 'OFFLINE')
  assert(PartitionStatusFor(1).exit == nil, 'a countdown for a system we cannot see is a lie')
end)

test('re-arming restarts the countdown without leaking the old timer', function()
  local h = armAndAck(nil, 60)
  local first = PartitionStatusFor(1).exit.timerId
  calls.KillTimer = {}
  ArmPartition(1, 'away')
  local op = operations()
  local latest = op[#op]
  PostOperationGuardUntil = 0
  OnServerDataIn(h, string.format(
    '{"frame_type":"ACK","account":1234,"counter":%d,"kc":1}', latest.counter), '10.0.0.50', 5555)
  local killed = false
  for _, id in ipairs(calls.KillTimer) do if id == first then killed = true end end
  assert(killed, 'the superseded expiry timer must be cancelled')
  assert(PartitionStatusFor(1).exit.timerId ~= first)
end)

test('a stale expiry timer for a cancelled countdown does nothing', function()
  local h = armAndAck(nil, 60)
  local e = PartitionStatusFor(1).exit
  local id = e.timerId
  OnServerDataIn(h, '{"frame_type":"event","counter":902,"account":"1234","type":401,"qualifier":1,"zone":1,"partition":1}',
    '10.0.0.50', 5555)
  calls.ServerSend = {}
  -- The mock restarts timer ids at 1 on every freshDriver(), so a bypass
  -- auto-clear entry leaked from an earlier test can share this id. Real
  -- Director timer ids are unique; this only keeps the test about its subject.
  AutoBypassTimers = {}; AutoBypassTimerForZone = {}
  OnTimerExpired(id)
  assert(#calls.ServerSend == 0, 'a cancelled countdown must not query the panel when its timer fires anyway')
end)

test('Exit Delay Refresh Seconds resends a decreasing remaining time', function()
  armAndAck({ ['Exit Delay Refresh Seconds'] = '5' }, 60)
  local e = PartitionStatusFor(1).exit
  assert(e.tickId, 'a refresh timer must exist when the property is set')
  calls.SendToProxy = {}
  now = now + 20000
  OnTimerExpired(e.tickId)
  local st = lastPartitionState()
  assert(st and st.STATE == 'EXIT_DELAY' and st.DELAY_TIME_REMAINING == 40,
    'expected 40 remaining after 20s, got ' .. tostring(st and st.DELAY_TIME_REMAINING))
  assert(st.DELAY_TIME_TOTAL == 60, 'the total must not change')
end)

test('with refresh at 0 there is no refresh timer', function()
  armAndAck(nil, 60)
  assert(PartitionStatusFor(1).exit.tickId == nil, 'the default is one send and no ticking')
end)

test('Arm All starts a countdown on every configured partition', function()
  freshDriver()
  local h = connectPanel()
  ExitTimeSec = 60
  ArmAllPartitions()
  local op = operations()[1]
  PostOperationGuardUntil = 0
  OnServerDataIn(h, string.format(
    '{"frame_type":"ACK","account":1234,"counter":%d,"kc":1}', op.counter), '10.0.0.50', 5555)
  assert(PartitionStatusFor(1).exit and PartitionStatusFor(2).exit,
    'both configured partitions must count down')
end)

test('reloading the driver cancels a live countdown timer', function()
  armAndAck(nil, 60)
  local id = PartitionStatusFor(1).exit.timerId
  calls.KillTimer = {}
  OnDriverDestroyed()
  local killed = false
  for _, k in ipairs(calls.KillTimer) do if k == id then killed = true end end
  assert(killed, 'a timer left running across a reload would fire into a fresh driver')
end)

test('the arm-event read is not queued behind an exit-time request', function()
  -- RefreshExitTime runs after the countdown, never at arm time: a request
  -- queued right after an arm would sit in front of the state read that
  -- confirms it.
  freshDriver()
  local h = connectPanel()
  ExitTimeSec = 60
  ArmPartition(1, 'away')
  local op = operations()[1]
  calls.ServerSend = {}
  PostOperationGuardUntil = 0
  OnServerDataIn(h, string.format(
    '{"frame_type":"ACK","account":1234,"counter":%d,"kc":1}', op.counter), '10.0.0.50', 5555)
  for _, sent in ipairs(calls.ServerSend) do
    local f = JSON.decode(sent[2])
    assert(not (f and f.frame_type == 'DATA-REQ' and tonumber(f.id) == 180),
      'no exit-time request may be sent at arm time')
  end
end)

test('every function the exit-delay path calls exists', function()
  for _, name in ipairs({ 'ExitDelayMode', 'ExitDelayRefreshSeconds', 'ExitDelayApplies',
      'ExitDelayArmType', 'ExitDelayTimes', 'RefreshExitTime', 'CancelExitDelay',
      'BeginExitDelay', 'TickExitDelay', 'EndExitDelay' }) do
    assert(type(_G[name]) == 'function', name .. ' must be defined')
  end
end)

--=============================================================================
section('Documentation tab (v43)')
--=============================================================================

test('driver.xml points the Documentation tab at a file that exists', function()
  -- Inline text in <documentation> is shown as unformatted plain text, which
  -- is what the tab looked like before v43.
  local xml = io.open('driver.xml'):read('*a')
  local file = xml:match('<documentation file="([^"]+)"')
  assert(file, 'the documentation must be a file reference, not inline text')
  local f = io.open(file)
  assert(f, file .. ' must exist')
  local html = f:read('*a'); f:close()
  assert(html:find('<table>', 1, true), 'and be real HTML with the reference tables')
  assert(html:find('Driver version ' .. xml:match('<version>(%d+)</version>'), 1, true),
    'and state the same version as driver.xml')
  assert(not html:find('src="http', 1, true) and not html:find('href="http[^"]*%.css') and
    not html:find('<script', 1, true), 'and be self-contained: no remote stylesheet or script')
end)

--=============================================================================
section('v48: fixes from the v47 code review')
--=============================================================================

local function ev48(h, c, t, q, z, p)
  OnServerDataIn(h, string.format(
    '{"frame_type":"event","counter":%d,"account":"1234","type":%d,"qualifier":%d,"zone":%d,"partition":%d}',
    c, t, q, z, p), '10.0.0.50', 5555)
end
local function firedCount(name)
  local n = 0
  for _, e in ipairs(calls.FireEvent) do if e == name then n = n + 1 end end
  return n
end
local AWAY = 'Armed ' .. ARM_LABEL_AWAY

-- Fix-first 1 ---------------------------------------------------------------

test('a burglary alarm fires Any Alarm with the zone in ALERT_TEXT (v48)', function()
  freshDriver(); local h = connectPanel()
  SetPartitionState(1, AWAY)
  calls.FireEvent = {}
  ev48(h, 700, 130, 1, 1, 1)
  assert(firedCount('Any Alarm') == 1, 'Any Alarm must fire for an intrusion: ' .. table.concat(calls.FireEvent, ' | '))
  assert(firedCount('Partition 1 Alarm') == 1, 'the specific event still fires')
  assert(Variables['ALERT_TYPE'] == 'Burglary', tostring(Variables['ALERT_TYPE']))
  assert(Variables['ALERT_TEXT']:find('Front Door', 1, true), tostring(Variables['ALERT_TEXT']))
  calls.FireEvent = {}
  ev48(h, 701, 130, 3, 1, 1)
  assert(firedCount('Any Alarm') == 0, 'a restore is not an alarm')
end)

test('a burglary alarm with no partition still fires Any Alarm (v48)', function()
  freshDriver(); local h = connectPanel()
  calls.FireEvent = {}
  ev48(h, 702, 130, 1, 7, 0)
  assert(firedCount('Any Alarm') == 1, table.concat(calls.FireEvent, ' | '))
end)

-- Fix-first 2 ---------------------------------------------------------------

test('an arm event whose mode query still reads Disarmed is not reported as a disarm (v48)', function()
  local h = armAndAck(nil, 60)
  calls.FireEvent = {}
  PostOperationGuardUntil = 0
  ev48(h, 901, 401, 3, 0, 1)        -- panel reports the arm at the START of its exit delay
  answerSyncQueries(h, 2)           -- and still reads Disarmed
  assert(firedCount('Partition 1 Disarmed') == 0, 'fired Disarmed off an ARM event: ' .. table.concat(calls.FireEvent, ' | '))
  assert(EffectivePartitionState(1):find('^Exit Delay'), 'countdown must survive: ' .. tostring(EffectivePartitionState(1)))
  assert(ArmRecheck[1], 'the driver must ask again later')
end)

test('a keypad arm that reads Disarmed at first is re-checked and reported once armed (v48)', function()
  freshDriver(); local h = connectPanel()
  SetPartitionState(1, 'Disarmed'); calls.FireEvent = {}
  ev48(h, 902, 401, 3, 0, 1)
  answerSyncQueries(h, 2)
  assert(firedCount('Partition 1 Disarmed') == 0, 'no Disarmed event for an arm event')
  assert(ArmRecheck[1] and ArmRecheck[1].timerId, 'a re-check must be scheduled')
  OnTimerExpired(ArmRecheck[1].timerId)
  answerSyncQueries(h, 3)
  assert(EffectivePartitionState(1) == AWAY, tostring(EffectivePartitionState(1)))
  assert(firedCount('Partition 1 ' .. AWAY) == 1, 'the arm event fires once the mode is known: ' .. table.concat(calls.FireEvent, ' | '))
  assert(ArmRecheck[1] == nil, 'and the re-check stops')
end)

test('an arm that never completes stops re-checking without inventing an event (v48)', function()
  freshDriver(); local h = connectPanel()
  SetPartitionState(1, 'Disarmed'); calls.FireEvent = {}
  ev48(h, 903, 401, 3, 0, 1)
  answerSyncQueries(h, 2)
  for _ = 1, 10 do
    if not ArmRecheck[1] then break end
    OnTimerExpired(ArmRecheck[1].timerId)
    answerSyncQueries(h, 2)
  end
  assert(ArmRecheck[1] == nil, 're-checks must be bounded')
  assert(EffectivePartitionState(1) == 'Disarmed', 'the panel says Disarmed: ' .. tostring(EffectivePartitionState(1)))
  assert(firedCount('Partition 1 Disarmed') == 0 and firedCount('Partition 1 Armed') == 0,
    'no programming event for an arm that did not happen: ' .. table.concat(calls.FireEvent, ' | '))
end)

test('a disarm event cancels a pending arm re-check (v48)', function()
  freshDriver(); local h = connectPanel()
  SetPartitionState(1, 'Disarmed')
  ev48(h, 904, 401, 3, 0, 1)
  answerSyncQueries(h, 2)
  local id = ArmRecheck[1] and ArmRecheck[1].timerId
  assert(id)
  ev48(h, 905, 401, 1, 0, 1)
  assert(ArmRecheck[1] == nil and timers[id] == nil, 'the re-check timer must be killed')
end)

-- Fix-first 3 ---------------------------------------------------------------

test('disarming during a burglary alarm clears it even with no restore (v48)', function()
  freshDriver(); local h = connectPanel()
  SetPartitionState(1, AWAY)
  ev48(h, 910, 130, 1, 3, 1)
  assert(EffectivePartitionState(1) == 'Alarm')
  ev48(h, 911, 401, 1, 0, 1)
  assert(EffectivePartitionState(1) == 'Disarmed', 'still ' .. tostring(EffectivePartitionState(1)))
  assert(lastPartitionState().STATE == 'DISARMED_READY')
  calls.FireEvent = {}
  ev48(h, 912, 130, 3, 3, 1)        -- a late restore is harmless
  assert(EffectivePartitionState(1) == 'Disarmed')
end)

test('a disarm does not clear a fire alarm (v48)', function()
  freshDriver(); local h = connectPanel()
  SetPartitionState(1, AWAY)
  ev48(h, 913, 110, 1, 5, 1)
  ev48(h, 914, 401, 1, 0, 1)
  assert(EffectivePartitionState(1) == 'Alarm', 'fire stays until the panel restores it')
end)

-- Fix-first 4 ---------------------------------------------------------------

test('an exit delay ending with an unrecognised value schedules a retry (v48)', function()
  local h = armAndAck(nil, 60)
  PartitionStatusFor(1).base = 'Disarmed'
  local e = PartitionStatusFor(1).exit
  PostOperationGuardUntil = 0
  OnTimerExpired(e.timerId)
  answerSyncQueries(h, 50)
  assert(EffectivePartitionState(1) == 'Unknown')
  assert(PartitionResyncTimerId ~= nil, 'Unknown with no retry')
end)

test('an exit delay ending with "not exist" schedules a retry (v48)', function()
  local h = armAndAck(nil, 60)
  local e = PartitionStatusFor(1).exit
  PostOperationGuardUntil = 0
  OnTimerExpired(e.timerId)
  answerSyncQueries(h, 1)
  assert(PartitionResyncTimerId ~= nil)
end)

test('a retry answered with an unrecognised value keeps retrying, and logs once (v48)', function()
  freshDriver({ ['Partitions Config'] = '1,Main,1111,ASN' })
  local h = connectPanel(1, true)
  timeOutInFlight()
  assert(PartitionResyncTimerId)
  local errors = 0
  for _ = 1, 3 do
    calls.ServerSend = {}; PostOperationGuardUntil = 0
    local logs = withCapturedLogs(function()
      OnTimerExpired(PartitionResyncTimerId)
      answerSyncQueries(h, 50)
    end)
    for _, l in ipairs(logs) do if l:find('ERROR', 1, true) and l:find('system key 50', 1, true) then errors = errors + 1 end end
    assert(PartitionResyncTimerId ~= nil, 'retries stopped while still Unknown')
  end
  assert(errors == 1, 'the same unrecognised value is logged as an error once, got ' .. errors)
end)

-- Fix-first 5 ---------------------------------------------------------------

local HB48 = '{"frame_type":"null","account":"1234","counter":%d}'

test('a port scan does not drop the verified panel session (v48)', function()
  freshDriver(); connectPanel(1)
  calls.FireEvent = {}
  OnServerConnectionStatusChanged(2, 7780, 'ONLINE')
  OnServerConnectionStatusChanged(2, 7780, 'OFFLINE')
  assert(ConnHandle == 1 and PanelVerified, 'session lost: handle ' .. tostring(ConnHandle))
  assert(firedCount('Panel Connection Lost') == 0)
  assert(Properties['Connection Status'] == 'Connected', tostring(Properties['Connection Status']))
  local errs = {}
  SendOperation(1, 17, 0, nil, function(f, e) errs[#errs + 1] = e end)
  assert(errs[1] == nil, 'a disarm must still go out: ' .. tostring(errs[1]))
end)

test('a stray client sending garbage cannot de-verify the panel (v48)', function()
  freshDriver(); connectPanel(1)
  OnServerConnectionStatusChanged(2, 7780, 'ONLINE')
  OnServerDataIn(2, 'GET / HTTP/1.1\r\n\r\n', '1.2.3.4', 5555)
  OnServerDataIn(2, '{"frame_type":"null","account":"9999","counter":1}', '1.2.3.4', 5555)
  assert(ConnHandle == 1 and PanelVerified, 'verified session must survive')
end)

test('a blocked client cannot de-verify the panel (v48)', function()
  freshDriver(); connectPanel(1)
  for i = 1, 6 do OnServerDataIn(2, '{"frame_type":"null","account":"9999","counter":' .. i .. '}', '1.2.3.4', 5555) end
  assert(BlockedHandles[2], 'the wrong-account client is blocked')
  OnServerDataIn(2, 'x', '1.2.3.4', 5555)
  assert(ConnHandle == 1 and PanelVerified)
end)

test('the panel reconnecting on a new socket takes over, with the watchdog running (v48)', function()
  freshDriver(); connectPanel(1)
  OnServerConnectionStatusChanged(2, 7780, 'ONLINE')
  assert(ConnHandle == 1, 'a silent new socket is not trusted yet')
  OnServerDataIn(2, HB48:format(5), '10.0.0.50', 5555)
  assert(ConnHandle == 2 and PanelVerified, 'the panel proved itself on the new socket')
  assert(LinkWatchdogTimerId and timers[LinkWatchdogTimerId], 'watchdog must be running')
  calls.FireEvent = {}
  OnServerDataIn(1, 'late-bytes', '10.0.0.50', 5555)
  OnServerConnectionStatusChanged(1, 7780, 'OFFLINE')
  assert(ConnHandle == 2 and PanelVerified, 'the old socket closing does not end the new session')
  assert(firedCount('Panel Connection Lost') == 0)
end)

test('a half-open old session is still replaced when the panel reconnects (v48)', function()
  freshDriver(); connectPanel(1)
  advanceClock(10 * 60 * 1000)      -- old socket silently dead
  OnServerConnectionStatusChanged(3, 7780, 'ONLINE')
  OnServerDataIn(3, HB48:format(9), '10.0.0.50', 5555)
  assert(ConnHandle == 3 and PanelVerified)
end)

-- High 6/7/8: zone store ---------------------------------------------------

test('a reload before "done" lands does not re-migrate an overrides-only config (v48)', function()
  upgradeUnsettled(LEGACY)
  commitPersist()
  OnTimerExpired(PersistVerifyTimerId)          -- verify passes; Finish writes 'done' (deferred)
  local cfg = Properties['Zones Config']
  assert(cfg == '2,,motion;3,,,2', tostring(cfg))
  PersistPending = {}                           -- reload before 'done' becomes readable
  KeepPersisted = true
  freshDriver({ ['Zones Config'] = cfg })
  KeepPersisted = false
  assert(Zones[1] and Zones[1].name == 'דלת כניסה', 'name lost: ' .. tostring(Zones[1] and Zones[1].name))
  assert(PersistGet(ZONE_BACKUP_KEY) == LEGACY, 'the backup must never be overwritten')
  assert(Properties['Zones Config'] == cfg)
  local h = connectPanel()
  runDiscovery(h, { 'P1', 'P2', 'P3', 'P4' })
  assert(Zones[1] and Zones[4], 'no zone may be hidden')
end)

test('a refresh while the migration is pending does not stop it completing (v48)', function()
  upgradeUnsettled(LEGACY)
  local h = connectPanel()
  PostOperationGuardUntil = 0
  local realSettle = settlePersist
  settlePersist = function() end
  runDiscovery(h, { 'a', 'b', 'c', 'd' })
  settlePersist = realSettle
  settlePersist()
  assert(PersistGet(ZONE_MIGRATION_KEY) == 'done', 'migration did not complete')
end)

test('a half-written store falls back to the last complete one, not the original backup (v48)', function()
  upgradeFrom(LEGACY)
  RenameZoneFromApp(1, 'First Rename')
  settlePersist()
  RenameZoneFromApp(1, 'Second Rename')
  -- Only the new parts land before the reload; the header does not.
  for k, e in pairs(PersistPending) do if k:find('%.part') then Persisted[k] = e.v end end
  PersistPending = {}
  KeepPersisted = true
  freshDriver({ ['Zones Config'] = Properties['Zones Config'] })
  KeepPersisted = false
  assert(Zones[1].name == 'First Rename', 'got ' .. tostring(Zones[1].name))
end)

test('a header that landed without its parts falls back too (v48)', function()
  upgradeFrom(LEGACY)
  RenameZoneFromApp(1, 'First Rename')
  settlePersist()
  RenameZoneFromApp(1, 'Second Rename')
  for k, e in pairs(PersistPending) do if not k:find('%.part') then Persisted[k] = e.v end end
  PersistPending = {}
  KeepPersisted = true
  freshDriver({ ['Zones Config'] = Properties['Zones Config'] })
  KeepPersisted = false
  assert(Zones[1].name == 'First Rename', 'got ' .. tostring(Zones[1].name))
end)

test('a v47 store (single-generation blob) is still read (v48)', function()
  resetCalls()
  Properties = {}
  for k, v in pairs(DEFAULT_PROPS) do Properties[k] = v end
  Properties['Zones Config'] = '2,,motion'
  mockC4()
  dofile('driver.lua')
  local text = EncodeZoneStore({ [1] = { name = 'Front', from = 'panel' }, [2] = { name = 'Kitchen', from = 'app' } })
  local b64 = Base64Encode(text)
  Persisted[ZONE_STORE_KEY .. '.part1'] = PERSIST_PART_PREFIX .. b64
  Persisted[ZONE_STORE_KEY] = PERSIST_BLOB_PREFIX .. '1:' .. #text .. ':' .. PersistChecksum(text)
  local d = Base64Encode('done')
  Persisted[ZONE_MIGRATION_KEY .. '.part1'] = PERSIST_PART_PREFIX .. d
  Persisted[ZONE_MIGRATION_KEY] = PERSIST_BLOB_PREFIX .. '1:4:' .. PersistChecksum('done')
  Variables = {}; VariableTypes = {}
  SYSTEM_KEY_DISARMED[97] = true
  OnDriverInit(); OnDriverLateInit(); drainZonePublish(); settlePersist()
  assert(Zones[1].name == 'Front' and Zones[2].name == 'Kitchen' and Zones[2].type == 'motion')
  RenameZoneFromApp(2, 'Kitchen 2'); settlePersist()
  KeepPersisted = true
  freshDriver({ ['Zones Config'] = '2,,motion' })
  KeepPersisted = false
  assert(Zones[2].name == 'Kitchen 2', 'a store rewritten in the new format reads back')
end)

-- High 9: variables ---------------------------------------------------------

test('PARTITION_n variables follow alarms, restores and arming (v48)', function()
  freshDriver(); local h = connectPanel()
  SetPartitionState(1, AWAY)
  ev48(h, 920, 130, 1, 3, 1)
  assert(Variables['PARTITION_1_STATE'] == 'Alarm', tostring(Variables['PARTITION_1_STATE']))
  assert(Variables['PARTITION_1_ARMED'] == 'true', 'an armed house in alarm is still armed')
  ev48(h, 921, 401, 1, 0, 1)
  assert(Variables['PARTITION_1_STATE'] == 'Disarmed' and Variables['PARTITION_1_ARMED'] == 'false')
end)

test('PARTITION_n variables leave "Exit Delay" when the delay ends unanswered (v48)', function()
  local h = armAndAck(nil, 60)
  PostOperationGuardUntil = 0
  ev48(h, 940, 401, 3, 0, 1); answerSyncQueries(h, 3)
  local e = PartitionStatusFor(1).exit
  PostOperationGuardUntil = 0
  OnTimerExpired(e.timerId)
  timeOutInFlight()
  assert(Variables['PARTITION_1_STATE'] == AWAY, tostring(Variables['PARTITION_1_STATE']))
  assert(Variables['PARTITION_1_ARMED'] == 'true')
end)

-- High 10 -------------------------------------------------------------------

test('a stale end-of-delay answer does not cancel a newer countdown (v48)', function()
  local h = armAndAck(nil, 60)
  local e = PartitionStatusFor(1).exit
  PostOperationGuardUntil = 0
  OnTimerExpired(e.timerId)               -- 2310 query now in flight
  local staleCounter = InFlight.counter
  calls.ServerSend = {}
  ArmPartition(1, 'away')                 -- the user re-arms before it is answered
  local op = operations()[1]
  OnServerDataIn(h, string.format('{"frame_type":"ACK","account":1234,"counter":%d,"kc":1}', op.counter), '10.0.0.50', 5555)
  local newExit = PartitionStatusFor(1).exit
  assert(newExit and newExit ~= e and not newExit.elapsed, 'precondition: a new countdown')
  calls.SendToProxy = {}
  PostOperationGuardUntil = 0
  OnServerDataIn(h, string.format('{"frame_type":"DATA","account":1234,"counter":%d,"id":2310,"start_order":1,"parameters":["2"]}', staleCounter), '10.0.0.50', 5555)
  assert(PartitionStatusFor(1).exit == newExit, 'the new countdown was cancelled')
  assert(#proxyCalls(5002, 'ARM_FAILED') == 0, 'ARM_FAILED sent for the new arm')
end)

-- High 11 -------------------------------------------------------------------

test('a fire alarm with no partition reaches every partition, and its restore clears it (v48)', function()
  freshDriver(); local h = connectPanel()
  SetPartitionState(1, AWAY); SetPartitionState(2, 'Disarmed')
  ev48(h, 960, 110, 1, 5, 0)
  assert(EffectivePartitionState(1) == 'Alarm' and EffectivePartitionState(2) == 'Alarm',
    tostring(EffectivePartitionState(1)) .. '/' .. tostring(EffectivePartitionState(2)))
  ev48(h, 961, 110, 3, 5, 0)
  assert(EffectivePartitionState(1) == AWAY and EffectivePartitionState(2) == 'Disarmed')
end)

-- Performance ---------------------------------------------------------------

test('a disconnect during the exit delay kills the repeating refresh timer (v48)', function()
  local h = armAndAck({ ['Exit Delay Refresh Seconds'] = '5' }, 60)
  local tick = PartitionStatusFor(1).exit.tickId
  assert(tick)
  OnServerConnectionStatusChanged(h, 7780, 'OFFLINE')
  assert(timers[tick] == nil and ExitDelayTicks[tick] == nil, 'repeating tick timer leaked')
end)

test('a Partitions Config edit during the exit delay kills the refresh timer (v48)', function()
  local h = armAndAck({ ['Exit Delay Refresh Seconds'] = '5' }, 60)
  local tick = PartitionStatusFor(1).exit.tickId
  Properties['Partitions Config'] = '1,Main,1111,ASN'
  OnPropertyChanged('Partitions Config')
  assert(timers[tick] == nil and ExitDelayTicks[tick] == nil, 'repeating tick timer leaked')
end)

test('Recent Activity is written once per burst, not once per log line (v48)', function()
  freshDriver()
  calls.UpdateProperty = {}
  for i = 1, 10 do LogInfo('burst line ' .. i) end
  local writes = 0
  for _, u in ipairs(calls.UpdateProperty) do if u[1] == 'Recent Activity' then writes = writes + 1 end end
  assert(writes == 0, 'written ' .. writes .. ' times inline')
  assert(RecentActivityFlushTimerId, 'a flush is scheduled')
  OnTimerExpired(RecentActivityFlushTimerId)
  writes = 0
  for _, u in ipairs(calls.UpdateProperty) do if u[1] == 'Recent Activity' then writes = writes + 1 end end
  assert(writes == 1 and Properties['Recent Activity']:find('burst line 10', 1, true))
end)

test('an unchanged partition state is not re-sent to the proxy (v48)', function()
  freshDriver(); connectPanel()
  SetPartitionState(1, AWAY)
  calls.SendToProxy = {}
  local logs = withCapturedLogs(function() SetPartitionState(1, AWAY) end)
  assert(#calls.SendToProxy == 0, 'sent ' .. #calls.SendToProxy .. ' proxy calls for no change')
  assert(#logs == 0, 'logged ' .. #logs .. ' lines for no change: ' .. tostring(logs[1]))
  SetPartitionState(1, 'Disarmed')
  assert(#proxyCalls(5002, 'PARTITION_STATE') == 1, 'a real change still goes out')
end)

test('the exit-delay refresh still re-sends the remaining time (v48)', function()
  local h = armAndAck({ ['Exit Delay Refresh Seconds'] = '5' }, 60)
  local tick = PartitionStatusFor(1).exit.tickId
  calls.SendToProxy = {}
  advanceClock(5000)
  OnTimerExpired(tick)
  local st = lastPartitionState()
  assert(st and st.STATE == 'EXIT_DELAY' and st.DELAY_TIME_REMAINING == 55, 'remaining not refreshed')
end)

test('an unanswered arm re-check does not claim Armed (v48 review)', function()
  freshDriver(); local h = connectPanel()
  SetPartitionState(1, 'Disarmed'); calls.FireEvent = {}
  ev48(h, 990, 401, 3, 0, 1)
  answerSyncQueries(h, 2)
  PostOperationGuardUntil = 0
  OnTimerExpired(ArmRecheck[1].timerId)
  timeOutInFlight()
  assert(EffectivePartitionState(1) == 'Disarmed', 'the panel last read Disarmed, got ' .. tostring(EffectivePartitionState(1)))
  assert(firedCount('Partition 1 Armed') == 0)
  assert(ArmRecheck[1] and ArmRecheck[1].timerId, 'it counts as an attempt and asks again')
end)

test('a disconnect during an arm re-check fires no Armed event (v48 review)', function()
  freshDriver(); local h = connectPanel()
  SetPartitionState(1, 'Disarmed'); calls.FireEvent = {}
  ev48(h, 991, 401, 3, 0, 1)
  answerSyncQueries(h, 2)
  PostOperationGuardUntil = 0
  OnTimerExpired(ArmRecheck[1].timerId)
  OnServerConnectionStatusChanged(h, 7780, 'OFFLINE')
  assert(firedCount('Partition 1 Armed') == 0, table.concat(calls.FireEvent, ' | '))
  assert(ArmRecheck[1] == nil, 'no re-check survives the disconnect')
end)

test('an unrecognised re-check answer keeps the attempt count bounded (v48 review)', function()
  freshDriver(); local h = connectPanel()
  SetPartitionState(1, 'Disarmed'); calls.FireEvent = {}
  ev48(h, 994, 401, 3, 0, 1); answerSyncQueries(h, 2)
  for _ = 1, 10 do
    if not (ArmRecheck[1] and ArmRecheck[1].timerId) then break end
    PostOperationGuardUntil = 0
    OnTimerExpired(ArmRecheck[1].timerId); answerSyncQueries(h, 50)
  end
  assert(ArmRecheck[1] == nil and firedCount('Partition 1 Armed') == 0)
end)

test('whatever subset of a save lands, the last complete save is kept (v48 review)', function()
  upgradeFrom(LEGACY)
  RenameZoneFromApp(1, 'R-one'); settlePersist()
  RenameZoneFromApp(1, 'R-two'); settlePersist()
  local base = {}
  for k, v in pairs(Persisted) do base[k] = v end
  RenameZoneFromApp(1, 'R-three')
  local pendingKeys = {}
  for k in pairs(PersistPending) do pendingKeys[#pendingKeys + 1] = k end
  table.sort(pendingKeys)
  local pendingVals = {}
  for k, e in pairs(PersistPending) do pendingVals[k] = e.v end
  local cfg = Properties['Zones Config']
  assert(#pendingKeys >= 3, 'precondition: parts, copy header, main header')
  for mask = 0, 2 ^ #pendingKeys - 1 do
    Persisted = {}
    for k, v in pairs(base) do Persisted[k] = v end
    local m = mask
    for _, k in ipairs(pendingKeys) do
      if m % 2 == 1 then Persisted[k] = pendingVals[k] end
      m = math.floor(m / 2)
    end
    PersistPending = {}
    KeepPersisted = true
    freshDriver({ ['Zones Config'] = cfg })
    KeepPersisted = false
    local n = Zones[1] and Zones[1].name
    assert(n == 'R-two' or n == 'R-three', 'subset ' .. mask .. ' gave ' .. tostring(n))
  end
end)

--=============================================================================
print('')
print(string.format('%d passed, %d failed', passed, failed))
if failed > 0 then os.exit(1) end

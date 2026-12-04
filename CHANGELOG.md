# Changelog

Driver versions are a single integer in `<version>` (and `DRIVER_VERSION` in
`driver.lua`, which the tests check for drift). Composer Pro only offers an
update when the version is **higher** than the installed one.

Note that changes to properties or `<capabilities>` are static device
metadata; those updates generally need a Director restart, while Lua-only
changes hot-reload.

---

## v66 — no false "Arm failed" when the panel arms a moment late

- **Fixed: "Arm failed" (twice in History) followed by "ARMED Stay" in the same
  minute.** The driver's countdown runs the configured exit time from the
  panel's ACK, then asks the panel what it did. The panel finishes arming a
  moment after that, so the first answer was still "disarmed" and the driver
  declared the arm failed just before it went through.
  - A "disarmed" at the end of the countdown is now followed by up to three
    more questions, 5 seconds apart, with the countdown held at 0. An arm
    reported meanwhile settles it. Only a partition still disarmed after
    that (about 15 seconds) is reported as a failed arm, once.
- v65 was a build that was never released (variable order); this version
  keeps the v62-v64 variable numbering.
- Why History showed two "Arm failed" lines for one failure is not known: the
  driver sends one.

Also in v66, from the field notes of homebridge-pima-force (same JSON
interface, observed on live panels):

- **The panel's refusal is readable.** The panel refuses with Hebrew text in
  Windows-1255 (e.g. "סגור/בטל אזורים!", close/bypass zones), which reached the
  log and the status line as raw bytes. NAK reasons are now decoded, and the
  arm-failed line shows the panel's own words (`panel says: ...`) when there is
  no zone to name.
- **Zones in alarm are known after a reload.** The zone-status read's Alarmed
  bit was only logged; it is now kept, so a leak or smoke zone in alarm is
  named on the arm-failed line even if the alarm happened before the reload.
- **No false "Disarm failed".** The panel refuses to disarm a partition that is
  already disarmed ("all partitions are disarmed"). The driver now asks the
  panel after a refused disarm and reports a failure only if it is not
  disarmed. The decision is made from the state, not from the text.
- **Home-X/Shabbat event (441) with qualifier 1 is no longer taken as a
  disarm.** Only qualifier 3 (arm) is documented; for anything else the
  driver asks the panel.

---

## v64 — arm failures name the zone in alarm, and say why

- **Fixed: the status line said only "Arm failed".** The driver named open
  zones only, and a leak sensor in alarm is in alarm, not open, so nothing was
  named; the panel's reason went to the log only.
  - Zones in alarm (burglary, fire, panic, medical, duress events with a zone)
    are now tracked until their restore and named like open zones:
    `Arm failed: הצפה מזווה -- bypass to arm`.
  - With no zone to name, the line says what happened: `refused by panel --
    check zones`, `no reply from panel`, `not armed at end of exit delay --
    check zones`, `panel not connected`, and so on.
  - The status line may be up to 96 bytes (was 64) and is never cut through
    a Hebrew letter.
- The colour of the line is set by the Control4 app, not the driver: it
  cannot be made red.

---

## v63 — a missed state check is not an error

- **Fixed: a misleading ERROR after v61.** When the panel did not answer a
  partition state question, the log said the partition "reads Offline in the
  app" even when its state was known and nothing had changed. Now:
  - The 5-minute state check (v61) is silent when unanswered: the known state
    stands and the next check asks again (Debug trace only).
  - Any other unanswered state question still logs an error, but only says
    "Offline" if the partition's state is actually unknown; otherwise it names
    the state that stands.
- The cause of the panel not answering is still unknown.

---

## v62 — a failed arm says why

- **Fixed: arming from Control4 with a zone open or in alarm appeared to do
  nothing.** The panel refuses the arm (its keypad says to bypass first), and
  the driver only sent Control4 a bare `ARM_FAILED`, which adds an "Arm
  failed" line to History but shows nothing at the time, cannot trigger a
  push, and gives no reason.
  - The partition's status line now reads e.g. `Arm failed: open הצפה מזווה
    -- bypass to arm`, until the next arm or disarm command or until the
    partition is armed.
  - New driver event **Arm Failed** and variable **ARM_FAILED_TEXT** (partition,
    open zones, and the panel's reason) for a push notification. The event is
    appended to the end of the list, so existing programming is unaffected.
  - Covers every way an arm fails: refused by the panel, no reply, still
    disarmed when the exit delay ends, an arm mode not enabled in Partitions
    Config. The zones named are those the driver knows to be open and not
    bypassed in that partition.

---

## v61 — the driver checks the panel's real state

- **Fixed: the app kept showing Armed / Burglary Alarm after the panel was
  disarmed at its keypad.** Nothing asked the panel again: the only re-check
  was for a partition whose state was Unknown, and an arm/disarm report
  without a partition number was dropped on purpose (applying it to a guessed
  partition could disarm a whole house in Control4).
  - Such a report now makes the driver ask the panel for each partition's
    state and apply the answer.
  - Every 5 minutes the driver also asks the panel for each partition's state.
    A difference is corrected, logged ("the panel says Disarmed, Control4 had
    ..."), and fires the partition's event, as if the panel had reported it.
    A confirmed disarm also clears a burglary alarm.
  - A partition in an exit delay, with an arm re-check pending, or with an
    arm/disarm command awaiting the panel is not checked, so a countdown is
    never cancelled by an early "disarmed".
- Not confirmed which report the panel sent for the keypad disarm in the field
  case; the periodic check corrects it within 5 minutes whatever it was.

---

## v60 — no "trouble cleared" on every driver load

- **Fixed: a "Trouble cleared" event (and push notification) every time the
  driver reloaded.** Whenever event notifications were enabled, which includes
  every driver load, the driver sent Control4 a trouble clear for "Event
  notifications disabled". That was a clean-up for a standing trouble that
  versions v31-v36 used to raise and that no longer exists. Since v51 the
  clear carries its text, so Control4 fired its native Trouble clear event for
  a trouble that was never raised. The clear is no longer sent. Real trouble
  clears (phone line, AC, battery, tamper, zone and the rest) are unchanged.

---

## v59 — unused zone slots are no longer added as zones

- **Fixed: Composer freezing for good right after the panel connects.** The
  panel names every unused zone slot "Zone N" ("אזור N"), so reading its name
  list returns up to 144 entries on a house with 35 real zones. The driver
  added all of them as `contact` zones: a "List Zones" showed 144 zones, 109
  of them placeholders (36 to 144), and the zone-info document sent to
  Control4 right after verification was about 21 KB instead of about 7 KB.
  Composer froze while Director handled it (the v57 step markers showed the
  freeze at that call).
  - A name that is just the placeholder for its own number ("Zone 36",
    "אזור36", spaces and reversed text included) is never added from the panel.
  - On load, zones an earlier version added from the panel under such a name
    are removed from the zone store (logged once). Zones you named, imported,
    renamed in the app or mention in Zones Config are never touched, including
    an imported placeholder such as zone 13.
  - A zone you name on the panel later is added automatically.
- Still printed (temporary): the v57 `step:` lines and the zone document
  start. v58's valid-XML clean-up is kept (harmless; the names were already
  valid).

---

## v58 — zone names are made valid XML before Director sees them

- **Fixed (probable): Composer freezing for good right after the panel
  connects (Log Level Info).** The v57 step markers showed the freeze starts
  at sending the zone-info document to Control4 (`ALL_ZONES_INFO`). That
  document carries every zone name, and the escaping only handled `& < > " '`.
  A control character (NUL padding) or a byte sequence that is not valid UTF-8
  (Hebrew in an older code page, a name cut mid-character) makes it invalid
  XML. Names now keep only characters XML allows: control characters are
  dropped and invalid UTF-8 becomes `?`. Valid Hebrew is untouched.
- Still printed (temporary): the `step:` lines from v57, and the start of the
  zone document (first 600 bytes, non-printable bytes shown as `\xNN`) before
  it is sent. If Composer still freezes, that line shows exactly what was sent.
  Not confirmed on a live Composer.

---

## v57 — diagnostic: step markers after the panel connects (temporary)

- **Diagnostic only.** Composer freezes for good right after
  `Panel verified`, at Log Level = Info. v53-v56 assumed Debug and were wrong.
  This build prints one `step: ...` line before each step that runs right
  after verification (state sync, zone sync, fault sync, exit time, zone
  discovery, the partition and zone info documents sent to Control4, and
  clearing each partition's zone list). If Composer freezes, the last `step:`
  line on screen names the step that hung. Remove once the cause is known.

---

## v56 — Last Raw Frame In can no longer freeze Composer

- **Fixed (probable): Composer freezing for good at Log Level = Debug, right
  after the panel connects.** At Debug the read-only `Last Raw Frame In`
  property becomes visible, and the driver wrote the whole text of every
  frame into it. The first answers after a connect are whole zone-name pages
  and fault lists, several KB each, with Hebrew names. Composer's property
  grid has to draw that in a single cell; nothing shows this at Info because
  the property is hidden there. The value is now one printable line of at most
  300 characters (anything else becomes `?`), cut after redaction so a PIN is
  never half-masked. The full frame is still in the Lua trace. Not confirmed
  on a live Composer.
- Builds v53, v54 and v55 (trace volume limits) were aimed at the wrong cause
  and were never released; this version replaces them and has none of their
  changes.

---

## v52 — the arm-mode question is asked again

- **Fixed: every arm from the app logged "mode query failed: timeout".** Right
  after the panel reports an arm, the driver asks which mode it armed in. In
  the field the panel did not answer that question during the exit delay; only
  the question asked after the delay was answered. The driver took the silence
  as "armed, mode unknown", showed a bare `Armed` and fired the `Partition N
  Armed` event seconds into an exit delay that can still be cancelled. It now
  asks again, up to three times in all (about 5 s apart), before settling for
  that. A real answer is used as soon as it arrives, so the event carries the
  right mode. Only a timeout is retried: a refusal (wrong code) or a dropped
  link falls back at once, as before. Worst case the fallback is about 10 s
  later than it was.

---

## v51 — the trouble clear names the trouble

- **Changed: `TROUBLE_CLEAR` now carries `TROUBLE_TEXT`**, the same text as the
  matching `TROUBLE_START` (for example "Phone line fault"), so the history can
  say which trouble was cleared instead of just "Trouble cleared". This is an
  extra parameter beyond the reference driver's. If your Control4 history still
  shows a bare "Trouble cleared", the proxy ignores it and this change has no
  effect; nothing else depends on it.
- **Added: `LAST_CLEARED_TYPE` / `LAST_CLEARED_TEXT`**, set on every trouble
  clear before the clear is sent. `LAST_TROUBLE_*` only changes when a trouble
  is raised, so a notification on the clear used to name whichever trouble was
  raised last, which is wrong with two troubles standing.
- **Fixed: Refresh Troubles could clear a zone cut/short.** The fault list has
  no entry for it (CID 144), so a list read treated it as gone. It is now
  cleared only by its own restore event, unless the list raised it.

---

## v50 — the rest of the panel's trouble reports

Before this, most panel troubles raised only `Unmapped Panel Event` with a log
warning, and none were read from the panel's fault list at connect except the
phone line and monitoring-station ones from v49.

**New events** (each with a Restored pair, and each also fires `Any Trouble`
and shows a trouble in the app)

- `Device Trouble` — expander, keypad, wireless receiver fault or tamper
  (CID 143/145).
- `Zone Wiring Trouble` — zone cut/short, tamper or anti-mask (CID 144).
- `Power Trouble` — expander AC loss, low battery, voltage or auxiliary
  voltage fault (CID 312/338/342).
- `Siren Trouble` — internal or external siren (CID 321/322).
- `Wireless Trouble` — wireless detector trouble, supervision loss, low
  battery (CID 373/381/384).
- `Jamming Detected` / `Jamming Cleared` — wireless jamming (CID 344).
- `Pre-Alarm` (CID 138), `Access Denied` (CID 421) and `System Inactivity`
  (CID 454), which are single events with no restore.

**Fault list** — the panel's fault list (parameter 2250) now drives AC loss,
low battery and every kind above, so a fault present when the driver connects
is reported. A kind missing from the list is cleared; for a kind still present,
only entries the list raised are cleared.

**Behaviour**

- Each expander, zone, siren and wireless device is tracked separately, so a
  second failure is not hidden behind the first. The app trouble clears when
  the last one is fixed. The text names the device, or the zone name for
  zone and wireless troubles.
- AC loss and low battery now share this code. Their events, alert texts and
  app troubles are unchanged; a repeated report of a fault that is already
  active is no longer raised twice.
- Not mapped on purpose: panel tamper (faults 3/4, already an alarm), invalid
  code (66), time not set (69) and the reserved IDs.
- Monitoring-station, phone, GSM and network faults are tracked once per kind,
  because the panel's event and its fault-list entry do not number the
  channel the same way. A second channel failing while the first is active
  does not raise a second event.

---

## v49 — phone line and network faults are reported

- **Fixed: a dead phone line was invisible to Control4.** The keypad showed
  "Telephone line voltage" while the driver reported nothing. The panel reports
  this as CID 351 (PSTN line / GSM module / network / SIM fault), which the
  driver did not handle at all. It now raises `Phone Line Trouble` /
  `Phone Line Restored` (new events) plus `Any Trouble`, and a proxy trouble.
  GSM and network faults raise `Any Trouble` and a proxy trouble.
- **Fixed: a fault already present at connect was never reported.** Events only
  arrive when something changes. The driver now reads the panel's fault list
  (parameter 2250) after every verified connect and on *Refresh Troubles*, and
  raises or clears the phone line, GSM and network troubles to match.
- A failed report to the monitoring station (CID 350, faults 30-38) is also
  read from the fault list at connect, and shares one state with the CID 350
  event so it is raised once. `Communication Trouble` / `Restored` unchanged.

---

## v48 — fixes from the v47 code review

**Alarms and arming**

- **Fixed: a burglary alarm never fired Any Alarm.** Only `Partition N Alarm`
  fired, or `Unmapped Panel Event` when the panel named no partition. A
  notification on Any Alarm therefore sent nothing for an intrusion. It now
  fires, with `ALERT_TYPE` = `Burglary` and the zone name in `ALERT_TEXT`.
- **Fixed: an arm could end as "Disarmed".** The panel reports an arm when its
  exit delay *starts*, while it still reads Disarmed. The follow-up check then
  applied Disarmed, cancelled the countdown and fired `Partition N Disarmed`.
  Now the driver leaves the state alone and asks again after the exit delay
  (up to three times). An armed answer fires the arm event then; if the panel
  never reads armed, nothing is fired.
- **Fixed: a burglary alarm stayed on the shield after a disarm** when the
  panel sent no restore, and entering the code in the app could not clear it.
  A confirmed disarm now clears the burglary alarm. Fire, medical, panic and
  duress still wait for their own restore.
- **Fixed: a fire, medical or panic alarm with no partition never reached the
  shield.** It is now shown on every configured partition, and its restore
  clears it everywhere.
- **Fixed: re-arming quickly could cancel the new countdown** and report
  `ARM_FAILED`, when the answer for the previous countdown arrived late. That
  answer is now ignored.
- **Fixed: more ways to get stuck Offline.** An exit delay ending with an
  unrecognised or "partition does not exist" answer, or a retry answered with
  an unrecognised value, left the partition Unknown with no retry. They now
  retry like a failed query. The same unrecognised value is logged once.
- **`PARTITION_n_STATE` / `_ARMED` are now updated on every change**,
  including alarms, restores and the end of an exit delay. `_ARMED` follows
  the panel's arm state, so it stays `true` during an alarm on an armed house.
- Editing Partitions Config while connected now re-reads the partition states
  straight away.

**Connection**

- **Fixed: any TCP connection to the listen port dropped the panel session.**
  A port scan or network probe that opened and closed the port caused
  "connection lost", Offline and refused arm/disarm until the panel's next
  frame. While a session is live, a new connection now takes over only once it
  sends a frame with the configured account, which the panel does at once
  when it really reconnects. A blocked client can no longer de-verify the
  panel, and a session adopted from incoming data now has its link watchdog.

**Zone store**

- **Fixed: a reload at the wrong moment of the migration could empty the
  store** and hide every zone. The driver now recognises that the migration
  already finished, and never overwrites the backup of your original Zones
  Config.
- **Fixed: Refresh Zones From Panel during a pending migration stopped it
  completing.**
- **Fixed: a save interrupted by a reload lost every rename since the
  migration.** Saves now alternate between two copies, so an incomplete save
  falls back to the previous one. Stores written by v47 are still read.

**Performance** (see `docs/PERFORMANCE.md`)

- The exit-delay refresh timer no longer leaks on a reconnect or a Partitions
  Config edit.
- Recent Activity is written once per burst instead of once per log line.
- An unchanged partition state is not re-sent or re-logged. A full
  arm/disarm cycle went from 85 Director calls to 69.

**Tests**

- 34 new regression tests, one or more per finding. The suite now runs under
  Lua 5.1, the controller's version (four tests used `\x` escapes that 5.1
  does not have), and `build.sh` prefers `lua5.1`.

## v47 — the partition no longer gets stuck Offline after a restart

Field report: after a Director restart the app showed **Trouble created →
Communication trouble → Trouble cleared**. After that the partition stayed
**Offline** and couldn't be armed or disarmed, even though zone events kept
arriving in History.

- **Fixed: a failed state check left the partition Offline indefinitely.**
  When the panel connects, the driver asks it once for each partition's
  state. Right after a restart the panel is busy delivering everything it
  saved up during the outage, and that one question can time out. The driver
  logged `state query FAILED`, left the partition Unknown (Offline in the
  app), and **never asked again**. Offline blocks arming, so the only thing
  that could have corrected it, an arm or disarm, couldn't happen from the
  app. A deadlock.
- **The driver now keeps asking while any partition is Unknown and the panel
  is connected:** after 10 s, 30 s, 60 s, then every 5 minutes. It stops as
  soon as every partition has a state, and on disconnect.
- **It also asks immediately when the panel reports its communication
  restored.** That's exactly when the first question is likely to have been
  missed.
- The trouble sequence itself was correct. While Director restarted the panel
  couldn't reach it, raised its own communication trouble, and reported the
  trouble and the restore once it reconnected.
- The *"Set the 4th field of each Zones Config entry"* log line is now quiet
  on a single-partition system. Leaving the partition out is the intended
  form since v43. With several partitions it still points out zones on the
  fallback partition, with the correct override syntax.
- Tests reproduce the field sequence: the first state check times out while
  zone events keep arriving, then a retry succeeds and the app leaves
  Offline. They also cover back-off timing, stopping on disconnect, and the
  communication-restored trigger.
- Repo: restored the missing `docs/COMPOSER-GUIDE.md` (it rebuilds the
  committed Documentation tab byte for byte), and brought
  `tests/test_driver.lua` up to date.

## v46 — one cause behind three field failures

Field log from v45:

```
ERROR: Persistent storage changed what was written to pima.zones.v1.part1: came back as a nil.
```

- **The real cause: on this controller, a value written with
  `PersistSetValue` becomes readable only some time later.** A brand-new
  key read straight back is empty. That explains all three reports:
  - **v43:** the read returned the *previous* value, decoded into a table.
  - **v44:** the read returned the *previous* value as text, so it looked
    "changed."
  - **v45:** the key was new, so the previous value was nothing.

  **Storage was working the whole time; the driver checked too early.**
  v44's and v45's changes treated symptoms. They stay because they're
  harmless and guard against real hazards (JSON decoding on read, escape
  processing, length limits), but they weren't the problem.
- **Writes are now checked later, not in the same moment.** The first check
  is 5 seconds after a write, then 30 and 120 seconds if the data hasn't
  landed. The result is logged either way, and on failure it names exactly
  which value differs and how.
- **The migration is two-phase.** It writes the backup and store, keeps
  running on your full Zones Config (the app is identical either way), and
  shortens Zones Config only once storage confirms the save. If storage
  never confirms during this load, nothing changes and the next load tries
  again. A panel refresh that finishes before confirmation still hides zones
  your old list left out, and those `N,,hidden` entries survive the rewrite.
- **Fixed: a Composer edit could be silently undone.** The driver remembers
  what it last wrote to a property so it doesn't rewrite the same value. When
  you edited that property in Composer, the memory went stale, and a later
  driver write that matched the old value was skipped. That could leave a
  stale name override in place after a rename from the app. The memory is now
  cleared on every edit.
- **Tests:** the persistence mock now applies writes late, as this controller
  does. Every earlier mock applied them instantly, which is why three rounds
  of fixes passed offline and failed in the field. Tests cover the moment
  before confirmation, a controller slower than the first check, storage that
  never confirms, and a controller that applies writes immediately.

## v45 — zone storage that the controller cannot alter

Field log from v44:

```
ERROR: Zone store did not read back as written (Director returned a string)
```

- **v44's prefix worked, but the text still came back changed.** Director now
  returned a string rather than a table, but not the one written. The
  driver's own encoding round-trips the zone list exactly, as a test with
  quote marks (ממ"ד), backslashes, Hebrew and padded names proves. So the
  change happens in storage, and the log didn't say how.
- **Stored values are now immune to every likely cause at once:**
  - **base64:** only A–Z, a–z, 0–9, `+`, `/`, `=`. Nothing is left for escape
    processing, character-set conversion or a JSON reader to touch. It uses a
    pure-Lua implementation, not `C4:Base64Decode`, which is known to
    mishandle short input.
  - **parts of at most 600 characters,** so a length limit can't cut one off.
  - **a header written last** with the length and a checksum, so a half-written
    or altered value is never trusted.
- **Every part is read back after writing.** If storage still changes
  anything, the log names the part, both lengths and the first differing
  position, so a further failure is a diagnosis rather than another guess.
- **A damaged store after a completed migration is rebuilt from the backup** of
  your original Zones Config. Falling back to the shortened Zones Config alone
  would have shown every zone as "Zone N".
- v43 and v44 formats are still read, so no data is stranded.
- Tests now run the migration against storage that caps length at 1000
  characters, processes backslash escapes, and decodes JSON, singly and all
  together, including across a reload.

## v44 — the zone store on a real controller

Field log from v43:

```
WARNING: Persistent key pima.zones.v1 held a table, not the expected text; ignoring it
ERROR: Zone store did not read back as written; zone changes will not survive a reload
Zones: added 35 new zone(s) from the panel: 1, 2, 3, ... 35.
```

- **Fixed: the controller hands stored JSON back as a decoded Lua table.**
  v43 stored the zone list as JSON text and verified the save byte for byte,
  so on this controller every save "failed". The migration's safety check
  caught it and changed nothing, so **Zones Config was never shortened and no
  data was lost**. But the migration never completed, and each connection
  re-stored the panel's zones without the step that hides zones your old list
  left out.
- Every value is now stored as **prefixed text that no JSON reader will
  parse** (`PIMAZONES1:` for the store, `PIMATEXT1:` for the backup and
  flags). The driver's own lenient JSON reader turns `1,Front Door,...` into
  the number `1`, and Director's may too.
- **Read-back compares content, not bytes**, and accepts the store in any
  form: prefixed text, v43's unprefixed JSON, or an already-decoded table.
- **Recovery:** the migration flag, which is written only after a verified
  migration, now decides whether to migrate. v43 left a store with panel
  names and no flag, so v44 completes the migration on its first load: your
  names win, Zones Config is shortened, and zones outside your old list are
  hidden on the next refresh. A test reproduces that exact field state.
- "N new zone(s)" now means **new to the app**. v43 announced all 35 zones
  of an existing install as new.
- **Tests:** the persistence mock now decodes JSON on read the way this
  controller does. v43's mock returned strings verbatim, which is how a check
  that fails on hardware passed offline — the same lesson as v40's permissive
  variable mock.

## v43 — zones out of the property grid, and a real Documentation tab

### Zone store

- **The zone list no longer lives in Composer properties.** Through v42 it
  was the whole Zones Config string (about 1.7 KB for 40 Hebrew-named zones)
  plus a copy in Discovered Zones, redrawn by Composer on every write and
  edited in a one-line box. Zone numbers and names now live in DriverWorks'
  persistence store, which survives driver updates and Director restarts and
  is not shown in Composer.
- **Zones come from the panel automatically.** Once per driver load, on the
  first connection, the driver reads the zone names and adds zones it does not
  know. It never renames a known zone and never removes one; a zone the panel
  stops naming is reported instead. **Refresh Zones From Panel** does it on
  demand.
- **Zones Config is now overrides only**, with empty fields keeping the stored
  value: `5,,motion`, `7,,,2`, `12,New Name`, and new `9,,hidden` to remove a
  zone from the app.
- **Upgrading needs no setup.** On first load the old Zones Config is backed
  up verbatim, imported, verified by reading it back, and only then shortened
  to your real changes (for example `2,,motion;3,,,2`). Manual types and
  partitions carry over; the zones in the app are identical, which a test
  checks field by field. Zones the panel has but your old list left out are
  added as `N,,hidden` on the first refresh, so they stay out of the app as
  before. If saving or verification fails, or the controller
  has no persistent storage, nothing is changed. **Restore Zones Config** puts
  the original back.
- New actions **List Zones** (full table in the log, with where each value
  came from) and **List Recent Activity**. New read-only **Zones Summary**
  property. Removed: the **Discovered Zones** property and **Apply Discovered
  Zones** action. **Discover Zone Names** is renamed **Refresh Zones From
  Panel**; the old name still works.
- A rename in the app is stored and survives reloads, and drops any name
  override for that zone so the rename actually shows.
- **Recent Activity** shows only the newest 5 entries (was 25). It is
  rewritten on every Info log line, so its size is what Composer redraws each
  time; **List Recent Activity** prints all 25.

### Documentation tab

- **Fixed: Composer showed the Documentation tab as plain text.** The
  documentation was inline text inside `<documentation>`, which Composer shows
  unformatted. It is now an HTML file in the package
  (`www/documentation/index.html`), referenced with `file=`, the same
  convention a maintained public driver template uses.
- Rewritten as an installer guide: panel and driver setup, zones and
  overrides, the app (exit delay, status line, Functions menu), programming
  and notifications, troubleshooting. The property, action and event tables
  are **generated from the driver definition**, so they cannot drift from the
  build. Self-contained: no remote stylesheet, font or script.
- `build.sh` now keeps the `www/` path inside the `.c4z` and fails the build
  if the file driver.xml names is missing. Building needs `pip install
  markdown`.

## v42 — exit-delay countdown, and a Director-load review

### Exit delay

- **Added: the app now shows the exit delay as a live countdown**, with its
  Cancel button, after you arm from the app or from programming. The length
  is read from the panel (exit time, parameter 180) — there is nothing to
  type in, and a panel with no exit delay configured shows no countdown.
- When the countdown ends the driver **asks the panel** what happened.
  Armed is shown armed. If the panel is still disarmed — an open zone at the
  end of the delay, typically — the app is told the arm **failed**, instead of
  being left on a countdown that ended in nothing. No answer shows Unknown,
  never a guessed Disarmed.
- Pressing Cancel, disarming at a keypad, or losing the panel ends the
  countdown; an alarm outranks it. A panel "armed" report does **not** end it,
  since the panel may report the arm at the start of its exit delay.
- New properties: **Exit Delay Countdown** (`Auto - all arm modes` /
  `Auto - Away only` / `Off`) and **Exit Delay Refresh Seconds**.
- **Two things this build cannot know and needs one field test for:** whether
  Navigator counts down by itself from the remaining time (the assumption —
  the driver sends it once), and when the panel reports its arm event. If the
  number in the app sits still, set **Exit Delay Refresh Seconds** to 1–5.
  The design does not depend on either answer.
- Scope: the countdown starts when an arm **this driver sent** is ACKed. An
  arm made at the keypad shows none.

### Director load (see [docs/PERFORMANCE.md](docs/PERFORMANCE.md))

- **Fixed: hidden diagnostic properties were written on every zone event.**
  2.5 blocking `UpdateProperty` calls per event for properties nobody can see
  unless Debug is on — more than the useful work. A zone open+close pair drops
  from **13 Director calls to 8**. Rare events still write them.
- **Fixed: every arm and disarm left a stale 5-second timer running** after the
  panel had already answered.
- Measured, not assumed: CPU is ~0.1 ms per zone event, memory is flat over
  20,000 events, and there is no polling. The profiling harness is committed
  as `tests/profile_director_calls.lua`.

## v41 — the app catches up with a disarm immediately

- **Fixed: the shield stayed on "Armed" for a few seconds after disarming.**
  An ACK means "command received", not "system disarmed", so the driver has
  never moved the shield on an ACK — it waited for the panel to report the
  disarm as its own CID 400/401 event, which the panel sends on its own
  schedule. Correct, and slow enough that someone would tap disarm twice.
  On an ACK the driver now **asks** the panel: one system-key read
  (parameter 2310), the same authoritative query the cold sync uses. Still
  not a guess — the shield moves when the panel says it moved, without
  waiting for the panel to volunteer it. This is v26's bypass rule (verify;
  never trust an ACK) applied to arming.
- The read is spaced by the queue's existing 500 ms post-`OPERATION` pacing,
  so it needs no delay of its own, and it is sent with events suppressed —
  the panel's own event still fires the programming event, so nothing
  doubles.
- **Deliberately not done for arming.** An arm has an exit delay, during
  which the panel legitimately still reads disarmed. Reading back there would
  paint "Disarmed" over a system that is arming correctly — the
  wrong-direction error this driver exists to avoid. A test asserts the arm
  path stays silent.
- A disarm the panel ACKs but does not apply is now reported in the log,
  naming the likely cause (a code without rights to that partition). It is
  deliberately **not** escalated to `DISARM_FAILED` on the widget: the
  panel's own event may still be in flight, and a false "disarm failed" is
  worse than a slow one.
- Tests: fixed a set of existing tests that fed frames on a nil handle —
  `freshDriver()` returns nothing, so they were exercising the driver's
  unverified path rather than the one they named. Found while verifying a
  new test was passing for the right reason; it was not.

## v40 — the BOOL variables never worked

- **Fixed: `PANEL_CONNECTED`, `EVENTS_ENABLED` and `PARTITION_n_ARMED` have
  been failing every write since v30.** Director's variable API takes strings
  only — it rejects a Lua boolean with *"strValue should be a string"* — and
  all three were being set with real booleans. The `pcall` around the write
  kept the driver up, and until v32 made variable failures loud there was
  nothing in the log to say so either. For nine versions those three
  variables held nothing, so any notification text or programming condition
  referencing them read empty. The STRING variables (`PARTITION_n_STATE`,
  `ALERT_*`, `LAST_TROUBLE_*`) were never affected. Programming built against
  the BOOL variables will start working with no change on your side.
- **Fixed the cause, not just the call sites.** Every value now passes
  through one coercion (`VariableValueString`), booleans rendering as
  `true` / `false`.
- **The test mock now rejects a non-string exactly as Director does.** This
  is what let the bug live: three tests asserted `Variables['X'] == false`
  and passed, because the mock stored whatever it was handed. A mock more
  permissive than the runtime is worse than no test — it certifies the
  broken behaviour. Those assertions are corrected and the boundary is now
  enforced for every call site, present and future.

## v39 — init is synchronous again, and measured

v36 moved driver init onto a timer to fix a ~50 second Composer freeze.
v38 then had to patch two races that created. That is the wrong trade for a
security driver: it swaps a guaranteed annoyance for a rare wrong answer
about whether a house is armed.

- **Init is synchronous again.** When `OnDriverLateInit` returns, the driver
  is fully loaded — no window in which a panel frame can interleave with a
  half-built driver, and no timer whose loss leaves it stranded. The v36
  staging, the v38 rescue path and the v38 seed race all go away with it,
  because none of them can happen any more.
- **The freeze is treated as a volume problem instead.** On a 40-zone,
  one-partition install the load callback made **55** blocking Director calls
  at v35; it now makes **36**, and no per-zone call touches it at all:
  - **No zone batch runs inline.** v13 left the first batch synchronous as a
    compromise. Zone publishing was always the one deferral with no
    correctness question attached — a zone *inventory* arriving 50 ms later
    cannot mis-state whether the house is armed, which is exactly the
    distinction v38 had to learn the hard way.
  - **Partition variables are declared only for partitions that exist.** A
    one-partition house was paying four extra `AddVariable` round trips per
    load to create variables for partitions it does not have — and Composer
    offered them in the programming picker as though it did.
- **Every load now reports where its time went**, at Info:
  `init timing: variables 000ms, visibility 000ms, proxies 000ms, zones 000ms,
  TOTAL 000ms`. The "0.4s per Director round trip" this project has been
  optimising against came from a single v13 observation and has been
  extrapolated across five versions without recheck. The next cut should be
  aimed at whichever phase that line actually implicates — the largest
  remaining block is 12 `SetPropertyAttribs`, and whether that is 5 seconds
  or 50 milliseconds is currently unknown.
- The load-callback test is now a **budget** (40 calls) rather than a
  deferral check. Cut calls; do not move them.

## v38 — hardening the deferred init

Two risks the v36 deferral introduced, found by going looking for them
rather than by hitting them in the field.

- **Fixed: init could overwrite live partition state with `OFFLINE`.** The
  `PARTITION_STATE_INIT` seed is `OFFLINE` because at load time the driver
  genuinely does not know the state. Once that seed moved onto a timer, a
  panel reconnecting inside the window could report *Armed Away* first — and
  the seed would then paint an armed house as offline until the next sync.
  The seed is now skipped in favour of the real state when the panel has
  already verified.
- **Added a rescue path if the init timer is ever lost.** A dropped timer
  left the driver permanently half-loaded — no variables, partition proxies
  never enabled — with a connected panel and nothing in the log pointing at
  the cause. A verifying panel now completes init inline and says so at
  Warning level. It costs nothing on the normal path and only runs when
  something has already gone wrong.

## v37

- **The mute indication moved to the app's partition status line** — the line
  on the Status tab below the lock indicator. While events are muted it reads
  `Notifications OFF`.
- **Removed the standing "Event notifications disabled" trouble** that v31
  used for this. It asserted a fault on a panel that has none, and since v35
  gave troubles stable identifiers it also took a slot in a list meant for
  real conditions. The *clear* is still sent on every enable, so a driver
  upgraded from v31–v36 while muted does not leave a phantom trouble behind.
- **Bypassed zones are named on the same line** — `Bypassed: Patio Door`, or
  `Bypassed: 5 zones` past three. A bypass is a disabled detector; Control4
  shows it per zone on the Zones tab, where noticing it means going to look.
  A bypassed **Quiet** zone is named too: that setting silences open/close
  chatter, and was never meant to hide a bypass.
- **Partition Display Text** is no longer an experiment. It is the fixed
  prefix of the line, so an installer label and the driver's status coexist:
  `Ground Floor | Bypassed: Patio Door`.
- Settled the v24 question: `DISPLAY_TEXT` does **not** fill the Zones-tab
  `UNKNOWN` header. It renders on the Status tab. Nothing further on the
  driver side will change that header.

## v36

- **Fixed: Composer Pro froze for ~50 seconds on every driver update.** v13
  batched the per-zone publishing off the driver-load callback for exactly
  this reason, but everything added since went straight back onto it — 12
  `AddVariable` calls (v30–v35), 12 `SetPropertyAttribs` (v15), the partition
  notifications and the first zone batch. Each one is a blocking Director
  round trip, and on a 40-zone install that measured **55 of them before
  `OnDriverLateInit` returned**, which is the thread Composer waits on.
  None of that work has to finish before the callback returns, so it now runs
  on a short timer instead: **2 blocking calls at load, down from 55.**
- The deferred work is split into three stages, one per timer tick, so it does
  not simply move a multi-second block onto Director's own thread. A stage
  that throws is logged and the remaining stages still run — a driver whose
  partition proxies were never enabled is unusable, and that must not depend
  on a cosmetic stage succeeding first. If no timer can be created the work
  still runs inline, because a driver that skipped its init would be worse
  than a slow one.
- A regression test now **counts** the blocking calls made by the load
  callback and fails if the number creeps back up. Counting is the only guard
  that holds; the previous fix was correct and still regressed, because
  nothing stopped the next feature from adding one more call to that path.

## v35

- **Fixed: two `Force::TROUBLE_TYPE` variables in Composer.** The security
  panel proxy already declares its own `TROUBLE_TYPE`; v32 added driver
  variables with the same names on top of it, so Composer showed two entries
  with no way to tell them apart — and the one referenced in notification
  text was the proxy's, which this driver does not populate. The driver's
  pair is renamed **`LAST_TROUBLE_TYPE`** / **`LAST_TROUBLE_TEXT`**, which
  cannot collide. A test now asserts no driver variable takes a
  proxy-declared name.
- **Fixed: every trouble was sent with `IDENTIFIER = 0`.** That is how the
  proxy tells standing troubles apart, so they overwrote each other: with
  mains power and low battery both active, clearing either cleared the single
  id-0 trouble and the other silently vanished from the app while still being
  a real condition. Each trouble now has its own stable identifier.
- `TROUBLE_CLEAR` now carries `IDENTIFIER` alone, matching the shipped
  reference driver's parameters exactly.

## v33 / v34 — event correctness review

Prompted by alarm and trouble events firing with no fault behind them.

- **Fixed: a reconnect replayed the panel's event buffer as live events.**
  PIMA's spec has the panel buffer events and report them once a connection
  is up, and resend anything un-ACKed. The guard against that was a single
  remembered key, *cleared on every connect* — so a reconnect re-fired
  alarms and troubles for things that had already happened, and any
  notification wired to them fired again. Replaced with a bounded,
  time-windowed set that deliberately survives reconnects.
- **Fixed: a retransmit arriving after any other event was dispatched
  again.** Single-slot dedupe only caught back-to-back repeats.
- **Fixed: routine panel housekeeping fired `Unmapped Panel Event`.** The
  periodic test (CID 602), power-up, programming change, manual test,
  time/date change and remote upload are normal operation; they are now
  named in the log and raise nothing. Genuinely unrecognised events still
  fire `Unmapped Panel Event`, and now also log at Warning.
- Removed a dead `panelWide` variable in the burglary path that could only
  ever be false, and a stale comment on `PartitionTargets` that described
  partition 0 fanning out to every partition — behaviour deliberately removed
  as a safety fix, and the comment was inviting someone to restore it.

## v32

- **Fixed: trouble restores also fired `Any Trouble`**, so every mains
  flicker or comms blip produced two notifications instead of one. Alarms
  were already scoped to the new condition only; troubles now match.
- **Added `TROUBLE_TYPE` and `TROUBLE_TEXT` variables.** Notification text
  referencing them resolved empty because they had never existed. They are
  set alongside `ALERT_*` on every trouble, and unlike `ALERT_*` they survive
  a later alarm, so "the last trouble" and "the last thing that happened" are
  separately available.
- **Fixed: variable failures were silent.** `AddVariable` and `SetVariable`
  were wrapped in `pcall` logging only at Debug, so if variable creation
  failed the only symptom was notification text resolving empty with nothing
  in the log to explain it. Both now report at Error level and say that
  notification text will be empty as a result.
- Added a **Report Variables** action that reads every variable back from
  Director and logs it, so an empty notification is answerable from one log
  line rather than by guesswork.
- Alerts are never published with empty text: a blank value falls back to the
  alert type.

## v31

- Added **Disable Event Notifications** / **Enable Event Notifications** to
  the app's Functions menu, for muting a panel that has started
  machine-gunning events.
- Muting gates `C4:FireEvent` only, through a single `FireDriverEvent`
  choke point. **Live state is never muted** — the shield still shows ALARM,
  zones still update. Silencing the notification about an alarm is
  reasonable; silencing its display is not.
- While muted the driver raises a standing panel **trouble**, so the mute is
  visible in the app rather than silent, and it publishes an
  `EVENTS_ENABLED` variable for programming.
- The mute **auto-re-enables** after **Event Mute Minutes** (default 60), and
  a driver reload always comes back un-muted. A forgotten mute on a security
  system is its own hazard.

## v30

- **Two programming scripts instead of forty-four.** Added consolidated
  **`Any Alarm`** and **`Any Trouble`** events that fire alongside the
  specific ones, so a complete push-notification setup is two scripts rather
  than one per condition.
- Added **`Panel Connection Lost`** / **`Panel Connection Restored`** events.
  The link watchdog already detected this; there was simply nothing to
  program against, despite an unreachable panel meaning the system is not
  being monitored.
- Added driver **variables** — `ALERT_TYPE`, `ALERT_TEXT`, `PANEL_CONNECTED`,
  and `PARTITION_N_STATE` / `PARTITION_N_ARMED` — so programming can test
  partition state directly instead of maintaining a Variables-agent boolean
  by hand, and so notification text can name what happened if the agent
  supports interpolation. Added at runtime, so they need no static metadata.
- **Fixed:** `PanelWasConnected` used the self-preserving `X = X or false`
  idiom, which would have kept `true` across a driver reload and suppressed
  the first `Panel Connection Restored`.
- Tests: one asserting every function the driver calls by name exists (a
  helper that failed to insert passes `luac -p` and only breaks at runtime),
  and one asserting every fired event is declared in `driver.xml`.

## v29

- Corrected the **Non-Bypassable Zones** description, which claimed the
  property put a bypass control on a zone in the app. It does not — Control4
  has no such control (see v28). Behaviour unchanged.

## v28

- Added **Bypass Open Zones** and **Clear All Bypasses** to the app's
  Functions menu, after confirming from Control4's user guide that the Zones
  screen has **no per-zone bypass control** — tapping a zone was never going
  to bypass it. Both are scoped to the partition whose menu was opened,
  respect Non-Bypassable Zones, and go through bypass verification.

## v27 — validated against PIMA's specification

- **Fixed: CID 400 (arm/disarm by master code) was unhandled.** Only 401
  (user and remote codes) was. Arming or disarming with the master code
  reported nothing, so the app kept showing the previous state until a later
  sync corrected it.
- **Fixed:** system key `1` means *Partition Not Exist*, not an unknown arm
  code. It was logging an error on every sync for a partition that simply is
  not configured on the panel.
- **Fixed:** faults now decode to readable text via the spec's 98-entry fault
  table, instead of being reported as raw hex.
- **Changed:** Arm All / Disarm All send one operation to `partition: 0`, the
  panel's documented all-partitions target, instead of one frame per
  partition — falling back to per-partition when a partition is restricted
  from arming Away.

## v26

- **Fixed: a bypass ACK is not proof the bypass was applied.** A zone
  cancelled in technician programming is acknowledged and then not bypassed.
  Every bypass write is now read back and the app is told what the panel
  reports, not what was requested. Unapplied bypasses are reported as
  failures; a failed *clear* re-arms the safety auto-clear.

## v25

- Added the app's **Functions** menu (`<functions>` capability): Check
  Status, Arm All, Disarm All, Refresh Troubles. Every entry is backed by a
  real panel command.
- Added **Non-Bypassable Zones**, enforced driver-side wherever a bypass
  originates. Clearing a bypass is never blocked.
- Emergency (fire / medical / police / panic) deliberately left disabled:
  PIMA's protocol has no command to raise one.

## v24

- Added **Partition Display Text**, an experiment against the Zones-tab
  `UNKNOWN` header using the `DISPLAY_TEXT` notify.
- Documented the confirmed finding that `ZONE_STATE` drives both the app's
  History rows and the live zone list, so the two cannot be separated.

## v23

- **Quiet Zones** now accepts zone **numbers** as well as type words, since
  the app draws `motion` and `interior` identically and a type word could
  match nothing silently. The log now names the zones it silenced, or warns
  that the setting matched none.
- A quiet zone publishes as closed and is never seeded with a live status.

## v22

- **Fixed:** zones could resolve to *no* partition — published with an empty
  `<partitions>` field and no `HAS_ZONE` — whenever two or more partitions
  were configured and a zone's config omitted its partition. They now fall
  back to the lowest configured partition, and the fallback is reported.
- Added **Quiet Zones** and **Zone State Reporting** to control what reaches
  the app's History.

## v21 — validated against a second implementation

- **Fixed: zone status (parameter 2149) was decoded with the wrong model.**
  It is a *sparse* list where the zone number is packed into the low byte and
  a 16-bit status field sits above it — not one value per requested zone. The
  earlier "truncated response" diagnosis was wrong.
- **Fixed:** arm operations send `order: 1` (was `0`), matching validated
  panel traffic. Disarm keeps `order: 0`.
- **Changed:** Link Timeout default 90s → 600s. The panel's real heartbeat
  cadence is about four minutes, so 90s risked false disconnects on a healthy
  panel.

## v20 and earlier

Earlier versions predate this changelog. The significant work, documented in
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md):

- **v19** — system key `2` confirmed as Disarmed against a real panel.
- **v18** — removed an unjustified "unknown system key means disarmed"
  default, which could show an armed house as disarmed.
- **v16** — log levels; `SET_ZONE_INFO` handling; a link watchdog for
  half-open sockets that left the driver reporting Connected forever.
- **v15** — diagnostic properties hidden from the config grid; partition
  state seeded and then restated live.
- **v14** — property-write deduplication, after the properties panel became
  unusable during zone-event bursts.
- **v13** — zone inventory published across timer ticks instead of in one
  blocking burst, fixing a ~40 second Composer freeze on every driver update.
- **v12** — the partition document is republished when a partition's state
  changes, fixing a header stuck on `Unknown`.
- **v1–v11** — initial implementation: TCP listener, JSON protocol engine,
  security proxies, arming, zones, bypass, Hebrew name decoding.

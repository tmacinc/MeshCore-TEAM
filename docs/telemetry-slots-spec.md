# Telemetry slots: draft spec

Status: **draft for discussion, nothing built yet** (2026-12-31)

## 1. Problem

Each phone sends telemetry on its own timer, which starts whenever the app starts. Two users on the same interval can line up and keep colliding, even though the channel is mostly idle.

Seen in the field: 8 nodes at 60 s with few issues, but directly connected, stationary users sometimes jump to a higher hop count. The likely cause is that the direct copy was lost and a repeated copy arrived instead. Fading, or the receiver transmitting at that moment, would look the same.

## 2. Goals

- Prevent avoidable collisions between telemetry senders.
- Keep airtime low. About 10% is a guide, not a limit the app enforces, until testing shows where each method breaks down (section 13.7).
- Work offline with no coordinator and no setup.
- Work with nodes that repeat as needed, and with standard repeaters.
- Make no change to `#TEL`, the firmware or repeaters.

**Not goals:** strict TDMA, scheduling chat or adverts, or guaranteeing zero collisions. The radio's existing carrier sensing remains the fallback.

## 3. Slot layout

| Item | Value |
|---|---|
| Cycle | 60 s, aligned to UTC |
| Slot | 2 s, so 30 slots per cycle (0–29) |
| Current slot | `floor((unixSeconds mod 60) / 2)` |
| Send time | Slot centre ± up to 0.5 s, random each time |
| Clock source | Phone clock |

The layout never changes, so phones don't have to agree on a new one when the group grows or forwarding turns on.

### Intervals

The interval setting becomes a choice of four values. Existing values round to the nearest one.

| Interval | Slots used |
|---|---|
| 30 s | Two, 30 s apart (`s` and `s + 15`) |
| 60 s | One per cycle |
| 120 s | One, every 2nd cycle |
| 180 s | One, every 3rd cycle |

## 4. Knowing which slots are taken

Each phone keeps a table of peers and their slots, built from received telemetry.

- **Use the sender's timestamp in the packet, not the arrival time.** It survives relaying, so it works over any number of hops.
- **Confirmed slot:** the peer has used it in two cycles.
- **Tentative slot:** the peer has used it once. New users avoid it when choosing.
- **Expiry:** a slot frees up after about 3 missed updates at that peer's usual interval.

### Estimating the slot from arrival time

The timestamp shows which slot the sender **meant** to use. Arrival time and hop count show which slot they **actually** used, by our clock. Only the hops from the sender to us matter, not how far the packet travels afterwards.

`send time ≈ arrival time − airtime − hops × (average relay delay + airtime)`

At the baseline settings that is `arrival − 0.25 − hops × 0.57 s`. Airtime is calculated from the current radio settings.

| Hops to us | Subtract | Uncertainty from relay delays |
|---|---|---|
| 0 | 0.25 s | – |
| 1 | 0.8 s | ±0.3 s |
| 2 | 1.4 s | ±0.6 s |
| 3 | 2.0 s | ±1.0 s |

- Take arrival time from the first copy heard (`PUSH_LOG_RX_DATA`), not from when the message is later read from the radio.
- Use the timestamp's slot by default, with this estimate as a check.
- If the two disagree by more than the uncertainty over several updates, one of the clocks is probably wrong. Treat **both** slots as taken.
- If most peers disagree by a similar amount, our own clock is probably the wrong one.
- At 3 or more hops, one estimate can be a slot out, so average several updates.
- Busy channels and BLE add further delay, so measure the real values in the HIL tests.

## 5. Choosing a slot

1. Send one position straight away, so the user appears on the map.
2. Listen for one 60 s cycle.
3. If the previously saved slot is still free, use it.
4. Otherwise take the middle of the largest gap. Break ties with the user's *name number* (section 6).
5. If nobody has been heard, start in a slot derived from the name number.
6. Save the slot so it survives an app restart.

Existing users do not move when someone joins or leaves.

### Example: 6 users growing to 8

All at 60 s, joining one at a time. A's slot is set to 0 to keep the example simple.

| User | Slot | Sends at |
|---|---|---|
| A | 0 | :00 |
| B | 15 | :30 |
| C | 7 | :14 |
| D | 22 | :44 |
| E | 11 | :22 |
| F | 26 | :52 |
| **G** (7th) | 3 | :06 |
| **H** (8th) | 18 | :36 |

With 6 users the spacing is 8–14 s. With 8 it is 6–8 s, and A–F have not moved. Times shown are slot starts.

## 6. Resolving clashes

A clash is two users holding the same slot. Each phone resolves it alone using a shared rule, with no extra messages.

**Name number:** a fixed hash of the radio name, which is already in every packet. The iOS and Android code must calculate it identically.

**Rule:** the lower name number stays and the higher one moves. If the numbers are equal (duplicate names), both move.

**Moving:** wait a random 0–2 cycles, then choose again as in section 5, step 4. The wait stops several users jumping into the same gap.

| Situation | What resolves it |
|---|---|
| They hear each other | The rule above |
| Their packets overlap | New random offsets next cycle, so they will probably hear each other then |
| Out of direct range, but relayed | The relayed copy has the original timestamp, so the same rule applies |
| A known peer goes quiet, and its last slot was the same as mine | Treat as a possible clash and move once |
| Out of range with no relay | Occasional random re-pick, about every 10–15 minutes |

Most clashes between users in range should clear in 1–3 cycles. Until then, those two users have the same collision risk as today.

**Known weak spot:** in the last case, a third user between them may lose both packets while neither sender knows. A faster fix needs that user to report the clash, which means a new message type. Left out unless testing shows a need.

## 7. Movement updates

- Triggered by the minimum distance setting, as now.
- Sent in the next free slot, or the user's own slot if that comes first.
- The 15 s minimum between sends stays.
- They don't claim a slot. One update from a peer that has a confirmed slot elsewhere is ignored for clash purposes.
- The regular slot continues unchanged, but is skipped if it falls within the 15 s minimum.

## 8. Clock accuracy

A 0.25 s packet centred in a 2 s slot leaves about ±0.87 s. The ±0.5 s random offset uses part of that, leaving **about ±0.37 s** for clock error and BLE delay before a packet crosses into the next slot. Small overruns usually land in an empty slot.

- Phones that recently had network time should normally be close enough.
- Phones offline for days may drift by a second or more. Correcting from GPS time is a possible addition.
- Comparing the timestamp with the arrival estimate (section 4) can reveal a wrong clock, including through relays. It becomes less precise with each hop.

## 9. Relaying and airtime

Estimates only, for SF7, 62.5 kHz, CR5 and an 8-character name: about 0.25 s per packet. The camp preset (CR8) is about 40% longer.

| Users at 60 s | Forwarding off | Every node repeating (worst case) |
|---|---|---|
| 4 | 1.7% | 7% |
| 6 | 2.5% | 15% |
| 8 | 3.4% | 27% |
| 10 | 4.2% | 42% |

Slots prevent collisions between original sends. They do not schedule repeats or reduce airtime. Spreading users out leaves time for repeats to finish before the next send.

### Interval needed for about 10% airtime

Worst case for 10 users: every node hears and repeats every update. Excludes messages, adverts and movement updates.

`interval = users × transmissions per update × airtime per packet ÷ target airtime`

| Group of 10 | Transmissions per update | Interval for 10% | Same, camp preset | Load at 60 s | Load at 180 s |
|---|---|---|---|---|---|
| No relaying | 1 | 25 s | 35 s | 4% | 1.4% |
| 5 repeaters, no forwarding | 6 | 2 min 32 s | 3 min 31 s | 25% | 8.5% |
| All users forwarding | 10 | 4 min 14 s | 5 min 52 s | 42% | 14% |

A spread-out group should do better, because each location hears only some of the transmissions:

| Heard at a typical location, per update | Interval for 10% |
|---|---|
| Sender + 2 relays | 1 min 16 s |
| Sender + 3 relays | 1 min 42 s |
| Sender + 5 relays | 2 min 32 s |

Starting points until measured: 90–120 s with 5 repeaters, and 180 s with 10 users forwarding.

Options to consider:

- **Longer intervals:** add 240 or 300 s. The 60 s cycle stays the same, and users skip more cycles.
- **Adaptive interval:** lengthen it when forwarding turns on. The catch is slower updates just as the group spreads out.
- **Fewer redundant repeats:** with about 3 repeats per update instead of 9, 10 users forwarding would need about 1¾ minutes, not 4¼.

## 10. Related change: forwarding wind-down

While forwarding is on, any peer reporting a path length above 0 cancels the 5-minute wind-down. One missed direct packet can therefore keep every node repeating.

**Proposal:** for wind-down, use the lowest hop count from each peer's last 3 updates. Turning forwarding on is unchanged.

**To confirm on hardware:** a peer reachable only through a repeater never reports a path length of 0, so forwarding may stay on indefinitely once triggered. The proposal above does not fix this case.

**Out-of-range peers keep their hop requirement.** A peer that goes quiet should still count, using their last known hop count, so they reconnect as soon as someone is in reach. Someone who has really left is removed from the group by the users. The 3-update rule applies only to updates actually received, so silence never lowers the hop requirement.

Two cases where a quiet peer stops counting. Both are fine as they are:

- **After 12 hours:** intentional, so the group resets from day to day.
- **After an app restart:** only that phone forgets. Its teammates still signal that forwarding is needed, so it turns forwarding back on at the next `#TEL` it hears from one of them. It would only matter if everyone restarted.

**Hop limit:** there is no fixed cap. The limit is the longest path seen plus one, up to the protocol maximum of 63. (The app previously stopped at 4.)

## 11. Compatibility

| Device | Effect |
|---|---|
| Older app versions | Still work. They send at any time, so they can still collide |
| Standard repeaters | No change needed. Other people's traffic on them ignores slots |
| Autonomous trackers | Not slotted. They would need a firmware change |

## 12. Where the code changes

- **iOS:** the Dart timer in `lib/services/telemetry_send_service.dart` targets the next slot.
- **Android:** the native sender in `MeshBleService.kt` does the same, replacing its 5 s check for regular sends. It must keep working when the Dart side is not running, including tracking peers' slots or falling back to the last known slot.
- **Settings:** interval choices, with text in all 7 languages.
- **Forwarding:** the wind-down change in `forwarding_v1_strategy.dart`.
- **Docs:** `README.md` and `RELEASE_NOTES.md`.

## 13. Measuring current vs slots

Two tests answer different questions:

- **HIL (8 radios):** does the slot method reduce collisions, under controlled and repeatable conditions?
- **Field (phones):** does it still help with real clocks, BLE delays, movement and terrain?

### 13.1 What is already available

No firmware change is needed for these:

| Source | Gives |
|---|---|
| `PUSH_LOG_RX_DATA` (0x88) | Every packet the radio hears, **including repeats**, with path, SNR and RSSI |
| `CMD_GET_STATS`, radio | Total transmit and receive airtime, in whole seconds, and noise floor |
| `CMD_GET_STATS`, packets | Packets sent, received and received with errors |

The current debug log is not enough: it holds 2,000 lines, in memory only. Diagnostics need their own file.

### 13.2 What to record

One JSON line per event, in the same format from HIL and phones, so one analysis tool reads both.

| Event | Main fields |
|---|---|
| `run` | Run ID, mode (`current` or `slots`), interval, radio settings, app and firmware versions |
| `tx` | Sender timestamp, planned time, actual time sent to the radio, slot, reason (regular or movement) |
| `rx` | Arrival time, packet hash, hop count, SNR, RSSI, and sender + sender timestamp when it can be decoded. One line **per copy heard** |
| `slot` | Chosen, clash seen, moved, re-picked, and why |
| `fwd` | Forwarding on or off, max hops, and why |
| `stats` | The radio counters above, every 60 s |

- Sender + sender timestamp links each `rx` to its `tx`. The packet hash links copies of the same update.
- Raw packets are encrypted, so the recorder needs the tracking channel key to read the sender and timestamp.
- **Never record positions or the channel key.** Replace names with short IDs in exports.

### 13.3 Results to compare

For every update and every other node, the outcome is one of: **direct copy heard**, **only a repeat heard**, or **lost**.

| Measure | Why |
|---|---|
| **Direct copy rate** (main result), for pairs in direct range | Losing the direct copy is the problem slots should fix. Repeats can't hide it |
| Delivery rate, direct or repeated | What users actually experience |
| Losses where another send overlapped | Separates collisions from fading |
| False hop jumps: stationary direct pairs arriving with 1 or more hops | The symptom seen in the field |
| Longest gap between updates, per pair | Shows repeated collisions that averages hide |
| Transmit airtime per update | Cost of repeating |
| Time with forwarding on | Whether lost packets are keeping it on |
| Clashes, and cycles taken to clear | Whether section 6 works |

### 13.4 HIL setup

Eight radios on USB (companion USB firmware), driven by one PC program that acts as eight phones.

- **One PC clock** timestamps everything, so overlaps are easy to find.
- **Add realistic errors:** a clock offset and a random send delay per simulated phone. Without them, slots would look better than they are.
- **Write the slot logic as plain Dart**, with no Flutter dependencies, so the test program runs the same code as iOS. Check the Kotlin version against shared test cases.
- **Fix the forwarding setting** (off, or a set max hops) for the main comparison. Test the automatic policy separately.

**Radio layout matters.** On a desk, all radios hear each other and carrier sensing prevents many collisions, so the benefit would be understated. Use at least two layouts:

1. **All in range:** lowest transmit power, radios spaced out to avoid overloading receivers.
2. **Hidden nodes:** two groups that can't hear each other, with one or two radios between them that hear both. Use attenuators, shielding or separate rooms, and confirm the layout from the `rx` log first.

### 13.5 Radio settings and range tests

Do these first, because the settings determine the airtime behind every other result.

Calculated values compared with SF7, 62.5 kHz, all at CR5:

| Setting | Airtime per packet | Sensitivity change | Likely range in trees |
|---|---|---|---|
| SF7, 62.5 kHz (baseline) | 254 ms | – | – |
| SF7, 125 kHz | 127 ms | about 3 dB worse | up to about 15% shorter |
| SF7, 250 kHz | 64 ms | about 6 dB worse | up to about 30% shorter |
| SF8, 125 kHz | 233 ms | about 0.5 dB worse | about the same |
| SF9, 125 kHz | 361 ms | about 2 dB better | up to about 10% further |
| SF8, 62.5 kHz | 467 ms | about 2.5 dB better | up to about 15% further |

Range figures are rough estimates. Antenna height, body blocking and frequency will often matter more than 2 dB.

- SF7 at 125 kHz halves airtime for a modest loss of range. It is the main candidate for faster updates.
- SF7 at 250 kHz halves it again, for a further loss of range.
- SF9 at 125 kHz is 42% slower than the baseline. It only wins if the extra 2 dB regularly saves a relay hop.
- **Judge each setting on total airtime to reach the whole group**, not on range alone.
- Record SNR and direct copy rate against distance, with only one radio sending at a time so collisions don't affect the result.
- Use the same positions, antennas and transmit power for each setting.

**Tree range test:** compare SF7 at 62.5, 125 and 250 kHz, plus SF9 at 125 kHz.

- For each setting, record the range where the direct copy rate drops, and the SNR margin at typical group spacing.
- Then run the whole group at normal spacing with forwarding on. Record hops, relaying neighbours heard, local airtime and delivery rate.
- The second part matters most: it shows whether shorter packets outweigh the extra hops.

All radios must use the same settings, including repeaters. Using existing public repeaters means keeping their settings.

Take the best one or two settings into the HIL tests.

### 13.6 HIL test runs

In current mode, timers keep nearly the same alignment for a whole run. **One long run is therefore only one sample.** With 8 nodes at 60 s, only about 1 random start in 5 has any pair overlapping. Use many short runs with new random start times.

| Test | Setup | Purpose |
|---|---|---|
| 1. Worst case | Two hidden nodes started together | Quick check that the test can show the problem |
| 2. Typical | Random starts, 60 s, forwarding off | Normal use |
| 3. Repeating | Random starts, 60 s, all nodes repeating | The 8-node group's likely state |
| 4. Busy | 30 s interval, with movement updates | Higher load |
| 5. Joining | 6 nodes growing to 8, and all 8 starting together | Slot choice and clash handling |
| 6. Bad clocks | One node 1 s off, then 3 s off | Tolerance |
| 7. Mixed | 4 nodes on slots, 4 on current | Gradual rollout |

- Start with 20 runs of 15 minutes per mode for tests 2–4. That is about 10 hours per test per layout, so run overnight.
- **Alternate modes run by run**, using the same start times for each pair, so interference affects both equally.
- Exclude the first 3 minutes from the main result, and report joining behaviour separately.
- Compare **run by run**, not packet by packet, because packets within a run are not independent.

### 13.7 Finding the breaking point

The aim is to measure how much airtime each method can carry before it breaks down, replacing the 10% guess.

- **Load steps:** about 5, 10, 15, 20, 30 and 40% airtime.
- **Relaying:** none, repeaters, and all nodes forwarding.
- **Layouts:** all in range, and hidden nodes.
- **Definition, agreed beforehand:** for example, the direct copy rate falling 5 points below its low-load level. Track delivery rate separately, since repeats hold it up for longer.
- **Plot measured airtime, not interval**, so results roughly carry over between radio settings and group sizes.

**Slot length must be a test setting.** 2 s slots allow 30 sends a minute, which is only about 13% airtime at the baseline settings without relays. Going higher needs relayed traffic or shorter slots. Without relaying, 1 s slots double that ceiling but leave less room for clock error.

**Expected result, to be tested:** the current method degrades gradually, and earlier with hidden nodes. Slots hold up longer, until repeats run into the next user's slot. That crossover shows when to lengthen the interval.

This is a large set of combinations. Run a few short runs of each to find roughly where each method breaks, then do full paired runs around that point.

### 13.8 Field test

- Beta and debug builds only: a diagnostics switch, a mode choice (current, slots, or alternating), and a file export.
- **Alternating mode** changes method every 30 minutes on UTC time, so the same people and terrain test both.
- Every phone must be on the test build and export its file. A missing `tx` file makes lost updates harder to count.
- Keep the app running. On Android, recording received packets stops if the Dart side is closed.
- Include a stationary period in direct range, which shows false hop jumps most clearly.

### 13.9 What would count as success

Suggested targets, to agree before testing:

- [ ] The direct copy rate is higher in the hidden-node layout, consistently across paired runs.
- [ ] No drop in delivery rate in any test, including mixed groups.
- [ ] Repeated losses between the same pair are cleared within a few cycles.
- [ ] No increase in airtime per update.

If slots show no clear gain in the hidden-node layout, they aren't worth the complexity.

### 13.10 Unit tests

Slot choice, the 6-to-8 example, clash rule, expiry and interval rounding. The Dart and Kotlin versions must give the same results.

## 14. Network profiles: trading range for speed

**Idea:** run the fastest radio settings the group's real spacing allows, and let forwarding cover the lost range. Collisions and airtime are local, not network-wide, so shorter range is not only a cost.

`local load ≈ users × (1 + relaying neighbours in range) × airtime per packet ÷ interval`

Faster settings can help twice: each packet is shorter, and fewer neighbours repeat it within earshot. **Repeats are local, but original updates are not:** every update still reaches the whole group, so each area carries at least one copy of everyone's telemetry.

Calculated for 10 users forwarding at 60 s. The neighbour counts are examples, not measurements:

| Setting | Relaying neighbours heard | Local load |
|---|---|---|
| SF7, 62.5 kHz | 9 (everyone) | 42% |
| SF7, 125 kHz | 9 (compact group) | 21% |
| SF7, 125 kHz | 4 (spread out) | 11% |
| SF7, 250 kHz | 3 (spread out) | 4% |

**Costs**

- More hidden nodes, so slots matter more.
- More hops, so more chances to lose a packet, and one person moving can split the group.
- Reaching a distant node takes longer, because each node raises its hop limit step by step as it sees longer paths.

**Choosing settings**

- Use the measured SNR margin on the links that hold the group together. Doubling bandwidth costs about 3 dB, so 10 dB or more to spare on the weakest essential link suggests room to go faster.
- Start with a few tested profiles, such as Fast, Balanced and Long Range, chosen before heading out. Team Config already carries radio settings, so it can share them.
- The app could later recommend a profile from logged SNR.
- Don't switch settings live at first: anyone who misses the change is cut off.

**Later option:** send most updates only to nearby users, and every third or fourth to the whole group. This would make original updates local too, but needs firmware work.

## 15. Suggested order

1. Diagnostics recording and the analysis tool
2. Radio settings and range tests
3. HIL program, with a baseline of the current method
4. Slot logic in plain Dart, compared on the HIL setup
5. Breaking-point tests for both methods
6. Forwarding wind-down change, measured separately
7. Slots in the iOS and Android apps, then the field test
8. Later, if needed: fewer redundant repeats in the TEAM firmware, slots for trackers, clash reports, network profiles, nearby-only updates

Slots are proven on the HIL setup before the harder Android work begins.

## 16. Open questions

- [ ] Are 30, 60, 120 and 180 s the right interval choices, and should 240 or 300 s be added?
- [ ] Should the interval lengthen automatically when forwarding turns on?
- [ ] What slot length works best, and what counts as breaking down?
- [ ] Should movement updates use any free slot, or wait for the user's own?
- [ ] Is ±0.5 s the right random offset? A smaller one leaves more room for clock error, but makes clashes harder to detect.
- [ ] Is GPS time correction needed in the first version?
- [ ] On Android, what should happen to slot tracking after the app is swiped away?
- [ ] Should there be an on/off setting, or a beta-only switch for testing?
- [ ] What should happen above about 15 users, when gaps get too short for repeats?
- [ ] For the HIL setup, how will the hidden-node layout be made: attenuators, shielding or distance?
- [ ] How many network profiles are useful, and which settings should each one use?

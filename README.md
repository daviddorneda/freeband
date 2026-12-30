<img src="docs/img/icon.png" width="96" height="96" alt="Freeband icon: an open arc">

# Freeband — Redmi Watch 3 Active (M2235W1) fork

A fork of [Freeband](https://github.com/cobanov/freeband) that adds support for the **Redmi Watch 3 Active (model M2235W1)**, and builds on an older Mac (Xcode 15.4 / Intel) with no Apple Developer account.

Freeband reads a Xiaomi/Redmi band or watch on iPhone **directly over Bluetooth LE** — no Mi Fitness app and no Xiaomi account at runtime — and writes the data to Apple Health. Everything here is for **personal use**, not distribution.

Upstream already supports the Xiaomi Smart Band 10 / 10 Pro (BLE V2), the Redmi Watch 5 Active and the Xiaomi Watch S1 Active (BLE V1). This fork makes the **Redmi Watch 3 Active** work end to end, which took solving several device‑specific quirks documented below.

---

## Why this fork

The Redmi Watch 3 Active is a BLE **V1** device (same channel family as the Watch S1 Active and Mi Band 8: service `FE95`, characteristics `0051`/`0052`/`0053`). In principle Freeband's V1 support should cover it, but out of the box it didn't work:

- it was **misidentified as a "Band 10"** (it fell through the device table),
- Freeband **couldn't find/connect** to it, and
- even once connected it **wouldn't hand over its activity files** (sleep, workouts).

Each of those is a real behavioural difference of this watch, and each needed a fix.

---

## What this fork adds and changes

### 1. Device identification
Added a `redmiWatch3Active` case to the device `Family` (and its render mapping). Before, the watch matched nothing and defaulted to "Band 10". It is now identified as *Redmi Watch 3 Active*. (`Data/Models.swift`, `UI/Common/BandPresentation.swift`.)

### 2. Manual key entry
Freeband needs the band's **auth key** (a 32‑hex token Xiaomi's server creates at first pairing). On Android it can be read from a log, but **on iOS the key lives inside Mi Fitness's app container** at:

```
On My iPhone → Mi Fitness → VirtualDevice_registerList/manifest.sqlite
```

It sits in an `NSKeyedArchiver` bplist inside the `inline_data` blob of the `registerList_*` row (fields `encryptKey` / `token`, plus the MAC). That container is **read‑only** — you can't copy the file out, and the folder picker often won't select it. So this fork adds a **"paste the key by hand"** field in onboarding (key + optional MAC). (`UI/Onboarding/OnboardingView.swift`.)

### 3. Connecting — the hard part
Once the watch is bonded it advertises a **bare BLE packet with a rotating (privacy) address**: no name, no service UUID, and no MAC in the advertisement. So it can't be matched by advertised name, by MAC‑in‑beacon, or by an advertised `FE95` service.

Fix — **connect‑and‑probe** (`Band/BandLink.swift`): when nothing identifies a device by its advertisement, Freeband connects to the nameless candidates **strongest signal first** and keeps the one that, once connected, exposes the `FE95` GATT service. The winning peripheral's identifier is remembered for next time.

> Tip: for a clean first connection, put the watch into pairing/advertising mode — on the watch, **Settings → System → Connect new device** — then open Freeband and Connect. A watch left bonded (or recently paired to a PC) may not advertise connectably.

### 4. Activity file sync — ACK to advance
This watch serves only **one activity file per connection**, and re‑requesting the file list within ~90 s returns an **empty list** (a cooldown). That defeats the usual "reconnect and ask again" approach.

What actually unblocks it is doing what Gadgetbridge does: **acknowledge (ACK) each file right after it's stored**, which makes the watch delete it and hand over the next one **on the same connection**. With that, a whole day's files (summary, per‑minute, sleep, workouts) come down in a single sync.

This is exposed behind the existing **Settings → Data → "Clear band after sync"** toggle (`Band/BandLink.swift`, `UI/Settings/SettingsView.swift`).

> Trade‑off: ACK **deletes** the file from the watch, so Mi Fitness won't get those files afterwards. The raw file is stored by Freeband before the ACK, so a parse failure doesn't lose data. Leave the toggle off if you still rely on Mi Fitness.

### 5. Find (vibrate) hidden
The watch acknowledges the Find command but doesn't vibrate (same as the Watch S1 Active), so Find is hidden for it (`supportsFind`).

### 6. Workouts → Apple Health
Workout summaries are parsed and exported as `HKWorkout` (activity type, **active** duration, active energy):

- **Active energy** is written as a sample associated with the workout, so the Move/Exercise rings are credited (upstream wrote no active energy at all).
- **Heart rate is written the "Apple Watch way"**: the workout **owns** its heart rate within its time window (HR samples associated with the workout), and the **day export excludes that window**. So the HR appears exactly **once** — visible both in the day's Health graph and inside the workout in Apple Fitness, with no duplicates. (`Integrations/HealthKitWriter.swift`, `Integrations/HealthExportService.swift`.)
- Sport → `HKWorkoutActivityType` mapping (elliptical, running, treadmill→running, walking, cycling, swimming, rowing, jump rope, HIIT, else `.other`).

Notes: for an **elliptical**, Apple Fitness shows HR + calories but not step count (that's how Apple models it); steps/distance are shown for walking/running. The workout's `HKWorkoutActivityType` drives the type icon — you can't supply a custom image via HealthKit.

---

## Device notes (Redmi Watch 3 Active, M2235W1, firmware 2.7.92)

- **Bluetooth:** answers over **BLE LE** (not only Classic), which is why iOS can talk to it at all.
- **Channel:** BLE **V1** — `FE95` service, `0051` command‑read, `0052` command‑write, `0053` activity; same auth handshake as the Watch S1 Active (244‑byte writes).
- **Advertising:** bare packets with a rotating privacy address once bonded (no name/UUID/MAC in the advert) → connect‑and‑probe.
- **Activity files:** 7‑byte file IDs; daily data arrives as paired *summary*/*details* files, often **out of order**, and the watch answers **one file per connection**, with a ~90 s list cooldown → ACK‑to‑advance.

---

## Building on Xcode 15.4 / Intel Mac (macOS Sonoma)

Upstream builds with current tooling. This fork is also set up to build on an **Intel Mac that can't run Xcode 16**:

1. **Xcode 15.4** (iOS 17.5 SDK). The sources are patched to compile under **Swift 5.10 / the iOS 17 SDK**: SwiftUI views that call `@MainActor` helpers are annotated `@MainActor` (the iOS 18 SDK does this implicitly), plus a couple of "expression too complex to type‑check" and `cos`/`+` ambiguity fixes.
2. **XcodeGen:** the current XcodeGen needs Swift 6, so use the **prebuilt `xcodegen` 2.43.0** binary — it writes a project in a format Xcode 15.4 can open. `ios/project.yml` also sets `options.xcodeVersion: "15.3"`.
   ```sh
   curl -L -o xcodegen.zip https://github.com/yonaskolb/XcodeGen/releases/download/2.43.0/xcodegen.zip
   unzip xcodegen.zip && sudo ./xcodegen/install.sh
   ```
3. Point the toolchain at full Xcode and build the **unsigned** IPA:
   ```sh
   sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
   cd ios && sh tools/build-ipa.sh      # → ios/build/Freeband.ipa
   ```
   `build-ipa.sh` builds Release with `CODE_SIGNING_ALLOWED=NO`, so **no Apple Developer account** is needed. Sideload the IPA with SideStore / AltStore.

---

## Using it with a Redmi Watch 3 Active

1. **Get the key** from Mi Fitness (`VirtualDevice_registerList/manifest.sqlite`, the `encryptKey`/`token` of the `registerList_*` entry). Keep it private — it's your device secret. **Don't reset the watch or remove it from the Mi Fitness account**, or the key changes.
2. **Sideload** the IPA; open Freeband and grant **Bluetooth** and **Apple Health** (including **Workouts** and **Active Energy**).
3. In onboarding, use **"paste the key by hand"** — enter the key (and the watch MAC, e.g. `8C:CE:FD:F1:66:5C`, which helps matching).
4. On the watch: **Settings → System → Connect new device**, then Freeband → **Connect**.
5. **Settings → Data → enable "Clear band after sync"** so every file syncs.
6. Sync. Workouts (with HR), sleep, steps, heart rate and SpO₂ flow into Apple Health.

---

## Credits

Based on **[Freeband](https://github.com/cobanov/freeband)** by cobanov (and the [rfivesix fork](https://github.com/rfivesix/freeband) that added Apple Health writing), and on the Xiaomi/Huami protocol reverse‑engineering in **[Gadgetbridge](https://codeberg.org/Freeyourgadget/Gadgetbridge)**. The protocol write‑ups live in [`docs/`](docs/) (`ACTIVITY.md`, `BLE-V1.md`, …). Upstream story: [freeband.cobanov.dev/story](https://freeband.cobanov.dev/story).

This fork's changes are personal‑use additions for the Redmi Watch 3 Active.

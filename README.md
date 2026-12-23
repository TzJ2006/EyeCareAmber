# Amber · Screen dimming and color temperature for macOS

> [中文文档](README.zh-Hans.md)

[![CI](https://github.com/TzJ2006/EyeCareAmber/actions/workflows/ci.yml/badge.svg)](https://github.com/TzJ2006/EyeCareAmber/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

**Amber (EyeCareAmber)** is a free, open-source menu bar app for macOS 15 and later. It gradually warms and dims your screen in the evening and returns it to your daytime settings before you wake. It runs on Apple Silicon and Intel Macs.

If you want an alternative to **Night Shift or f.lux** that schedules both color temperature and dimming, set your bedtime and wake time in Smart mode. For a 09:00 wake time, the morning transition runs from 08:30 to 09:00. Open your Mac halfway through and Amber picks up at the current point in the schedule.

- **Privacy** — Scheduling works offline without location permission. Sunset timing can follow macOS Auto appearance or use optional coordinates.
- **Display support** — Amber adjusts the gamma lookup table (LUT) and falls back to an overlay when needed. Disable Night Shift to avoid stacking filters. Gamma changes can affect HDR.
- **Source** — Built with Swift and SwiftUI under the [MIT license](LICENSE). See the [schedule](Sources/Amber/Core/Schedule.swift), [display controller](Sources/Amber/Core/GammaController.swift) and [project index for AI assistants](llms.txt).

[Download](https://github.com/TzJ2006/EyeCareAmber/releases/latest) · [Features](#features) · [Known limitations](#known-limitations) · [Self-tests](#self-tests)

<p align="center">
  <img src="docs/images/menu-en.png" width="34%" alt="Amber Smart mode menu at 22:15">
  <img src="docs/images/day-night.svg" width="60%" alt="Illustration of daytime, evening, night and dawn color temperatures and brightness factors">
</p>

Example with bedtime at 23:30, wake at 07:30 and sunset adjustment off. The menu shows 22:15. The illustration approximates screen whites over time. Percentages are dimming factors applied on top of the system backlight.

---

## Quick start

### Install with Homebrew

The [project’s Homebrew tap](https://github.com/TzJ2006/homebrew-tap) installs the universal build. If you installed Amber manually, quit it and move the existing app out of Applications first.

```bash
brew install --cask tzj2006/tap/eyecareamber
open /Applications/Amber.app
```

If Homebrew reports an untrusted tap, review the [cask](https://github.com/TzJ2006/homebrew-tap/blob/main/Casks/eyecareamber.rb). If you trust it, run `brew trust --cask tzj2006/tap/eyecareamber` and retry the installation.

### Download manually

[Download Amber 1.2.1](https://github.com/TzJ2006/EyeCareAmber/releases/download/v1.2.1/Amber-1.2.1-universal.zip) for Apple Silicon and Intel. This release fixes lingering night colors after wake. Compare the ZIP’s SHA-256 with the [release checksum](https://github.com/TzJ2006/EyeCareAmber/releases/tag/v1.2.1), unzip it and drag Amber.app into Applications.

Both methods use the same ad-hoc signed build without Apple notarization. If macOS blocks the first launch, verify the source and choose **System Settings → Privacy & Security → Open Anyway** only if you trust the download. You can also build from source.

### Build from source

```bash
git clone https://github.com/TzJ2006/EyeCareAmber.git
cd EyeCareAmber && ./build.sh --install
```

The build product is `build/Amber.app`. `--install` copies it to `/Applications` and launches it. Look for the icon in the menu bar.

```bash
./build.sh              # arm64 only (recommended)
./build.sh --universal  # arm64 + x86_64
```

---

## Approach: why not an overlay window

Most similar tools **paint a translucent yellow overlay**. Amber instead **writes the display gamma lookup table (LUT)** — the same path used by f.lux and system Night Shift.

| | Overlay window | Gamma LUT (this project) |
|---|---|---|
| Ongoing cost | Compositor blends an extra fullscreen layer every frame | **0** — written once into the display pipeline, then applied by scan-out hardware |
| Coverage | Cannot cover windows above it | All screens, all windows, fullscreen apps, games, menu bar, Dock |
| Contrast | Adds light on top; blacks go gray | Scales output; black stays black |
| Screenshots / recording | Captured in the image | Not affected (usually a plus) |

Trade-off: a few capture cards / virtual displays cannot accept LUT writes. The app detects that and falls back to an overlay, or you can force overlay in Advanced settings.

The overlay is used only for explicit “extra dimming” or when LUT is unavailable. Science presets use 0 extra dimming at night; the window stays closed when not needed.

### Division of labor with system auto-brightness

Keep macOS auto-brightness on. The system owns the ambient light sensor and hardware backlight. Amber's normal run path does not read the ALS, and Amber never sets system brightness; it only applies relative LUT attenuation on top of the current backlight.

`--ambient` is a diagnostic command that does read the sensor, but its output is a **raw, uncalibrated number with no unit** — it has not been checked against a lux meter, so it is not lux and must not be treated as such. Nothing in the running app consumes it, and it is never shown in the UI.

On the built-in display Amber estimates the resulting backlight in nits. That closes a loop relative attenuation alone cannot: the night preset's relative output is 119 nits at a 400-nit backlight and 8.9 nits at 30 nits, and the second one is below every published comfort floor. Once the screen is already dark enough, Amber stops dimming further — it never makes the display harder to read than leaving it off.

**The nits the IORegistry reports are not readings at all.** On a Mac16,7 running macOS 26.5.2, `BrightnessMilliNits` stayed byte-identical for seven hours while covering the sensor moved macOS's own brightness slider within one second and visibly changed the screen. Staleness is not the reason. The same node publishes `backlight-calibration-parameters`, and decoding that as 16.16 fixed point shows every field of `BrightnessMilliNits` to be a factory constant: `min` is `lMinPanel` at 0.9765 nits, `value` is `lMidPanel` at 381.79 nits, `max` is `lMaxPanel` at 1599.99 nits, and `uncalMilliNits` is `lMidProduct` at 140.0 nits. `CurrentNits` pinned at 0, and the `backlight report / brightness report` IOReport channels returning the same figures, have the same explanation. A frozen value that looks plausible is worse than no value — v1.1.0 shipped exactly that and displayed it as a measurement.

So the figure is **modeled, not measured**, and rebuilt from the display's own factory brightness ladder instead:

```
full scale = top rung of backlight-marketing-table = 600 nits
nits       = linear brightness × full scale
```

`backlight-marketing-table` holds 17 rungs of 16.16 fixed point — zero plus the 16 keyboard brightness steps — reading 0, 1.0, 2.03, 4.11, 8.31, 16.83, 34.11, 69.12, 140.0, 167.9, 201.4, 241.6, 289.8, 347.7, 417.0, 500.2 and 600.0 nits. Two unrelated sources agree on that ceiling: `DisplayServicesGetLinearBrightnessUsableRange` reports a lower bound of exactly 1/600, and the ladder's lowest non-zero rung over its top rung is 1.0/600.0. Linear brightness is therefore nits divided by the top rung, and the model re-checks that agreement on every read, returning nothing when it fails. 600 nits is also Apple's published SDR peak for this display; the two nearby figures that invite confusion are 1000 nits, which is sustained full-screen HDR, and 1600 nits, which is peak HDR and is `lMaxPanel` above. Checking an SDR scale against an HDR number gives the wrong answer, which is how an earlier revision arrived at 586.

It has never been checked against a photometer, so the UI says “about N nits, a modeled estimate”, and where the model cannot be built — external displays, Intel Macs, a renamed symbol — Amber treats the display as unreadable and runs the time curve on relative attenuation alone. An external display offers no substitute: the DDC/CI brightness control (VESA MCCS VCP 0x10) is a dimensionless 0–100 with no photometric meaning, and the EDID HDR static metadata block describes HDR capability rather than the current SDR white point. So on an external display Amber makes no absolute claim at all.

Because that division of labor only holds while the system side of it is switched on, Advanced Settings carries a switch for it. It reads and writes the macOS “Automatically adjust brightness” setting directly — the same one in System Settings → Displays — through `DisplayServices`. The state shown is always read back from the system rather than cached as an Amber preference, and the switch is disabled on displays with no ambient light sensor. Amber still never reads illuminance and never sets the backlight itself; writing the backlight would fight the very control loop this hands it back to.

### Power design

- **No polling loop.** A single `DispatchSourceTimer`; the next fire time comes from the scheduler.
- **Adaptive steps on ramps** by perceptual thresholds, not a fixed interval. CCT threshold 5 mired, brightness 0.8% — both below what the eye can resolve under gradual, no-reference conditions. Flat ends of the curve can sleep for tens of minutes; only the steep middle wakes every few tens of seconds.
- **Generous leeway** (300 s on plateaus) so the kernel can coalesce wakes with other processes.
- **No LUT write if gains are unchanged.**
- **UI updates only while the menu is open.**
- No `CVDisplayLink`, no per-frame callbacks, no resident background thread.

Measured: ~271 timer wakes in 24 hours (about once every 5 minutes). For comparison, an idle Mac has thousands of timer wakes per second.

---

## Evidence base

Three things the literature does **not** support — so this app is not built on them:

1. **Screen blue light does not damage the eyes.** The American Academy of Ophthalmology’s position is that blue light from digital devices neither causes eye strain nor eye disease. Screen blue light is about one-thousandth the intensity of daylight.
2. **Blue-blocking glasses have no proven effect on eye strain.** A 2023 Cochrane review (17 studies, 619 people) found that, at short follow-up, blue-filtering lenses **may not** reduce computer-related eye strain versus clear lenses, with no difference in best-corrected acuity and no evidence of retinal protection.
3. **Digital eye strain is driven mainly by how we use our eyes, not by spectrum.** Lower blink rate, sustained accommodation, dry eye — those are the usual sources. The useful advice is the 20-20-20 rule (every 20 minutes, look 20 feet away for 20 seconds).

**So the evidence-backed goals of this software are not “eye protection,” but “reduce nighttime light’s interference with circadian rhythm and sleep,” plus lowering screen-to-room contrast in the evening.** Both of those are well supported.

### Light dose: where the numbers come from

Brown et al. (2022, *PLOS Biology*) is the leading expert consensus, signed by core circadian researchers including Brainard, Cajochen, Czeisler, and Lockley. It uses **melanopic EDI** (melanopic equivalent daylight illuminance, CIE S 026:2018) and recommends:

| Period | Recommended melanopic EDI (vertical, at the eye) |
|---|---|
| Daytime | **≥ 250 lux** |
| 3 hours before bed | **≤ 10 lux** |
| During sleep | **≤ 1 lux** (≤ 10 lux for necessary nighttime activity) |

It also states that daytime light **should** be rich near the melanopsin peak, and evening light should be depleted in that band.

**That directly shapes this app’s curve: daytime is deliberately not yellowed.** Short-wavelength light by day is a positive circadian input; all-day warmth works against you.

### Why brightness must drop too

Nagare, Plitnick & Figueiro (2019) measured iPad Night Shift’s effect on melatonin. Screen brightness was held at maximum throughout. Less Warm (5997 K) suppressed melatonin 19% after two hours, More Warm (2837 K) 12% — no significant difference between the two settings, and **all conditions still suppressed melatonin significantly relative to the dim control**. The study had no Night-Shift-off arm, so it cannot say what Night Shift is worth against a native screen; what it does show is that moving the slider from coldest to warmest, at unchanged brightness, does not rescue you.

Conclusion: **changing spectrum alone, without lowering intensity, is not enough to avoid melatonin suppression.**

Presets therefore combine spectrum and dose: bedtime 4300 K ×0.55 (~42.6% relative model output); deep night 2700 K ×0.56 (~30.0%). The factor is LUT attenuation on top of system backlight, not hardware brightness. Sliders show both the factor and model “relative output.”

The night pair is chosen to satisfy both endpoints at once. Luminance is fixed first: about 30% relative output, which lands near 36 cd/m² **in a dark room**, where macOS auto-brightness settles the backlight around 120 nits, matching the low-stimulus arm of Li et al. (2026) that improved DLMO, cortisol, subjective sleep, visual fatigue **and** cognition together — the one measured luminance where both endpoints move the right way. That figure is conditional on the dark room. Overnight logs on the development machine (three nights, lights on) found macOS holding the backlight far higher, so the same factor landed the screen at roughly 60–90 cd/m². That is not the factor being wrong. With the lights on, the comfort literature already puts the lower bound at 113 cd/m² for 50 lx (Kim et al. 2017), the lamp dominates the melanopic dose at the eye, and pulling the screen down to 36 cd/m² would buy little for sleep while making it hard to read. When the room is lit, visual comfort takes precedence and the dark-room target does not apply. A screen that is too dim has its own cost, but the study usually cited for that does not measure what it gets quoted as measuring: in Yu & Akita (2019) the 9 and 25 cd/m² figures are the **room's** luminance, not the screen's — reading a tablet in the darker room brought on physical, psychological and visual fatigue, in the less dark room only visual. That is evidence about the screen-to-room ratio, not about an absolute floor for the screen.

Colour temperature is then picked where the two cost curves cross. Holding that luminance, melanopic output falls roughly linearly as the screen warms, but the blue channel collapses: going from 2700 K down to 1950 K buys about 5 more points of melanopic reduction while the blue gain drops 27-fold, from 0.101 to 0.0037, which turns blue interface elements black. Going warmer than 2700 K is where you stop paying for what you get.

### Wavelength choice

Melanopsin on ipRGCs peaks near 480 nm; after pre-retinal filtering the effective peak is about **490 nm** — the main channel for melatonin suppression and circadian phase shift. The built-in curve uses a Govardovskii A1 visual-pigment template (λmax = 490 nm); self-test confirms the peak at 490 nm.

Night intervention studies commonly use amber filters that **cut below ~550 nm**. RCTs by Burkhart & Phelps (2009) and Shechter et al. (2018) found better subjective and objective (actigraphy) sleep after wearing amber lenses for 2 hours before bed. Amber’s deep-night default is 2700 K, the warmest colour temperature with direct melatonin data behind it (Nagare, Rea, Plitnick & Figueiro 2019 report 18.4% suppression at 2700 K against 24.7% at 6500 K, SEM 1.0% each); the verified literature has nothing at all between about 3000 K and 4400 K. Read those two figures for what they are: marginal means for the spectrum factor pooled across 40–1000 lux at the eye and 0.5–3 hours of exposure, in 18 adolescents and 23 adults. A screen cannot deliver that illuminance, so they support the *direction* — 2700 K suppresses less than 6500 K, all else equal — and not any dose estimate for a display.

Against that sits Xie, Yu & Chen (2025), which found the opposite for the other endpoint: across 36 participants at both 3 lux and 450 lux, 2800 K produced the **highest** visual fatigue, while 4500 K was best in the dark and 4500/6500 K were best in the office. Its abstract says nothing about whether the three colour temperatures were luminance-matched, and that has not been possible to verify, so the finding cannot be separated from a possible brightness confound. Amber keeps 2700 K by default because one unreplicated study with an unresolved confound is not enough to move everyone’s default — but the conflict is real, and it is a conflict between two different endpoints rather than a disagreement about one. The sliders still reach 1950 K for anyone who wants maximum amber, and stop there because below about 1930 K the blue gain clamps to exactly zero and nothing further changes.

### Why evening dimming exists

ISO 9241-303 suggests 100–150 cd/m² for screens at 500 lx horizontal illuminance. Under low light the comfortable band is far lower, though the literature is not tight about where: Na & Suk (2015) measured 10 cd/m² for a first glance and 40 for continuous viewing, Zhou et al. (2021) 20.63 to 36.20 at 0 lx across three endpoints, Lin et al. (2022) 63.9 at 1 lx — a sixfold spread across studies. Amber treats 20 cd/m² as a floor rather than a target, and takes it from the bottom of that spread rather than from any single study. That spread is only about near-dark rooms; once the room is lit the same literature disagrees by a factor of three — Kim et al. (2017) put the lower comfort limit at 113 cd/m² for 50 lx, where Zhou et al. (2021) measured optima of 34.5 and 41.4 cd/m² at the same illuminance. There is no ambient-independent floor. Keeping noon-level screen brightness after dark is a major source of evening discomfort — hence the dusk transition.

---

## Features

### Smart mode

Scheduled from wake / bedtime anchors:

| Phase | When | Default |
|---|---|---|
| Day | Wake → 3 h before bed | 6500 K ×1.00 |
| Dusk | From sunset (if earlier than the boundary above) | Smooth to ~5280 K ×0.84 |
| Bedtime | From 3 h before bed; 90 min ramp then hold | 4300 K ×0.55 |
| Deep-night sleep aid | From bedtime; 45 min ramp then hold | 2700 K ×0.56, no extra dimming |
| Dawn | 30 min before wake | Return to day values |

Transitions use smoothstep; CCT interpolates in mired space (perceptually linear for color temperature).

### Sunrise / sunset sources

Four options; default is the second:

| Source | Notes |
|---|---|
| Off | Schedule from wake / bedtime only |
| **Follow system appearance** (default) | macOS Appearance → Auto switches to Dark at sunset. Listening for `AppleInterfaceThemeChangedNotification` infers sunset. **No location permission, no continuous power cost.** Requires Appearance set to Auto |
| Use location | CoreLocation fetches coordinates once, caches locally; all later math is local |
| Manual coordinates | Enter lat/lon; 0.1° is enough (error < 1 minute) |

Sunrise/sunset use the NOAA Solar Calculator locally. Self-test checks:

| Place / date | This app | Reference |
|---|---|---|
| Greenwich 2025-06-21 | Sunrise 03:42, sunset 20:20 UTC | 03:43, 20:21 |
| Greenwich 2025-12-21 | Sunrise 08:03, sunset 15:52 UTC | 08:04, 15:53 |
| Beijing 2025-03-20 | Sunrise 06:18, sunset 18:25 CST | 06:19, 18:26 |

### Manual mode

Sliders for CCT (1950–6500 K), LUT factor, and extra dimming; manual defaults 4500 K ×0.80. Night CCT range is 1950–4500 K. With night sleep aid on, entering the deep-night window still switches to more conservative values.

### Live metrics

The menu shows, for the current settings:

- **Melanopic output** — light that drives melatonin suppression, relative to native white at full brightness
- **Relative output** — photopic model output after LUT and overlay
- **Blue-channel attenuation** — model attenuation after LUT and overlay

Values use a spectral model of a typical LED-backlit sRGB panel. **They describe relative screen output for comparison only — not hardware brightness, lux, nits, or absolute mEDI.**

Reference numbers:

| Preset | Melanopic output | Relative output | Assumed backlight 30 / 120 / 400 nits |
|---|---|---|---|
| Day 6500 K ×1.00 | 100% | 100% | 30 / 120 / 400 nits |
| Bedtime 4300 K ×0.55 | 32.8% | 42.6% | 12.8 / 51.1 / 170.4 nits |
| Deep night 2700 K ×0.56 | 15.3% | 30.0% | 9.0 / 36.0 / 120.1 nits |

Absolute-brightness columns are scenarios for a given backlight, not runtime measurements or guarantees.

---

## Self-tests

```bash
swift run Amber --selftest             # Color science, melanopsin curve, solar times, 24 h schedule walk-through
swift run Amber --compare-presets      # Compare v1/v2 presets; relative metrics and backlight scenarios
swift run Amber --apply 2700 0.62      # End-to-end LUT write accuracy + restore
swift run Amber --restore-test         # Confirm restore does not damage display calibration
swift run Amber --render-ui out.png    # Offscreen-render the menu UI to PNG
swift run Amber --auto-brightness      # Read system auto-brightness; add on/off to write it
swift run Amber --ambient --watch      # Log raw ambient-sensor readings to CSV; read-only
python3 Scripts/check-localization.py  # Four-locale key parity + locale codes vs build product
python3 Scripts/check-readme-parity.py  # Keep README.md and README.zh-Hans.md in sync
```

The “locale code vs build product” check in `check-localization.py` exists for a real reason: the source directory is `Resources/zh-Hans.lproj`, but SwiftPM lowercases it to `zh-hans.lproj` inside `Amber_Amber.bundle`. `Bundle.path(forResource:ofType:)` matches the resource table by exact string; a case mismatch returns nil and the Chinese UI silently falls back to raw keys — no compile error, only visible when you switch to Chinese. Always check the **build product**, not the source tree.

`--render-ui` needs neither Accessibility permission nor clicking the menu bar: it hosts the real `MenuContentView`, runs full layout, and screenshots — catching overflow, narrow controls, and contrast issues that compile-time checks miss.

`--restore-test` writes a nonlinear fake calibration with an S-curve, runs the full “capture baseline → apply → restore” loop, compares the whole table pointwise, and subtracts a write-then-read control to isolate table-length resampling noise.

**Why that test exists:** an early implementation called `CGDisplayRestoreColorSyncSettings()`, which on built-in XDR panels wiped the system-loaded calibration to a linear ramp and did not restore it — permanently breaking the user’s display calibration until re-login. Restore now writes back the original LUT captured before adjusting each display; attributable error 0.000000.

---

## Known limitations

- **Do not run system Night Shift at the same time.** It works below the gamma layer, so it does not overwrite the LUT — the two warmings multiply instead, and the result is warmer than either intends. Tools that *do* fight over the same table are f.lux, Lunar, BetterDisplay and MonitorControl; every 15 minutes Amber checks whether one of them overwrote it and, if so, adopts that table as the new baseline — damage control, not a good setup.
- Absolute nits are **modeled, never measured**, and only on Apple Silicon built-in displays, from two undocumented `DisplayServices` symbols plus one IORegistry metadata field, any of which Apple may rename. The model has not been checked against a photometer. On external displays, on Intel Macs, or if any input goes missing, Amber falls back to relative attenuation and the comfort floor cannot be enforced.
- The “Automatically adjust brightness” switch also goes through undocumented interfaces (three `DisplayServices` symbols, looked up weakly with `dlsym`). If the symbols disappear the switch disables itself and nothing else is affected; the private API does mean Amber is not a candidate for the Mac App Store.
- Dimming through the LUT scales white but not black, so on an LCD the on-screen contrast ratio falls with the output factor. On the mini-LED XDR panels the loss is irrelevant; on a MacBook Air it is not.
- Writing gamma tables makes macOS turn off HDR/EDR while Amber is active.
- There are reports (FB18559786, FB19136488) of `CGSetDisplayTransferByTable` being silently ignored on Apple Silicon built-in displays while “Automatically adjust brightness” is on. It reproduces on some macOS builds and not others; `--apply` verifies by reading the table back, so run it if colours never change.
- Room light can dominate dose at the eye; relative melanopic metrics describe the screen model only, not room total light or absolute mEDI.
- Exposure duration is part of dose. In Wood et al.’s tablet study, one hour at max brightness alone did not significantly suppress melatonin; two hours did. Amber does not track usage time.
- LUT changes do not appear in screenshots or screen recordings.
- A few capture cards / virtual displays cannot write LUTs; the app falls back to an overlay.
- The overlay sits above `CGShieldingWindowLevel` and can cover system alerts (clicks pass through).
- Launch-at-login uses `SMAppService`; the app must be signed (`build.sh` ad-hoc signs) and at a stable path — prefer `/Applications`.

---

## Code layout

```
Sources/Amber/
  main.swift              Entry; handles diagnostic flags first
  AmberApp.swift          MenuBarExtra + AppDelegate + signal handling
  Diagnostics.swift       Self-test / verification tools
  Localization.swift      Four-locale string tables and formatting
  Core/
    ColorScience.swift    CIE CMFs, Planckian locus, melanopsin, melanopic metrics
    SolarClock.swift      NOAA sunrise/sunset
    SolarProvider.swift   Unified solar info sources
    Schedule.swift        Time → light target (pure) + adaptive stepping
    Settings.swift        Persistence with tolerant decoding
    GammaController.swift LUT I/O, baselines, lossless restore, overwrite detection
    OverlayController.swift Overlay (extra dim / fallback only)
    BacklightReader.swift Current built-in backlight in nits (IORegistry)
    AutoBrightness.swift  System “Automatically adjust brightness” (DisplayServices, weak lookup)
    Engine.swift          Orchestration + low-power timing + system events
  UI/
    MenuContentView.swift Menu UI
  Resources/
    {en,fr,es,zh-Hans}.lproj/Localizable.strings
Scripts/
  check-localization.py   Localization integrity checks
```

`Schedule.evaluate` and `ColorScience` are pure functions with no system APIs — that is why self-tests can cover the core logic.

---

## References

- Brown TM, Brainard GC, Cajochen C, et al. (2022). Recommendations for daytime, evening, and nighttime indoor light exposure to best support physiology, sleep, and wakefulness in healthy adults. *PLOS Biology* 20(3): e3001571. https://doi.org/10.1371/journal.pbio.3001571
- Singh S, Keller PR, Busija L, McMillan P, Makrai E, Lawrenson JG, Hull CC, Downie LE (2023). Blue-light filtering spectacle lenses for visual performance, sleep, and macular health in adults. *Cochrane Database of Systematic Reviews* 8: CD013244. https://doi.org/10.1002/14651858.CD013244.pub2
- Nagare R, Plitnick B, Figueiro MG (2019). Does the iPad Night Shift mode reduce melatonin suppression? *Lighting Research & Technology* 51(3): 373–383. https://doi.org/10.1177/1477153517748189
- Zhou Y, Shi H, Chen Q-W, Ru T, Zhou G (2021). Investigation of the optimum display luminance of an LCD screen under different ambient illuminances in the evening. *Applied Sciences* 11(9): 4108. https://doi.org/10.3390/app11094108
- Kim SR, Lee SH, Jeon DH, Kim JS, Lee SW (2017). Optimum display luminance dependence on ambient illuminance. *Optical Engineering* 56(1): 017110. https://doi.org/10.1117/1.OE.56.1.017110
- Na N, Suk H-J (2015). Adaptive display luminance for viewing smartphones under low illuminance. *Optics Express* 23(13): 16912–16920. https://doi.org/10.1364/OE.23.016912
- Lin C, Yi X, Ji Z, Hou D, Lin Y (2022). Optimum display luminance under a wide range of ambient light for cockpit displays. *Optics Express* 30(21): 38439–38457. https://doi.org/10.1364/OE.466039
- Yu H, Akita T (2019). Effect of luminance contrast ratio of character on readability and visual fatigue during long-term reading using tablet PC in low luminance environment. *Journal of the Architectural Institute of Korea Structure & Construction* 35(5): 191–202. https://doi.org/10.5659/JAIK_SC.2019.35.5.191
- Xie X, Yu S, Chen D (2025). Effects of screen color mode and color temperature on visual fatigue under different ambient illuminations. *International Journal of Human–Computer Interaction* 41(2): 821–833. https://doi.org/10.1080/10447318.2024.2305982
- Nagare R, Rea MS, Plitnick B, Figueiro MG (2019). Nocturnal melatonin suppression by adolescents and adults for different levels, spectra, and durations of light exposure. *Journal of Biological Rhythms* 34(2): 178–194. https://doi.org/10.1177/0748730419828056
- Wood B, Rea MS, Plitnick B, Figueiro MG (2013). Light level and duration of exposure determine the impact of self-luminous tablets on melatonin suppression. *Applied Ergonomics* 44(2): 237–240. https://doi.org/10.1016/j.apergo.2012.07.008
- Li Z, Zhu Y, Ye Q, Luo MR (2026). Impact of mobile display background illuminance and spectrum on circadian rhythms, visual fatigue, and cognitive performance in nighttime environments. *Building and Environment* 288: 113961. https://doi.org/10.1016/j.buildenv.2025.113961
- Phillips AJK, Vidafar P, Burns AC, McGlashan EM, Anderson C, Rajaratnam SMW, Lockley SW, Cain SW (2019). High sensitivity and interindividual variability in the response of the human circadian system to evening light. *PNAS* 116(24): 12019–12024. https://doi.org/10.1073/pnas.1901824116
- Burkhart K, Phelps JR (2009). Amber lenses to block blue light and improve sleep: a randomized trial. *Chronobiology International* 26(8): 1602–1612. https://doi.org/10.3109/07420520903523719
- Shechter A, Kim EW, St-Onge M-P, Westwood AJ (2018). Blocking nocturnal blue light for insomnia: a randomized controlled trial. *Journal of Psychiatric Research* 96: 196–202. https://doi.org/10.1016/j.jpsychires.2017.10.015
- CIE S 026/E:2018. *System for Metrology of Optical Radiation for ipRGC-Influenced Responses to Light.*
- Govardovskii VI, Fyhrquist N, Reuter T, et al. (2000). In search of the visual pigment template. *Visual Neuroscience* 17(4): 509–528.
- Wyman C, Sloan PP, Shirley P (2013). Simple analytic approximations to the CIE XYZ color matching functions. *Journal of Computer Graphics Techniques* 2(2): 1–11.
- Kim YS, et al. (1996). Cubic polynomial approximation of the Planckian locus (1667–25000 K).
- American Academy of Ophthalmology. *Should You Be Worried About Blue Light?* https://www.aao.org/eye-health/tips-prevention/should-you-be-worried-about-blue-light
- ISO 9241-303:2011. *Ergonomics of human-system interaction — Requirements for electronic visual displays.*

---

## Contributing

Before changing code, run these three — they cover the easiest regressions:

```bash
swift build && swift run Amber --selftest && python3 Scripts/check-localization.py
```

When changing light parameters, always check `--compare-presets` for the net effect on **melanopic dose**. The biggest pitfall this project hit: tuning CCT from one paper without recomputing dose afterward — visual-fatigue and circadian literature optimize **different endpoints**, and their optima often conflict.

New UI copy must be added to all four `Localizable.strings` files (`en` / `fr` / `es` / `zh-Hans`); a missing key shows as the raw key in that locale.

## License

[MIT](LICENSE)

This project is not a medical device and does not give medical advice. Parameters are **engineering starting points** from public literature, not clinical thresholds. Individual sensitivity to nighttime light varies more than 50-fold: Phillips et al. (2019) found half-maximal melatonin suppression anywhere from 6 to 350 lux across 55 people. For sleep or eye conditions, see a professional.

# Where the C version stands (1.3.2), before the C++ rewrite

Measured and read on 28 December 2026. The C version is kept on
`old_C_version_main`; the line numbers below are that version's.

## Targets

| | Machine | Rule |
|---|---|---|
| Flat | i7-1270P, Iris Xe, 1920x1200 at 60 Hz | 60 fps, every pass at native size, no internal scaling |
| Memory | any, at the display's full size | at most 2 GB of video memory |
| VR | the main PC, RTX 3080 Ti and Quest 2 | the VR guide's twelve rules |

## Speed on the Iris Xe

Unclamped time from one frame to the next, fullscreen. The GPU timer agrees
with it to within a few per cent.

| Run | Scene / cloud buffer | Frame | fps |
|---|---|---|---|
| automatic quality (settles at 5) | 1024x640 / 418x261 | 51 ms | 19.5 |
| clear, quality 100 | 1920x1200 / 1498x936 | 173 ms | 5.8 |
| Himalaya, quality 100 | same | 186 ms | 5.4 |
| towering, quality 100 | same | 252 ms | 4.0 |
| thunderstorm, quality 100 | same | 378 ms | 2.6 |

The budget is 16.7 ms, so quality 100 is 10 to 23 times too slow. Runs were
about 20 seconds and held steady; a long run (heat, battery) is not measured.

**Do not use the log's own "fps avg"**: it divides by a clock whose step is
clamped to 0.1 s (`app.c:1406`), so it never reads much below 10.

Per pass, towering, quality 100, mean of 40 frames:

| Pass | 4 samples | 1 sample |
|---|---|---|
| terrain | 123.1 ms | 83.4 ms |
| cloud march | 105.3 | 104.8 |
| weather map + cloud shadow | 6.0 | 6.0 |
| multisample resolve | 4.3 | 2.5 |
| aircraft | 3.9 | 2.9 |
| composite, bloom, final, the rest | 6.7 | 6.6 |
| **total** | **249.3** | **206.2** |

* **Terrain** works out `terrain_height()` from raw noise three times in every
  pixel, dozens of octaves each time (`terrain.frag`, `main`), and the land
  cover on top. Nothing is kept from one frame to the next. Heights and
  normals belong in clipmap textures that are filled only where new ground
  comes into view.
* **Clouds** march up to 140 steps in every pixel of their buffer.
* **Everything else is about 21 ms**, already over the budget by itself.

## What each part is worth

Towering, quality 100, one sample, 18 frames each, with parts of the shaders
switched off. These are bounds on what a change can save, not finished work.

| Switched off | Terrain | Clouds | Whole frame |
|---|---|---|---|
| nothing | 82.4 ms | 104.3 | 204.8 |
| terrain heights | 35.7 | 104.3 | 158.2 |
| terrain land cover | 43.8 | 104.7 | 166.6 |
| both | 4.3 | 103.4 | 125.7 |
| clouds: hashed drags replaced by a texture read | 82.7 | 68.0 | 167.3 |
| clouds: march toward the sun | 81.7 | 100.1 | 199.7 |
| clouds: both | 81.9 | 64.4 | 162.9 |
| clouds: both, 48 steps for 140 | 82.2 | 24.3 | 122.9 |
| the same, cloud buffer at full size | 82.3 | 39.1 | 138.7 |
| all of it, cloud buffer at full size | 4.2 | 38.6 | 59.9 |

* Storing the heights is only half of it: the land cover has to be stored too.
* The march toward the sun is cheap here. Most of the cost is stepping, much of
  it probably through empty air, so skipping that comes before a light volume.
* The last row still leaves 17 ms outside terrain and clouds.

## Video memory

Peak, from Windows' own counters.

| | Peak |
|---|---|
| Iris Xe, 1920x1200, quality 100 | 540 MB (shared) |
| Iris Xe, automatic quality | 210 MB (shared) |
| RTX 3080 Ti, 3840x2160, quality 100, 2 samples | 1197 MB + 32 MB shared |

## VR audit, against the guide

Read from the code. Nothing here has been judged in a headset.

| Guide | Finding | Where |
|---|---|---|
| 4.1 | **Wrong.** The step comes from the wall clock, not the display times | `app.c:1404` |
| 4.2 | **Wrong.** The aircraft, which carries the viewer, is moved before `xrWaitFrame` | `app.c:1417` |
| 4.3 | Partly. Poses are located after the wait and submitted untouched, but the swapchain image waits, the HUD and the menu come between locating and drawing. No `glFlush` before release | `vr.c:661`, `vr.c:692` |
| 4.4 | **Wrong.** Vsync is chosen for the monitor before the headset takes over and never switched off, then the window is swapped every frame: on a 60 Hz monitor that can hold the headset to 60. Otherwise a limiter at 90 paces it | `app.c:151`, `app.c:1457` |
| 5.1 | Good. Eye position in double, geometry relative to the eye | `app.c:1149` |
| 5.3 | Good. Lopsided projection from the four tangents | `mathx.h:172` |
| 5.4 | To check. Terrain levels are laid out separately for each eye | `render.c:998` |
| 6 | To check. Aircraft near plane 0.12 m, the guide wants 0.03 to 0.05 | `camera.c:351` |
| 7 | **Wrong.** One projection layer; HUD and menu are painted into the eye picture | `vr.c:700` |
| 8 | **Wrong.** Resolution scale down to 0.6, moved by the automatic quality | `render.c:180` |
| 9 | **Wrong.** The scene is drawn twice | `app.c:1115` |
| Rule 10 | **Wrong.** Clouds accumulate over frames at 0.93; lens effects stay on | `render.c:1221` |
| 12.3 | **Wrong.** The trigger has one threshold, no hysteresis | `app.c`, `vr_controls` |
| 14 | **Missing.** `vr_recentre()` is empty | `vr.c:552` |
| 16 | **Missing.** No fake headset, no timing log | |

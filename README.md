# Camera Reprojection for Godot

**English (EN)** | [Русский (RU)](README.ru.md)

**Smoother camera motion between full 3D renders.**

![Godot 4.7](https://img.shields.io/badge/Godot-4.7-478CBF?logo=godotengine&logoColor=white) ![Renderer: Forward+](https://img.shields.io/badge/Renderer-Forward%2B-6750A4) [![License: MIT](https://img.shields.io/badge/License-MIT-2ea44f)](LICENSE)

[How it works](#how-it-works) | [Limitations](#limitations)

**Verified on Godot 4.7.2 stable (.NET build), Forward+.** Other patch versions have not been verified for this listing.

This experimental add-on uses the latest camera pose to reproject the last fully rendered perspective view. An optional cropped render refreshes one moving subject and the scenery revealed behind it. The HUD is drawn separately.

| Output cadence | Full world renders | Intermediate output |
|---:|---:|---:|
| 60 Hz, Auto Interval 2 | Up to 30/s | Up to 30/s |
| 120 Hz, Auto Interval 2 | Up to 60/s | Up to 60/s |
| 120 Hz, Auto Interval 3 | Up to 40/s | Up to 80/s |

These are expected schedules at a steady output rate, not benchmark results. Intermediate output can be a warped or held image. Camera cuts and fast movement can cause extra full renders. The add-on does not change VSync or the frame cap.

## Quick start

1. Copy `addons/camera_reprojection/` into the Godot project root, beside `project.godot`.
2. Use **Godot 4.7 / Forward+**, a perspective **Camera3D**, and disable TAA. No .NET, engine fork, SteamVR, or headset is required.
3. Open **Project → Project Settings → Plugins** and enable **Camera Reprojection**.
4. In your scene, add **CameraReprojection** as a direct child of the camera. Start with **World FPS = 0** and **Auto Interval = 2**. Use one presenter per viewport.
5. Optionally set **Focus Target** to the moving actor's root at foot level; size the focus capsule to cover its animation, hair, and equipment. Keep the HUD on a canvas layer above −100. Run the scene to see the effect.

| Setting | What it does |
|---|---|
| **World FPS** | Zero uses the Auto Interval; a positive value sets a target for full world renders. |
| **Auto Interval** | 2–4 output frames per full world render under steady conditions. |
| **Focus Target** | Enables the cropped render for one actor. |
| **Follow Current Camera** | Follows camera switches in that viewport and discards stale history. |
| `enabled` / `invalidate()` | Switch back to native rendering / request a fresh full frame after an abrupt change. |

## How it works

1. A **SubViewport** renders a slightly padded view. A **CompositorEffect** copies depth on the GPU. No CPU image readback is used.
2. Between full renders, a shader maps pixels in the latest view back into the cached image. Pure rotation uses only the camera transform; translation also samples depth to account for parallax.
3. When enabled and applicable, a cropped camera redraws the union of the subject's old and new screen bounds. A soft edge composites this region over the reprojected image. Abrupt changes can force a new full render rather than stretching invalid history.

## Limitations

- Best on mostly static scenery with moderate camera motion. Objects outside the focus region do not animate at the output cadence. Fine grass, particles and transparent surfaces may reveal artifacts.
- A cropped render still has visibility, geometry, and shadow cost. Benchmark frame times and input response against native rendering at the same settings. A frame counter alone does not prove every image was displayed.
- There is no extra output while Godot's own frame loop is blocked. This is not native high-FPS rendering, optical-flow interpolation, or a replacement for engine optimization.
- Compatibility, orthographic cameras, XR and TAA are not supported by this implementation. An existing camera compositor can prevent activation.

## Inspiration and references

This project is **based on the reprojection approach described by Valve for Steam Frame**: reuse a rendered frame with an updated view. It is an **independent Godot implementation for desktop displays**. It does not contain, link to, or require Valve's SteamVR compositor code and is not affiliated with or endorsed by Valve.

- Valve: [Steam Frame reprojection](https://partner.steamgames.com/doc/steamhardware/steamframe/reprojection) and [VR application preferences](https://partner.steamgames.com/doc/steamhardware/steamframe/vrpreferences)
- Godot: [SubViewport](https://docs.godotengine.org/en/4.7/classes/class_subviewport.html) · [CompositorEffect](https://docs.godotengine.org/en/4.7/classes/class_compositoreffect.html) · [Depth and reverse Z](https://docs.godotengine.org/en/4.7/tutorials/shaders/advanced_postprocessing.html)

## Contributing

If the add-on helps your project, consider [giving it a star on GitHub](https://github.com/IuriKiriak/godot-camera-reprojection/stargazers).

For rendering bugs, include the Godot version, graphics API, GPU, resolution, and a small reproducible scene if possible. Report whether the issue happens in native mode, and with the focus pass disabled.

## License

Source code is available under the [MIT License](LICENSE). Valve's documentation is linked as a reference and is not covered by this repository's license.

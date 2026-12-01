# Godot WebGPU (web)

Standalone tooling for shipping a Godot **web** export on the **WebGPU** backend.
No dependencies — drop it into any web project, XR or not. Two pieces:

- **Fast WebGPU setup** — one click configures the project + restarts the editor.
- a **`BakeAnchor`** node for declaring runtime-built materials so their shaders
  bake ahead of time.

Requires a custom Godot engine build that has the WebGPU driver + shader baker.
On a stock Godot it's a harmless no-op.

## Select WebGPU / WebXR / both

Selection always lives in each individual Web export preset, whether or not
XR Suite is installed. This lets one project keep a conservative WebGL preset
and a separate WebGPU preset without synchronized duplicate controls.

Project Validator reads those choices for validation but never changes them.
WebGPU options are registered only for Web presets and never appear in Android
profiles.

- **`WebGPU`** (this addon) → the WebGPU rendering backend. Turning it on bakes
  shaders automatically (the raw `Shader Baker` toggle is hidden - it's plumbing),
  points the web build at WebGPU, and shows an in-panel **status line**:
  `✓ WebGPU preset enabled` once the project is ready, or a warning +
  one-click setup popup if it isn't.
- **`Uses WebXR`** (Godot's own) → build an immersive **WebXR** app (also makes
  the WebGPU adapter XR-compatible when both are on).

Turn on **either, or both** — WebGPU and WebXR are independent and compose:
WebGPU alone = a non-XR WebGPU game, WebXR alone = a WebGL WebXR app, both =
WebXR running on WebGPU (adapting to WebGPU-XR where the browser supports it,
else WebGL-XR).

## Fast WebGPU setup (one click + restart)

A WebGPU build needs the editor on the **Mobile** renderer (so the shader baker
runs — it only runs when the *editor* uses a RenderingDevice renderer, fixed at
startup). That's the one fiddly bit, so **ticking `WebGPU` on an unconfigured
project pops a one-click dialog**: it sets `rendering_method = mobile`,
`rendering_method.web = mobile`, `driver.web = webgpu`, disables multiview XR
shaders, and **restarts the editor**. After the restart, tick `WebGPU` again — it
sticks, and the status line reads **✓ WebGPU preset enabled**. The status is
shown only when the editor is actually running the required renderer, so it
never claims ready before a needed restart.

## Runtime-built materials on WebGPU: declare-and-bake

WebGPU has no in-browser shader translation. Shaders are baked ahead of time at
export (SPIR-V → WGSL) — the same model as Unity's shader variant collections —
so a material whose **shader** is first seen at runtime has nothing baked and
fails on the WebGPU backend (`missing from the baked shader cache`). Engines that
author shaders in WGSL directly (Bevy) sidestep it; engines with their own shader
language (Godot, Unity) precompile. This is the industry-standard tradeoff.

Most runtime material changes need **nothing**: changing *uniforms* (albedo
colour, roughness, energy, swapping a texture) reuses an already-baked shader.
You only act when the **shader itself is new** — a `StandardMaterial3D` whose
feature flags differ from anything an exported scene already renders
(`emission_enabled`, transparency, a different cull/blend mode…), or a
`ShaderMaterial` with code no exported scene already uses.

For those, **declare them** with a `BakeAnchor`:

```gdscript
# 1. Save the material as a .tres with its codegen flags frozen (the flags that
#    change the shader — transparency, emission_enabled, cull mode, etc.).
# 2. Drop a BakeAnchor node into any scene reachable from your main scene and add
#    the .tres to its `materials` array (in the inspector or from code).
# 3. At runtime, load()/duplicate() that .tres — its shader is already baked.
```

`BakeAnchor` references each declared material on tiny hidden meshes so the
exporter's shader baker includes it; the references are invisible and freed at
runtime, so there is zero in-game cost. Harmless no-op on WebGL / non-web.

> Verified: a custom `ShaderMaterial` referenced *only* by a `BakeAnchor`, then
> applied to a mesh at runtime, renders on the WebGPU backend with no
> `missing from the baked shader cache` error.

## Texture compression: Basis Universal for one set everywhere

GPUs disagree on compressed formats: desktop GPUs have BC, phones and headsets
have ETC2 and ASTC (some phones also have BC). The WebGPU driver handles all
three, but a texture imported as BC only helps BC devices, and a device without
the format falls back to uncompressed RGBA8.

Import textures with **Compress → Mode = Basis Universal** instead. One file
ships, and at load it is transcoded to whatever the device has: BC7 on a desktop
GPU, ASTC or ETC2 on a phone or headset, RGBA8 only on a device with none of
them. KTX2 files (`.ktx2`, Basis-supercompressed) load the same way, sRGB ones
included. Verified on desktop Chrome (BC7) and a Galaxy S25 Ultra (ASTC 4x4 for
the import, BC7 for KTX2), with all three checkerboards identical.

## First visit: record the pipelines your game uses

A browser compiles every render and compute pipeline the first time a site uses
it, and caches the result for later visits. On a cold first visit the engine
asks for its pipelines a frame before drawing with them, so they compile one
after another while the page is frozen (several seconds on a busy scene).

Record which pipelines your game uses, once, and ship the list:

1. Export, open the page with `?recordpipelines` added to the URL, and play
   through the scenes a first visit should feel smooth in.
2. In the browser console, run `copy(window.__godotWebGPUPipelineKeys)` and paste
   the result into a file named `webgpu_pipelines.keys` at the project root.
3. Export again. This plugin packs the file.

On a first visit the engine then starts compiling those pipelines in the
background the moment it creates them, on the browser's worker threads, ahead of
everything else. On a 48-light Forward+ scene the page went from 6.8 seconds
frozen (ending 8.4 seconds into the boot) to 1.8 seconds (ending at 3.4). Each
entry is a hash of the shader source and the pipeline settings, so an entry made
stale by a change simply stops matching; record again after large changes.
Recording on desktop also covers phones, except for the few pipelines drawn
straight to the screen, whose format differs. `?nopipelinekeys` ignores the list
for comparison.

Recordings add up. A recording starts from the list the export shipped with
(when that list came from the same engine build), and the browser keeps what
each recording found, so several short play-throughs can each cover part of the
game. `?recordpipelines=fresh` starts from nothing. The file names the engine
build that recorded it, and at export this plugin warns when that build is not
the editor's (pipelines whose shaders changed are then missing from it) and when
the list is shorter than at the previous export.

Without a list, the engine compiles scene pipelines in the background at
start-up and holds frames until they are ready, so a first visit is slower but
never compiles a large scene pipeline while the page waits.

## Stripped templates: the build-profile check

Godot's web template carries the whole engine — every class registered, both
renderers, every server — whether or not your project touches any of it. A
custom template built against an engine *build profile* leaves the unused half
out. Measured on a 48-light gallery: **40.5 MB of wasm down to 26.8, and 7.11 MB
of brotli down to 4.99.** Same frame, same console.

The catch is that such a template fits **one project at one moment**: the
classes it left out are gone from the binary, so the day you add a node it does
not have, the scene fails to load — and nothing at export time says so.

So when this preset's `custom_template/release` has a `.build` file beside it
(which `misc/webgpu_scripts/build-web-profiled.sh` writes when it builds one),
exporting re-runs the editor's own detection and names any class the project has
started using since. An ordinary template has no such file and pays nothing.

## Contents

```text
addons/godot_webgpu/
  plugin.cfg / plugin.gd     # WebGPU toggle + conditional "Set up WebGPU rendering"
  webgpu_export_plugin.gd    # the "WebGPU" Web-export toggle (auto-bakes, hides Shader Baker)
  bake_anchor.gd             # BakeAnchor: declare runtime-built materials to bake
```

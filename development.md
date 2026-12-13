# Developing DXController

Script-side mod for the DXController project, plus the launcher source it
ships alongside. Builds `DXController.u` (the mod), an overlay on stock
`DeusEx.u` (a few hooks into base-game classes), and `DeusEx.exe` (the
launcher with the SDL3-based gamepad backend).

## Repo layout

```
DXController/Classes/*.uc   the mod — one package, compiles to DXController.u
DeusEx/Classes/*.uc         overlay edits to stock DeusEx classes (rebuilds DeusEx.u)
launcher/                   launcher source (fork of Deus Exe — builds DeusEx.exe)
assets/                     source art + generators for the DXController textures
build.ps1                   build + install everything (see Building)
sync-and-build.sh, flake.nix maintainer's WSL/Nix wrapper for the same steps
.github/workflows/build.yml CI build and release packaging
scripting-reference.txt     UE1-era UnrealScript language reference
```

Base-game behaviour is changed by placing an edited copy of a stock class
under `DeusEx/Classes/` — the build overlays it on the stock tree.
Unrebuildable packages (`Engine.u` and friends) are diverted by
subclassing and repointing an `.ini` binding instead. See
[Source overlay model](#source-overlay-model).

CI clones a private `deusex-buildtools` repo holding a stock game tree
(engine `.u` files, `UCC.exe`, base `.ini`s) so the build can run
without a game install.

## Building

Prerequisites, all on Windows:

- A Deus Ex GOTY install.
- Visual Studio 2022 Build Tools (or Visual Studio) with the "Desktop
  development with C++" workload.
- [`uv`](https://docs.astral.sh/uv/): `winget install astral-sh.uv`,
  then open a new terminal. `uv` fetches Python and the texture
  generators' dependencies during build.

One-time setup: export the stock `DeusEx` source so the overlay has
something to sit on top of. From the game's `System\` directory:

```
ucc batchexport DeusEx.u Class uc ..\DeusEx\Classes
```

Then, from the repo root in PowerShell:

```
.\build.ps1 -GameDir "C:\Games\Deus Ex"
```

`-SkipLauncher` and `-SkipScripts` build one half only. If PowerShell
refuses to run the script, allow local scripts once with
`Set-ExecutionPolicy -Scope CurrentUser RemoteSigned`. Output lands in
`<GameDir>\System\`: `DeusEx.u`, `DXController.u`, `DeusEx.exe`.

## Releases

CI builds on every push to `master`; on a `v*` tag it assembles a
release `.zip` containing `DeusEx.u`, `DXController.u`, `README.md`,
and `DeusEx.exe` (built by `build.ps1`).

To cut a release, push a `v*` tag.

## Launcher architecture

### Error-handling policy

Four ways to react to a failure, one per situation:

- **`GError->Log`** — fatal, unwinds. Unrecoverable startup failures only.
- **`GLog` and continue** — degraded but still running. The default for a
  failed Win32 call or a missing ini section.
- **Silent return** — only with a comment saying why nothing is logged.
- **`assert`** — internal invariants ("can't happen given our own code").
  Never the sole guard on a condition reachable from external state (ini
  contents, Win32 return values, engine/script objects, file system): it
  compiles out in Release, leaving an unguarded dereference. Guard those,
  and keep the assert only if it still documents something.

Inside the main loop, prefer the documented silent return: a condition that
holds for many consecutive frames would otherwise flood the log.

### Pure-unit layer and test scaffold

Launcher logic that is pure computation — no syscalls, no engine headers,
no PCH — lives as a `.h`/`.cpp` pair directly in `launcher/src/` (a plain
`<windows.h>` include for types like `RECT`/`SYSTEMTIME`/`DWORD` is fine).
The main loop and its handlers stay thin shims: gather OS/engine facts,
call a pure function to decide, apply the result via Win32/engine calls.
Current units: `FrameStats`, `FramePacing`, `CursorPolicy`, `LogTime`,
`LogPath`, `CrashRecord`, `StartupHeader`, `StickResponse`,
`ButtonMapResolve`, `AxisMapParse`, `PadActivity`, `PadNavGraph`,
`PadRepeat`.

`launcher/tests/` builds these units against doctest (vendored header,
`launcher/tests/doctest.h`) via `launcher/tests/tests.vcxproj`, a
console-exe project in `launcher.sln` that never includes engine headers
or links engine libs. The solution build compiles the tests but never
runs them. `build.ps1` and `sync-and-build.sh` run the test exe after
msbuild and before installing, so a red test blocks the install;
`launcher/build.sh` builds and runs it without installing. CI gets this
through `build.ps1`.

Every new pure-unit or test source file needs explicit `launcher.vcxproj`/
`tests.vcxproj` (+ `.filters`) entries — no globbing — and must not set
`PrecompiledHeader=Use`.

A pure unit that is mostly a data table lives entirely in a header, so
the tests can check the real table rather than a copy: `FixAppNavTable.h`
and `BytePatchSites.h` are the two.

### Main loop (`CLauncher::MainLoop`, `Launcher.cpp`)

The loop paces itself with a message-aware wait rather than a busy-spin:
a high-resolution waitable timer (`CreateWaitableTimerExW` with
`CREATE_WAITABLE_TIMER_HIGH_RESOLUTION`, falling back to a
non-high-res timer or, if timer creation fails outright, to
`MsgWaitForMultipleObjects`'s own millisecond timeout) is waited on with
`MsgWaitForMultipleObjects(..., QS_ALLINPUT)`; a message wake pumps
`PeekMessage` and re-arms the wait, a timer wake proceeds to tick. This
keeps the window responsive at any `FPSLimit`, including 1. The thread
is deliberately **not** MMCSS-registered. MMCSS budgets threads that
wait each cycle; at `FPSLimit=0` the loop never waits and is
periodically demoted to near-idle priority. Bisect-confirmed effects of
registering: stuttering menu animation, and permanent lockups inside
the NVIDIA driver's texture-creation critical section (the demoted
thread loses the unfair-lock race against driver worker threads
indefinitely; the hung window then stalls every
`SendMessage(HWND_BROADCAST)` sender on the desktop, up to and
including the shell).

The effective tick period is the smaller *non-zero* rate among
`FPSLimit` and `pEngine->GetMaxTickRate()` — not a plain `min()`, which
would let a zero (unlimited) value win over a real cap. Zero on both
sides means no wait, one pump per iteration. The next deadline is
derived from the current frame's post-wait timestamp (non-accumulating),
so an overrunning frame doesn't trigger a catch-up burst.

Facts are gathered at two points in the loop, deliberately:

- **Pre-tick** (`GetCursorPos`, `GetFocus`, client rect, etc.) — feeds
  the message pump, the modifier-release check, and `Gamepad.Poll`
  (which needs this frame's focus state). Gamepad poll and the final
  input pump run immediately before `Tick`, so pad input has the same
  one-frame freshness as mouse input.
- **Post-tick** — `Tick()` can destroy the viewport (window closed
  mid-tick), so `m_pViewPort` is re-validated against
  `pEngine->Client->Viewports.Num()` right after `Tick` returns, and
  everything that dereferences the viewport (player/`rootWindow`/
  `bInMenu`, auto-FOV, cursor apply) reads its facts only after that
  re-validation, not before. Collapsing the two fact blocks into one
  reintroduces a use-after-free. The same block re-reads `Viewports(0)`
  and its window handle every frame: a video-mode change can replace
  either, and anything bound to the old handle (raw-input registration)
  is moved to the new one when it changes.

The loop also restores the game window when it is the foreground
window yet minimized (alt-tab back into exclusive fullscreen can leave
it that way). Keyed on the game window itself, not the process, so the
log window being foreground while the game is minimized is left alone.

A ring buffer records per-frame stats (frame duration, deadline
overshoot); `GetFrameStats` (an exec command, alongside `GamepadGetInfo`
etc.) logs count/avg/p50/p99/max and stdev, then resets the buffer.

After each `Tick`, a level watcher logs map changes, `LevelAction`
transitions and queued travel, and the feedback context
(`FFeedbackContextLog`) logs each distinct slow-task status string.
Both feed the crash report's breadcrumbs.

### Data directories and file overrides

`FFileManagerDeusExe` sits under every engine file access and applies
two redirects before the Documents rebase:

- **`.int` overrides** (`IntPaths` in the launcher's ini section): built
  on first use as soon as `GConfig` exists, not at game start. The
  engine reads `DeusEx.int` during `appInit`, and the config cache keeps
  whichever copy it read first, so a list built later would miss it.
- **Conversation packages** (`DeusExCon*.u`): the game requests these
  by bare file name, and `appFindPackageFile` satisfies a bare name from
  the current directory (`System`) before it consults `Core.System
  Paths`, so a mod's copy in a data directory never loads on its own.
  At game start the data directories are scanned in `Paths` order
  (Documents-redirected copy before the install's, `System` itself
  skipped) and each package name maps to the first copy found.

Both redirects apply to `FileSize` as well as `CreateFileReader`, since
`FConfigCacheIni::Find` and `appFindPackageFile` probe existence with
`FileSize` before reading.

### Crash and cursor-state handling

The engine's VC6 guard chain catches a hardware fault in `catch(...)`
and rethrows it as a C++ exception, so by the time anything of ours
runs, the registers and the faulting frames are gone. A vectored
exception handler (`CrashContext::Install`, first thing in `WinMain`)
therefore records every error-severity exception first-chance: the
record, the thread context and a copy of the top 16 KB of the faulting
stack. Latest wins, and the report states the record's age, because
some DLLs raise and swallow probe faults of their own.

`CLauncher`'s constructor sets `GIsGuarded = 1` around the `MainLoop`
call and wraps it in `try/catch(...)`: on catch it calls
`CrashContext::LogReport`, then `GError->HandleError()` for the stock
message box, then force-exits via `appRequestExit(1)` without falling
through into normal constructor teardown (which would run against an
object system `HandleError` already tore down). A
`SetUnhandledExceptionFilter` handler backstops faults that never reach
the guard chain (another thread, a window procedure): reentrancy gate,
cursor release, `GLogHook = NULL`, then the same report.

The report logs, in this order: origin (first-chance record or live
filter pointers, thread, age), exception code and address, the map and
engine-stage breadcrumbs, the register dump, `GErrorHist` (via `Log`,
not `Logf` — the history can already fill Core's format buffer), and
*last* the faulting module+offset and a DbgHelp stack walk — those take
the loader lock and can deadlock if the fault happened under it. The
walk reads the crashed frames from the first-chance snapshot rather
than live memory, since the reporting code runs in frames above them
and would have overwritten them. Launcher frames resolve through `DeusEx.pdb`,
which the release zip ships next to the exe; engine frames resolve
through export tables, which already name most engine functions. Everything runs against static buffers; the line
formatting is the pure `CrashRecord` unit.

Unverified pending the batched manual playtest: the force-exit
semantics of `appRequestExit(1)` (declaration-only in the vendored SDK
headers, no visible definition to check against).

A cursor guard object, constructed at `MainLoop` entry, owns the
currently-applied clip rect and the net `ShowCursor` delta this code
has applied; its destructor releases both (covering normal return and
C++ unwind). The clip is re-verified once per frame against
`GetClipCursor`, so an externally-cleared clip self-heals within a
frame. The clip is also gated on `GetForegroundWindow() == m_hWnd`
rather than `GetFocus()` — `GetFocus()` is thread-queue focus and can
diverge from what the user perceives as the active window — so an
alt-tabbed-and-hung game can never hold a desktop-global clip.

**Quirk — `ShowCursor` is a per-thread counter, and `GetCursorInfo`
does not report it.** Each `ShowCursor` call moves the calling thread's
display counter by exactly ±1 and returns the new value; the cursor
draws over that thread's windows while the counter is ≥ 0. Nothing
else reports that counter: `GetCursorInfo`'s `CURSOR_SHOWING` is the
state of whichever thread's window last received the cursor, and it
only agrees with our counter once the mouse has moved over the game
window. Stepping the counter against `CURSOR_SHOWING` once per frame
therefore ran it away at frame rate — thousands of stray `ShowCursor`
calls after one alt-tab — and the cursor stayed visible in-game for
minutes afterwards. The cursor guard keeps the counter from
`ShowCursor`'s return values (sampled once at construction with a
down/up pair), walks it to the wanted side of zero on each transition
using those return values, and tracks the net delta so its destructor
can return the counter to where it found it. Stock WinDrv touches the
same counter (its capture release walks it up to ≥ 0), which the walk
absorbs.

### Native dialogs

The launcher's three modal dialogs (`CLauncherDialog`, `CFixApp`,
`CDataDirDialog`) derive from `CDialogHost`, which owns the plumbing a
Win32 dialog proc otherwise repeats: the `"this"` window property that
lets the static proc find its object, the title-bar icon, the gamepad
navigator (`m_pPadNav`), and the `WM_TIMER`/`WM_DESTROY`/`WM_CLOSE`
handling. A proc calls `Self<T>()` for its object, then
`HandleCommonMessage()` before its own `switch`, and `Attach<T>()` in
`WM_INITDIALOG`. `CDialogHost`'s destructor is declared in the header
and defaulted in the `.cpp` — `CDialogPadNav` is only forward-declared
in the header, so the `unique_ptr` deleter cannot be instantiated there.

### Log format

`FOutputDeviceFileFlush::Serialize` prepends a `[HH:MM:SS.mmm]` local-time
prefix to every line before delegating to the base class — except
`NAME_Title` events (the `WLog` window caption), which pass through
unprefixed, and a re-entrant call from the base's own critical-error
path, guarded against double-prefixing. At startup, before `appInit`,
the previous log is rotated to `<package>.old.log` (the stock output
device does not rotate on its own); right before `MainLoop` starts, a
single delimited block logs the facts most useful for a bug report in
one place — versions, exe/command line, OS build, renderer/viewport
config, effective FPS cap, active pad identity, `BytePatch` per-site
outcomes, and the ini values that change behaviour.

### Stock-DLL byte patches

`launcher/src/BytePatch.cpp` rewrites a handful of instructions in the
stock DLLs in memory at startup, for bugs that cannot be reached from
UnrealScript. Each site carries a whole-instruction fingerprint and is
written only on an exact match, so an unrecognised build is refused
rather than corrupted; the first mismatch prompts the user and abandons
every remaining site, in every module, because a mismatch means the
install is not the build the patches were measured against. Outcomes are
reported per site in the startup header.

Patched today: two `WinDrv.dll` joystick bugs (see the input pipeline
below) and `DeusEx.dll`'s save-index scan, which read only the low three
digits of a `SaveNNNN` directory name and so capped new save slots at
`Save1000`, overwriting it on every subsequent save. Addresses are given
against each module's preferred image base and relocated by the observed
load delta.

The patcher runs after `InitEngineAndViewport`, which is what guarantees
both modules are bound: loading the game package pulls in `DeusEx.dll`,
and `WinDrv.dll` with it.

## Source overlay model

`DeusEx.u` is rebuildable, so additions live in `DeusEx/Classes/<File>.uc`
banner-delimited like:

```
// === DXController additions: BEGIN ===
...
// === DXController additions: END ===
```

See `DeusEx/Classes/DeusExPlayer.uc` for the canonical example.

**In-place gates are acceptable when surgical.** When a vanilla call
inside a stock function body needs to be suppressed based on
controller-side state, wrap the call in a one-line `if (!bSomeFlag)`
gate tagged with an inline `// DXController gate` comment. See
`DeusEx/Classes/ConWindowActive.uc` for the canonical example. Don't
restructure function bodies, change control flow beyond the gate, or
add new function-internal logic — at that point the change has outgrown
the overlay pattern.

### `DeusEx` can't reference `DXController` types

`DeusEx.u` builds in pass 1 before `DXController` exists. Code under
`DeusEx/Classes/` cannot name a `DXController` type (e.g.
`ControllerRootWindow`, `RadialMenuWindow`).

Pattern when a `DeusEx`-side addition needs to interact with a
`DXController` object: keep the `DeusEx`-side code **state-only** (vars
and pure setters/getters), and orchestrate from `DXController` code
(typically `ControllerConsole` or `ControllerRootWindow`). The crouch
pair is the simplest precedent — `OnGamepadCrouchPress/Release` just
write `bDuck`; the `ControllerConsole` side knows when to call them.

### Packages that can't be rebuilt

`ucc batchexport` recovers scripts, textures, and sounds — not fonts or
meshes. `Engine.u` contains both, so we can't ship an edited version.

Most engine plug-points are ini-bound: `DeusEx.ini`'s `[Engine.Engine]
Console=`, `GameEngine=`, `DefaultGame=`, `ViewportManager=`,
`RenderDevice=`, `AudioDevice=`, `NetworkDevice=`. Subclass the stock
class in `DXController/Classes/` and repoint the binding. See
`DXController/Classes/ControllerConsole.uc` for a working example.

Limits:
- Hardcoded `class'X'` / `Spawn(class'X')` literals inside an
  unrebuildable package can't be diverted. Mitigation: override the
  *caller* if it lives in a package you can rebuild.
- `final function`s can't be overridden in a subclass at all.
- `var config` section identity changes with class identity:
  `Engine.Console` reads `[Engine.Console]`; the subclass reads
  `[DXController.<Name>]`. Migrate keys if existing user settings need
  to apply.

### State-scoped dispatch

UScript `state` blocks can redeclare a function. The actor is in
exactly one state at a time; calls dispatch to the current state's
version if it exists, else to the global one. A subclass that only
overrides `global KeyEvent` therefore intercepts:

- global / gameplay state — yes.
- a parent state that falls through to `global.KeyEvent` — yes (e.g.
  `Console.state Typing`).
- a parent state that handles the event itself — **no** (e.g.
  `Menuing`, `EndMenuing`, `MenuTyping`, `KeyMenuing` on `Console`).

To hook every path, redeclare the state on the subclass and override
the function there too. `Super.X` inside a state block resolves to the
parent's same-state body, not parent's global.

Canonical example: `ControllerConsole.state Menuing`. Stock
`Console.state Menuing.KeyEvent` short-circuits on `Action != IST_Press`
and drops every axis event. The override forwards stick axes
(X/Y/U/V) to `global.KeyEvent` so the class-scoped handler's axis
branch runs in menu mode; triggers stay on `Super` so they don't fire
weapons mid-menu.

## Input flow

```
[OS / gamepad, via SDL3]
       │
       ▼
[Gamepad backend in launcher/src/Gamepad.cpp]
   per-tick poll, deadzone + response curve, edge dedup,
   focus-loss synthetic releases
       │  IK_Joy*/IK_JoyPov*/IK_JoyX/Y/U/V/Z/R + IST_Press/Release/Axis
       ▼
UEngine::InputEvent (Engine.dll)
       ├──► Console::Key  ─►  Console.KeyEvent (script — first chance)
       │                          ↑ this is where DXController hooks
       └──► XInputExt::Process (Extension.dll, == Extension.InputExt)
              ├──► XRootWindow::Process (UI capture? if yes, swallow + sweep releases)
              └──► binding dispatch via Bindings[Key] in [Extension.InputExt]
```

Authoritative reference for stage-by-stage native behaviour:
`../deusex-native-re/docs/input-chain.md`.

The engine's first script-side entry point for any key/axis event is
`Console.KeyEvent(EInputKey Key, EInputAction Action, float Delta)`.
Axes arrive with `IST_Axis` and the raw axis value in `Delta`;
buttons/POV arrive with `IST_Press` / `IST_Release`. State-scoped
overrides exist — see [State-scoped dispatch](#state-scoped-dispatch).

### Native input pipeline

`UseJoystick=False` in `[Engine.Engine]`. This disables `WinDrv.dll`'s
legacy `joyGetPosEx` poll path entirely — the launcher's gamepad
backend is the *only* source of joystick events. Don't re-enable
`UseJoystick`: the legacy path has known bugs (see
`../deusex-native-re/docs/windrv-input.md`) and would race the backend
for the same `IK_Joy*` slots.

The launcher also patches `WinDrv.dll` at startup (see
`launcher/src/BytePatch.cpp` and `windrv-input.md`) to fix two
joystick bugs in the stock binary. The patches are defence-in-depth
given `UseJoystick=False`. `BytePatch: fingerprint MISMATCH` in the
launcher log means the patcher refused to write into an unrecognised
DLL — confirm against the GOG / Steam build the patch was
authored for.

The launcher additionally synthesizes modifier-key releases when the
game window regains focus (`Launcher.cpp`, the `bHasFocus` rising-edge
block). Alt-tabbing away eats the modifier's keyup, leaving Alt held in
every engine key table — including `XRootWindow`'s `keyDownMap`, which
script `IsKeyDown()` reads. Stock `MenuUIWindow` /
`PersonaScreenBaseWindow` `VirtualKeyPressed` reject *all* keys while
`IsKeyDown(Alt|Shift|Ctrl)`, so a stuck Alt killed keyboard Escape and
the gamepad B→Escape synthesis on every menu/persona screen until the
next physical Alt press (a vanilla bug too). The engine cannot
self-heal: WinDrv's `GetKeyState` reconciliation trailer reads
thread-queue state that is just as stale as the bitmaps.

### Script-visible input handler: `Extension.InputExt`

The active `UInput` is `Extension.InputExt` (native class `XInputExt`,
wired via `[Engine.Engine] Input=Extension.InputExt`). It is *not*
stock UE1 `UInput`; its `Process` override changes what reaches the
binding system:

1. **UI gets first refusal.** If the current pawn is an
   `Extension.PlayerPawnExt` with a non-null `rootWindow`, every event
   (key *and* axis) is offered to the C++ window system first. If the
   UI consumes it, InputExt synthesises an `IST_Release` for every
   currently-held bound key (so movement/aim doesn't stick when a menu
   takes focus) and returns without dispatching the binding. This is
   why look/move freeze the instant a UI surface appears.
2. **Press/release de-duplication.** `IST_Press`/`IST_Release` get
   per-key pressed-bit tracking; duplicates and stray releases are
   dropped. `IST_Axis` skips this entirely.
3. **Binding dispatch.** Whatever survives goes through the normal
   `UInput::Exec` path against `Bindings[Key]` from `[Extension.InputExt]`
   in `User.ini`.

Also: `PreProcess` is stubbed to return true (button-alias state-change
synthesis is dead here; pure axis bindings are unaffected). `Key(iKey)`
routes typing into `rootWindow.Key` for UI text controls.

**Implication for the mod:** `Console.KeyEvent` runs *upstream* of
`InputExt::Process`, so axis events reach the script-side hook on
every frame regardless of UI state. What can make axes appear dead in
script is the `state Menuing` short-circuit covered above.

### SDL → UE event mapping

`launcher/src/Gamepad.cpp` (see `kButtonMap`) feeds these `EInputKey`
slots into `Console.KeyEvent`. Buttons beyond the original 14 + D-pad
are ini-remappable via `[DXController.GamepadButtonMap]` (README); the
axes below are fixed, not ini-mapped.

| SDL source                  | UE `EInputKey`        | Byte        | Action          |
|------------------------------|-----------------------|-------------|-----------------|
| Left stick X                 | `IK_JoyX`             | 0xE0        | `IST_Axis`      |
| Left stick Y                 | `IK_JoyY`             | 0xE1        | `IST_Axis`      |
| Left trigger                 | `IK_JoyZ`             | 0xE2        | `IST_Axis`      |
| Right trigger                | `IK_JoyR`             | 0xE3        | `IST_Axis`      |
| Right stick X                | `IK_JoyU`             | 0xE8        | `IST_Axis`      |
| Right stick Y                | `IK_JoyV`‡            | 0xE9        | `IST_Axis`      |
| South (A)                    | `IK_Joy1`             | 0xC8        | Press / Release |
| East (B)                     | `IK_Joy2`             | 0xC9        | Press / Release |
| West (X)                     | `IK_Joy3`             | 0xCA        | Press / Release |
| North (Y)                    | `IK_Joy4`             | 0xCB        | Press / Release |
| Left shoulder (LB)           | `IK_Joy5`             | 0xCC        | Press / Release |
| Right shoulder (RB)          | `IK_Joy6`             | 0xCD        | Press / Release |
| Back                         | `IK_Joy7`             | 0xCE        | Press / Release |
| Start                        | `IK_Joy8`             | 0xCF        | Press / Release |
| Left stick click             | `IK_Joy9`             | 0xD0        | Press / Release |
| Right stick click            | `IK_Joy10`            | 0xD1        | Press / Release |
| Paddle1 (upper right)        | `IK_Joy11`            | 0xD2        | Press / Release |
| Paddle2 (upper left)         | `IK_Joy12`            | 0xD3        | Press / Release |
| Paddle3 (lower right)        | `IK_Joy13`            | 0xD4        | Press / Release |
| Paddle4 (lower left)         | `IK_Joy14`            | 0xD5        | Press / Release |
| Misc1                        | `IK_Joy15`            | 0xD6        | Press / Release |
| Touchpad click                | `IK_Joy16`            | 0xD7        | Press / Release |
| D-pad Up                     | `IK_JoyPovUp`†        | 0xF0        | Press / Release |
| D-pad Down                   | `IK_JoyPovDown`†      | 0xF1        | Press / Release |
| D-pad Left                   | `IK_JoyPovLeft`†      | 0xF2        | Press / Release |
| D-pad Right                  | `IK_JoyPovRight`†     | 0xF3        | Press / Release |

† Modern names from `Actor.uc`. In `Console`-scope these slots are
`IK_UnknownF0..F3` (Console.uc's stale enum) — see UnrealScript quirks.

‡ When `InvertLookY` is set, the launcher emits this axis negated
(`Gamepad.cpp`, right-stick `EmitStickAxes` call). `ControllerConsole`
restores raw values for UI consumers (radial stick, text/camera
scroll), and look-like UI views re-negate locally so they invert too
(`ComputerScreenSecurityNav`'s camera pitch); gameplay look sees the
negated value via the engine binding.

`Guide` and `Misc2`-`Misc6` are unmapped by default (OS-owned / rare
macro keys); reachable via the ini map, like any other slot.
`[DXController.GamepadAxisMap]` (README) adds further analog sources —
gyro rate, accelerometer, touchpad position, raw joystick axes — onto
spare `UnknownXX` slots; see the scope caveat below.

Active-pad selection: the first pad opened becomes active; a button
press or a stick push past a fixed switch threshold from a different
pad hands it the active slot (`CGamepad::ProcessEvents`,
`kActiveSwitchAxisValue`). Trigger motion never switches the active
pad — some pads report a non-zero trigger floor, and SDL delivers
initial axis-state events right after a pad opens, so an idle pad must
not steal the slot. Only the active pad's events are forwarded;
switching first releases/flushes everything the outgoing pad held.

### `[DXController.GamepadButtonMap]`

Layers ini overrides onto the compiled-in default button map
(`LoadButtonMap()`): a line names an SDL button (resolved via
`SDL_GetGamepadButtonFromString`) and an `EInputKey` destination
(resolved via `pViewport->Input->FindKeyName()`, same table
`[Extension.InputExt]` bindings use). Applied as defaults-then-overrides,
then validated on the *final* resolved map — a destination collision
(with another button, a fixed axis slot, or an axis-map destination)
is rejected and logged, and the losing button reverts to its default
or to `None`. This is what makes a two-line swap onto an occupied slot
valid: the displaced button's own remap line removes it from the
default slot before validation runs. Backfills unset SDL button names
on load, like `[DXController.ControllerSettings]`. User-facing format
and worked examples are in the README.

### `[DXController.GamepadAxisMap]`

No compiled-in defaults — an empty map does nothing, and the section
is never backfilled. Each line names a source (`gyro.*`, `accel.*`,
`touchpad.*`, `joyaxis.N`) and an `EInputKey` destination with optional
`Scale`/`Deadzone`, resolved and validated the same way as the button
map (`LoadAxisMap()` runs after `LoadButtonMap()`, so it also rejects
destinations the button map already claimed). `gyro.*`/`accel.*`
sources demand-enable the corresponding SDL sensor on the active
pad's hardware only while the map contains such an entry, and disable
it again once the last entry referencing it is removed. See the
README for source units, the free-slot list, and required-`Scale` /
required-`Deadzone` pitfalls.

Ini-mapped axis slots are outside the ranges the mod's script-side
input hooks whitelist: `ControllerConsole.IsGamepadKey` covers
`Joy1..16`/D-pad/`JoyX/Y/Z/R/U/V` only, and `state Menuing`'s axis
override forwards only `JoyX/Y/U/V`. Sources bound through this map
drive `[Extension.InputExt]` bindings but are invisible to the mod's
cursor-mode logic and menu input hook.

### Axis value range: `-1000..1000`, not `-1..1`

`IST_Axis` events arrive at `Console.KeyEvent` with `Delta` in
`-1000..1000`. The shim sends raw `-1000..1000`; the engine passes it
through unchanged. UE's binding system (`Axis aBaseY Speed=…`) assumes
this scale — that's why default `Speed=` values feel responsive without
a multiplier. Don't normalise at the shim.

Implication for script-side thresholds: scale against `-1000..1000`.
`ControllerConsole.uc`'s `TriggerThreshold = 0.3` effectively does "any
value at all" duty; the shim's deadzone is what actually decides
held-state.

### Deadzone, response curve, edge events: all done in the backend

The gamepad backend already applies a configurable radial deadzone, a
per-stick response curve (`StickCurveLeft`/`StickCurveRight` — Linear,
Power, Expo, or Sigmoid, each with its own tunable parameters), and
edge-emits `IST_Axis(0.0)` exactly once when an axis crosses from
non-zero to zero. It also synthesises releases (button `IST_Release` /
axis `IST_Axis(0.0)`) on focus loss and controller disconnect.

- **Don't add a script-side deadzone or response curve** — re-tune the
  backend's ini settings instead. Two stacked deadzones interact
  non-linearly.
- **Don't add a "stuck input on alt-tab" workaround in script.** If you
  see one, flag it as a backend/focus defect per [Flag, don't compensate](#flag-dont-compensate).
- **Trust the zero-edge `IST_Axis`.** When the stick re-enters the
  deadzone the backend emits one final `IST_Axis(0.0)` and stops
  sending — script can rely on "received `0.0` means the player let
  go" and clear accumulators on that edge.

### Downstream of the shim: FOV scaling and integer rotation truncation

Two stock-script behaviours shape what an axis delta becomes after it
leaves the shim — relevant when reasoning about scoped-aim feel:

- **Look axes are FOV-scaled in script, not native.** Stock
  `Engine.PlayerPawn.PlayerInput` (PlayerPawn.uc:2661, :2731) multiplies
  `aTurn`/`aLookUp` by `FOVScale = DesiredFOV * 0.01111` every tick —
  the same factor the mouse gets via `MouseScale`. With a scope up
  (`DeusExWeapon.ScopeFOV`, e.g. 10 on the sniper rifle vs default 75)
  stick aim runs at `ScopeFOV/75` of its unzoomed rate. It reads
  `DesiredFOV`, so the change snaps the instant the scope toggles. A
  ghidra pass over Engine/Extension/WinDrv confirmed the native chain
  (`UGameEngine::InputEvent` → `XInputExt::Process` → `UInput::Exec`
  axis accumulation `aTurn += Delta * Speed * 0.01`) applies no FOV
  factor anywhere.
- **Sub-unit per-frame rotation is lost, not accumulated.** Stock
  `Engine.PlayerPawn.UpdateRotation` (PlayerPawn.uc:3341) does
  `ViewRotation.Yaw += 32.0 * DeltaTime * aTurn` into an int field —
  the fractional part truncates away each frame. Any deflection whose
  FOV-scaled contribution stays below 1 rotation unit (1/65536 turn)
  per frame produces exactly zero motion. Combined with the FOV scale
  above, this widens the effective deadzone while scoped: deflections
  just past the shim deadzone that move the view unzoomed freeze
  entirely when zoomed.

Both live in `Engine.u` (stock, not rebuildable), but both are plain
script functions that the modifiable `DeusEx.u` overlay's
`DeusExPlayer` can override — a script-side fix is legitimate here;
the [Flag, don't compensate](#flag-dont-compensate) rule covers native
code only.

### Mid-game launcher state via `ConsoleCommand` exec hooks

The launcher exposes exec commands consumed from script:

- `GamepadReload` — re-reads `[DXController.ControllerSettings]`,
  `[DXController.GamepadButtonMap]`, and `[DXController.GamepadAxisMap]`,
  and re-applies the demand-driven sensor enables. Called by
  `MenuChoice_*` after `SaveConfig()` so stick-feel changes take effect
  without restart.
- `GamepadSampleCurve <Left|Right> <N>` — returns N comma-separated
  curve outputs sampled at `x = i/(N-1)`. The settings UI uses this to
  render the curve without re-implementing the shape script-side.
- `GamepadGetRawMag` — returns `"L=<f> R=<f>"` (per-stick raw magnitude
  in `[0,1]`). Polled per Tick by the preview windows.
- `GamepadGetInfo` — returns a short token naming the active pad's
  controller family (from `SDL_GetGamepadType`), e.g. `PS5`,
  `XboxOne`, `SwitchPro`, `Unknown`, or `None` when no pad is active.

Canonical pattern when a native runtime component owns state that
script-side UI needs to read or react to: add exec commands on the
native side; parse the string return from script.

## Menu navigation

Per-screen gamepad navigation lives in `DXController/Classes/<Screen>NavController.uc`,
each extending `MenuNavController`. `ControllerRootWindow` keeps a
class→controller registry and attaches when a registered screen class is
added to the root via `DescendantAdded`, detaches when it leaves via
`DescendantRemoved`. To add a new screen: write the controller, then add
one `RegisterNav(Class'DeusEx.X', Class'XNavController')` line in
`ControllerRootWindow.RegisterNavControllers()`.

`MenuScreenAutoSave` is a standard options page registered to
`OptionsNavController`, like the other `MenuScreen*` options screens.

The multiplayer screens: `MenuMPMain` is a `MenuUIMenuWindow` driven by
`MenuMainNavController`. The Join browsers (`MenuScreenJoinInternet`,
`MenuScreenJoinLan`) are built by hand -- a server list, Host / Join /
Refresh, the address field, three filter checkboxes -- and get
`JoinGameNavController`: a list region and a column region, Y opening the
on-screen keyboard on the address, X refreshing. The Host screens
(`MenuScreenHostNet`, `MenuScreenHostLan`) are the choices[] pattern;
`HostGameNavController` extends `OptionsNavController` only to enter the
action bar at the `BEGINHOST` button by key. `MenuScreenPlayerSetup`
creates its choices out of visual order (Class and Team first, at the
bottom) and has a name field among them: `PlayerSetupNavController`
sorts the collected choices by position and gives the field the stop
above them. The abstract bases `MenuScreenJoinGame` and
`MenuScreenHostGame` are never pushed, so only the concrete classes are
registered.

### Window-stack observation: use engine events, never polling

Attach/detach is driven by `ControllerRootWindow.DescendantAdded(Window)`
and `DescendantRemoved(Window)`. By the time `DescendantRemoved` fires
the descendant is still a valid `Window` pointer (vanilla
`HUDBarkDisplay.DescendantRemoved` calls `descendant.IsA(...)` on it),
so detach can safely log `descendant.Class` and clear refs *before* the
C++ object is freed.

Why this matters: `InvokeUIScreen`-style screen swaps destroy the old
screen and push the new one synchronously inside one event handler.
A "did the top window change?" check that runs *after* the swap
inspects a dangling pointer and crashes. Engine events fire *during*
the swap, against a live pointer.

Use this pattern for everything "react to a window appearing or
leaving the stack" — nav attach/detach, the radial wheel's UI-takeover
cancel (`RadialMenuWindow.OnTopWindowPushed`), and anything similar in
future. Don't use `RefreshDisplay`, `RefreshHUDDisplay`, or any polling
loop for window-stack observation.

### `InitFocus` and the deferred-init retry

`ControllerRootWindow.Tick` re-calls `activeNav.InitFocus()` every
frame until `activeNav.bFocusInitDone` is true. Some screens (e.g.
`PersonaScreenInventory`) populate child windows *after* the controller
attaches, so the first `InitFocus()` finds an empty screen.

Contract:
- `InitFocus()` may be called many times before the screen is fully
  built. Make it idempotent.
- The first call comes from `Attach`, inside `DescendantAdded`, before
  the screen's own `InitWindow` has built its children: a controller
  whose screen builds its widgets by hand (the Join browser, Player
  Setup) must return with nothing focused while they are `None`, and
  let the Tick retry find them.
- Grid/menu controllers that set `focused` to a real `Window` get
  `bFocusInitDone` set for free (by `Attach` and the Tick retry).
- List/scroll controllers keep `focused == None` by design (rows aren't
  `Window` objects). They MUST set `bFocusInitDone = True` themselves
  once their content is ready. If they don't, the retry re-runs
  `InitFocus()` every frame and undoes navigation.

### `EInputKey` is not in scope from controllers

`MenuNavController extends Object`. `EInputKey` is on `Engine.Actor`
and isn't reachable from `Object` scope, so `HandleActivate` takes
`byte`, not `EInputKey`. Compare against literal byte values, each
with a comment:

- `200` = `IK_Joy1` (A)
- `201` = `IK_Joy2` (B)
- `202` = `IK_Joy3` (X)
- `203` = `IK_Joy4` (Y)
- `209` = `IK_Joy10` (R-stick click)

`ControllerRootWindow.VirtualKeyPressed` is in `Window` scope and *can*
see `EInputKey`, but UE1 rejects implicit `EInputKey`→`byte` coercion
in function args. Use a local: `local byte bkey; bkey = key;` before
`activeNav.HandleActivate(bkey)`.

### Button activation idiom

Use `btn.PressButton()` (no args) — same path the keyboard uses, fires
`ButtonActivated` upstream. `btn.ActivateButton(IK_LeftMouse)` also
works but mixes in right-click semantics. Always gate on
`btn.bIsSensitive` before pressing.

Note: `bIsSensitive` lives on `Window`, not on `ButtonWindow`. The
intuitive `ButtonWindow.bSensitive` does not exist — reference the
typed action-button field directly (e.g. `s.btnEquip.bIsSensitive`).

### Controller patterns

Three patterns, by screen kind:

- **List screens (`PersonaListWindow`).** For native list-backed
  screens (Images, Logs, Conversations, Load/Save, Themes), use the
  row API on `Extension.ListWindow`:
  `SetRow(IndexToRowId(0), True, True)` to select first,
  `MoveRow(MOVELIST_Up/Down, True, True)` to navigate, read
  `GetFocusRow()` before/after `MoveRow` to detect edges. The screen's
  `ListSelectionChanged` callback usually drives side-panel updates
  automatically. `GetFocusedRect` returns `false` (rows aren't `Window`
  objects). Canonical: `ImagesNavController.uc`.

- **Uniform single-cell grids (Augs, AugInstall).** Buttons all the
  same size, occupying one cell. Get each button's centre via
  `ConvertCoordinates(btn, 0.5*btn.width, 0.5*btn.height, root, cx, cy)`,
  filter candidates by direction with a `bSkip` boolean (UE1 has no
  `goto`/`continue`), rank by squared Euclidean distance. Canonical:
  `AugsNavController.uc`.

  **Do not** use centre-distance when buttons can span multiple cells —
  a multi-slot item collapsed to its geometric centre mis-picks
  neighbours (see git history of `InvNavController.uc`).

- **Tile-cursor grids (Inventory).** Track a logical cursor cell
  `(cursorX, cursorY)` kept inside the focused item's tile rectangle;
  the perpendicular coordinate is the **lane**, preserved across
  straight-line travel so leaving a multi-slot item exits under the
  cell it was entered on. A candidate is in-direction when its near
  edge is strictly past the focused item's far edge along the pressed
  axis (rectangle edges, not centres). Wrap within the lane when
  nothing is in-direction. Canonical: `InvNavController.uc`.

- **Text scrolling (`PersonaScrollAreaWindow`).** No pixel-granularity
  API — only `vScale.MoveThumb(MOVETHUMB_StepUp/Down)`. For R-stick
  smooth scroll: ~200 deadzone on the `-1000..1000` axis scale, fire
  one step per ~500 accumulated units, reset on stick re-entering
  deadzone. R-stick up sends positive `ry` → `StepUp`. Two access
  patterns: direct field (e.g. `PersonaScreenLogs.winScroll`) or
  parent-chain walk via `CreateScrollTileWindow` (e.g.
  `PersonaScreenGoals.winGoals.GetParent().GetParent()`). Canonical:
  `LogsNavController.uc` (direct), `GoalsNavController.uc` (chain).

### Verify field names against stock source before coding

UE1 enforces typed field access at compile time but does not validate
`IsA('Name')` strings — a wrong field name fails the build (good), a
wrong `IsA` only fails silently at runtime (bad). Before writing a new
controller, read the stock screen class and confirm the exact field
names, types, and any `Select*`/`ListSelectionChanged` callbacks that
drive auto-display. For action buttons, follow the inheritance chain
to `ButtonWindow` to confirm `PressButton()` is available without a
cast. If the screen is a subclass of another, register the subclass
separately if it needs different navigation — registry key match is
exact.

### Swapping menu background tiles at runtime

`MenuUIClientWindow` holds its own `clientTextures[6]`, positions each
tile at a fixed `(col*256, row*256)`, and redraws all of them every
frame in `DrawWindow`. A screen can therefore change its background
mid-display by calling `winClient.SetClientTexture(i, tex)` for each
slot — the next `DrawWindow` picks them up, with no re-init or
reposition. `MenuScreenController` uses this to switch the
controller-settings panel among per-visible-row-count background
variants (`SelectBackground`), so the painted recesses always match the
rows currently shown. The variant tile sets are generated by
`assets/gen-menu-bg.py` (see Asset tooling).

## UnrealScript quirks (this is UE1-era UScript — newer references will mislead)

- **The repo is LF; `UCC.exe` wants CRLF.** Covered above under
  [Building](#build-details-worth-knowing). When vendoring stock scripts,
  convert CRLF→LF before the verbatim commit.

- **Enums are bytes, but `int(enumValue)` doesn't compile.** The conventional
  idiom for getting the textual name of an enum value is in
  `../deusex-scripts/DeusEx/Classes/MenuScreenCustomizeKeys.uc`:
  ```uc
  Mid(string(GetEnum(enum'EInputKey', Key)), 3)   // "IK_JoyPovUp" -> "JoyPovUp"
  ```
- **`case` clauses must each be on their own line.** Stacking
  `case A: case B:` on one line fails with "Bad or missing expression in 'Case'".
  Empty fall-through (one case per line, no body) is fine — see
  `../deusex-scripts/DeusEx/Classes/DeusExPlayer.uc` around the
  `FloorMaterial` switch.
- **`case` labels must match the switch expression's type.** A
  `const NAME = 0xF0;` is `int`-typed; using it as a case label against
  an `EInputKey` (byte) switch fails with "Type mismatch in 'Case'".
  Workarounds: switch on an existing enum value that already occupies
  that byte slot (e.g. `case IK_UnknownF0:` for 0xF0 in Console's stale
  enum), or rewrite as `if`/`else if`. Casting `int(Key)` is not an
  option; `int(enumValue)` does not compile (see bullet above).
- **`Engine/Classes/Console.uc` carries its own local copy of `EInputKey`**
  that's out of date relative to `Engine/Classes/Actor.uc` (e.g. 0xF0–0xF3
  are `IK_UnknownF0..F3` instead of `IK_JoyPov{Up,Down,Left,Right}`).
  `Console extends Object`, so Actor's enum is not in scope here at
  all — the stale copy is what the compiler resolves in `Console` and
  its subclasses. Since we don't rebuild `Engine.u`, reach the missing
  slots by their `IK_UnknownXX` names instead (e.g. `case IK_UnknownF0:`
  for D-pad up).
- **A class-scoped `enum` tag is not globally visible — qualify it through
  an object as `obj.EnumType.Tag`.** An `enum` declared inside a class (e.g.
  `EGameDirectoryTypes { GD_Maps, GD_SaveGames }` in `GameDirectory`) is in
  scope only within that class. From any other class the bare tag
  `GD_SaveGames` fails to resolve; reach it through an instance of the
  declaring class:
  `saveDir.SetDirType(saveDir.EGameDirectoryTypes.GD_SaveGames)`. Stock has
  zero bare-tag uses across packages — see
  `../deusex-scripts/DeusEx/Classes/MenuScreenLoadGame.uc:750` and
  `LoadMapWindow.uc:27`. (Contrast `EInputKey`, reachable unqualified only
  because it's declared on the widely-inherited `Actor`/`Console` base.)
- See `scripting-reference.txt` at the repo root for a fuller language
  rundown — much of the modern UScript material online does not apply here.
- **Unary `+` on a constant on the RHS of an assignment fails to parse.**
  `x = +SomeConst;` errors with `Bad or missing expression in '='`. The
  matching unary `-` (`x = -SomeConst;`) is fine — the parser only chokes
  on the redundant `+`. Just drop it: `x = SomeConst;`.
- **All `var` declarations must appear before any `function` / `event` /
  `state` body in the class.** A `var` placed after the first function
  compiles to `Error, 'Var' is not allowed here`. Move vars to the top
  of the class body; function order itself is unconstrained.
- **`const` initializers must be literals, not expressions referencing
  other consts.** `const A = 28; const B = A + 4;` fails to compile with
  `Error, const B: Value is not constant` — UCC evaluates const initializers
  before const-symbol resolution. Same applies to compound expressions
  on plain literals: `const X = 150 + 16;` is rejected. Precompute the
  dependent value as a literal and document the formula in a comment.
- **UE1 has no cross-class `const` access syntax.** `Class'X'.const.NAME`,
  `Class'X'.NAME`, and `X.NAME` (from another class) all fail. Consts are
  class-scoped only. `Class'X'.Default.varName` works for `var`s but not
  for `const`s. Workaround: re-declare or hardcode the value at the call
  site with a back-reference comment naming the source const.
- **`var travel class<X>` is not supported — compiles fine, crashes on
  next level transition.** UE1's travel serializer cannot round-trip
  a `UClass` reference. Stock code documents the same limitation in
  `../deusex-scripts/DeusEx/Classes/DeusExWeapon.uc:283` and works around
  it by saving the class **name** in a `travel name` alongside a
  parallel `class<X>[]` lookup table. If you need to persist a class ref
  across travel, follow that pattern; otherwise drop `travel` and accept
  that the value resets on map change.
- **`Joy*`/`JoyPov*` bindings live in `[Extension.InputExt]` in `User.ini`,
  not `[Engine.Input]`.** The active `UInput` is `Extension.InputExt` and
  `UInput::Exec` reads `Bindings[Key]` keyed off its own class identity.
  Bindings written under `[Engine.Input]` are ignored. A stock `User.ini`
  ships with both sections populated (often with divergent values from
  accumulated edits); set the values you care about in
  `[Extension.InputExt]`.
- **`DeusExRootWindow.RefreshDisplay` is dead code in single-player.**
  `DeusExPlayer.RefreshSystems` is the only per-tick caller and it
  short-circuits on `Level.NetMode == NM_Standalone`. Don't put logic
  there. For per-tick mutation hooks, use `Tick(float)` on
  `Extension.RootWindow` (line 164) — verified to fire on
  `ControllerRootWindow` and to safely call `AskParentForReconfigure`-
  triggering methods like `PersonaScreenInventory.SelectInventory`
  (Tick runs between frames, not during draw). For per-frame *read-only*
  state queries, `DrawWindow` on a child window is fine; never trigger
  attach/select/`PressButton` from `DrawWindow` (calls
  `AskParentForReconfigure`, which UE1 forbids during draw — crashes the
  game). For "react to a window appearing or leaving the stack", use
  `DescendantAdded`/`DescendantRemoved` instead.
- **`DeusExRootWindow.GetTopWindow()` reflects the `PushWindow` stack
  only.** It returns `winStack[winCount-1]`. Windows added via direct
  `NewChild` on the root — notably conversation windows
  (`ConPlay.uc:84` does `rootWindow.NewChild(Class'ConWindowActive', False)`)
  and the HUD-side children — never enter `winStack`. So
  `GetTopWindow() == None` is **not** a reliable "no UI is foregrounded"
  test. To check whether any UI screen owns the foreground (e.g. "should
  the wheel open?"), walk `root.GetTopChild()` siblings looking for a
  `DeusExBaseWindow` match — same predicate `DescendantAdded` uses to
  drive the radial cancel-on-UI-takeover.
- **Conversation windows `Hide()`/`Show()` mid-dialog, transiently
  detaching the nav controller.** `Hide()` unlinks the window from the
  root's child list, so `FindTopmostModalNav` reports no modal for a
  frame and Tick reconciliation detaches/re-attaches
  `ConversationNavController` around the gap. Corollary: do not park
  per-conversation state in fields set from `Attach`/`Detach` — it goes
  stale inside the gap. Concrete instance: a `bGamepadMode` flag on the
  `ConWindowActive` overlay was cleared by the transient detach, letting
  `AddButton`'s vanilla `root.ShowCursor(True)` re-show the cursor
  mid-conversation. Query live state at call time instead — the
  `ShowCursor` gates now call `root.IsGamepadCursorMode()`, a
  `DeusExRootWindow` hook overridden in `ControllerRootWindow`.
- **`RootWindow.ShowCursor(False)` hides the cursor sprite AND suppresses
  script-level `MouseMoved` dispatch.** The native (index 1522, used by
  vanilla `MenuScreenCustomizeKeys` / `ConWindowActive`) does both. To
  detect "user grabbed the mouse" while the cursor is hidden, poll
  `GetCursorPos(out x, out y)` in `Tick` and compare to a baseline
  captured at hide time. See `ControllerRootWindow.HideCursorAndClearHover`
  (baseline capture) and the cursor-poll block at the top of
  `ControllerRootWindow.Tick`. Corollary: the `event MouseMoved` override
  on the root window is reached only in `CM_Mouse`; the
  `CM_Gamepad → CM_Mouse` transition runs from the `Tick` poll.
- **`Console.KeyEvent` is the first script entry point for *all*
  input — mouse and keyboard included, not just the gamepad.** Mouse
  motion arrives as `IK_MouseX`/`IK_MouseY` `IST_Axis` events; mouse
  buttons as `IK_LeftMouse` etc. Any cursor-mode / "gamepad is active"
  signal driven from `KeyEvent` MUST whitelist the gamepad key slots
  (buttons `0xC8-0xD7`, D-pad `0xF0-0xF3`, axes `0xE0-0xE3`+`0xE8/E9`)
  first — see `ControllerConsole.IsGamepadKey`. An unfiltered hook
  misreads the mouse's own `IK_MouseX/Y` stream as gamepad activity
  and the cursor mode oscillates every frame. Title-screen specific:
  `UIPauseGame` skips `ShowMenu()` when `AtIntroMap()` is true, so the
  console never enters `state Menuing` there — every event reaches the
  class-scoped `KeyEvent`. The in-game pause menu *is* in `Menuing`,
  where the state override forwards only `JoyX/Y/U/V` to
  `global.KeyEvent`, so mouse axes don't reach the hook and the bug
  doesn't show.
- **Vanilla `VirtualKeyPressed` overrides may silently swallow
  unrecognised keys.** UE1 event dispatch bubbles `VirtualKeyPressed`
  up the window tree only while each handler returns `false`. The
  persona/menu pattern is
  `bHandled = True; switch (key) { case …; default: bHandled = False; }
  if (!bHandled) return Super.VirtualKeyPressed(...);` — but **older /
  less-trafficked window classes lack the `default:` case** and just
  return `True`. Vanilla never needed gamepad routing so the bug was
  never visible. Concrete instance: stock `ConWindowActive.VirtualKeyPressed`
  consumes every gamepad slot unless the overlay adds
  `default: bHandled = False;` to its inner switch. When adding a
  gamepad controller for any new in-world window (keypad, medbot,
  computer, ATM, hack…), **read its `VirtualKeyPressed` first** and
  check whether unrecognised keys reach root. If not, add a
  default-bubble in the overlay; otherwise the root-window intercept is
  dead code.
- **`Window.SetFocusWindow(w)` does not make a HUD-style root child the
  first key handler.** Setting engine focus to a persistent child of
  the root (a `HUDBaseWindow` such as `OnScreenKeyboardWindow` or
  `RadialMenuWindow`) does *not* route `VirtualKeyPressed` to it first
  — keys still bubble up the window tree to root as normal. To make a
  drawn overlay window modal-capture input, intercept in
  `ControllerRootWindow.VirtualKeyPressed` (gate on a flag and route to
  the window). Caveat: a physical-keyboard key that a *lower* window
  consumes before it can bubble — notably `IK_Escape`, eaten by
  `ComputerUIWindow.VirtualKeyPressed` — never reaches that intercept.
  Such keys need a separate path: a gated overlay of the consuming
  class calling back up via a virtual hook declared on the rebuildable
  `DeusEx`-side base (the on-screen keyboard routes Esc via
  `DeusExRootWindow.CloseGamepadKeyboard`, overridden in
  `ControllerRootWindow` — a DeusEx-side class can't name a
  `DXController` type).
- **`DSTY_Translucent` is additive — texture luminance IS opacity; black
  adds nothing and can never darken.** The formula is `framebuffer +=
  texel * tileColor`, so a texel with RGB (0,0,0) contributes zero
  regardless of tile colour. To use a greyscale texture as a shaped
  tinted fill: keep the art on a pure-black background, draw
  `DSTY_Translucent`, and set the tile colour to the desired tint.
  Stock item-bar (HUDObjectBelt) uses this: measured luminances are **50**
  for cell interiors (`HUDObjectBeltBackground_Cell`) and **75** for
  frames (bar fill / cell edges). The DXController UI (weapon wheel, OSK
  panel) derives tile colours from those same constants so the widgets
  follow the player's HUD theme colour. Stacked translucent draws sum —
  drawing a cell fill (lum 50) on top of a panel fill (also lum 50) adds
  to an effective 100. Constants and helpers live in
  `DXController/Classes/DXCUITheme.uc`.
- **No `GC` blend style gives a uniform translucent fill — combine two.**
  `GC` has only `DSTY_None/Normal/Masked/Translucent/Modulated`; there
  is no alpha blend. `DSTY_Translucent` over `Texture'Solid'` is purely
  *additive* (`framebuffer += texel * tileColor`, ignores tile alpha),
  so a near-black tint adds ~nothing — the panel reads as fully
  transparent. `DSTY_Modulated` is purely *multiplicative*
  (`dest * texel * 2`, texel `128` = identity) and **ignores the GC
  tile colour entirely** — UE1 render devices force modulated polys to
  identity colour, so the darkening strength must live in the
  *texture's texel value*. Evidence: stock `ConWindow.uc` sets
  `SetTileColorRGB(0,0,0)` yet the conversation letterbox is the ×0.5
  dim of its flat-grey-64 `ConWindowBackground` texture, not black;
  `DeusExScopeView.uc` never sets a tile colour before its modulated
  scope draws; and `Texture'Solid'` is flat *white* 255, so a
  modulated draw over `Solid` is `dest × 2` — a **brighten**, whatever
  tint you set (this bug shipped in the first OSK/hint-overlay veils).
  For an *even* dark veil, draw twice: `DSTY_Modulated` over a flat
  dark texture (`Texture'DXController.Veil'`, flat 32 = ×0.25,
  generated by `assets/gen-veil.py`) to pull the scene down, then a
  `DSTY_Translucent` pass to add a flat floor back if needed. See
  `OnScreenKeyboardWindow.DrawWindow` and `ControllerHintOverlay.uc`.
  Modulated draws also ignore the colour key, so a veil is always the
  full rectangle. For a *shaped* veil bake the shape into the texel
  values: 128 (identity) outside, dark inside — `WheelVeil`, drawn under
  the belt-assign wheel's plate in `RadialMenuWindow.DrawBackplate`.
  An additive plate alone cannot cover a bright persona screen, which
  reads as the screen being drawn on top of the wheel.
- **For a translucent-tinted glow over arbitrary geometry, use
  `DSTY_Translucent` over a greyscale-on-black texture.** UE1's
  additive blend makes black texels add nothing, so the visible shape
  is the texture's lit pixels and the brightness/colour is the tile
  colour at draw time. Useful for shapes `GC` has no primitive for
  (non-axis-aligned arcs, pie slices, soft falloffs) and when the shape
  needs to track a theme accent. **Background must be pure black, NOT
  magenta-keyed** — masked-import textures rendered through
  `DSTY_Translucent` show the magenta as hot pink. See
  `RadialMenuWindow.DrawHighlightSlice` and the `Wedge0..Wedge9`
  non-masked imports in `DXControllerTextures.uc`.
  Consequence for textures that serve *both* masked and translucent
  paths (e.g. `WheelPlate`): the engine masks by palette index 0, not
  by colour value — use a **black** index-0 key so the transparent
  region adds nothing additively. Pass `--key black` to
  `assets/png-to-pcx.py` (see the `WheelPlate` conversion call in
  `build.ps1`).
- **`GC.SetTextColorRGB` / `SetTileColorRGB` leave `Color.A == 0`.**
  Both helpers build a `Color` from R/G/B only and never touch the
  alpha byte. Under `DSTY_Masked` the *text* renderer honours that
  alpha — text set via `SetTextColorRGB` draws fully transparent.
  Masked tile/texture draws ignore tile-colour alpha, which is why
  `SetTileColorRGB(255,255,255)` works for icons but `SetTextColorRGB`
  silently eats labels. Build the `Color` with an explicit `A = 255`
  and use `SetTextColor` / `SetTileColor` instead. Vanilla gets away
  with `SetTextColorRGB` only because it pairs it with `DSTY_Normal`.
- **`GC.DrawTexture` is a 1:1 blit — it does not scale.** Its signature
  is `DrawTexture(destX, destY, destWidth, destHeight, srcX, srcY, tx)` —
  it takes a source *origin* but no source *size*, so destination
  width/height only **clip** the blit. A 64×64 texture drawn into a
  16×16 box shows only the top-left 16×16 texels. To scale, use
  `DrawStretchedTexture(destX, destY, destW, destH, srcX, srcY,
  srcWidth, srcHeight, tx)`. Note `RadialMenuWindow` draws inventory/aug
  icons with `DrawTexture` at `IconSize` (~48) — fine only as long as
  those icons are ≤ that size; larger stock icons would be silently
  cropped.
- **A `struct` of two `string`s is 384 bytes and cannot be indexed as
  an array element through a context expression.** UE1 stores each
  `string` as a fixed 192-byte buffer. Accessing a field of such a
  struct held in an array on another object — `nav.hints[i].id` —
  makes UCC materialise the 384-byte element as a context-expression
  intermediate and fails with `Context expression: Variable is too
  large (384 bytes, 255 max)`. Mitigation: use parallel arrays of the
  scalar fields instead of an array-of-struct (`var string
  hintIds[16]; var string hintLabels[16];`). The 255-byte ceiling is
  on the context-expression *intermediate*, not the `var` itself.
- **`GC` has no line primitive.** Draw natives are `DrawText`,
  `DrawIcon`, `DrawTexture`, `DrawPattern`, `DrawBox`,
  `DrawStretchedTexture`, `DrawActor`, `DrawBorders`. Draw an
  axis-aligned line as a 1–2 px `DrawPattern` rectangle on
  `Texture'Solid'` (a degenerate filled rect). Non-axis-aligned lines
  (e.g. radial spokes) have no primitive at all and must be baked into
  a texture.
- **UE1 does NOT null `Object`/`Window` references when the target is
  `Destroy()`ed — a stored child-window pointer dangles (and the freed
  slot is reused).** Only `Actor` references *stored in level actors*
  get swept to `None` on destruction (`ULevel::CleanupDestroyed` runs
  the nulling pass over `Level->Actors[]` only — actor refs held by
  windows or any other non-actor `Object` are never nulled; see the
  mission-travel entry below). `Window` extends `Object`, not `Actor`,
  so a held pointer stays non-`None` and points at freed (or recycled)
  memory.
  Bit the menu focus overlay: `MenuNavController.focused` = a screen
  child button, and vanilla can free that button while the controller
  stays attached (dropping or using up an inventory item runs
  `RemoveSelectedItem → selectedItem.Destroy()`). `focused` then
  dangles and `MenuFocusOverlay.DrawWindow → GetFocusedRect`
  dereferences freed memory on the next frame, crashing *inside*
  `DrawWindow`. You cannot null-check your way out — the pointer is
  non-`None`, and the slot may be reused by a different live window.
  Detect staleness with a **downward** live-descendant walk from the
  (always-live) `screen` — `MenuNavController.IsDescendantOf` /
  `IsFocusedLive`, pointer-compares only. Never call
  `focused.GetParent()` (or cast/`IsA` it) on a possibly dead pointer.
  Recovery runs from `ControllerRootWindow.Tick` via the
  `OnFocusedDestroyed` hook, never from the draw path.
  **Corollary: when vanilla rebuilds a subtree in place (destroy +
  recreate, same screen), NO pointer probe can detect it — not even
  the liveness walk.** The freed slots are immediately reused by the
  replacement windows, so a stale pointer compares equal to a *new
  live* window and every check passes while focus silently points at
  the wrong widget (the medbot aug-install bug: after
  `InstallAugmentation → PopulateAugCanList`, the cached "right
  column" button aliased the new left button, reversing D-pad nav;
  the not-reused pointers crashed in `GetClientObject` once the heap
  churned). The only reliable detector is event-driven invalidation:
  `ControllerRootWindow` pumps `DescendantAdded`/`DescendantRemoved`
  into the active controller's `OnScreenDescendantAdded/Removed`
  hooks; a controller that caches subtree pointers marks them dirty
  there (filter by descendant class) and re-collects from the live
  tree on next use — deferred, because the Added hook fires before
  vanilla has filled the new windows' client data. See
  `AugInstallNavController`.
- **Mission travel hard-deletes the player's aug/skill actors, then
  paints the old window tree once more for the loading screen — a
  window still drawing from cached actor refs at that paint
  dereferences freed memory.** Sequence (verified in the binaries —
  see `../deusex-native-re/`): `ClientTravel` → engine
  `SetClientTravel` dispatches `PreTravel()` synchronously to every
  level actor; on the next engine Tick DeusEx's `Browse` runs
  `PruneTravelActors` (destroys every `Augmentation` + its manager,
  every `Skill` + manager — so they aren't serialized into the level
  being saved for re-entry) and `SaveCurrentLevel` (forced
  `CleanupDestroyed` — actor memory is freed, and the ref-nulling pass
  covers level actors only, never windows); `LoadMap` then immediately
  paints the loading screen through the OLD window tree
  (`PaintProgress` → `PostRenderFlash` → `DrawWindow`s). Crashed live:
  aug wheel held open through a map exit GPF'd inside
  `RadialMenuWindow.DrawWindow` on freed `augSlots` entries. The
  script-side hook that fires early enough is `DeusExPlayer.
  PreTravel()` → `DeusExRootWindow.PreTravelNotify()` (overlay no-op
  hook) → `ControllerRootWindow.PreTravelNotify()` →
  `RadialMenuWindow.OnPreTravel()`, which closes the wheel and nulls
  its cached actor refs. Any future HUD window that caches actor refs
  must hook the same chain. (Plain load-game / new-game paints are
  safe — the old level's actors are still alive when that loading
  screen is painted.)
- **`PersonaScreenInventory.CleanBelt()` empties the *real* HUD belt
  and only repopulates the screen's local copy — never call it to
  "refresh" the belt.** The belt has three views over one source of
  truth (per-item `bInObjectBelt`/`beltPos`): `root.hud.belt` (the
  gameplay item bar, and what `RadialMenuWindow` reads),
  `invBelt.hudBelt` (an *alias pointer* to `root.hud.belt`), and
  `invBelt.objBelt` (the inventory screen's private `HUDObjectBelt`).
  `CleanBelt` nulls every slot of the real HUD belt and repopulates
  *only* `objBelt`. Result: gameplay item bar and weapon wheel go
  permanently empty; the inventory screen's own bar self-heals on
  reopen — which masks the breakage as "looks fine in the menu, broken
  in gameplay." `CleanBelt` is non-destructive in stock only because
  its sole SP caller (`RefreshWindow`) is dead under `NM_Standalone`.
  To assign an item to a belt slot from a controller, use
  `PersonaScreenInventory.invBelt.AddObject(inv, slot)` (the same call
  the drag-and-drop drop handler uses) — it updates the player's real
  belt and the local `objBelt` together, non-destructively, and no-ops
  on slot 0 (the NanoKeyRing slot).
- **`PersonaScreenInventory.bDragging` gates the 0.25s item-button
  rebuild — set it to suppress the rebuild during a modal grid
  mutation, and restore `invSlots` on teardown.** `RefreshWindow`
  rebuilds every `winItems` button (and runs `CleanBelt`) each 0.25s
  but only `if (!bDragging)`. A modal operation that holds a `focused`
  button pointer and temporarily clears an item's `invSlots` (the
  gamepad move mode — `InvNavController` `subDialogActive == 'Move'`,
  the mouse drag's script-side analogue) must set `bDragging = True` on
  enter so the rebuild can't destroy the button or refill the cleared
  cells mid-operation, and clear it on every exit. Crucially the
  player's `invSlots` grid lives on the pawn and persists when the menu
  closes, so if the operation can be interrupted by a menu-close
  (Back/Start bypass the in-screen cancel), it must restore the cleared
  footprint from `Detach()` — which still runs against a live `screen`
  pointer — or the next pickup's slot search sees phantom-free cells.
  See `InvNavController.EnterMove` / `Detach`.
- **Textures compile into `DXController.u` via an `#exec` holder, not a
  separate package.** `DXController/Classes/DXControllerTextures.uc`
  (`class … extends Object;`, no runtime code) carries the
  `#exec TEXTURE IMPORT` lines: masked button glyphs + `WheelPlate`
  (`FLAGS=2` = PF_Masked, keys palette index 0), and non-masked
  greyscale wedges (`Wedge0..Wedge9`, no FLAGS — for additive
  `DSTY_Translucent` draws). Textures over 256px **must** import
  `MIPS=On`: render devices walk down the mip chain when a texture
  exceeds the device cap, and stock D3DDrv caps at 256x256 and
  appErrors when no mip fits. Masked + mips is safe — the importer's
  mip filter excludes the key from the blend, so `MIPS=On` never
  bleeds the key colour. `FILE=` paths are **relative to the package
  dir** (`DXController/`); the build script generates the PCX into
  `<gamedir>/DXController/Textures/` before the pass-2 compile.
  Reference textures as `Texture'DXController.<name>'`.
- **Index-by-int arrays of Texture refs can be initialised from
  `defaultproperties` with `arr(i)=Texture'Pkg.Name'`.** UE1 resolves
  the texture literal at link time, so as long as the package
  containing the texture is built in the same pass (or earlier), the
  array slots are populated before any draw call. Avoids a per-frame
  switch on integer-keyed texture lookups. The wheel's `wedgeTex[10]`
  uses this.
- **UE1 `var config` writes to `[Package.ClassName]`, not arbitrary
  section names — coordinate with the native side if it also reads.**
  A `class Foo extends Object config(Bar);` writes to `[Pkg.Foo]` in
  `Bar.ini`. If a native component reads the same keys, it must name
  the section `[Pkg.Foo]` too — the launcher does this for
  `[DXController.ControllerSettings]` via
  `GConfig->GetInt(L"DXController.ControllerSettings", ...)`. A naked
  `[DXController]` section is invisible to script's `var config` and an
  `[DXController.SomeOtherClass]` write is invisible to the launcher.
- **`Float` is a 32-bit float — large numeric sort keys silently lose
  precision.** Stock `MenuScreenLoadGame.BuildTimeJulian` packed the
  save timestamp into a Float (~1.36e9 in 2026, where adjacent
  representable values are 128 apart), so saves made within ~2 minutes
  collided on the load list's hidden date-sort column; the native
  `XListWindow` tie-break (row insertion order = save-slot order) then
  listed the older save as newest. Fixed in our overlay
  (`DeusEx/Classes/MenuScreenLoadGame.uc`) with a fixed-width
  `YYYYMMDDHHMMSS` string key in a `COLTYPE_String` column. If a list
  needs an exact numeric sort key, keep its magnitude under 2^24 or
  sort a fixed-width digit string instead.
- **The console renders straight to the raw `UCanvas`, bypassing the
  launcher's GUI scaling fix entirely.** That fix
  (`launcher/src/GUIScalingFix.cpp`) only rewrites
  `XRootWindow.hMultiplier/vMultiplier`, so it scales the window-system
  tree (HUD, menus, conversations). `Console.PostRender` is a separate
  engine path drawn directly onto the viewport canvas — it never touches
  `XRootWindow` — so console text stays at native pixel size and reads
  microscopic at high resolution. `Canvas.DrawText` is `final native`
  with **no scale parameter** (verified in `Engine/Classes/Canvas.uc`),
  so the only lever for canvas text size is which `Font` you assign.
  Stock `DrawSingleView` (the "press T" typing line) and
  `DrawConsoleView` (scrollback) both draw with `C.MedFont`. To enlarge
  console text without reimplementing those large stock draw functions,
  override `PostRender` and temporarily repoint `C.MedFont` to a bigger
  font (`C.LargeFont`, the engine's Height=32 TrueType) across the
  `Super.PostRender` call, restoring it after — see
  `ControllerConsole.PostRender`. Note `Deus Ex` leaves `myHUD` unset
  (its HUD is the window system, not a `HUD` actor), so the
  `DrawSingleView` early-return at `Console.uc:523` never fires and the
  typing block always runs.

## Debug logging

Gamepad-domain logs are split into three tiers:

- **Unconditional** (plain `Log(...)` at the call site) — the baseline every
  user ticket log should contain: proof the integration is hooked, device
  handoffs and detection, abnormal states. Reserve this tier for rare,
  edge-triggered messages — at most one line per screen change, never
  per-event.
- **`bNavDebugLog`**, via `class'DXControllerDebug'.static.NavLog("DXC-…")` —
  UI/navigation diagnostics.
- **`bGamepadDebugLog`**, via `.static.DebugLog(...)` — input-layer detail
  (the launcher also reads this flag for its device-idle edges).

DeusEx-overlay classes cannot reference the DXController package
(`DeusEx.u` builds first); they route diagnostics through the
`DeusExRootWindow.GamepadNavLog` / `GamepadDebugLog` hooks instead.

Do **not** create new ad-hoc `Log(...)` calls in controller code or
per-class config bools; if a new debug category needs its own toggle, add a
sibling `var config bool` to `DXControllerDebug.uc` plus a parallel helper.
Prefix all such logs with `DXC-<area>`. Enable via `DeusEx.ini`:

```ini
[DXController.DXControllerDebug]
bGamepadDebugLog=True
bNavDebugLog=True
```

Output goes to `System/DeusEx.log`.

## Asset tooling

All DXController textures are generated at build time and compiled into
`DXController.u` via `#exec Texture Import` in
`DXController/Classes/DXControllerTextures.uc` — there is no separate
texture package.

- `assets/gen-wheel.py` — renders the weapon-wheel plate
  (`WheelPlate.png`), its plate-shaped modulation veil
  (`veil/WheelVeil.png`) and the ten slice-highlight wedges
  (`wedges/wedge0..9.png`). The plate is an open ring of ten framed
  wedge cells (luminance 75 frame / 50 fill, matching the stock belt)
  plus a centre readout plate; the wedges are matching per-slot glow
  shapes for additive highlight draws. Parametric; same inputs give
  byte-identical output.
- `assets/gen-menu-bg.py` — renders the recessed-panel menu backgrounds from
  a list of page specs. The **controller-settings** page (`MenuScreenController`)
  shows a variable number of option rows depending on the selected stick
  curves, so it emits one 2×3 tile set per possible visible-row total
  (`MenuControllerBackground_<N>_<tile>`, N in {6,7,8,9,10,12}); the menu swaps
  to the matching set at runtime. The **autosave** page (`MenuScreenAutoSave`)
  has a fixed 3-row layout, so it emits a single narrower 2×1 tile set
  (`MenuAutoSaveBackground_<tile>`). The tile grid is derived from each page's
  client width/height; a page spec's `client_w`/`client_h`/`help_y` must match
  the screen class's `defaultproperties`. Parametric; same inputs give
  byte-identical output.
- `assets/png-to-pcx.py` — PNG → 8-bit PCX, two modes: `masked`
  (magenta key at palette index 0) and `grey` (linear grey palette, no
  key, for the additive wedges).
- Button glyphs are hand-authored PNGs under `assets/XboxSeries/`.

The generate-and-convert recipe lives in `build.ps1` and
`sync-and-build.sh`; change both when adding a generator or a conversion
flag. Each generator pins its Python dependencies in a PEP 723 header,
resolved by `uv run`; the pins match the flake's nixpkgs so both paths
produce identical textures.

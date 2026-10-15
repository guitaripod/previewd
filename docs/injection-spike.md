# Injection spike: in-place Swift edits in a running simulator app

Date 2026-10-15. Mac: Apple silicon, macOS 27.2, Xcode 27.1 RC, iOS 27.0 simulator runtime, Swift 6.4.
Sample: PhotoNotes (UIKit, programmatic, `final class`, SWIFT_VERSION 6.0, xcodegen). Scratch on the Mac: `~/pvtest/spike-inject/` (PN, dd, lib, work, InjectionNext and HotReloading clones, release 2.0.2RC3 app). Private simulator set `/tmp/injset`, one throwaway iPhone 17 Pro, deleted at the end. Prototype scripts: `scripts/spike/`.

## Verdict

**GO, as an opt-in fast path with a full-rebuild fallback.** An edit to a Swift file takes effect in the already-running process (same pid) about 0.3 s after the save, with no source edit to the app and no rebuild, install or relaunch. Three moving parts, all outside the app's project: two ad-hoc-signed dylibs inserted with `SIMCTL_CHILD_DYLD_INSERT_LIBRARIES`, and a daemon-side compiler step that reuses the exact swift-frontend line Xcode logged. The honest caveats: it does not redraw anything by itself (see "Showing the change"), it cannot take layout-changing edits, and for a tiny app like PhotoNotes the incremental baseline is already only about 2.5 s, so the win grows with project size.

## Measured

Edit to new pixels, PhotoNotes, `saveHeight` rewritten in Metrics.swift, 5 repetitions each, alternating 70 and 130. "In-app commit" is a timestamp taken inside the app on the first CADisplayLink tick after the refresh ran, on the same host clock as the edit, so it is the real edit-to-frame number. A `simctl io screenshot` costs 400 to 550 ms on this busy Mac, so ten-per-second screenshot polling cannot resolve it; screenshots only prove the pixels changed (all 5 of 5 reps changed, bbox over the Save button and list, pid alive before and after).

| Route | in-app commit, min / median / max | screenshot showing new pixels finished at |
|---|---|---|
| Own headless server (`inject_server.py`) + hook | 280 / 281 / 297 ms | +654 / +662 / +677 ms |
| Zero server: InjectionNext client standalone + hook (rep 0 of 5 had a bogus screenshot baseline, in-app numbers are valid) | 313 / 331 / 390 ms | +643 / +682 / +687 ms |

Breakdown of one server-route edit of Metrics.swift: mtime detect about 20 ms (polling), swift-frontend compile 102 to 112 ms, clang link of the dylib 113 to 133 ms, client load and rebind 5 to 7 ms, scene rebuild plus frame about 35 ms. Editing SaveButton.swift (a class) costs a bit more: compile 138 to 154 ms, load 50 to 371 ms (heap sweep), total about 640 ms in the one cold sample, about 290 ms warm. NotesViewController.swift: compile 206 ms, load 92 ms, about 430 ms.

Baseline on the same machine, same app (incremental, one changed file, same flags): `xcodebuild` reports 0.89 to 1.02 s (1.44 to 1.70 s wall), then `simctl terminate` + `install` + `launch` 0.49 to 0.54 s. About 2.0 to 2.3 s before the app draws its first frame. The 4 to 10 s figure from the brief applies to bigger projects; injection does not grow with the project the way link and install do, but its compile step is a whole-module type-check of the other files' declarations, so it grows too, slowly.

## 1. Reading the sources

(a) **Client entry without a source edit: yes.** The release app ships `iOSInjection.bundle/iOSInjection`, a universal Mach-O dylib that is exactly the InjectionNext client (`+load` in `ClientBoot.mm` connects to the server, and falls back to the in-process InjectionLite if it cannot). It loads through `SIMCTL_CHILD_DYLD_INSERT_LIBRARIES` on a simulator app. **Gotcha, cost me a while:** copying the binary out of the bundle drops its signature (the signature lives in the bundle's `_CodeSignature`), and dyld then skips the library silently, no error, process runs normally. `codesign -f -s - lib.dylib` fixes it. The package route (linking the `InjectionNext` SPM product) is only needed for device injection, not for the simulator.

(b) **Server input and protocol.** The InjectionNext.app server needs: the app's xcactivitylog lines (or Xcode launched by it), the Xcode path it sends to the client, and a connected client. Wire protocol (`Sources/InjectionNextC/include/InjectionClient.h`, `SimpleSocket.mm`): TCP `127.0.0.1:8887` (compile-time constant, `INJECTION_HOST` changes only the host), native little-endian int32 plus length-prefixed UTF-8 strings. Client sends `4001`, `NSHomeDirectory()` (in the simulator that path contains the device UDID, so a server can route by it), then responses: `platform` (0: string platform, string arch), `tmpPath` (3), `executable` (8), `projectRoot` (5), and later `injected` (1) or `failed` (2), `unhide` (4). Server sends commands: `xcodePath` (3, string, once at connect), `load` (1, string path of a dylib on the shared filesystem) or `inject` (2, name plus bytes, for devices), `log` (0). That is the whole contract for the simulator. `inject_server.py` implements it in about 300 lines.

(c) **Headless: yes, three ways.** The shipped app is a menu-bar AppKit GUI (it also has a Unix control socket `/tmp/InjectionNext-control.sock` and port 8919 for its MCP server, but it still needs the app running). Better for a daemon: (1) own server speaking the protocol above (done, `scripts/spike/inject_server.py`); or (2) no server at all: with no server listening, the same client dylib runs InjectionLite standalone in the app process, watches directories with FSEvents and compiles itself. Standalone needs `INJECTION_DIRECTORIES=<project root>,~/Library` (the simulator's `NSHomeDirectory` is the app container so the default watch root is useless) and the build log named through the launch argument `-HotReloadingBuildLogsDir <path to .xcactivitylog>` (it reads that UserDefaults key; otherwise it only learns the log when a build writes one after launch). Verified working: console printed `Setting derivedLog`, `Recompiling`, `Compiled in 160ms`, `Hot reload complete - Rebound 5 symbols`. Standalone is per process, so several simulators work in parallel with no port; the server route has one fixed port and must route by the client's home path.

(d) **How the compile command is obtained on Xcode 27.** Three modes in the source: Xcode launched by the app with SourceKit logging; a patched `swift-frontend` wrapper script that feeds the commands to the app (`swift-frontend.sh`, needs to modify the toolchain, avoid); and xcactivitylog parsing (`LogParser.swift`). The last one is what works for `xcodebuild`. With `EMIT_FRONTEND_COMMAND_LINES=YES` on the xcodebuild command line, `Logs/Build/*.xcactivitylog` (gzip) in the derived data path contains one `swift-frontend -frontend -c ... -primary-file X ...` line per source (6 for PhotoNotes, one primary file each in Debug). The log is parsed in about 1 ms for a small project. The transformation to a single-file object (verified): drop `-o`, `-emit-dependencies-path`, `-emit-const-values-path`, `-emit-reference-dependencies-path`, `-serialize-diagnostics-path`, `-index-unit-output-path`, `-index-store-path`, `-supplementary-output-file-map`, `-pch-output-dir`, `-clang-build-session-file`, `-index-system-modules`, `-validate-clang-modules-once`, `-whole-module-optimization`; append `-o /tmp/x.o -DINJECTING`; link with `clang -arch arm64 -Xlinker -dylib -isysroot <sdk from -sdk> -mios-simulator-version-min=9.0 -L<toolchain>/usr/lib/swift/iphonesimulator -undefined dynamic_lookup -dead_strip -Xlinker -objc_abi_version -Xlinker 2 -Xlinker -interposable -fobjc-arc -fprofile-instr-generate -rpath /usr/lib/swift`, write the dylib into the app's `tmpPath` and send `load`. The explicit-module command lines of Xcode 27 (`-explicit-swift-module-map-file`) work unmodified because the prebuilt modules stay in the derived data path.

## 2. Prototype

Build (nothing edited in the project; flags on the command line):

```
xcodebuild -project PhotoNotes.xcodeproj -scheme PhotoNotes -configuration Debug -sdk iphonesimulator \
  -destination "generic/platform=iOS Simulator" -derivedDataPath $DD ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
  EMIT_FRONTEND_COMMAND_LINES=YES CODE_SIGNING_ALLOWED=NO OTHER_LDFLAGS='$(inherited) -Xlinker -interposable' build
```

First build 10.9 s wall, `BUILD SUCCEEDED`. The binary exports the Metrics accessors as interposable externals (`nm` shows `external _$s10PhotoNotes7MetricsO10saveHeight...vau`).

Launch: `SIMCTL_CHILD_DYLD_INSERT_LIBRARIES=lib/libInjectionClient.dylib:lib/libRefreshHook.dylib xcrun simctl --set /tmp/injset launch <udid> dev.guitaripod.photonotes`. Server route log, verbatim:

```
[   0.014] parsed 63427587-...xcactivitylog: 6 compile commands in 1 ms
[  26.544] client hello version=4001 home=/tmp/injset/D1A50581-.../data/Containers/Data/Application/50145B0A-...
[  26.544] platform=iPhoneSimulator arch=arm64
[  36.915] changed Metrics.swift: compile 225 ms, link 115 ms, sent load (343 ms since detect)
[  36.930] client: injected
```

Evidence of in-place effect: pid 37432 alive before and after five edits, screenshot bbox `(60, 1189, 1146, 1906)` on every rep, Save button visibly 130 pt tall in the screenshot after the edit, and a spacing change spanning two files (see experiments).

## 3. What happens with edits that cannot be injected

| Edit | Result |
|---|---|
| Constant in an enum (`static let`) | injected, picked up by the next code that reads it |
| Body of a computed property in a `final class` (SaveButton.height) | injected (needs `-interposable`, which we passed) |
| New `static let` in Metrics.swift plus use in NotesViewController.swift, two saves 2 s apart | both injected, new symbol resolved, spacing visibly grew, same pid |
| Compile error in the edited file | server logs `INJECT BUILD ERROR` with swift-frontend's diagnostics (`error: cannot convert value of type 'String' to specified type 'Int'`), app untouched and alive, nothing loads |
| New stored property in a `final class` (SaveButton) | **client refuses**: `Reloader` detects the changed instance size, blocks, answers `failed` plus `unhide`; the source (`Reloader.swift` line 153) prints "Size of a type changed over injection ... this injection is blocked. If you try to inject it again it will be attempted." (that stdout line was not captured in my run because the app's stdout is block-buffered when redirected; the `failed`/`unhide` answers and the unchanged screenshot were observed). The app keeps running the old code. |
| Same edit saved a second time (touch) | the client then **forces** it and answers `injected`; in the sample it happened to render (new instances were allocated from the new dylib) but any old instance would read past its allocation. Never allow the second try; treat a `failed` as "needs full rebuild" and relaunch. |

Also seen on every class injection: `objc: Class ...SaveButton is implemented in both PhotoNotes.debug.dylib and eval_injection_SaveButton_1.dylib. This may cause spurious casting failures` on stderr. That is expected and harmless for injection, but the daemon's log reader must not treat it as a failure.

## Showing the change (the part injection does not do)

Injection only rebinds code. Nothing re-runs the edited code, so after the first `saveHeight` injection the screenshot was byte-identical (`diff bbox None`): `SaveButton.install` ran at `viewDidLoad` and is not called again. InjectionNext's own convention is `@objc func injected()` per class, called by a heap sweep on live instances of the injected file's classes, which needs a source edit and does nothing for an enum-only file like Metrics.swift. Re-running `viewDidLoad` is also not safe in general: NotesViewController keeps `header` in a stored `let`, so a second `viewDidLoad` adds a second stack into the same header.

What worked with no source edit (`scripts/spike/refresh_hook.m`, a 90-line Objective-C dylib): re-invoke the app's own `scene(_:willConnectTo:options:)` on every connected `UIWindowScene` (options built with `class_createInstance(UISceneConnectionOptions.class, 0)`, since `new` is unavailable), then hide the previous windows. This rebuilds the whole UI through the app's own root-construction code, reads the same `CommandLine.arguments` (so `--screen settings` and `--flawed` keep working), and takes 20 to 40 ms. Triggers tried: a socket poke from the server after `injected`, and (zero-server route) `_dyld_register_func_for_add_image` on the `evalN.dylib` image, dispatched to the main queue so it runs after the injection block that is still holding the main queue. Cost: navigation state, scroll position and typed text reset to the root screen, which for previewd's screen-launch model (a `--screen` argument) is the right semantics. Not tested: SwiftUI (needs a body re-evaluation hook, `@ObserveInjection` or equivalent, which is a source edit; the scene rebuild would also work for `UIHostingController` roots in principle), apps without `UIWindowSceneDelegate`, state restoration.

## 4. Verdict details

**Minimal set of parts**
1. Build flags on the xcodebuild command line: `EMIT_FRONTEND_COMMAND_LINES=YES`, `OTHER_LDFLAGS='$(inherited) -Xlinker -interposable'`, and for safety `COMPILATION_CACHE_ENABLE_CACHING=NO` (the shipped tool documents that caching, whose lines contain `llvmcas://`, breaks injection; PhotoNotes did not have it on, not tested). Debug configuration only; whole-module mode is unsupported. A project with its own OTHER_LDFLAGS: `$(inherited)` at command-line level should merge, untested here.
2. Two ad-hoc-signed dylibs from the daemon's home, inserted at launch: the InjectionNext client (7 MB, MIT, redistribute `LICENSE`) and a refresh hook of our own. Re-sign after copying.
3. Daemon side: xcactivitylog reader for the compile line (the daemon already has `BuildLogReader.swift`), a compile and link step (about 100 lines, `Compiler` class in `inject_server.py`), a socket server speaking the 6-command protocol, and the file watcher it already has. One sim per client route by the UDID in the client's home path. Or skip the server and use standalone clients with the two env vars and the launch argument.
4. Fallback: any `failed`, any compile error that is not the user's own diagnostic, any new stored property, a changed `Package.resolved`, a new file, a changed build setting, a changed `project.yml`: run the existing xcodebuild path. After a fallback build the xcactivitylog is fresh, so reload the compile commands.

**`final class` apps.** Works, because `-interposable` makes every function symbol, including final-class methods, go through an indirect stub (verified for a private computed property getter). Without the linker flag only non-final class methods (vtable) inject. Adding or removing stored properties, or reordering them, is not injectable and is detected and refused (first try). Adding a method or a static to a final class is fine.

**UIKit view controllers.** `viewDidLoad` is not re-run (shown above). A changed screen appears only if something rebuilds it; the scene-reconnect hook is the generic way and fits previewd because screens are chosen by launch arguments. `static let` singletons re-initialise when their file is injected (the new dylib has its own storage), so state held in them is lost.

**Swift 6 / Xcode 27.** SWIFT_VERSION 6.0 strict concurrency: no issue (the app, the compile line and the injected dylib all use the same frontend flags). Xcode 27.1 RC: the `-frontend` lines appear in the log only with `EMIT_FRONTEND_COMMAND_LINES=YES` (without it the log has `builtin-Swift-Compilation --` lines that InjectionLite can only partly use). The line is preceded by log framing junk and contains backslash-escaped `\=`, `shlex.split` handles both. Explicit modules are on and fine. Xcode path: take it from the `-sdk` argument in the logged command, not from `xcode-select` (this Mac has Xcode.app and Xcode-27.1.0-Release.Candidate.app side by side). Rosetta simulators would need the arch swap (`inject_server.py` uses the arch the client reports).

**Risks and open questions**
- Edit-to-pixel numbers above are for a 6-file app on a busy Mac; compile cost for a large file or a file with heavy type inference will dominate. The compile prints `-warn-long-expression-type-checking=150` warnings for slow expressions, useful for diagnostics.
- Package and framework code: a local SwiftPM package or dynamic framework needs `-interposable` on its own link; the command-line OTHER_LDFLAGS reaches project targets, SPM static products are linked into the app image, not tested.
- Class-hierarchy edits (changing a superclass, protocol conformance shapes, generics, `@objc` selectors added): InjectionNext has special handling for some (`Generics.swift`, `KeyPaths.swift`), none tested.
- Hardened or Release-signed apps and real devices are out of scope: this only works because the simulator runs the app as a host process.
- The server route's port 8887 is compile-time; running two previewd sessions needs one server for both or the standalone route.
- Licence: InjectionNext, InjectionIII and HotReloading are MIT, the dylib can be shipped.

## Files

- `scripts/spike/inject_server.py` headless server, protocol client, compile and link, 20 ms mtime watcher, refresh poke.
- `scripts/spike/refresh_hook.m` scene-reconnect hook with a frame-commit probe.
- `scripts/spike/build_hook.sh`, `relaunch.sh` (server route), `relaunch_standalone.sh` (zero-server route), `measure.py` (edit loop, screenshot polling, in-app commit time).
- On the Mac: `~/pvtest/spike-inject/work/server.log` has the raw timeline of the whole session.

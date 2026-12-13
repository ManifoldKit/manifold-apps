# Known issues

## Draft PRs always show a red `test` / `macos` check

The shared `swift-ci.yml` workflow (ManifoldKit/.github) deliberately fails
fast on draft PRs — a skipped required check would otherwise count as
passing branch protection (the hazard that let manifold-llama#153 merge
unverified). Expected; mark the PR ready for review to get a real verdict.

## ManifoldKit pin floats within `upToNextMinor`

`project.yml` pins ManifoldKit via `minorVersion:` (XcodeGen's
`upToNextMinorVersion`), not an exact version. The generated
`Manifold.xcodeproj` (and any `Package.resolved` it would produce) is
gitignored, so there is nothing to lock the resolved version — a fresh
`xcodegen generate` + build can pick up a newer ManifoldKit patch/minor at
any time. If a build breaks after a ManifoldKit release, check
ManifoldKit's own CHANGELOG.md before assuming a bug in this repo.

## Sidebar detection must not accept an arbitrary cell

Feature forms and lists also expose `XCUIElementTypeCell` descendants. A
sidebar helper that falls back to `app.cells.firstMatch` can therefore report
the sidebar as visible while a feature detail is still full-screen, then tap a
form row instead of a chat session. Detect sidebar visibility only from its
title, New Chat button, or a row with the explicit `session-row` identifier;
keep the generic-cell fallback only for lookup after the sidebar is known to
be visible.

## Feature navigation needs different compact and regular-width semantics

On a compact iPhone 16, the sidebar's sibling `SessionListView` and feature
`List` can report a lower feature button as existing and hittable, synthesize
its tap, yet never run the button action. First-row Tools still passes while
fifth-row Theming fails, and an artificial pre-tap list scroll makes Theming
pass, proving the stacked-list hit-routing/position is causal rather than the
detail transition. Render the iOS feature region as a `ScrollView` with a
`LazyVStack` of full-width plain `Button`s that synchronously select the
feature and reassert the detail column on compact widths. On regular-width
iPad, keep a native `List(selection:)`: replacing it with those explicit
buttons puts the visible feature rows below NavigationSplitView's detail
hit-testing layer, so taps synthesize without changing selection. Keep stable
`feature-sidebar-row-<id>` identifiers inside `feature-sidebar-list` on both
paths. UI tests must query identified descendants without constraining the
element type (iPad exposes the native row as a cell/combined label, not a
button), use a center-coordinate tap only when the native row reports a real
frame but `isHittable == false`, and assert the app-owned detail directly.

## Xcode 27 beta can leave physical-device UI automation on a black screen

On an iPad running iOS 27 beta, Xcode 27 beta UI tests can still install and
launch Manifold and expose its complete accessibility hierarchy while every
synthesized tap or text-entry event is ignored. Both XCTest screen recordings
and `devicectl device capture screenshot` are black (sometimes with a spinner),
even though `devicectl` reports the device connected, paired, unlocked,
Developer Mode enabled, and the backlight active. Restarting CoreDeviceService
restores enumeration but not display capture or input. A full-suite retry after
a reboot can pass its first app launch and then degrade again on later launches;
an isolated test can pass immediately beforehand. Fresh `xcodebuild` processes
do not reset the device-side XCTest/compositor state, and terminating
`testmanagerd` or `AutomationModeUI` does not recover the display. The release
gate therefore keeps the complete simulator/macOS suite in `make test` and
runs exactly one physical XCTest session: isolated UI-test store → production
Foundation model load → generated reply. Fresh production-install behavior
stays in the separate TestFlight acceptance checklist. The gate inspects the
xcresult so a missing, skipped, zero-test, wrong-device, or failed result cannot
pass. Treat simultaneous black capture + a still-running app as a device-runner
failure, not an app-layout verdict; reboot and unlock the iPad before rerunning
the isolated device gate.

## Ad-hoc simulator UI tests cannot prove App Group sharing cross-process

Xcode can correctly generate `CODE_SIGN_ENTITLEMENTS` and a
`*-Simulated.xcent` containing `com.apple.security.application-groups` while
the locally ad-hoc-signed simulator app / UI-test runner still expose empty
signed entitlements. In that configuration, `UserDefaults(suiteName:)` from
the runner does not seed the app process's suite, even when both targets name
the same group. Verify production configuration from the generated iPhoneOS
build settings and entitlement intermediate; exercise the store/read/buffer
logic in-process on the simulator, and do not describe that test as
cross-process App Group proof.

## Mac UI test startup can wait for authorization

On macOS 27.0.1 with Xcode 27.2, the **Enable UI Automation** authentication
panel opened even though the desktop was unlocked and developer tools were
enabled. When authentication remained pending, XCTest timed out after 60
seconds while enabling automation mode. No test cases or model generations
started, even though the app built successfully.

Run the full Mac suite from an unlocked desktop session with someone present
to complete the system prompt. Afterward, inspect the test result bundle for
executed cases, including the opt-in real-model case for `make mac-real-models`.

## Manifold Mac real-model UI tests must stage models outside Documents and await a terminal turn

A macOS XCUITest app can remain on its loading screen while the main actor is
blocked in `NSURLDirectoryEnumerator` / `__open` against the maintainer's
Documents model library, even though the same files are readable from the
shell. Stage clone-on-write copies under a uniquely named `/private/tmp`
directory, pass their validated byte sizes across the XCTest launch boundary,
and let the companion backend perform the authoritative format check when the
model is selected. Also do not treat the first non-empty assistant accessibility
node as turn completion: a tool-call placeholder can appear while generation
is still waiting for approval. Require a new non-empty assistant reply,
absence of `Stop generation`, and the idle `Regenerate last response` control;
reject approval sheets, tool-invocation rows, turn failures, and error banners.
Do not require observing Stop appear: a real four-token MLX answer can complete
before XCTest's first snapshot, leaving a correct reply that the old transient
state check falsely failed. A missing `xcrun --find metallib` result is not an app-build
preflight; Xcode's package plugins can still compile and bundle the required
Metal libraries, so the real load is the authoritative check.

## macOS XCTest caps long transcript labels

The real-model Stop tests sent a 3,489-character prompt successfully on macOS
27.0.1. The composer exposed the complete text, while each submitted message
label contained exactly the first 512 characters of the expected label. Check
the full composer value before sending. After submission, require one new
transcript row with the exact label visible to XCTest and a cleared composer.
For early Stop, check the receipt after cancelling so that the additional
accessibility queries do not delay the Stop click.

## macOS can move the model-switcher toolbar chip into More overflow

On a hosted arm64 runner, `chat-model-switcher-chip` can exist in the
accessibility tree but remain non-hittable for the full wait because macOS has
collapsed the principal toolbar item into the system `More` overflow. A bounded
existence-and-hittability wait still handles transient launch settling; if the
chip remains unavailable, open the real `More` toolbar button and select the
same accessibility-identified chip from its menu hierarchy. Do not resize the
window, tap coordinates, or add a navigation repair that bypasses the user path.
After selection, macOS may expose nested buttons with that same identifier: the
outer button carries the active model label while its child is labelled
`Switch model`. Assertions about the active model must filter the identified
query by the expected label before taking `firstMatch`; a keyed single-element
lookup fails when both accessibility nodes are present.

## macOS UI tests can launch with no window or leave the host app frontmost

The GUI process that launched `xcodebuild` can remain frontmost after the test
app launches, leaving its controls disabled and non-hittable. Calling
`XCUIApplication.activate()` is not a repair: under the full gate it can block
for about a minute and throw while the app stays `Running Background`. A prior
test can also persist an intentional all-windows-closed state, leaving only the
app menu bar after relaunch. Launch with `-ApplePersistenceIgnoreState YES`,
send Command-N when no app window appears, then click an inert point in the tested
window's title region and assert foreground state before interacting with
controls. In the macOS Manifold app, normalized x=0.3 is the title; x=0.5 hits the
model-switcher chip and opens its popover, so a generic title-center click
introduces a different test failure.

## SwiftUI layout-group identifiers can replace child control identifiers

An Explore source Link and embedded theme picker/reset/readout existed in the
UI but could not be found by their own identifiers. The captured XCUITest
hierarchy showed the identifier on each transparent parent VStack had
propagated to every child, replacing the controls' identifiers. Put identifiers
on individual labels or controls; avoid adding one to a reusable content
wrapper that already contains identified descendants. Inspect the captured
accessibility hierarchy before treating a lookup failure as missing UI.

## Session row text does not carry native list selection

The identified `session-row` can be a StaticText whose `isSelected` is false
even for the active conversation. Selecting the first apparently inactive row
therefore selected the newest chat again. For the isolated relaunch fixture,
require exactly two unpinned nonempty chats, use the released newest-first
`updatedAt` ordering to select the second row, and assert the actual older
`User said:` bubble before relaunch. A sidebar title alone does not prove the
active conversation.

## Sidebar visibility must include native macOS row text

Mac Explore's first navigation failed in `app.swipeRight()` although the native
sidebar was already visible. The captured hierarchy exposed `session-row` as
StaticText; the shared helper only queried Cell and Other. Match the exact
app-owned identifier across all element types so the existing session row
proves sidebar visibility before any compact-navigation fallback. Keep the
identifier constraint: an arbitrary cell or static text is not sidebar proof.

## iPad multiline composer tests must avoid the scrollbar hit region

Five chat-entry tests failed with no keyboard focus after a generic TextField
tap on iPad, including four unchanged tests reproduced on main. Interactive
click/type/send worked. The captured 22pt-high field included a horizontal
scrollbar across its center: the default XCTest hit point was in that band.
Tap inside the same field at normalized x=0.05, y=0.20, above the scrollbar,
then use ordinary typeText and the existing completed-turn assertions. This
changed the complete iPad target from five focus failures to 47 passes and one
expected physical-device skip. Keep this interaction in tapMessageEditingArea;
do not inject text into app state or weaken the conversation assertions.

## CUA text grouping is not an XCTest selector contract

CUA displayed the Mac theme preview heading and radius as combined text, but
XCTest exposed the radius separately with theming-corner-radius-label. A query
for CUA's merged string failed the complete Mac target. Use the captured XCTest
identifier and exact label/value (Bubble corner radius: 20pt or 22pt), and query
the native preset as a radio button. The corrected complete Mac target passed.

## Coarse Mac UI-test swipes can skip the target entirely

Mac Explore's Brand radio button existed but stayed non-hittable on hosted
macOS 15.7.9. Diagnostic geometry showed one fast swipe moved it from below
the scroll viewport to above it; subsequent downward scrolling never recovered.
A shorter local macOS 26 window reproduced the same failure, while ordinary
user scrolling and Brand/reset worked. Use bounded incremental scroll events,
recompute direction from the target and viewport frames each time, and click only
when the native control is hittable. For XCUIElement's Mac scroll event, negative
deltaY reveals lower content and positive reveals higher content. A full short-
window target proved the original failure and the corrected direction; do not
resize the window inside tests or replace real taps with state injection.

## UI tests must observe feature arrival before navigating away again

Hosted iPhone Theming coverage selected Cloud and immediately reopened the sidebar. The initial Theming route passed, but the return route could fail because `showSidebarIfNeeded` accepted an existing session accessibility node while `feature-sidebar-list` was absent during the transition. The test also had no assertion that Cloud actually replaced Theming. Await the real `APIConfigurationView` title (`Cloud APIs`, using the same label/value predicate as CloudUITests) after the Cloud tap, then navigate back and retain the restored Classic readout assertion. This keeps synchronization local to the test and leaves shared sidebar behavior unchanged. A complete iPhone negative-control run with an impossible title failed only the new arrival assertion; after exact restoration the Theming round trip passed. Failure-only screenshots and AX output remain when Theming sidebar-row selection fails.

## Fresh MLX resolution requires OS 26 app deployment targets

On 2026-09-20, an unchanged iOS 18/macOS 15 app checkout resolved published
manifold-mlx 0.6.2 and failed at `import ManifoldMLX`: that release raises both
platform floors to 26.0. Existing cached products and earlier green CI do not
prove a fresh resolution still builds. Align both app/test deployment targets
with OS 26, keep the published `minorVersion` range starting at MLX 0.6.2, and
run Mac UI tests on a macOS 26-or-newer runner. Both complete app builds passed
on Xcode 27 after that alignment. The macOS 26 hosted image uses Xcode 26.6
and an installed iPhone 17/iOS 26.5 simulator for the CI configuration.

## Chat UI fixtures must accept the app's advertised tools

New edit/regenerate UI tests failed on their first ordinary text turn, before
reaching the actions. The fixture advertised `supportsToolCalling: false`,
but `ToolsFeature` had installed the reference tool catalog and the unknown
test backend identity received tool definitions. Released core 0.78.0 rejects
that request in `GenerationQueue` before calling the backend. Match the
existing `ScriptedBackend` capability (`supportsToolCalling: true`) while
retaining exact prompt/history validation in the fixture. Live Mac checks then
completed both regeneration and editing the middle of a three-turn conversation.
Do not remove the production tool advertisement to make a chat fixture pass.

## Xcode 27 simulator failure diagnostics can delay a completed test run

A local iOS target had already reported all 55 results, but `xcodebuild` waited
another 600 seconds for simulator diagnostic collection before exiting with
its test failure. Its log reported a timeout collecting diagnostics from the
simulator. For local failure/negative-control investigation, the documented
`-collect-test-diagnostics never` option avoids that extra sysdiagnose wait;
it does not skip tests or assertions. Keep the original test failure and full
target result as the verdict. This was observed on local Xcode 27.0, not the
hosted Xcode 26.6 runner.

## macOS XCTest tap can synthesize input without invoking an AppKit control

On 2026-09-21 with Xcode 27/macOS 27, three complete Manifold Mac UI cases
failed after tap events, including two where Manifold was foreground and its
identified buttons existed. A separate native AppKit button-counter probe
confirmed the input mismatch: `XCUIElement.tap()` synthesized an event but
left the counter at zero, while `click()` and Return on the default button
each incremented it. All three probe cases had passed window, foreground,
button, and initial-count assertions; the corrected complete probe target
reported two passes and the expected tap failure. Use `click()` for macOS
XCUIElement and XCUICoordinate primary actions, preserving `tap()` for iOS
through the shared `clickOrTap` helper. Keep the complete app UI targets as
the gate: the probe diagnoses input delivery, not every app route.

## SwiftUI Toggle accessibility can identify its whole list row

On Xcode 27/iOS 27, the identified `sample-tools-enabled-toggle` Switch spans
its 370-point list row, while the visible switch is a separate 63-point control
at the trailing edge. `tap()` on the identified element's center synthesizes
an event on the label and leaves its value at zero. The failure hierarchy and
screen recording confirmed the geometry. UI tests tap the actual trailing
switch using the row's normalized x=0.88 midpoint, then assert its changed value
and live registry behavior. Do not replace the tap with launch-time opt-in or
state injection; the default-off refusal case must still exercise production
executor absence.

## Real MLX runs can leave an unsigned metallib in the Mac build product

Published manifold-mlx 0.6.3 stages its bundled `mlx.metallib` beside the running
binary. After the first real-model run, a subsequent incremental Mac test build
can fail CodeSign with `code object is not signed at all` for
`Manifold.app/Contents/MacOS/mlx.metallib`. This is runtime-generated output in
DerivedData, not an app source or package-resolution failure. Preserve the
failed result, move only that staged file out of the task-owned build product,
and rerun the complete unchanged gate so Xcode signs a clean app before launch.
Do not disable signing or claim the failed invocation ran any tests. This is a
local Debug workaround, not a Release/archive packaging qualification.


## Incremental signed builds must preserve Metal-library signature attributes

A normal unsigned `make build` followed by signed `build-for-testing` exposed
an important distinction in the MLX staging fix: generic `mlx.metallib` code
signatures live in extended attributes, so signing can leave the file bytes
unchanged. A byte-and-mode equality fast path left the old unsigned runtime
copies in place and the outer app's CodeSign failed before tests could run.
The Mac post-build phase now always copies the signed source with its metadata,
checks identical bytes and mode, and verifies each destination signature before
Xcode signs the app. The packaging regression exercises that exact unsigned to
signed transition with a real Metal library. Preserve the failed build as a red;
do not bypass outer codesigning or remove the shader to make this gate pass.

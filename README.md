# Osmium

An iOS utility application for file management, personalization, and device tools, licensed under the GNU General Public License v3.0 (`GPL-3.0-only`).

> **Status: work in progress.** Osmium is under active development. Features are being connected to their engines module by module; some screens may be incomplete, and behavior may change between builds. There is no stable release yet.

## Install

CI publishes an **unsigned** `Osmium.ipa` as the `Osmium-unsigned-ipa` workflow artifact. Only use the artifact from a run whose `build-and-test` check is green: the IPA job runs in parallel with the tests, so an artifact can exist on a run whose tests failed. It is not signed for distribution: install it with your own signing method (for example a developer certificate, AltStore, or SideStore). When re-signing, keep the bundle identifier consistent with your certificate's application identifier, or installation will fail.

## Risks

Some features read or modify device or system state outside the app sandbox through an on-device access backend. Those channels depend on the iOS version and may stop working after an iOS update. **Back up your device before using system-modifying features**, and expect individual tweaks to need re-verification on each iOS release. Use at your own risk.

## Build

Requires Xcode 16.4 and XcodeGen.

```sh
brew install xcodegen
xcodegen generate
open Osmium.xcodeproj
```

Run the `Osmium` scheme on an iPhone or iPad simulator. Local document workspaces, verified writes, version history, and transaction recovery run in the app sandbox. Features that read or modify private device or system containers require a compatible authorized on-device access backend.

## Test

Run unit and UI tests from the command line:

```sh
xcodebuild test \
  -project Osmium.xcodeproj \
  -scheme Osmium \
  -destination 'platform=iOS Simulator,name=iPhone 16 Pro' \
  CODE_SIGNING_ALLOWED=NO
```

## CI

The GitHub Actions workflow ([`.github/workflows/ios.yml`](.github/workflows/ios.yml)) generates the Xcode project, runs unit and UI tests on an iPhone Simulator, builds an unsigned `iphoneos` Release app, and uploads `Osmium-unsigned-ipa` as a workflow artifact.

## License and Notices

Osmium is licensed under the GNU General Public License v3.0 (`GPL-3.0-only`). See [LICENSE](LICENSE) for the full license text.

Osmium builds on open-source work by others, including [Facet](https://github.com/huami1314/Facet) and [GestaltX](https://github.com/huami1314/GestaltX) by huami1314, [Regitela](https://github.com/ichitaso/Regitela) by ichitaso, and the hotd0g / worse_query system-access components, among others.

Full upstream attributions, copyrights, and third-party license notices are provided in [NOTICE](NOTICE), [Infrastructure/SystemAccess/NOTICE](Infrastructure/SystemAccess/NOTICE), and the headers of reused or adapted source files.

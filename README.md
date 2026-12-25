# Osmium

An iOS utility application for file management, personalization, and device tools, licensed under the GNU General Public License v3.0 (`GPL-3.0-only`).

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

Upstream attributions, copyrights, and third-party license notices are provided in [NOTICE](NOTICE), [Infrastructure/SystemAccess/NOTICE](Infrastructure/SystemAccess/NOTICE), and the headers of reused or adapted source files.

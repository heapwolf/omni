# Omni

SwiftUI-style Swift. Native views on macOS, iOS, Android, Linux and Windows.

Render native components on every platform. 

```swift
import OmniUI

@main
struct Counter: App {
    @State var count = 0
    var window = WindowConfig(title: "Counter", width: 320, height: 200)

    var body: some View {
        VStack(spacing: 12) {
            Text("count = \(count)")
            Button("Add", action: { count += 1 })
        }
    }
}
```

```bash
omni run                      # macOS
omni run -p ios-simulator
omni run -p ios
omni run -p android           # attached device
omni run -p linux
omni run -p windows
```

## Install

```bash
curl -fsSL https://raw.githubusercontent.com/heapwolf/omni/master/install.sh | bash
```

Or `./install.sh` from a checkout, which builds that checkout: an app that
depends on omni by path (`../omni`) then uses a CLI that matches its library.
It installs Apple's Command Line Tools if needed, builds omni, and links it at
`~/.omni/bin/omni`. An older copy elsewhere on `PATH` is pointed at the new
build. Then:

```bash
omni doctor -p android --fix   # or ios, ios-simulator, macos
omni update                    # later: pull, rebuild, relink
```

## Use

```swift
// Package.swift
.package(url: "https://github.com/heapwolf/omni.git", branch: "master")

.product(name: "OmniUI", package: "Omni")
```

## Complete and Tested Cross-Platform Components

| Kind       | Views                                                                                         |
| ---------- | --------------------------------------------------------------------------------------------- |
| Layout     | `VStack` `HStack` `ZStack` `Stack` `LazyVStack` `LazyHStack` `Spacer` `Divider` `GeometryReader` `Responsive` `Group` `ForEach` |
| Scroll     | `ScrollView` `List` `Table`                                                                   |
| Navigation | `NavigationStack` `NavigationLink` `NavigationSplitView` `TabView` `Sidebar` `SplitView`      |
| Text       | `Text` `TextField` `SecureField` `TextEditor`                                                 |
| Controls   | `Button` `Toggle` `Slider` `Picker` `DatePicker` `ActionMenu` `Menu` `ShareLink`              |
| Media      | `Image` `WebView` `QRCode` `Canvas` `ProgressView` `TimelineView`                             |
| Shapes     | `Rectangle` `RoundedRectangle` `Circle` `Ellipse` `Capsule` `LinearGradient`                  |
| Effects    | `GlassEffectContainer`                                                                        |
| Utility    | `AnyView` `EmptyView`                                                                         |

## Modules

Take only what you use.

| Module         | For                               |
| -------------- | --------------------------------- |
| `OmniUI`       | Views, state, navigation          |
| `OmniData`     | SwiftData-style models on SQLite  |
| `OmniHTTP`     | `fetch`, WebSocket                |
| `OmniKeychain` | Secrets, device and Face ID keys, attestation |
| `OmniLiveness` | A liveness check's capture: the live face, its recording, the guide |
| `OmniCamera`   | Capture, photo picker             |
| `OmniPush`     | Push token and notifications      |
| `OmniProbe`    | End-to-end tests. Never shipped.  |

```swift
let user = try await fetch(url).json(User.self)
```

```swift
try Keychain.default.setString(token, for: "token")
let token = try Keychain.default.getString("token")
```

```swift
let signature = try await ApprovalKeys.default.sign(payload, with: "approval",
                                                    prompt: ApprovalPrompt(reason: "Approve $25.00", cancel: "Use PIN"))
```

```swift
let photo = try await Camera.default.capture()
```

## CLI

| Command          | Does                                     |
| ---------------- | ---------------------------------------- |
| `omni build`     | Compile                                  |
| `omni run`       | Compile, install, launch                 |
| `omni package`   | Installer: `.pkg`, `.deb`/`.rpm`, `.msi`; Android `.aab`; iOS App Store `.ipa` |
| `omni provision` | iOS certificate, App ID, device, profile; `--distribution` for the App Store |
| `omni doctor`    | Check this Mac for a platform; `--fix` installs what's missing |

```bash
omni package -p linux --format both
omni doctor -p android --fix
```

`build` and `run` check first and set up what they can: Homebrew, Apple's
Command Line Tools, a swift.org toolchain, the Android NDK, SDK and a JDK,
and for iOS, Xcode, its license and components, and a simulator. Anything
that needs a password, an Apple ID or a large download is asked about first.

`--version`, `--build-number` and `--bundle-id` work with `build`, `run` and
`package` on every platform: the version users see (omni.json's `version`,
or 1.0), the number each store upload needs a new one of (default 1), and a
bundle ID / Android package other than omni.json's, for a second app that
installs beside the first.

### TestFlight

```bash
omni provision --login                        # once per Mac: the App Store Connect API key
omni provision --distribution -o App          # Apple Distribution certificate, App Store profile
omni package -p ios -o App --flags production --version 2.0.0 --build-number 1 --upload
```

The app needs a record in App Store Connect for its bundle ID first (Apps ›
New App); Apple's API can't create one. Use a released Xcode: App Store
Connect refuses builds from a beta. The profile goes to
`~/.omni/provisioning/<bundle ID>.appstore.mobileprovision`, or
`OMNI_APPSTORE_PROVISIONING_PROFILE` / omni.json's `appStoreProvisioningProfile`.
Set omni.json's `usesNonExemptEncryption` to `false` if the app's only
encryption is the OS's own (HTTPS, the keychain), or App Store Connect asks
about export compliance for every build.

## Config

Optional `omni.json` beside `Package.swift`:

```json
{
  "bundleIdentifier": "com.example.app",
  "urlSchemes": ["example"],
  "secureScreen": true,
  "flags": {
    "production": { "apiBase": "https://api.example.com" },
    "local": { "apiBase": "http://192.168.0.10:8787" },
    "mock": { "api": "mock" }
  },
  "devFlags": ["local", "mock"]
}
```

- `flags`: named profiles of values baked into the app, read through `Flags`:
  `omni run --flags local,mock --flag verbose=true` (profiles merge left to right,
  then `--flag`). See `src/cli/platform/AppFlags.swift`.
- `devFlags`: profiles that must never ship. `omni package` (every store build)
  refuses them, any value only they set (`--flag api=mock`), and any `http://`
  or `ws://` value, whatever its profile.
- `secureScreen`: keeps the screen out of screenshots and the app switcher.
  Android: `FLAG_SECURE` on the app's windows in a store build (a debuggable
  build stays capturable, for screenshots and tests). iOS: a plain cover, the
  launch screen's colour, whenever the app isn't active.

Every Android build turns off Google backup and device transfer
(`allowBackup`, `dataExtractionRules`), and drops a touch that came through
another app's window (`filterTouchesWhenObscured`).

Release builds: `omni build` and `omni run` mark the app as a development build;
anything else, `omni package` included, is a release build (`Flags.isRelease`).
Only a development build takes `--omni-flag key=value` launch overrides and
sends cleartext HTTP, and then only to loopback or a private-network address. A
release build refuses every `http://` URL (`FetchError.insecureURL`). See
`src/buildinfo/BuildInfo.swift`.

## Examples

`examples/smoke`, `examples/todo`, `examples/kitchensink`.

## License

[LICENSE.txt](LICENSE.txt)

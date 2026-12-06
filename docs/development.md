# Development

[Documentation index](README.md) · [Environment setup](setup.md) · [Design](design.md)

Run the commands below from the repository root.

## Swift language server

Use Xcode's `sourcekit-lsp` for Language Server Protocol (LSP) support. The app is an Xcode project, not a root Swift package. [xcode-build-server](https://github.com/SolaWing/xcode-build-server) supplies its compiler settings and index paths to SourceKit-LSP.

Install the build server, then bind it to the macOS build directory used by this repository:

```bash
brew install xcode-build-server
xcode-build-server config \
  -workspace "$PWD/chahua-apple.xcodeproj/project.xcworkspace" \
  -scheme chahua-apple \
  --build_root "$PWD/.ci/DerivedData/macOS"
```

Open the repository root in the LSP client and use `xcrun sourcekit-lsp` from the same Xcode installation used to build. Restart the language server after binding or changing platforms. The generated `buildServer.json` is ignored because it contains absolute local paths.

The build server reads compiler settings from existing Xcode build logs. If this build directory is empty, or dependencies or source files change, refresh it with:

```bash
xcodebuild build -project chahua-apple.xcodeproj -scheme chahua-apple \
  -configuration Debug -sdk macosx -destination 'platform=macOS' \
  -derivedDataPath .ci/DerivedData/macOS \
  -clonedSourcePackagesDirPath .ci/SourcePackages/macOS \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- CODE_SIGN_ENTITLEMENTS= \
  DEVELOPMENT_TEAM= PROVISIONING_PROFILE_SPECIFIER=
```

For iOS Simulator code, bind again with `--build_root "$PWD/.ci/DerivedData/iOS"` instead. Refresh that directory with:

```bash
xcodebuild build -project chahua-apple.xcodeproj -scheme chahua-apple \
  -configuration Debug -sdk iphonesimulator \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath .ci/DerivedData/iOS \
  -clonedSourcePackagesDirPath .ci/SourcePackages/iOS \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO
```

Only one platform's conditional code is active in a language-server session. Keep the iOS and macOS build directories separate, as in CI.

## iOS compatibility

The app and iOS share extension require iOS 17 or later. Use native SwiftUI navigation, sheet configuration, change observation, and text input; iOS 15 compatibility adapters are not retained. First-party packages retain their own supported deployment targets, all compatible with the app's iOS 17 minimum.

Swift 6.4 can assert while resolving chained observable-object dictionary lookups in optimized builds. Keep the dictionary and lookup key in separate locals at affected sites rather than changing pin-loading or route semantics.

## Thread inbox contract

`GET /threads` returns compact rows with `chatKind` and an optional DM `peer` (`MemberSummary`), not a `participants` array. Thread-row and header avatars use that identity directly, including when the parent chat is not loaded. Full participant lists remain paginated through `GET /chats/{chatId}/threads/{rootId}/participants` in thread information.

## iOS simulator signing

Simulator builds use ad-hoc signing (“Sign to Run Locally”); they do not need device provisioning profiles. If signing `ChahuaMarkdown_ChahuaMarkdown.bundle` reports `bundle format unrecognized, invalid, or unsuitable`, clean the build folder (**Product → Clean Build Folder**) and rebuild. Older builds copied a literal `Resources` directory into the bundle root, which codesign misidentifies as a different bundle layout. The package now processes resources into the platform-appropriate layout, and the highlighter loads `highlight.js` from the bundle root.

## macOS Debug sandbox

The macOS app's `Debug` configuration disables App Sandbox. `Local`, `Profile`, and `Release` remain sandboxed, and hardened runtime stays enabled in every configuration. iOS sandboxing is unchanged.

Unsandboxed Debug builds can use local-data paths outside the app container. Existing container-backed caches and preferences may not appear; do not delete the container to switch configurations. Use a sandboxed configuration to check file permissions and container behavior before release.

## macOS self-updates

The directly distributed macOS app uses Sparkle's standard update UI. Only the macOS `Release` configuration enables the updater; Debug, Local, Profile, previews, fixture modes, and hosted tests do not start it. The application menu contains **Check for Updates…**, disabled when updating is unavailable.

Configure these Xcode build settings when producing an updater-enabled release:

- `CHAHUA_UPDATE_FEED_URL`: the stable HTTPS appcast URL. In an `.xcconfig`, escape the URL's `//` as `https:/$()/…` to avoid starting a comment.
- `CHAHUA_UPDATE_PUBLIC_ED_KEY`: the base64-encoded Ed25519 public key printed by Sparkle's `generate_keys` tool.

The macOS Release target configures the public key and the stable Jenkins feed:

```text
https://jenkins.codetector.org/job/chahua/job/deploy/job/macos-notarize/lastSuccessfulBuild/artifact/build/artifacts/appcast.xml
```

An unconfigured Release build disables updating and logs the missing configuration; it never falls back to Apple-code-signing-only updates. The macOS Release plist enables Sparkle's installer XPC service and requires archive-signature verification before extraction. The existing sandbox network-client entitlement handles downloads.

### Jenkins release setup

The manually triggered `chahua/deploy/macos-notarize` job uses `ci/Jenkinsfile.macos-notarize`. Install that pipeline definition in the existing standalone job; do not add automatic triggers. It needs Git, Copy Artifact, Pipeline Utility Steps, and Credentials Binding, the existing `github-app` and App Store Connect credentials, and a Secret file credential named `chahua-sparkle-ed25519`. The secret file must contain the base64-encoded raw 32-byte Ed25519 seed corresponding to the configured public key, not PEM or OpenSSH data. Keep the private key outside the repository with an encrypted backup.

Build and release a commit containing the updated Fastfile and release helpers. `ci_artifacts` exports the macOS archive using Developer ID distribution before packaging, and records the actual checkout commit in its artifact metadata. Older artifacts without this provenance or the configured updater are not eligible for promotion.

Select a successful, newer Apple build with the job's `APPLE_BUILD` Run Parameter. The release job copies its artifacts, checks out that exact commit into `release-source`, and runs `ci/macos-release.sh`. The helper verifies the app's version, identity, feed, public key, and required security settings; downloads checksum-pinned Sparkle tools; notarizes and staples; signs the final repackaged ZIP; and verifies the generated appcast signature against the app's embedded public key. The private signing credential is bound only for appcast generation, without importing it into Keychain.

The job archives `appcast.xml`, `Chahua-macOS-notarized.zip`, and notarization metadata. The stable feed follows `lastSuccessfulBuild`, while its ZIP enclosure uses that release's numbered build URL. Each successful release is marked **Keep this build forever** to protect downloads from normal retention; manual deletion or renaming the job can still break installed clients. Both feed and ZIP must remain anonymously readable over HTTPS. Jenkins downtime prevents updating but does not prevent the installed app from running.

This internal-testing feed contains only the latest release, without delta updates or historical minimum-OS branches. Promotion rejects the same or an older app bundle version, including comparison with legacy successful notarization metadata. To recover from a bad release, publish corrected code with a higher `CFBundleVersion`.

Sparkle owns automatic-check permission, scheduling, installation prompts, and relaunch. This integration does not force downloads or restarts. Users of releases without Sparkle must manually install an updater-enabled release once. A genuine signed/notarized A → B update remains required before release; a local ad-hoc build cannot establish distribution-signing or installation correctness.

## Diagnostic reports

To investigate an issue after it occurs, export **Settings → Diagnostics** before quitting the app. Diagnostics is the last settings section. The report keeps up to 15 minutes or 2 MiB of recent events, whichever limit is reached first. It runs on iOS and macOS, stores the rolling log only in memory, and never sends it automatically.

Use `AppDiagnostics` for events that help distinguish application states. Log state changes and request outcomes, not every frame, scroll position, or socket message. Use fixed event labels, status codes, counts, and durations. Do not record message content, names, raw identifiers, credentials, URLs, headers, or request/response bodies. The report uses process-local references when events need to refer to the same conversation or message. HTTP (Hypertext Transfer Protocol) transport events use fixed route labels and do not replace the existing system logs.

## Profiling builds

Select the shared **chahua-apple Profile** scheme and use **Product → Profile** (⌘I) with a physical iOS device or **My Mac**. Both Run and Profile use the `Profile` configuration: Swift `-O` with whole-module compilation, C/Objective-C `-Os`, and matching dSYMs. The app and iOS share extension use the existing `match Development` provisioning profiles and development signing; push entitlements use the development APNs environment. Signing assets must be installed locally. Archive still uses `Release` for distribution.

The scheme enables `-scroll-profiling` and passes its launch arguments to Instruments. Disable that argument for an uninstrumented comparison. Use **Product → Profile**, rather than Run with the LLDB debugger attached, for performance measurements.

For Instruments capture steps and marker definitions, see [Scrolling performance](arch/scrolling-performance.md#capturing-scroll-traces).

## macOS AppKit bridges

See [Design](design.md) for adaptive layout, window chrome, materials, circular controls, and platform interaction guidelines.

- **Conversation-list scroller dismantling:** The macOS conversation-list scroller bridge must release native references without restoring spacing or scroller settings during representable dismantling. AppKit setters and column fitting can synchronously query SwiftUI rows after their view tree has been invalidated. Restoration is reserved for switching live native views, not closing the owning List or window.
- **Synchronous wheel monitors under Swift 6:** The synchronous AppKit wheel monitor returns only a Boolean consumed/not-consumed decision from `MainActor.assumeIsolated`. Its `NSEvent` return stays outside that closure because AppKit explicitly marks events non-Sendable under Swift 6.
- **Native media drop interception:** Composer and caption `NSTextView` editors advertise attachment pasteboard types and override `readSelection(from:type:)`; relying only on an enclosing SwiftUI `onDrop` lets AppKit insert Finder's filename into the draft instead.


## Local checks and formatting

Run the same checks locally with `bash ci/check.sh compile`, `bash ci/check.sh test`, and `bash ci/check.sh style`. Outputs live in ignored `.ci/`. Style checking uses Xcode's `swift-format`, `.swift-format` configuration, and first-party Swift files only. It is strict and read-only: existing violations must be formatted before the gate can pass; CI does not rewrite source files.

The Xcode compile and test commands use separate SwiftPM workspaces at `.ci/SourcePackages/iOS` and `.ci/SourcePackages/macOS`. Keep these destination-specific: sharing one package workspace across iOS and macOS can leave macOS-only binary artifacts such as Sparkle unresolved after the iOS build. Compile and test reuse the same workspace for each platform.

`App/` uses Xcode filesystem-synchronized source discovery, including platform subfolders such as `Features/Groups/macOS`. Keep Swift source directories out of the synchronized group's `explicitFolders`: those entries are opaque folder resources, so their Swift files are not compiled.

To format all first-party Swift files in place, including untracked files, run:

```sh
./format.sh
```

Run `./format.sh --check` to check without rewriting files. CI's `bash ci/check.sh style` calls this same check, using `.swift-format` and excluding vendored and generated code. The script also works when invoked from another directory.

## Jenkins

| Job | Pipeline definition | Trigger |
| --- | --- | --- |
| `chahua/chahua-apple` (multibranch) | `Jenkinsfile` | Branch/PR checks |
| `chahua/chahua-apple-build` | `ci/Jenkinsfile.apple-build`, SCM branch `main` | Successful main push checks, exact commit SHA |
| `chahua/deploy/apple-appstore-publish` | Separate inline Jenkins pipeline, not stored here | Manual selection of a successful artifact build |

Keep these job paths synchronized with the trigger, upstream allowlist, artifact-copy permission, and publishing build selector if renamed. Branch indexing, manual checks, replays, and timer runs do not trigger artifact builds.

Agents:

- `macos`: macOS 26.5+, Xcode 27, an available iPhone simulator on iOS 26.5+, and rbenv/ruby-build with Ruby compilation prerequisites. The check agent is headless: automated coverage must not depend on an interactive desktop. Keep full-window interaction checks in the manual feature test plan. No distribution credentials. macOS checks use ad-hoc signing without provisioning-only push entitlements.
- `macos-signing`: a separate trusted agent/user with Xcode 27, rbenv/ruby-build with Ruby compilation prerequisites, and GitHub SSH host keys in `known_hosts`. Never schedule PR code on this agent. Initialize the artifact job's build counter above previously uploaded builds; `CFBundleVersion` uses `BUILD_NUMBER` directly.
- Jenkins plugins: Pipeline (including Declarative, Multibranch, and Build Step), Git/GitHub Branch Source, Credentials Binding, SSH Agent, Copy Artifact, Pipeline Utility Steps, and Lockable Resources.

Install rbenv and ruby-build for the Jenkins agent user. After checkout, both pipelines run `rbenv install -s` to install the version from `.ruby-version` only when missing, then print the Ruby version. Installation is serialized per Jenkins node using a shared Lockable Resources lock. The artifact job then runs `bundle install`. First-time Ruby installation requires network access and may take several minutes; installed versions are reused from the agent user's rbenv directory.

On both Jenkins agents, configure **Node Properties → Environment variables** with `PATH+RBENV` set to `/Users/jenkins/.rbenv/shims:/Users/jenkins/.rbenv/bin:/opt/homebrew/bin:/usr/local/bin`, replacing `/Users/jenkins` with the actual agent user's home directory. Leave `RBENV_VERSION` unset so the shims select the checkout's `.ruby-version`. The pipelines use plain `ruby`/`bundle` commands and do not initialize rbenv or override PATH. Verify after checkout with `command -v ruby`, `ruby --version`, and `rbenv version`.

Credentials on the artifact/publishing jobs:

| ID | Type | Purpose |
| --- | --- | --- |
| `github-app` | Existing GitHub checkout credential | Apple source checkout |
| `apple-match-ssh` | SSH private key | Read access to the existing distribution Match repository |
| `apple-match-password` | Secret text | Match repository decryption |
| `asc-api-key` | Secret file (`.p8`) | Team App Store Connect API key with upload and notarization access |
| `asc-key-id` | Secret text | API key ID |
| `asc-issuer-id` | Secret text | API issuer ID |

Provision the existing iOS App Store and macOS Developer ID Match assets before running CI; the artifact job never creates or repairs them. It archives `Chahua.ipa`, a universal Developer ID-signed but unnotarized `Chahua-macOS.zip`, and commit/build/checksum metadata. Artifacts are retained for 90 builds. The publishing jobs verify a selected artifact checksum without rebuilding: the iOS job uploads its IPA, while the macOS job notarizes, staples, and packages its ZIP. App Review submission and public release remain manual in App Store Connect.


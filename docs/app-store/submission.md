# Mac App Store preparation

The GitHub ZIP uses Developer ID signing and is not an App Store upload. `AppStore/project.yml` generates a separate Xcode project with sandboxing, its own bundle ID, an app icon, and a privacy manifest. The existing GitHub build remains separate.

Generate the project with `xcodegen generate --spec AppStore/project.yml`, then open `AppStore/AIMonitorAppStore.xcodeproj` in Xcode. Select your team, confirm the bundle ID, and let Xcode manage signing. Use Product > Archive and Organizer > Distribute App > App Store Connect after completing validation.

Alternatively, run `./scripts/build-app-store.sh` after configuring signing. Pass `-allowProvisioningUpdates` if Xcode needs to create or download signing assets for your signed-in developer account. It writes `dist/AI-Monitor-AppStore.xcarchive`. This command does not upload or accept agreements.

The sandbox allows outgoing provider requests, a temporary incoming loopback listener for sign-in, and read-only access to user-selected authentication files. Direct automatic CLI-file import is omitted from this build. Users can choose the file explicitly instead.

Both build variants now target `com.srizon.quotabar`, with Keychain service `com.srizon.quotabar.credentials`. The rejected App Store record uses `com.afzalh.aimonitor` and cannot accept builds with the new ID. The new ID is registered and the replacement App Store record is `6824478425`. Version 1.0.0 build 20 has been uploaded and selected on that record.

The Developer ID app imports known preferences from `com.local.ai-monitor` once and retains its existing account-list location. When a credential is first read, it copies a readable legacy Keychain entry into the new service without deleting the original. If macOS denies access, reconnect that account. The App Store sandbox cannot automatically import the old app's container or the Developer ID app's files; verify it with a clean test account. The new App Store record also needs its own signing and Xcode Cloud setup. Launch-at-login registration does not transfer between bundle IDs. Remove the old login item and enable it again for the updated app.

## Submission prerequisites

- Register the explicit App ID and create the App Store Connect app record.
- Obtain App Store distribution signing and a matching provisioning profile. Developer ID signing alone is insufficient.
- Test the signed sandboxed build, including external-browser callbacks, Keychain save/read/delete, selected-file import, launch at login, and clean launch.
- Confirm permission for provider integrations under App Review guideline 5.2.2. Public CLI client IDs do not themselves establish permission for a third-party App Store app.
- Publish and verify privacy/support URLs; check privacy labels against the final build.
- Capture screenshots from the sandboxed build at Apple's accepted Mac dimensions, such as 1280×800 or 1440×900. Existing README window crops do not meet those dimensions.
- Complete contact details, pricing, availability, age rating, content rights, encryption, and any required business declarations in App Store Connect.
- Upload and validate through Xcode Organizer or Transporter. Choose the processed build before submitting for review.

References: [Distribution preparation](https://developer.apple.com/documentation/xcode/preparing-your-app-for-distribution), [App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/), [Mac screenshot specifications](https://developer.apple.com/help/app-store-connect/reference/app-information/screenshot-specifications/).

## Xcode Cloud

The shared Xcode project and AIMonitor scheme are committed so Xcode Cloud can discover them. Regenerate with `xcodegen generate --spec AppStore/project.yml` after changing project.yml or adding source files, and commit the generated project changes. User-specific Xcode state and signing assets remain ignored.

The initial workflow archives the macOS app when main changes. It does not automatically submit App Review or distribute to testers. The SwiftPM test suite is separate from the Xcode scheme.

## Current review status

Apple rejected build 15 under guideline 2.4.5 because its automated analysis found the server entitlement without matching functionality. The entitlement is needed for browser sign-in. The [rejection response](rejection-2026-10-19.md) records the implementation evidence and reply sent to Apple. The replacement record includes the expanded explanation in App Review Information. Build 20 is selected. Free pricing, worldwide availability, the privacy URL, and review contact details are saved. Data Not Collected is published with owner confirmation, and the age rating is saved as 4+, with regional equivalents. The owner completed and saved the content-rights declaration on the replacement record. The new record also needs its Xcode Cloud workflow verified.

Version 1.0.0 build 20 was submitted on 19 October 2026 at 13:25 CEST and is Waiting for Review. Submission ID: `efc014ea-2667-4781-bf4a-b8e2c85dd46c`. Automatic release after approval is enabled.

Build 20 predates the reconnect and relaunch fixes in Developer ID 0.1.21. Version 1.0.0 build 21, archived from that code, was uploaded to record `6824478425` on 20 October 2026 at 16:46 CEST. Build 20 was removed from review, build 21 was selected, and version 1.0.0 was resubmitted on 20 October 2026 at 16:52 CEST. Version 1.0.0 was approved and released on 10 November 2026.

Version 1.0.1 build 22 (matching Developer ID 0.1.22 with 3 default quota bars and Claude extra usage spend) was archived, uploaded via Xcode Organizer, attached to macOS version 1.0.1, and submitted for App Review on 21 November 2026 at 11:51 CET. It is Waiting for Review. The existing Xcode Cloud workflow still runs on the legacy record `6824230786` and only archives.

Version 1.0.1 build 23 (matching Developer ID 0.1.23, adding Antigravity) was archived with `ANTIGRAVITY_CLIENT_SECRET` from `.env` and uploaded with `xcodebuild -exportArchive` on 22 November 2026 at 11:15 CET, to replace build 22 in the pending 1.0.1 review. At 11:23 CET the build 22 submission (`6c270e97-0b49-4ca0-a438-ee246407f440`) was cancelled, build 23 was selected, What's New gained the Antigravity line, and 1.0.1 was resubmitted (submission `2b96f0ff-46cc-482c-bdf4-30dd26719bea`). It is Waiting for Review and releases automatically after approval. Antigravity signs in with the Antigravity CLI's Google OAuth client, which falls under the same guideline 5.2.2 caveat as the Claude and Codex clients.

On 24 November 2026 App Review rejected 1.0.1 (23) under guideline 4 (Design) because sign-in opened the default web browser; Apple accepts browser sign-in only through `ASWebAuthenticationSession`. Build 24 opens the Claude, Codex and Antigravity sign-in pages in `ASWebAuthenticationSession`; the loopback callback server still receives the code and dismisses the session. A sandboxed development build was tested end to end before upload. Build 24 was uploaded with `xcodebuild -exportArchive` at 20:37 CET, attached to 1.0.1, a reply was posted in the Resolution Center thread, and submission `2b96f0ff-46cc-482c-bdf4-30dd26719bea` was resubmitted.

On 20 December 2026, App Store Connect showed 1.0.1 (24) as Ready for Distribution. Version 1.0.2 was created on record 6824478425 with automatic release after approval. Build 26 corresponds to the changes in the notarized 0.1.25 release.

On 20 December 2026 at 10:00 CET, macOS 1.0.2 (26) was submitted for App Review. App Store Connect confirmed Waiting for Review with automatic release after approval enabled.

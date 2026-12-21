# QuotaBar for AI

## Signing and releasing direct Mac downloads

Always use Xcode automatic signing for distribution. Xcode can sign through Apple's cloud service even when the local Keychain lists only Apple Development. This worked for v0.1.27. Try the export before requesting a certificate or private key.

1. Run `swift test`. Use `scripts/build-app.sh` to stage the universal app with hardened runtime. Keep Antigravity configured and credentials out of logs and commits. Apple Development is suitable for the staging build only.
2. Place the staged app at `QuotaBar.xcarchive/Products/Applications/QuotaBar for AI.app`. For a SwiftPM build, create an archive Info.plist with ArchiveVersion 2, CreationDate, Name and SchemeName (`AIMonitor`). Set ApplicationProperties to the relative ApplicationPath (`Applications/QuotaBar for AI.app`), Architectures (`arm64`, `x86_64`), CFBundleIdentifier, CFBundleShortVersionString, CFBundleVersion, SigningIdentity and Team from the staged build. Keep the Mac App Store archive and versioning separate.
3. Create an export options plist with string values `method=developer-id`, `signingStyle=automatic` and `teamID=8TWJM99T9H`. Use a fresh export directory.

   ```sh
   xcodebuild -exportArchive -archivePath "$archive" -exportPath "$exportDir" \
     -exportOptionsPlist "$options" -allowProvisioningUpdates
   app="$exportDir/QuotaBar for AI.app"
   codesign --verify --all-architectures --deep --strict "$app"
   codesign -dvv "$app" 2>&1 | grep -E 'Authority=|TeamIdentifier=|runtime'
   lipo -archs "$app/Contents/MacOS/AIMonitor"
   ```

4. Confirm Developer ID Application, team 8TWJM99T9H, hardened runtime and both architectures. Replace the staged app in `dist/` with the exported bundle using `ditto`. Run `scripts/notarize.sh` with the existing Keychain profile. Preserve the signed bundle unchanged through submission and stapling.
5. Require Apple acceptance, a valid stapled ticket and Gatekeeper acceptance. Run `scripts/package-dmg.sh` with `uvx` and a local Developer ID Application identity for the outer disk image. Keep the inner app's Xcode signature intact. Require separate notarization, stapling, Gatekeeper and mounted-content checks for the DMG. Publish the DMG and its `.dmg.sha256` file to GitHub. Verify the downloaded DMG against the checksum before updating Srizon. Run the website tests before pushing and check the live download link.

If export or notarization fails, keep the current stable download live and report the exact failure. Never substitute a development-signed build for a stable download.

# Releasing WorkFlow

This is the canonical release procedure. WorkFlow is distributed outside the Mac App Store because global `Fn` monitoring and targeted paste require capabilities that do not fit its sandbox model.

WorkFlow has two release routes:

- **Self-signed (current).** Releases are signed with WorkFlow's own self-made certificate and are not notarized, so no paid Apple Developer Program membership is needed. People install with `brew install --cask picturesuo/tap/workflow`, or download the archive and use **Open Anyway** once per version.
- **Notarized (later).** Releases are signed with a Developer ID Application certificate and notarized by Apple, so they open without any warning. This needs the paid membership.

Never publish an ad hoc (`codesign --sign -`), unsigned, or Apple Development build, and never sign WorkFlow with another project's certificate. macOS ties Microphone, Accessibility, and Input Monitoring grants to the certificate that signed the app, so every release must be signed by the same one: an ad hoc or differently signed build makes everyone grant them again.

## Self-signed releases

### The release certificate

Self-signed releases are signed only with the `WorkFlow Local Development Code Signing` certificate. `Scripts/package-release.sh` pins its SHA-1 fingerprint and refuses any other certificate, including a new one made with the same name.

The certificate is valid until December 2036. Back up that certificate and its private key (Keychain Access → File → Export Items, as a password-protected `.p12`) somewhere outside this repository. If it is lost, the next release has to be signed with a new certificate, the pin in `Scripts/package-release.sh` has to change, and every user grants WorkFlow's permissions again. Never commit the exported certificate or its password.

### Build

Once **Build Check**, the full test command under the README's [Development](../README.md#development) section, has passed on the commit you release, package it:

```bash
WORKFLOW_RELEASE_MODE=self-signed ./Scripts/package-release.sh 0.6.0
```

macOS may ask once to let `codesign` use the certificate's key; choose **Allow**. The script builds Release, checks the app version, refuses coverage-instrumented builds and apps missing `LICENSE` or `NOTICE` in `Contents/Resources`, signs nested code with the hardened runtime, a secure timestamp, and the pinned certificate, confirms the signature names that certificate, and writes:

- `dist/WorkFlow-VERSION-macOS-arm64.zip`, the release archive.
- `dist/workflow.rb`, the Homebrew cask for that archive, generated from `Scripts/homebrew/workflow.rb.in`.

The `Self-signed package` job in the **Build Check** workflow runs the same script on a GitHub-hosted Mac when the workflow is started by hand. It signs with a throwaway certificate it makes for that run and pins with `WORKFLOW_SELF_SIGNED_CERTIFICATE_SHA1`; that variable is only for such check builds. Its archive is for testing and is never published.

### Test before publishing

Test the archive on macOS 26 in a user account or virtual machine that has never trusted the certificate. Install it through a local copy of the tap (`brew tap picturesuo/tap /path/to/homebrew-tap`, then `brew install --cask picturesuo/tap/workflow`), open WorkFlow, and check that the Microphone, Accessibility, and Input Monitoring prompts appear and a dictation records. Then run the second-Mac checks under [Build and notarize](#build-and-notarize).

### Publish

Write the release notes in `docs/releases/vVERSION.md`, saying that the build is self-signed and how to install it. Review them for private information, then publish the archive under the version tag that matches the app:

```bash
gh release create v0.6.0 dist/WorkFlow-0.6.0-macOS-arm64.zip --notes-file docs/releases/v0.6.0.md
```

Then copy `dist/workflow.rb` to `Casks/workflow.rb` in the [picturesuo/homebrew-tap](https://github.com/picturesuo/homebrew-tap) repository and push it. `brew upgrade` picks up the new version from there.

Then rebuild the launch site so its Download button links to the release instead of reading Coming soon (it also rebuilds daily):

```bash
gh workflow run pages.yml
```

### What people see

- **With Homebrew:** `brew install --cask picturesuo/tap/workflow`, then open WorkFlow from Applications. The cask removes the download mark macOS uses to block apps that Apple has not notarized, so no warning appears. `brew upgrade` installs later versions the same way, and earlier permission grants carry over.
- **Without Homebrew:** download the archive from the Releases page, unzip it, and move WorkFlow to Applications. Opening it shows a message that Apple could not verify it; choose **Done**. Then open System Settings → Privacy & Security, scroll to Security, choose **Open Anyway** next to WorkFlow, and confirm with your login password. This repeats for each new version; permission grants carry over.

### Switching to notarized releases

Once the paid membership exists, follow [Notarized releases](#notarized-releases). The archive name and the cask stay the same; its quarantine step can then be removed from `Scripts/homebrew/workflow.rb.in`, and the cask can be offered to the official Homebrew catalog. Shorten install step 2 in `site/index.html`, which says macOS can't verify WorkFlow, once that release is out. The switch changes the certificate, so the first notarized release's notes must say that everyone grants Microphone, Accessibility, and Input Monitoring once more, removing the old WorkFlow entry under Accessibility with the minus button first if the new one does not work.

## Notarized releases

### One-time maintainer setup

1. Install a Developer ID Application certificate in the login keychain.
2. Store App Store Connect credentials:

   ```bash
   xcrun notarytool store-credentials workflow-notary \
     --apple-id YOUR_APPLE_ID \
     --team-id YOUR_TEAM_ID
   ```

   Enter the app-specific password at the prompt. Never put that password, an exported certificate, or a provider API key in this repository.

### Build and notarize

Once **Build Check**, the full test command under the README's [Development](../README.md#development) section, has passed on the commit you release, package it:

```bash
WORKFLOW_SIGNING_IDENTITY='Developer ID Application: Your Name (TEAMID)' \
WORKFLOW_NOTARY_PROFILE=workflow-notary \
./Scripts/package-release.sh 0.6.0
```

The packaging script verifies the certificate type and app version, refuses a build whose bundle carries LLVM code-coverage instrumentation or lacks the `LICENSE` and `NOTICE` files, builds Release, enables hardened runtime, signs nested code, submits to Apple, staples the ticket, runs Gatekeeper assessment, and writes `dist/WorkFlow-VERSION-macOS-arm64.zip` and the `dist/workflow.rb` cask. The legacy `CHAT_SIGNING_IDENTITY` and `CHAT_NOTARY_PROFILE` aliases remain accepted only for migration during the 0.x series.

Test the archive on a second Mac. Verify first-run permissions, a short and a rapid back-to-back `Fn` dictation, Bedrock and local fallback, targeted paste, clipboard fallback, vocabulary, per-app rules, meeting recording, History, VoiceOver labels, and launch at login.

### GitHub Actions

The **Notarized Release** workflow runs manually or from a `v*` tag after the repository variable `ENABLE_NOTARIZED_RELEASES` is set to `true`. Without that variable, the notarized-binary job is safely skipped so source-only releases do not create a failing build. Once enabled, the job fails before building when a required secret is missing and publishes the binary only for a pushed tag.

Configure:

- `MACOS_SIGNING_IDENTITY`
- `MACOS_CERTIFICATE_P12_BASE64`
- `MACOS_CERTIFICATE_PASSWORD`
- `MACOS_KEYCHAIN_PASSWORD`
- `APPLE_ID`
- `APPLE_TEAM_ID`
- `APPLE_APP_PASSWORD`

The workflow imports the certificate into an ephemeral keychain and delegates packaging to the same fail-closed script used locally. Secrets are not copied into the app or artifact.

### Publish a notarized release

Write the release notes in `docs/releases/vVERSION.md`, review them for private information, then use the version tag that matches the app:

```bash
gh release create vVERSION dist/WorkFlow-VERSION-macOS-arm64.zip --notes-file docs/releases/vVERSION.md
```

After publication, confirm that [the latest-release page](https://github.com/picturesuo/WorkFlow/releases/latest) serves the notarized archive and that a clean Mac accepts it without bypassing Gatekeeper, then update the tap's cask as for a self-signed release.

## Launch site

The site in `site/`, the launch page and its guide pages, is plain HTML and CSS, published to GitHub Pages by `.github/workflows/pages.yml` whenever `site/` changes on `master`. `Scripts/build-site.sh` copies it and swaps in the blocks from `Scripts/site-blocks/`: once a release exists, the header and hero Download buttons, the Homebrew line and the download step; once the GitHub Sponsors page is public, the Sponsor button. The workflow passes the latest release's `-macOS-arm64.zip` address as a fourth argument, so Download starts the download in one click; without it the buttons open the latest release's page. Preview it with `Scripts/build-site.sh /tmp/workflow-site false false` (or `true true`) and any static file server. The maintainer's figures in the cost section are counts from WorkFlow's own History and a competitor's published price; update them by hand, with their date, when they change. Pages must use **GitHub Actions** as its source (Settings > Pages).

The site uses Avenir Next from the visitor's own system, falling back to Avenir and then the system font. Don't add the font file: Apple licenses it only for use on its own devices.

The public site is `https://workflow.picturesuo.com/`. GitHub Pages redirects `https://picturesuo.github.io/workflow/` there. If restoring the custom domain, first point the `workflow` CNAME at `picturesuo.github.io`, then set the domain under Settings > Pages and enforce HTTPS once the certificate is ready. If the domain changes, update both pages' canonical and Open Graph URLs, `site/sitemap.xml`, `site/robots.txt` and `Scripts/test_site.py` together.

When the README's `docs/main-window-listening.png` changes, remake `site/preview.png` from the full width of the sample render, cropping from the top to a 1200 by 630 aspect ratio and resizing to 1200 by 630 pixels. Keep all three sample dictations visible and check the image alt text on both pages.

For a new guide, copy the existing guide's canonical link, Open Graph tags and Twitter card into its head. Set its own title, summary and page URLs, add its canonical URL to `site/sitemap.xml` and the URL list in `Scripts/test_site.py`, then run `python3 -I Scripts/test_site.py` to check the built site.

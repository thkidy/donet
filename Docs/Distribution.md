# Build, verify and distribute Donet

Donet targets Apple Silicon and macOS 26+. The Swift package requires Swift 6.2 or newer, Apple's macOS SDK 26 or newer, and the system build tools. Use a Mac to run the commands below. There is no signing service, deploy token or automated publication in the repository.

## Check a fresh public tree

From the project root, choose an output path that does **not** exist:

```sh
python3 -B Scripts/prepare-github.py ../Donet-public
(cd ../Donet-public && shasum -a 256 -c donet-github-source.zip.sha256)
(cd ../Donet-public/Donet && shasum -a 256 -c ../SOURCE_MANIFEST.sha256)
```

The `Donet/` directory is the repository content: no existing Git history, git user settings, caches, builds, models or user data. Its source ZIP contains exactly those files (including dotfiles and executable scripts). The timestamp-normalized ZIP is repeatable with identical source bytes, execution modes and compressor. The adjacent manifest hashes each member. `Scripts/github-files.txt` explicitly enumerates the public snapshot; code and template additions must be reviewed and listed. An automated check for likely secrets is a precaution, not proof: manually review the files before publishing. Do not upload the entire development checkout or build/cache directory.

To run the same entry point used by GitHub Actions, execute `./Scripts/ci.sh`. It tests a **new public export** inside a temporary directory, not an installed copy or existing dist. To retain the freshly built ad-hoc DMG and its SHA-256, pass `--preview-output /absolute/new-directory`. Standard CI does not contact a model provider, exercise paid keys, download models, sign using an account, or upload artifacts; the six voluntary integration checks remain disabled. The workflow uses [GitHub's standard macos-26 arm64 runner](https://docs.github.com/en/actions/reference/runners/github-hosted-runners) with the [macOS 26 image tool inventory](https://github.com/actions/runner-images/blob/main/images/macos/macos-26-arm64-Readme.md). Hosted results are separate from local checks.

For a quicker local build, run `./Scripts/build.sh release`, then `./Scripts/dmg.sh`. Installed app entry point: `dist/Donet.app`. The app retains the historical bundle ID `app.aura.mac`. The build verifies an ad-hoc signature; packaging checks the mounted read-only image, explicit file list, notices, and checksum. `./Scripts/check-release-ui.sh` is a separate GUI walkthrough; run on an interactive Mac. Local signing, hashing or testing is **not** Developer ID distribution or Apple notarization. Do not disable Gatekeeper to install a preview.

## Maintainer: Developer ID binary distribution

Public source can ship under the repository's MIT licence without a signing certificate. A frictionless downloaded Mac binary is a separate deliverable:

1. Use a trusted Apple Silicon Mac with Xcode command-line tools including `notarytool`, a valid Developer ID Application certificate/private key in Keychain, and a previously configured notarytool Keychain profile. Review this source and the requested network submission first. Do not put certificates, passwords, signing keys or Apple API keys in the repo.
2. When ready to send the compiled app and disk image **to Apple**, explicitly run:

   ```sh
   ./Scripts/distribution.sh --submit-to-apple \
     'Developer ID Application: Your Team (TEAMID)' \
     'your-notary-keychain-profile' \
     "$HOME/Desktop/Donet-signed-release"
   ```

   The destination must be new. The script builds an isolated public snapshot; applies hardened runtime and timestamp to the app; checks the Developer ID requirement; submits the app archive, verifies Apple's accepted verdict and staples the ticket. It then packages the stapled app, signs, notarizes and staples the DMG, and performs Gatekeeper, signature, integrity and checksum checks. Failure stops distribution; no GitHub upload occurs. This account-dependent path must be exercised with real credentials by the maintainer.
3. Verify a quarantined download on a second clean Mac: copy to Applications, launch, check the onboarding and routes, microphone/speech permissions only on request, existing profile/Keychain continuity on upgrade. Do not describe the binary as verified/notarized until the above gates actually pass for **that exact hash**.
4. In the intended GitHub repository, review the staged public tree, create the release tag from the intended commit and open a draft release. Use the [preview notes](Release-0.2.0-preview.9.md) as a starting point. For a source-only release omit binaries; otherwise attach only the validated DMG and matching SHA-256. Verify filenames/checksums after download. Never attach weights, developer caches, local databases or API keys. Do not label an ad-hoc DMG as an install-ready public release.

Apple references: [Developer ID](https://developer.apple.com/developer-id/), [signing](https://developer.apple.com/documentation/xcode/creating-distribution-signed-code-for-the-mac), [notarization](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution).

# Contributing

## Local signing

Local builds and CI default to ad-hoc signing. On the release Mac, reuse the persistent identity so
recording permissions survive rebuilds, and check permission changes in this signed app:

```bash
BETTER_MEETING_SIGNING_IDENTITY="Better Meeting Release Signing" \
    ./scripts/build-app.sh
```

## Optional checks

These checks use real models and disposable local audio. Each one skips unless its variable is set:

```bash
BETTER_MEETING_MODEL_CHECK=prepare swift test --filter testModelPreparationAcrossColdLaunches
BETTER_MEETING_MODEL_CHECK=offline swift test --filter testModelPreparationAcrossColdLaunches
BETTER_MEETING_TRANSCRIPTION_CHECK=/path/to/mixed.wav swift test --filter testRealMultilingualRecording
BETTER_MEETING_MODEL_SWITCH_CHECK=/path/to/pricing.wav swift test --filter testActualModelSwitching
BETTER_MEETING_SPEAKER_CHECK=/path/to/speech.wav swift test --filter testRealSpeakerDetection
BETTER_MEETING_OWN_VOICE_CHECK=/path/to/disposable-meeting swift test --filter testRealOwnVoiceLabel
BETTER_MEETING_ENGINE_CHECK=/path/to/meeting.wav swift test --filter testCompareEnginesOnRealAudio
```

The engine check needs `/path/to/meeting.wav.expected.json`: a list of
`{"start": 0, "end": 5, "phrases": ["план запуску"]}` windows in seconds. An empty
`phrases` list marks silence. Keep silent windows away from speech boundaries,
because segment times can cross them.

Set `BETTER_MEETING_ENGINE_CHECK_HINTS` to exercise the same vocabulary
field as the app. The report gives each line's start and end in seconds.
Use a disposable two-track MOV with both tracks enabled
to check overlapping speech. Include phrases unique to each track in the
reference. A check for a shared word alone can pass with one voice missing.
See the [local accuracy comparison](docs/transcription-accuracy.md) for
the reference audio and word error calculation.

## Publish a release

This repository is also the `kremnyi/better-meeting` Homebrew tap.
`Casks/better-meeting.rb` points to a versioned GitHub release. Releases use the
**Better Meeting Release Signing** self-signed identity in the maintainer's
login Keychain. `package-release.sh` pins its public
certificate fingerprint and fails if the private key is unavailable; it never
falls back to ad-hoc signing.

Keep an encrypted backup of this identity using Keychain Access, outside the
repository. Recreating the certificate changes the app's identity and requires
users to grant permissions again. Do not commit or upload the private key.

Sparkle uses a separate Ed25519 key under the Keychain account
`com.kremnyi.bettermeeting`. `SUPublicEDKey` in `App/Info.plist` contains its public
key. Keep the existing private key backed up securely; never commit or upload it.
The app-signing certificate and Sparkle key serve different purposes and both are
required to publish. Run Sparkle's `generate_keys --account com.kremnyi.bettermeeting`
to inspect the public key; do not replace the existing key when setting up releases.

### Live validation before stable

Complete [the live release-validation checklist](docs/release-validation.md) on a
signed candidate before promoting a beta to stable. The release script runs
automated checks only; it does not complete or waive that checklist.

### Release script

`scripts/release.sh` runs the whole release, for stable and beta versions alike:

```bash
scripts/release.sh stable 0.4.0 --notes path/to/notes.md
```

```bash
scripts/release.sh beta 0.4.1b1 --notes path/to/notes.md
```

Before it changes anything, the script checks that:

- the version has the right form: `0.4.0` for stable, `0.4.1b1` for beta;
- you are on an up-to-date `main` with no uncommitted tracked changes and no untracked files (ignored files are permitted);
- neither the tag nor the release already exists;
- `gh` is signed in, and you are on an Apple silicon Mac;
- the notes file mentions self-signing;
- for a beta, the current stable ZIP is in `dist/`.

It lists every problem at once. Add `--dry-run` to run only these checks and print the plan.

Then it follows the steps below:

1. Sets the version and the next `CFBundleVersion` in `App/Info.plist`.
2. Runs `swift test` and `package-release.sh`.
3. Checks the feed items and the archive signature against `SUPublicEDKey` without reading a private key. It also checks that every other download in the feed is reachable, so that a stable ZIP left in `dist/` by a release that stopped before publishing cannot reach the feed. Then it updates and checks the casks: `Casks/better-meeting@beta.rb` for every release, and `Casks/better-meeting.rb` for a stable release.
4. Commits, then asks `Publish v<version> to GitHub and push main? [y/N]`. Pass `--yes` to skip the question.
5. Pushes the tag.
6. Publishes the GitHub release, marked as a pre-release for betas, and checks the download.
7. Pushes `main` and checks that the public feed lists the new version.
8. Runs `brew fetch` for each updated cask. `brew fetch` loads only trusted casks, so trust both once on the release Mac with `brew trust --cask kremnyi/better-meeting/better-meeting kremnyi/better-meeting/better-meeting@beta`.
9. Prints the result of **Build and check**, the CI workflow, for each run of the release commit, and the command that reads it again. The script does not wait for CI on a stable or a beta release, because GitHub is sometimes without a macOS runner for a long time; the local `swift test` and packaging are the release checks. The exit code does not depend on CI. If GitHub cancelled a run because no runner took the job, run it again with `gh run rerun <run id> --failed`. Use the run of the tag: a rerun of the run of `main` can cancel the run of a newer commit.

If a step fails, the script names the step and what state it left:

- **Before the commit:** it prints the command that discards the version bump.
- **After the commit but before the tag is pushed:** it prints the command that undoes the local commit.
- **After the tag is pushed but before the GitHub release is published** (for example, CI failed on the tag): it prints the commands that delete the tag, undo the local commit, and remove the ZIP.
- **After the GitHub release is published:** the release is public. Finish the remaining steps below by hand, and never replace a published archive.

Write the release notes to a file first. Keep the Installing section about self-signing and first-launch approval from earlier releases.

### Manual steps

The script performs these steps; use them to finish a release it could not complete.

1. Update `CFBundleShortVersionString` and increment `CFBundleVersion` in `App/Info.plist`.
2. Run `swift test`, then `./scripts/package-release.sh`. This creates a
   self-signed ZIP and `.sha256` file in `dist/`, then signs the archive for
   Sparkle and generates `appcast.xml`. A version with a `b<number>` suffix gets
   the beta channel. The feed contains the latest full update;
   no delta archives or separate hosting are needed. After the feed check passes,
   the script prunes `dist/`: it keeps the new version, the versions listed in
   `appcast.xml` (for crash symbolication), and all stable ZIPs, and deletes
   older dSYMs, beta ZIPs and feed leftovers. Release notes are never deleted.
3. Set `version` and `sha256` in `Casks/better-meeting@beta.rb`, and for a stable
   release also in `Casks/better-meeting.rb`, to match that archive. Run `ruby -c`
   on each changed cask and commit the version, casks, and feed together.
4. Tag that commit as `v<version>` and push the tag. For a stable release, wait
   for GitHub Actions to pass the tests and app-bundle build. Do not wait for a
   beta.
5. Publish the matching GitHub release with the ZIP and checksum from step 2,
   then push the commit to `main`. The download must be available before the
   updated cask and Sparkle feed reach users.
6. Run `brew update`, then
   `brew fetch --cask` for each changed cask (`kremnyi/better-meeting/better-meeting`,
   `kremnyi/better-meeting/better-meeting@beta`) to verify the public
   download and its checksum. Check that the public `appcast.xml` points to the
   same archive. When changing the updater or signing, also test installation
   between two signed bundles and rejection of a modified archive.

Keep the old repository name `kremnyi/better-meeting` unused. Older app versions
use its update-feed URL, which redirects to this repository.

Keep the exact archive used for the checksum and Sparkle signature; rebuilding
can change it. Never replace a published version's archive. Publish a new version
instead. `auto_updates true` in the cask identifies the built-in updater.

Release notes must explain self-signing and first-launch approval. Keep checksum
verification and platform requirements in the cask. Install hooks must not disable
security checks or remove meetings.

## Publish a beta

Beta builds share the archive, signing identity, and feed with stable releases.
The feed item carries `sparkle:channel beta`, which hides it from everyone who has
not enabled **Options → App & updates → Include beta releases**. The same feed
keeps the current stable item, so stable users only ever see stable releases.

Opted-in users receive beta cuts through Sparkle like any other update.

Publish betas with `scripts/release.sh beta <version> --notes <file>` (see
[Release script](#release-script)). Use a `b<number>` suffix on the upcoming version
(for example `0.3.42b1`). Keep `Casks/better-meeting.rb` on the stable release;
`Casks/better-meeting@beta.rb` follows each beta and the stable release that ends the series. The
stable release that ends the series needs a higher `CFBundleVersion` than every beta
in it, so beta users move on to it. The feed pairs the beta with the current stable
archive from `dist/` or `.build/sparkle-release/`; packaging stops when that ZIP is missing.

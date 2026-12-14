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

Use the existing **Better Meeting Release Signing** identity in the release Mac's
login Keychain. Replacing it resets users' recording permissions. Sparkle uses
a separate Ed25519 key under account `com.kremnyi.bettermeeting`. Keep encrypted
backups of both outside the repository. Never print, upload, commit or replace
either private key. Keep the release certificate pin and Sparkle public key.
Do not use ad-hoc signing for a release.

Before promoting a beta to stable, complete [live validation](docs/release-validation.md)
on the signed candidate. The script cannot verify this step. Disclose outstanding
beta checks in the notes. Include the Installing section about self-signing and
first-launch approval.

Trust the two casks once on the release Mac.

```bash
brew trust --cask kremnyi/better-meeting/better-meeting kremnyi/better-meeting/better-meeting@beta
```

Choose one command. Use `--dry-run` to see the checks and plan first. Without
that flag the script makes a local commit before asking to publish. Use `--yes`
only with prior authorization.

```bash
scripts/release.sh stable 0.4.0 --notes path/to/notes.md
scripts/release.sh beta 0.4.1b1 --notes path/to/notes.md
```

The script reports CI status without waiting. For a missed runner, rerun the tag
job with `gh run rerun <run-id> --failed`. Rerunning main can cancel newer work.

### Interrupted release

Before publication, follow the script's recovery commands for the failed step.
After publication, never rebuild or replace the archive. Keep the exact ZIP that
was signed and checksummed. Publish a new version for corrections.

For a manual release, run `swift test` and `./scripts/package-release.sh` after
setting the version and incrementing the build. Keep the published stable ZIP
available for a beta. Commit the plist, feed and matching cask checksums together.
Push the version tag. For a manual stable release, wait for the test and bundle
jobs to pass. Publish the ZIP and checksum before pushing main. Mark betas as
pre-releases.

After publication, resume at the first incomplete step. Verify the download,
push main, check the public feed against the archive, then run `brew update`
and `brew fetch --cask` for each changed cask. Test a signed upgrade and rejection
of a modified copy when the updater or signing changes.

Keep `kremnyi/better-meeting` unused. Older clients rely on its feed redirect.

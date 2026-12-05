---
name: verify-processing-queue
description: Check a change to the transcription queue (JobSchedule, ProcessingQueue job order, cancel, batch, Retry options, or Wait and quit) against the queue model check and the past bugs it must catch. Use before committing any change to those files.
---

# Verify the processing queue

## What is verified

`QueueModelCheckTests` explores every order of these events on the real `JobSchedule`: a recording is queued (up to 2), a batch of 1 to 3 recordings starts, a capture starts and stops, the user cancels (up to 2 times), the running job ends with or without saving its work, and the user picks Wait and quit or Finish and quit. In every reachable state (more than 10,000) it checks that:

- no job waits while no job runs;
- a job ends cancelled only if the user cancelled that job;
- only batch items are dropped, and only after an earlier item failed or was cancelled;
- jobs start in the order they were queued;
- the batch report counts the batch and its saved items;
- Wait and quit quits only when nothing runs, waits or records, never after a failure or a cancelled batch, and always once everything saved.

The harm when one breaks: a recording is never transcribed, a cancel stops the wrong meeting, or the app quits with work unsaved or stays open after it saved everything.

## What is not verified

A cancel cannot outlive its job: `JobSchedule` keeps the cancel flag inside the running job. The model treats each job as one step that saves its work or not. It does not check transcription itself, the progress text, `finishRecording`'s file handling, or real Swift task scheduling. `TranscriptionQueueTests` checks those against the real `ProcessingQueue`.

## Coverage

- `Sources/BetterMeetingApp/JobSchedule.swift`: all of it.
- `Sources/BetterMeetingApp/ProcessingQueue.swift`: `startIfIdle`, `runQueue(from:)`, `jobEnded`, `cancel`, `retryOptions(for:)`.
- `AppModel.completeTermination` and `AppModel.terminationReply` (Wait and quit).

Last confirmed against the code at commit 18e0f2b. Move this commit forward only after you confirm that `World` in `QueueModelCheckTests` still drives `JobSchedule` the way `ProcessingQueue` does.

## Run it

```bash
swift test --filter QueueModelCheckTests
scripts/check-past-bugs.sh
```

The first takes about a second. The second reapplies each patch in `scripts/past-bugs` and checks that every test on its `# expect:` line fails on an assertion. CI runs both.

## Read a failure

A model check failure names the broken promise, the jobs that started, and how each ended. Replay that order of events by hand on `JobSchedule`.

- If the order cannot happen in the app, the model is wrong: fix `World.successors()` to match `ProcessingQueue` or `AppModel`, and say why in the commit.
- If it can happen, the code is wrong. Do not weaken `violations()` to make it pass.

If `check-past-bugs.sh` says a patch no longer applies, rewrite the patch so it replays the same bug in the current code. If it says a test passes on a past bug, that test stopped guarding the bug: fix the test, not the patch.

## Change the queue on purpose

Change `JobSchedule` first, then `World` so it drives the new rule the way `ProcessingQueue` does, then `violations()` only if the promise itself changed. Add a patch to `scripts/past-bugs` for every new queue bug you fix.

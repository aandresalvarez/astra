# Files Shelf Responsiveness

Use the development channel for validation. Do not point a feature build at the
production workspace store.

## Root cause and ownership

The Files shelf used to animate its docked width. Because the shelf and task
transcript share an `HStack`, that animation interpolated the transcript width
for every frame. Long conversations then repeatedly reflowed visible Markdown
and selectable text on the main actor. On the production reproduction task
with 270 conversation items, shelf chrome took 1.3–3.5 seconds even though the
78-node filesystem scan took only 28–150 ms. Closing the shelf had the same
0.9–2.8 second symptom, confirming that scanning was not the primary cause.

An open conversation now keeps its whole width when a panel opens or closes, and
reads the free part itself, so its transcript is not laid out again. Index and
preview work remain cancellable and derived from the filesystem source of truth.

The filesystem remains the durable source of truth. The file tree:

1. reads the workspace and the open task separately;
2. presents a bounded derived snapshot cache of the workspace, then always
   refreshes it;
3. pre-normalizes the searchable text of its nodes;
4. prepares searches and file previews off the main actor;
5. applies only immutable snapshots on the main actor;
6. checks that a read or a search is still the newest before it publishes it; and
7. cancels index and preview work when it leaves the screen.

The cache is intentionally stale-while-refresh. It must never be treated as a
second owner of workspace contents.

## Measurements

The Logs window and diagnostic bundle expose these privacy-safe Performance
events. They contain counts, buckets, and scope; they never contain file paths,
names, or content.

```text
event=files_shelf_index_scan
event=files_shelf_preview_load
event=screen_transition_to_view_ready destination=task_chat
```

`files_shelf_index_scan` is the time to read the folders of the workspace again.
Its `reason` tells the first read of a tree from a refresh.

The generic transition event additionally records `state_commit_ms`,
`state_to_view_ready_ms`, `max_main_actor_probe_gap_ms`, and
`main_actor_hitch_count`. These fields distinguish state mutation from a
main-actor layout/render stall; they do not claim to measure a GPU-presented
frame.

Warnings currently begin at 750 ms for a preview and 1,000 ms for an index scan.
These are diagnostic thresholds, not product
SLOs. Establish p50/p95 baselines on representative workspaces before choosing
an SLO.

## Reproduction matrix

Run each case at least three times on the same Mac and build.

| Case | Expected evidence |
| --- | --- |
| Large workspace, a task with few files | the files of the task do not wait for the workspace |
| Large workspace | bounded scan, with `truncated=true` at 5,000 nodes |
| Reopen an unchanged workspace | the rows of the earlier read at once, then the refresh |
| Refresh after files changed | the new snapshot replaces the cached rows |
| Search a tree of 5,000 nodes | no main-actor stall while filtering |
| Select a slow preview then a fast file | latest selection wins; stale preview is discarded |
| Open/close on a 250+ item conversation | no width animation; transition p95 stays below 1 s |

For a slow trace, correlate the Files events with SwiftUI, Time Profiler,
Hangs/Hitches, and the `os_signposts` track in Instruments.

## Automated checks

```bash
swift test --filter 'FilesShelfResponsivenessTelemetryTests|WorkspaceFilesTree|ShelfMarkdownAsyncLoadingTests|WorkspaceFileIndexStoreTests'
RUN_UI_STRESS=1 swift test --filter UIStressFilesShelfTests
swift test --filter ArchitectureFitnessTests
swift test
./script/build_and_run.sh --verify
git diff --check
```

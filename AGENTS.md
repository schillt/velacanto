# VelaCanto agent instructions

## Current authority and starting point

Current owner instructions, live issue contracts and their latest relevant comments
govern the work. Active development is **0.8.0**, tracked in
[milestone 8](https://github.com/schillt/velacanto/milestone/8). The **0.7.0**
engineering round is closed. Read the
[current handoff](docs/0.7.0-agent-handoff.md), the nested native guide and
[playback protection](docs/playback-protection.md) before changing shared behavior.
Older release plans, build records and worker reservations are historical evidence,
not active assignments. Do not resume an old worker or release checklist by default.

The [0.8 source checkpoint](https://github.com/schillt/velacanto/commit/6bfc7b8291c2edd9fc56b6ab872694290dd7925a)
covers local build 569. All ten issues in milestone 8 were accepted and closed
at that checkpoint. #243 was opened afterward for direct album and artist
downloads. Check current membership before acting. The owner
requested a Mac and iPhone UI review before TestFlight and has held distribution.
Keep #24, #209 and #236 follow-ups in 0.9, including offline listening and
seeking after a device restart. Leave local library entry points hidden until
after 1.0. Keep demo/server work #9 at 1.0 and animated artwork #231 after 1.0.
Preserve the working implementations when a physical check is deferred.

The owner requests a continuously updated local timestamped reporting dashboard.
The workspace sibling `release-dashboard/` contains its update helper and README;
update it at meaningful work/check/blocker/review transitions alongside GitHub.
It is local reporting, not acceptance or publication. Keep private evidence out.

The maintained app is `NativeFoundation/VelacantoFoundation.xcodeproj`, scheme
`VelacantoFoundation`, using Xcode 27. Product spelling is **VelaCanto**. Preserve
target, bundle, Keychain and storage identities. Canonical distribution naming is
VelaCanto; local validation may use VelaCanto Alpha. Publisher documentation uses
**NovoLuxor**, `support@novoluxor.dev`, United States; privacy and terms remain drafts.

At startup, verify live `alpha`, the checkout/branch/full SHA and dirty state. Keep
installed runtime, published source and Apple distribution identities separate.
Use a clean non-synchronized local checkout or isolated worktree for the selected
issue. Do not develop inside iCloud folders. At closeout, inspect committed, staged,
unstaged, untracked and ignored content; integrate useful work, retain only necessary
unique evidence, discard superseded material and remove obsolete checkouts under
the owner's cleanup authority. Leave retained development checkouts clean. Do not
carry dirty or redundant checkouts between rounds; protect unreviewed work during
active development until its disposition is known.

## Owner-approved hosted simulator exception — 2026-11-12

Owner direction on 2026-11-12: all local VelaCanto iOS testing and reviews use
one dedicated iPhone Duo simulator, named `VelaCanto Duo Test Sim`. Verify its
unique identity, device type and availability before each run; preserve other
simulators and data. The former `Velacanto Test Sim` selection is superseded.
For the GitHub-hosted `xcode-27` quality job only, the existing workflow may
use its uniquely selected available iOS 27.0 iPhone Air. This is a scoped hosted
exception, not permission to use another project's local simulator. A prior quality
job's metadata identified the GitHub Actions runner group and `xcode-27` label;
GitHub documents that label as a hosted image. Verify the actual runner and
destination for the exact authorized run; CI environment variables alone do not
establish ownership. No hosted run is authorized by this documentation.

## Scope and efficient execution

Through the v1 release, prioritize architecture stability and maintainability,
including reliability and bounded ownership cleanup. Measured performance and
UI/UX improvements are a close second: faster loading, smoother animations and
transitions, and clear, actionable errors and status. Give new features lower
priority until v1. Preserve accepted behavior, existing safeguards and issue
acceptance; reprioritization does not silently close, defer or remove milestone
items. Continue authorized active investigations and raise material scope decisions
with the owner.

Read the selected issue before editing. Execute clear requests without a separate
planning exchange for every small refinement. Batch related visual changes into
one reviewable candidate with a short platform-specific checklist. Separate product
preferences from functional regressions. Ask the owner only for a material decision,
missing authority or interaction evidence that cannot be obtained independently.

Choose a complete issue deliverable and its acceptance exit criteria before
starting a slice; continue toward the whole authorized contract, including review
and required evidence, instead of treating a narrow passing test as completion.
Timebox repeated validation: after two unsuccessful iterations on the same symptom,
preserve the evidence, reassess the hypothesis and change approach before further
repetition. Collect bounded reproduction, screenshots, crash or lifecycle evidence
where relevant; do not assume a platform, network or scheduling cause. Prove the
smallest supported public-API path before promising parity with Apple's own apps.

Run appropriate focused and integrated gates on the exact candidate. Once they pass,
do not repeat them without a changed path, failure, new evidence or unresolved
concern. Escalate a material missing decision or authority with a concrete,
reviewable recommendation, while continuing independent authorized work. Report
closed and owner-accepted issues separately from partial implementation, evidence
and outstanding release gates; do not invent weighted progress percentages. Close
a completed issue only after its required acceptance and actual owner approval;
record any separate owner-directed disposition explicitly. Preserve safety, issue
ownership and exact-source release requirements.

## Lessons from 0.8 reviews

- Give the owner the installed build, affected platform, shortest reproduction
  and expected result. Ask only for evidence still missing. Carry approvals
  forward at their stated scope. Keep a one-off report with its conditions
  and investigate further if it recurs or the code points to a defect.
- For a visual pass, compare the same state and content at normal and narrow
  widths. Check navigation, empty and loaded states, typography, contrast,
  focus, hit targets and text truncation. Preserve platform conventions.
  Keep captures private and record the build for each platform.
- For scrolling, check slow drags and flicks in both directions, the return
  to the top and page boundaries. Keep row geometry and identity stable.
  Separate pagination and artwork prefetch from full-page refresh. Defer
  disruptive updates during a gesture and preserve the visible anchor.
- Measure a cold start separately from a warm skip. Compare a new queue with
  an existing queue, Play with Shuffle, and Up Next open with it closed.
  Separate request, player readiness and first progress timings. Give
  playback priority over prefetch and optional work. A hidden spinner or
  moving playhead alone cannot establish faster or audible playback.
- For downloads, record source format, chosen destination, delivery format
  and effective storage. Check first tap, retry, removal, Download Again,
  relaunch and offline seeking separately. Verify retained siblings. Settings
  can lag or label audio as video. Cross-check the app and system package
  before retrying. Keep fixes independent of track, album and account IDs.

## Low-priority implementation follow-ups

These are accepted compromises in the 569 snapshot. Revisit when changing
the owning path or when new evidence warrants it. Preserve the regression
cases and document the replacement before retiring a workaround.

- [AirPlay slider](NativeFoundation/Sources/FoundationSystemVolumeView.swift)
  — `holdFrame` masks a stale thumb with a snapshot. `refresh` remounts
  the native control after 250 ms and allows 320 ms to settle, with an
  850 ms expiry. This can still flash. Prefer a supported route or control
  lifecycle signal when it proves reliable. Verify grouped speakers before
  and during playback, repeated pause/resume, touch and route changes.
  Never write a volume to correct the display.
- [Download artwork](NativeFoundation/Sources/FoundationDownloads.swift)
  — `originalStorageRequest` checks for an already scheduled cover up to
  12 times at 50 ms intervals. Replace polling with a bounded, cancellable
  completion signal for that cover if the artwork pipeline changes. Keep
  audio independent of missing art and avoid duplicate fetches. Test fast,
  late, absent and cancelled artwork with the native storage entry.
- [Mac list restoration](NativeFoundation/Sources/FoundationLibraryIndexView.swift)
  — `FoundationMacIndexScrollProbe.attemptCorrection` compensates for a
  lazy List changing height during restoration with up to two extra passes.
  Prefer a stable native anchor when available. Prove near and distant
  positions across source changes, resize and fresh user scrolling before
  removing the bounded correction. Never run it on ordinary scrolling.

## Owner-directed keyboard scope through v1

The owner explicitly defers general keyboard navigation/focus enhancements post-v1
under [#226](https://github.com/schillt/velacanto/issues/226), assigned to Post-1.0
Backlog, unless Apple requires a specific repair for release. Preserve existing
standard shortcuts, native text entry and accepted #225 shelf keyboard scrolling;
do not remove working controls. This does not defer VoiceOver/touch, Dynamic Type,
other accessibility, or unrelated functional input requirements. Existing #22,
#137, #168 and release contracts carry this explicit exception; deferral is not a
pass. Before release, check current Apple requirements on the exact candidate and
bring any specifically mandatory fix into the active milestone. The current HIG
recommendation for Full Keyboard Access is not by itself proof of a blanket App
Review requirement. Do not start general keyboard expansion before v1 solely to
satisfy superseded historical checklists.

## Engineering standards through v1

Treat correctness, data preservation and understandable ownership as release
requirements. The owner accepted the scoped local #219 reauthentication repair
and #203 account-lifetime work with their recorded evidence and limitations.
Preserve those changes and do not restart or reopen accepted work without new
evidence. Scoped #30 Keychain, token-rejection and sign-out checks are accepted closed;
stopped server administration and #25 privacy are not claimed remediated. Preserve
accepted #201 bounded test reliability. The owner deferred
unfinished playback-URL privacy #25 to 0.9.0 on 2026-11-12; preserve its
operational redaction and retention guidance. Measure performance and improve
accessibility on affected flows, with new features sequenced behind correctness.
A code-review score does not substitute for release acceptance.

Before changing a path, identify its owner, affected invariants, failure outcome
and smallest meaningful verification. Prefer cohesive functions and concrete,
narrow boundaries over shared mutable state, duplicated lifecycle wiring or a new
generic framework. Refactor around a demonstrated responsibility or change risk;
file length, naming style or a preferred architecture alone does not justify a
rewrite. Keep unrelated cleanup out of the candidate.

For authentication, replacement and deletion, separate preparation from the point
at which ownership or durable state changes. Preserve current data while an
operation is pending, fails or is cancelled; destructive cleanup needs the
applicable authenticated scope and user intent. Preserve successful sign-out's
explicit cleanup contract and pending-upgrade quarantine. Validate identity before
irreversible work, not only after an await. Return structured partial outcomes
where callers need them; never convert incomplete cleanup into reported success.

Give tasks, subscriptions, permits, continuations, files and playback leases an
explicit lifetime owner. Define cancellation and retirement ordering, reject stale
results, and drain or release held work where the contract requires completion.
Cancelling a task is not proof its resources have retired. Keep sharing and
cancellation scoped so one consumer cannot cancel another consumer's valid work.
Bound input size, parsing, queued demand, concurrency and retained storage; test
relevant limits and failure paths without weakening playback protection.

Keep potentially expensive I/O, encoding, decoding and catalog projection out of
UI-critical execution where evidence justifies it. An async function or Task does
not itself move work off the main actor. Measure the actual path before choosing
an optimization; preserve serialization, write ordering, durability, account scope
and cancellation when changing execution context. Do not replace a measured cost
with speculative caching, retries, polling or background infrastructure.

Use deterministic event/condition acknowledgements with elapsed-time deadlines in
async tests. A yield count is not a time bound. Release held operations on success,
failure, timeout and cancellation; preserve strict assertions and original failed
evidence. For a critical regression, verify that its test is included in the
applicable scheme and quality entry point, not just present in the source tree.
Keep compiler and formatting checks strict; do not grow a debt baseline, suppress
warnings, skip a failure or lengthen all deadlines to obtain a pass. Repair the
owned findings or record an explicit owner disposition for unrelated blockers.

For each changed behavior, run proportionate focused checks and applicable
integration/package checks on the exact candidate. Report source observations,
synthetic tests, measured runtime results and physical acceptance separately.
Performance evidence names the artifact/configuration, workload and comparable
before/after result; absence of a measurement is not proof of speed or a diagnosed
cause. Review user-visible errors for an honest state and useful next action,
without exposing implementation details or private data. Carry these standards
into each milestone through v1 using existing issues before creating duplicates.

## Project coordination and issue ownership

The GitHub Project board is the source of truth for development tracking across
turns. At the start of work, read the live board and the selected issue, including
its latest comments. Reconcile status with actual work: queued work is Todo,
active implementation or investigation is In Progress, review-ready work with
supporting evidence is Ready for Review, and Done requires actual acceptance and
owner approval or explicit disposition. Planning alone is not active implementation.
Do not silently close an issue, mark unverified work complete or move unrelated
items just to clear a board. Owner direction and live issue contracts continue to
govern scope and acceptance.

Every feature, bug fix or issue being worked on has a named implementation-owner
subagent. The main agent acts as coordinator: assign issue scope and file ownership,
manage dependencies, integrate and audit the resulting work, coordinate validation,
update the board and issue comments, report to the owner and request feedback on
material choices or acceptance. Do not have the coordinator replace the implementation
owner. Reuse existing Implementation, Acceptance and Auditor assignments when present;
use bounded parallel workers only for independent scope, keep integration serial and
avoid unnecessary review passes. If a required subagent is unavailable, report that
limitation rather than silently bypassing this ownership model. One coordinator
controls the serialized Xcode, simulator and physical-device lane; delegated execution
must not overlap it. No historical worker reservation carries into a new round.

When work is ready for owner review, present a concrete candidate with its scope,
source identity, checks, remaining gaps and any requested acceptance; distinguish
implementation completion from owner approval. Move the issue to Ready for Review
and keep it open while approval is pending. The owner can approve it or return it for
revision: move it back to In Progress, route feedback to its implementation owner,
coordinate the revision and proportionate revalidation, update tracking, and present
the revised candidate again. Do not infer approval or publication permission from
elapsed time, passing tests, or board status.

For each active issue, the coordinator keeps the Project item current and posts a
sanitized issue comment when work starts, at meaningful progress or handoff points,
and when it completes, pauses or is blocked. If new feature or bug work lacks an
issue, create or identify its issue and add it to the Project before tracking progress.
Comments state the assigned scope, local candidate or published SHA where applicable,
actual checks and platform, limitations, blockers and next action; distinguish local
work from published source and unperformed acceptance. Read back remote writes. Keep
credentials, private server/media/account/device information, raw logs, signed
artifacts and private evidence out of the public Project and comments. If GitHub or
Project access prevents an update, report the precise gap and reconcile it when
access is restored. Use the GitHub Project's status update function for concise,
sanitized project-level summaries at meaningful milestones, blockers, decisions,
review handoffs and revisions; do not substitute these for issue comments or post
routine unchanged updates. Describe progress, next actions and owner decisions needed,
including the status and limits of acceptance. Read back updates and use the actual
available status options. Status and tracking updates are authorized; they do not
authorize source publication, release promotion, distribution or device resets.

For v0.8, batch edits by issue. Validate the completed behavior with focused
simulator checks or native Mac checks as appropriate, then use owner testing
and approval to accept the issue. Do not rerun validation for each edit.
Record the result on the issue and close it when its scope is met and accepted.
Group integrated build and package checks at candidate handoff and release. Reuse scoped acceptance unless a changed path or new
regression warrants another check. Preserve assertions and deadlines; no arbitrary
sleeps, skipped failures or privacy weakening to make tests pass. Poll the same
live process handle; a timeout is not completion. Report actual platform/count/scope;
an owner pass with an unspecified platform stays unspecified. Device installation,
audible playback, accessibility, server behavior and distribution are distinct.

## Shared VelaCanto simulator

Use exactly one dedicated iPhone Duo simulator for local VelaCanto iOS testing
and reviews, named `VelaCanto Duo Test Sim`; the hosted-only exception above is
separate. The coordinator owns the serialized simulator/device lane and verifies
the unique available name, iPhone Duo device type and current UUID in the live
inventory before each run; never assume a saved simulator ID. Reuse it for all VelaCanto fixtures and tests;
do not create parallel or task-specific simulators. If the named simulator is absent,
unavailable or ambiguous, report the gap and resolve it before simulator testing.
Do not alter or remove simulators belonging to other projects. Remove temporary test
trust installed by a VelaCanto fixture after that fixture finishes; if removal cannot
be verified, report it. Do not modify host trust to work around simulator setup.

## Physical review destination — owner direction, 2026-11-30

The owner directs current physical local review to the available **iPhone 17 Pro**,
superseding the prior 13 mini destination for this 0.8 round. Verify its unique
live identity, package/profile compatibility and retained app data before updates.
The dedicated Duo-only simulator rule remains in force. This direction authorizes
local review; publication, TestFlight, server administration and resets stay separate.

## Additional physical test device — owner direction, 2026-12-01

The owner also offers the now-available **iPhone 13 mini** for autonomous physical
checks. Use the iPhone 17 Pro for owner AirPlay review. Verify the
13 mini's unique live identity and signing compatibility; preserve its installed
app and data, using isolated synthetic test identities where appropriate. The
single dedicated Duo simulator and coordinator-controlled native lane still apply.
Existing explicit physical-pressure authorization guards remain in force.

## Regular local owner review

The owner directs regular local Mac and iPhone review builds during development,
so they can try meaningful increments and approve them or request revisions while
other independent work continues. At each review handoff, freeze or otherwise
identify the exact source snapshot and any uncommitted changes, configuration,
version/build, artifact and destination. Run proportionate affected build, test and
safety checks before presenting or installing it; report actual results and open
risks. A build, install or elapsed time is not owner acceptance.

The coordinator schedules all build, simulator and physical-device activity through
the single native lane. Preserve real account, Keychain, downloads, queue and other
app data. The owner permits routine in-place review updates on the Mac and
dedicated iPhone 17 Pro without repeated prompts. Use the Mac for checks
without reserving time windows. If the owner interrupts, pause and coordinate
resumption. Respect explicit holds. Device resets, deleting user data and
repeating one-use tests require their own authority. Verify destination and existing app identity before an
update, and do not claim a data-preserving update without evidence. If the intended
device or safe update path is unavailable, report the gap and use available safe
checks; do not present a different platform as equivalent. Keep the reviewed snapshot
and artifact identifiable while owners examine them. Independent subagent work may
continue without changing that snapshot; route feedback to the issue owner and
revalidate changes before the next review.

Local review, installation and owner feedback do not authorize publishing source,
release promotion, cloud builds or distribution. Keep review artifacts and private
evidence on non-synchronized local disk and update issue/Project tracking with a
sanitized summary and actual platform outcomes.

## Mandatory pre-release milestone disposition gate

Before any release, release promotion, tag, GitHub release or prerelease, or
app distribution, inspect the live release milestone and every page of its
issues. Every issue must have one of these recorded dispositions:

- Completed against its acceptance criteria, owner accepted, and closed as
  completed with evidence.
- Explicitly deferred to a specific later milestone, removed from the current
  milestone, and updated consistently in active Project tracking.
- Explicitly discarded with a recorded reason, closed as not planned or an
  equivalent state, and removed from the current milestone and active Project
  or roadmap tracking, while preserving its historical issue record.

Unresolved, newly opened or reopened issues block the action. Do not mark work
complete, defer or discard it merely to bypass this gate. Record the milestone,
dispositions, evidence, verification time and unresolved count, and recheck
actual membership immediately before each release or distribution action.
An unavailable Project readback or missing acceptance is not a passed gate;
earlier tests, source publication or TestFlight activity do not replace it.

## Released milestones must have no open work

After a release, its milestone must contain zero open work issues. Audit every
page of actual issue and pull-request membership, including already closed older
milestones; summary counts alone are not sufficient. Complete and close an item
only with its required evidence and owner acceptance. Otherwise explicitly carry
its unfinished contract into the active milestone or defer it to a named future
milestone under current owner authority, and move the actual GitHub milestone
assignment. Record the origin, destination, remaining requirements and reason in
the issue and current handoff; preserve prior acceptance and failed evidence.
Do not leave unfinished work in a released milestone, merely say it is deferred,
remove its milestone without a destination, or mark it complete to improve a
percentage. If a released issue needs reopening, assign the current or future
milestone before reopening it. Keep completed issues in their historical release.

Reconcile work from earlier milestones. Finish it in scope or
explicitly assign its remaining work to an appropriate future milestone. Before
release closeout, read back every reassignment and verify every prior release
has zero actual open items, then close any released milestone still left open.
Report actual completed/accepted issues and remaining work separately from test
counts, builds and administrative milestone closure. Moving work or closing an
empty historical milestone does not establish implementation, verification or
release acceptance, and does not authorize source promotion or distribution.

## Publication and closeout

Preserve permanent `alpha`, `beta` and `main`; never delete, replace, force-push or
rewrite them. Temporary task/worktree refs stay local. The 2026-11-02 preparation
authorizes reviewed documentation/instruction and tracking updates to `alpha`.
It does not grant standing publication of future implementation, beta/main
promotion, tags, Cloud builds, TestFlight or App Store submission. Continue locally
until the owner authorizes the relevant next external action.

For an authorized alpha checkpoint, compare against the live remote head.
Reconstruct the candidate on a clean copy of that tree and check all input
hashes, new files and executable modes. Exclude generated Cloud manifests,
artifacts and private evidence. Use a single-parent fast-forward with an
expected head. Read back the parent, tree and branch tips. Preserve divergent
local history and uncommitted work. A checkpoint does not authorize delivery.

Read the effective build number from each signed product. The project default
can differ from a local stamp. Verify Cloud settings separately. Check the
actual Swift scanner result and toolchain compatibility before promotion.
Record any inaccessible Project separately from the paginated issue audit.
Never infer approval, a scanner waiver or a passed board check from a green
build or zero open issues.

Before release freeze/promotion, inspect the actual delivery entry point, selected
branch/SHA, configuration, entitlement selection and required CI/scanner toolchain.
Native Xcode Cloud archives may not run a local archive script. Surface blockers
before the final gate. Gate the exact frozen candidate, including amendments.
Security exceptions need explicit owner approval for that candidate and remain
exceptions. Stop on protection rejection; do not weaken a rule or publish a task
branch as a workaround. Source publication, signing/export, Apple processing and
tester availability require their own evidence.

Audit every page of the live milestone before release disposition. Record accepted
scope, explicit carry-forward or an owner-approved discarded item; never silently
check historical criteria or close issues just to clear a gate. At closeout, update
the existing current handoff/checkpoint after remote readback: exact source, changed
paths, checks, acceptance, remaining work and next owner. Remove completed actions
from the active next-step list; keep their historical evidence in release records.

## Runtime and privacy invariants

Keep one existing player/queue and the native activation/continuation owners.
Audio and Now Playing never wait for optional browsing or artwork. Only actual
playback/Now Playing receive preferential admission; browsing remains bounded,
equal and independently published. Preserve cancellation, occurrence identity,
account retirement and rejection of stale callbacks. No new player, generic
retry/polling/watchdog framework, hidden whole-catalog scan or speculative provider.

Preserve native appearance/underlap. End-of-scroll clearance must not become an
opaque overlay or clipped viewport. Related sheets respect system appearance.
Continue Listening remains remote-only, using the existing media card and one
song/usable-reported-queue action. Dismissal hides the card without stopping audio.
Non-native source stopping is best effort after receiver start and a matching-source
recheck; retain native Handoff safeguards and never silently truncate occurrences,
invent missing shuffle state or transfer credentials. Show Handoff guidance only
on clients/platforms that can use it.

On 2026-11-02 the owner accepted Production pin sync as working, with residual
iCloud delivery lag considered Apple-managed and no actionable app defect reported.
Do not reopen #198/#218 or add polling/retry work solely for that accepted lag.
Reopen only for new evidence of an app-controlled regression. Keep runtime opt-in,
account isolation, local availability, merge/deletion rules and existing identities.
Release selects Production entitlements/container; Debug/UITesting stay unconfigured
unless explicitly overridden for Development testing. Owner acceptance is not an
independent archive/profile audit or blanket edge-case pass.

Validate account/source ownership and server permissions before async results or
mutations. Keep modern Mac Data Protection Keychain and no legacy access/migration
or fallback. Local-file work remains unfinished and hidden until its actual scope
is accepted; do not confuse it with working offline Jellyfin downloads.

The repository is public. Read `SECURITY.md` and `docs/publication-safety.md`.
Stage explicit reviewed paths only, never broad `git add .`/`git add -A`.
Keep credentials, private server/media/account/device details, profiles, signed apps,
raw traces, receipts, generated Xcode state and Cloud manifests out of commits.
Keep build output and detailed evidence on non-synchronized local disk. Preserve
historical archives, installed apps and data. Legal drafts are not effective agreements.

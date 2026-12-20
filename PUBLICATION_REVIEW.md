# Publication review: Tok 0.1.2, build 9

Approved and published on 2026-09-07 at 05:42:55 UTC as a validation prerelease in
`adhishthite/tok-releases`, tag `v0.1.2`, targeting public commit
`bc63f4f69a41ee6189e68e2da629999294bc8771`. Do not mark it latest.
Private app source: `577d9e92f636900506efbbc63b49efde2f1115b8`.
Production promotion requires separate approval.

| Upload asset | Bytes | SHA-256 |
| --- | ---: | --- |
| Tok.dmg | 2730790 | d134bf3021072c6bc5b16075cf7d4c87fbe0f6852ee18e68a9664d848f6b278b |
| Tok.zip | 2641810 | 69ac9039e09d5b245a1cb5b0279dc466103a17b3c89d7c6e85542845a01bf59f |
| appcast.xml | 1176 | a32ac79f91c6e14c288362187f3f41426f825efb9dae602a3c11016561baec84 |
| appcast-validation.xml | 1176 | a32ac79f91c6e14c288362187f3f41426f825efb9dae602a3c11016561baec84 |
| checksums.txt | 315 | 5df1b40c20f921d1abbfaa5fa69624466d1cef7ea9b4d365da2f202f6bf83123 |

Exact files: `build/package/build-9/release-assets/`. Upload only the five files
above. The local manifest, source, logs, recovery files, keys, and application data
are excluded.

The validation feed has identical signed bytes to the production feed. Both
point to the exact versioned ZIP. Baseline 0.1.1/build 8 uses the pinned validation
URL; target 0.1.2/build 9 uses the production latest URL. A prerelease exposes the
validation path without promoting the production feed.

## Proposed public release notes

Tok 0.1.2 (build 9), an update-validation prerelease.

Signed, notarized, and stapled binaries declaring macOS 14 or later, with Apple
silicon and Intel code. Artifact checks ran on macOS 26.6.2 arm64. Other OS and
architecture combinations have not been runtime-tested in this release work.

Installed updates, fresh-account setup, keyboard and VoiceOver, real-speech
performance, and frame timing remain under verification. This prerelease does
not establish that those acceptance checks have passed.

## Local verification and limits

App and DMG signatures, tickets, Gatekeeper, extracted ZIP, and read-only mounted
DMG checks passed. The staging helper compared the complete ZIP app against the
verified bundle before signing the feed. Intact feed/archive signatures passed.
Changing the signed feed URL and appending bytes to the ZIP caused signature
rejection. Appending bytes outside the signed XML payload did not fail the feed
tool check; that case is not counted as tamper rejection.

No runtime updater tamper test has run. Native Tok control timed out, and an
isolated test account/Mac remains unavailable for installed-update preservation.
Neither build 8 nor build 9 is installed. The owner app is unchanged. No automatic
discovery, installed update, relaunch, or data-preservation result is claimed.

## Publication result

[Public validation release](https://github.com/adhishthite/tok-releases/releases/tag/v0.1.2)
is published, not draft, and marked prerelease. It was explicitly published with
`latest=false`. The public tag resolves to the reviewed public commit above.
All five server-reported asset digests matched the reviewed hashes before
publication. Anonymous HTTPS downloads of all five published assets then matched
again. The downloaded validation feed and ZIP passed Sparkle signature checks.
Anonymous verification files remain in `build/anonymous-release-verification/`.
No installed update or production promotion was performed.

# Publication review: Tok 0.1.3, build 10

Approved by the owner and published on 2026-09-07 at 16:14:51 UTC as the latest
release in `adhishthite/tok-releases`, tag `v0.1.3`, targeting public commit
`bc63f4f69a41ee6189e68e2da629999294bc8771`. Private app source:
`1312f18bc0f8888895f3a6ec094d7b3763136d53`. This is the first production-feed
release; it carries the Settings audit fixes merged in pull request 1.

| Upload asset | Bytes | SHA-256 |
| --- | ---: | --- |
| Tok.dmg | 2764670 | ddeb73ed01a838021935de424dbe08d9771d64ac558ff57a8f4098e0d51bf27b |
| Tok.zip | 2676207 | a23b3f6807583b386006786ce5ac5638405a319566022c66183b64b3fe1effe3 |
| appcast.xml | 1177 | 6eddd894e3058ec997ba1fb35c69f386b3f0a81a16f49d55dc165dd17697a8fc |
| checksums.txt | 226 | 70efeeed2e3dc2d03aa30927424c8da17b7841705f0805826c7a8160b8e8e64d |

Exact files: `build/package/build-10/release-assets/`. The local manifest was not
uploaded. No validation feed was published; the production latest URL serves
this appcast directly.

## Verification

Apple accepted the app ZIP (`b8a3e20e-b719-4315-8cec-688fc9ef8475`) and the
final DMG (`93e9bb6c-143e-4e79-baea-66c74ca4f1f3`). Both were stapled and
validated, and `spctl` reported `Notarized Developer ID`. `stage-assets`
verified the universal binary, macOS 14.0 minimum, team identifier, and ZIP
contents before signing the feed with the Keychain Sparkle key.

Anonymous HTTPS downloads of all four assets through both the versioned and the
latest URLs matched the staged hashes. The downloaded feed and archive passed
`sign_update --verify`. The tag resolves to the reviewed public commit and the
repository's latest release is `v0.1.3`.

The owner installed the update on the primary Mac from installed build 9. The
installed application afterwards reports 0.1.3 (10), source `1312f18bc0f8`, a
valid signature, a stapled ticket, and `Notarized Developer ID`. The Sparkle
last-check time is 16:16:56 UTC, two minutes after publication. Whether the
install went through the in-app Check for Updates button or a scheduled check
was not recorded; the earlier limits on scheduled-discovery evidence still apply.
Build 9 is preserved in `build/installed-backups/build-9-before-sparkle/`.

# Publication review: Tok 0.1.4, build 11

Approved by the owner and published on 2026-09-10 at 16:50:10 UTC as the latest
release in `adhishthite/tok-releases`, tag `v0.1.4`, targeting public commit
`bc63f4f69a41ee6189e68e2da629999294bc8771`. Private app source:
`2b9463235f70710319260c8a2c4317a48a275b04`, which passed CI run 34479534400.
It carries the Hindi default language, the About pane, the Privacy pane and
setup step, and opt-in local usage metrics from pull requests 2 and 3.

| Upload asset | Bytes | SHA-256 |
| --- | ---: | --- |
| Tok.dmg | 2862324 | ec45a3ed6fa2e75cc6b43974862e1766eff791f86d10f30a88c9536e877ae5b1 |
| Tok.zip | 2786275 | 26d52ef8f34e27a25f66a028f025c3df50e328352c85691ca6e5fe40522d39d3 |
| appcast.xml | 1177 | 7e415c6206ab65fba2b53414398a087ff6a434ea87bdaf18a025dfca3c31e290 |
| checksums.txt | 226 | 5752cf2bc5fffca63dd8b20ecb130775d2925fe79292e94dbfa8160187412611 |

Exact files: `build/package/build-11/release-assets/`. The local manifest was not
uploaded. The production latest URL serves this appcast directly.

## Verification

Apple accepted the app ZIP (`1689fd7b-a8ca-44ff-a1a4-ffcc1b1df14c`) and the
final DMG (`492a467d-6fb9-4413-aa6f-f14dfac22bd3`). Each was uploaded once and
resumed from its saved ID. Both were stapled and validated, and `spctl` reported
`Notarized Developer ID`. `stage-assets` verified the universal binary, macOS
14.0 minimum, team identifier, and ZIP contents before signing the feed with the
Keychain Sparkle key. All long steps ran under bounded supervisors.

The release is not a draft and not a prerelease. All four server-reported asset
digests matched the staged hashes. The tag resolves to the reviewed public
commit and the repository's latest release is `v0.1.4`. Anonymous HTTPS
downloads of all four assets through both the versioned and the latest URLs
matched the staged hashes. The downloaded feed and both downloaded archives
passed `sign_update --verify` with the Keychain account, and an archive with one
appended byte was rejected. Verification files are in
`build/anonymous-release-verification/v0.1.4/`.

The public release notes omit the menu-panel focus change because it was not
verified by hand. No installed Sparkle update from build 10 has been recorded
yet.

# Publication review: Tok 0.1.5, build 12

Approved by the owner and published on 2026-09-10 at 17:18:12 UTC as the latest
release in `adhishthite/tok-releases`, tag `v0.1.5`, targeting public commit
`bc63f4f69a41ee6189e68e2da629999294bc8771`. Private app source:
`0296b9baccdeb51c2b594ae4c2c1d6414e6aff20`, which passed CI run 34506648469.
It carries the live session cap, the vocabulary limit, and the aligned
end-of-turn signal default from pull request 4.

| Upload asset | Bytes | SHA-256 |
| --- | ---: | --- |
| Tok.dmg | 2871084 | c28293b59ce6580448273b156db29b3ca6dc71c3ca77a48e0eeacefe29adfe14 |
| Tok.zip | 2792291 | 6adffdae6615209c70bd073e64b662905e72faccd7025e86f91e2c6d098b3d68 |
| appcast.xml | 1177 | 5b68c76259f869bca8bdbc8c88b0717bd0ebbe994bf3e199a78d0cc03673f071 |
| checksums.txt | 226 | 2205e6e5c505b2d77e0b27efbf93b1a47b25b47a131ea6b8457d3f7b8505203a |

Exact files: `build/package/build-12/release-assets/`. The local manifest was not
uploaded. The production latest URL serves this appcast directly.

## Verification

Apple accepted the app ZIP (`6fb0f4bf-7242-4c7b-86ce-d91cc080ccf9`) and the
final DMG (`7f63861d-bd39-4bcd-9cdd-949f9cd3047a`). Each was uploaded once and
resumed from its saved ID. Both were stapled and validated, and `spctl` reported
`Notarized Developer ID`. `stage-assets` verified the universal binary, macOS
14.0 minimum, team identifier, and ZIP contents before signing the feed with the
Keychain Sparkle key. All long steps ran under bounded supervisors.

The release is not a draft and not a prerelease. All four server-reported asset
digests matched the staged hashes. The tag resolves to the reviewed public
commit and the repository's latest release is `v0.1.5`. Anonymous HTTPS
downloads of all four assets through both the versioned and the latest URLs
matched the staged hashes. The downloaded feed and both downloaded archives
passed `sign_update --verify` with the Keychain account, and an archive with one
appended byte was rejected. Verification files are in
`build/anonymous-release-verification/v0.1.5/`.

The aligned end-signal default shipped before a latency comparison against the
legacy signal was measured. The legacy signal remains available through
`WS_ENDPOINT_ALIGNED=false` for that comparison.

# Publication review: Tok 0.1.6, build 13

Proposed on 2026-09-11 for publication as the latest release in
`adhishthite/tok-releases`, tag `v0.1.6`, targeting public commit
`bc63f4f69a41ee6189e68e2da629999294bc8771`. Private app source:
`ba86aa654cb9` (Bump to 0.1.6, build 13), which passed CI run 34515559697.
It carries the Stats dashboard and separate stats database from pull request 5,
the Unicode word segmentation fix from that pull request's review, and the
emoji-led Privacy pane rows.

| Upload asset | Bytes | SHA-256 |
| --- | ---: | --- |
| Tok.dmg | 2990399 | e4c9ccb056b8ce721b1025aae85a2c1582e74d5cdc738cdb26b5ec369a9e7269 |
| Tok.zip | 3056952 | 50bb4956cac278e0e5fcf64454c165aefe984bbdcd98f5eceb99cef7c0edb89d |
| appcast.xml | 1177 | 6146b798c291d643e23dea0240911c913e3cf499c370ea0cc6f6485d6cb80b9c |
| checksums.txt | 226 | 0695b9f6f6fa0b649f08df3cec53ff24aa17466f38a050a0231c1edd89a0401f |

Exact files: `build/package/build-13/release-assets/`. Upload only the four
files above. The local manifest is not uploaded.

## Proposed public release notes

Tok 0.1.6 (build 13)

- New Stats window, from the menu panel, with words dictated, speaking rate,
  time saved compared with your typing speed, streaks, activity by day and hour,
  words by application, and your most and least used words, for today, this
  week, this month, this year, or all time.
- Stats are kept in a separate local database of counts and timing that never
  stores transcripts, so totals survive history being off, pruned, or cleared.
  Stats tracking and word counting are separate toggles in Settings > Privacy,
  with a Reset.
- The menu panel shows today's word count beside the Stats row.
- Settings > Privacy now lists each privacy statement with a short detail line
  and a button to check the claim.

Signed, notarized, and stapled for macOS 14 or later, Apple silicon and Intel.

## Verification

Apple accepted the app ZIP (`57ddc0b9-20f9-46e2-b4f5-6b2b00cf7af4`) and the
final DMG (`8f96b509-a18e-47b3-b6c3-fd39ae8f4384`). Each was uploaded once and
resumed from its saved ID. Both were stapled and validated, and `spctl` reported
`Notarized Developer ID`. `stage-assets` verified the universal binary, macOS
14.0 minimum, team identifier, and ZIP contents before signing the feed with the
Keychain Sparkle key. All long steps ran under bounded supervisors.

The Stats window was not opened by hand before packaging; its behavior is
covered by unit tests and a zero-context code review only. No installed Sparkle
update from build 12 has been recorded yet.

# Publication review: Tok 0.1.7, build 14

Published on 2026-09-12 at 07:58:17 UTC as the latest release in
`adhishthite/tok-releases`, tag `v0.1.7`, targeting public commit
`bc63f4f69a41ee6189e68e2da629999294bc8771`. Private app source:
`bb2362fcbbe4` (Bump to 0.1.7, build 14). It carries the 2026-09-12 audit fixes
from pull request 7: cancel and chord handling, feedback and privacy-mode fixes,
settings that apply without a restart, transport and microphone reliability,
history and diagnostics supportability, VoiceOver announcements, and the Sparkle
delegate that defers checks during a dictation.

| Upload asset | Bytes | SHA-256 |
| --- | ---: | --- |
| Tok.dmg | 3161840 | d37ef9eb2ff4ca32cd90c90243b4d09a784efa97912d1467e98513ffd8825e25 |
| Tok.zip | 3193419 | 382152e80c6eef471b37b0c3585dd0a2d7c19609441ced4942d1a9277a6308af |
| appcast.xml | 1177 | b8aa54a669e88b9cfeb67e9d88087394465443871f4af6af2034d5c217b9e70a |
| checksums.txt | 226 | 9ae19ad69f0e8712a4ed70dc0aa890990c4cec8b4061ce8316cd8b3c414c9706 |

Exact files: `build/package/build-14/release-assets/`. Only the four files above
were uploaded. The local manifest is not uploaded.

## Public release notes

The notes published with the release are kept at `build/release-notes-14.md`.

## Verification

Apple accepted the app ZIP (`50af9a03-76f6-4073-ac37-78c9b37c621e`) and the
final DMG (`ca773043-4750-4316-9f30-76460be3b3f1`). Each was uploaded once and
resumed from its saved ID. Both were stapled and validated, and `spctl` reported
`Notarized Developer ID`. `stage-assets` verified the universal binary, the
macOS 14.0 minimum, the team identifier, and the ZIP contents before signing the
feed with the Keychain Sparkle key. Server-reported digests of all four assets
matched the staged hashes before and after publication. Anonymous HTTPS downloads
through both the versioned and the latest URLs matched the staged hashes. The
downloaded feed and archive passed `sign_update --verify`; an archive with one
appended byte was rejected. Files remain in
`build/anonymous-release-verification/v0.1.7/`.

CI run 34681478781 for the source commit was first refused by GitHub because the
account's Actions minutes were exhausted (macOS runners bill at 10x). After the
plan change it ran: `make check` passed; the development packaging step was
stopped by its 120 second bound during a cold Release build. That step produces a
development artifact only, and the bound was raised to 240 seconds in `aab10ff`,
which also stops packaging on pull requests and skips documentation-only changes.

No installed Sparkle update from build 13 has been recorded yet. Full `make check`
on the merged source passed locally before the bump: TokEngineTests 111 (3 live
tests skipped), TokTests 52, TokHUDTests 12, Python script tests 25.

# Publication review: Tok 0.1.8, build 15

Published on 2026-09-26 at 07:05:25Z as the latest release in `adhishthite/tok-releases`, tag
`v0.1.8`, targeting hosting commit `ae0693c5c045bb57ecaf785edd283c10a50a1cb8`.
App source: `0e2b5a59d5f7` (Bump to 0.1.8, build 15), now in the public
`adhishthite/tok` repository. It carries pull request 8: shorter capture and
flush defaults measured by the latency harness, the adaptive noisy-room quiet
line, optional TypeSafe judgments, the Keychain read fix, and two-week
diagnostics. The owner approved the assets and notes before upload.

| Upload asset | Bytes | SHA-256 |
| --- | ---: | --- |
| Tok.dmg | 3331917 | a824937a3ac00f301ce10f0f21c82872d83f4b40132e4127e5a3c04255d73755 |
| Tok.zip | 3402838 | 817497ccd59c1e2f6c85f9fc6cf29d32e56f74a2afc840a3c7a6900a1aeab1a7 |
| appcast.xml | 1177 | 2c3f569f4b4e4a808160d98d86b4b029322f41a011dd9ae53b743a82cf47afef |
| checksums.txt | 226 | fb4911de59c75a52744ba0a822b78e094999a26b5643805c98edc59e341b969b |

Exact files: `build/package/build-15/release-assets/`. Only the four files above
were uploaded. The local manifest is not uploaded. The published notes are kept at
`build/release-notes-15.md`.

## Verification

Apple accepted the app ZIP (`87c92180-eb85-431c-85b8-156a31db2d79`) and the final
DMG (`9cc48dcd-4359-4cb5-9cbd-fc1dbfa6b822`). Each was uploaded once and resumed
from its saved ID. Both were stapled and validated, and `spctl` reported
`Notarized Developer ID`. `stage-assets` verified the binary, the macOS 14.0
minimum, the team identifier, and the ZIP contents before signing the feed with
the Keychain Sparkle key. Server-reported digests of all four assets matched the
staged hashes on the draft. Anonymous HTTPS downloads through both the versioned
and the latest URLs matched the staged bytes. The downloaded feed and archive
passed `sign_update --verify`; an archive with one appended byte was rejected.
Files remain in `build/anonymous-release-verification/v0.1.8/`.

Source checks: CI and Lint passed on `0e2b5a5` and on the merge commit
`79ce6e4`. Full `make check` passed locally before the bump. A security review
of `bb2362f..0e2b5a5` found no finding at confidence 8 or higher. No installed
Sparkle update from build 14 has been recorded yet.

# Publication review: Tok 0.1.9, build 16

Published on 2026-09-27 at 13:01:53Z as the latest release in `adhishthite/tok-releases`, tag
`v0.1.9`, targeting hosting commit `ae0693c5c045bb57ecaf785edd283c10a50a1cb8`.
App source: `5c2ade61d2ae` (merge of pull request 10). It removes the optional TypeSafe
(Jev) integration so that Tok sends generative AI requests to the Gemini API only. On
launch it deletes the retired TypeSafe Keychain item and drops the build 15 judgment
columns from history. The owner approved the release after merging pull request 10.

| Upload asset | Bytes | SHA-256 |
| --- | ---: | --- |
| Tok.dmg | 3196003 | 05caa27d81f308374a0b53c3eda9c65c11ef3601f57f63822447d6166928ba9c |
| Tok.zip | 3259611 | 8852793257a85cd34665acb680a532d6081d9a96f83538dd90266cc7557b6495 |
| appcast.xml | 1177 | 93efafa0a06b3aa355e3c8bd72c8fafe978b68f66339bc303c74b92d2689b0be |
| checksums.txt | 226 | 2341a798d3c4af769407adf3340846456752326773ee2c688573de0263cd577d |

Exact files: `build/package/build-16/release-assets/`. Only the four files above
were uploaded. The local manifest is not uploaded. The published notes are kept at
`build/release-notes-16.md`.

## Verification

Apple accepted the app ZIP (`5c360d33-2d65-4b41-8638-4a254797a4a3`) and the final
DMG (`5372bc1c-ca08-4619-969e-db081db29a8b`). Each was uploaded once and resumed
from its saved ID. Both were stapled and validated, and `spctl` reported
`Notarized Developer ID`. The app is version 0.1.9, build 16, `x86_64 arm64`, and
its binary contains no `api.typesafe.ai` string. `stage-assets` verified the binary,
the macOS 14.0 minimum, the team identifier, and the ZIP contents before signing the
feed with the Keychain Sparkle key. Server-reported digests of all four assets
matched the staged hashes on the draft. Anonymous HTTPS downloads through both the
versioned and the latest URLs matched the staged bytes. The downloaded feed and
archive passed `sign_update --verify`; an archive with one appended byte was
rejected. The app on a read-only mount of the downloaded DMG passed `stapler
validate` and `spctl`. Files remain in `build/anonymous-release-verification/v0.1.9/`.

Source checks: CI and Lint passed on the merge commit `5c2ade6`, and on the pull
request. Full `make check` passed locally before merge. A security review of
`d314827..5c2ade6` found no finding at confidence 7 or higher. The upgrade of an
installed build 15 (Keychain item deleted, history columns dropped) has not been
observed on a real machine yet.

# Publication review: Tok 0.1.10, build 17

Published on 2026-10-25 at 06:34:55Z as the latest release in `adhishthite/tok-releases`, tag
`v0.1.10`, targeting hosting commit `ae0693c5c045bb57ecaf785edd283c10a50a1cb8`.
App source: `e8bc6cc6e580` (merge of pull request 21, after pull request 20). It requires
macOS 15, sends REST audio as lossless FLAC with a WAV fallback, keeps MetricKit crash and
hang reports locally for saved diagnostics reports, and logs the Live socket's close code
and reason category. The owner approved the exact assets below before upload.

| Upload asset | Bytes | SHA-256 |
| --- | ---: | --- |
| Tok.dmg | 3219092 | 84c340dffd3fd18e51bba799ce19b38cc773d175062b4f3ec09b38915e3ab087 |
| Tok.zip | 3284809 | 24e2fdfb08e9b3d8769a7dec2a78a0d64a7973d43bb102afcf94b3160a9ba846 |
| appcast.xml | 1180 | 3b5fed31a5fae62a468af7cbf91d6ea462e66980bca2483f026250bcf37ffb20 |
| checksums.txt | 226 | b6c7304d1a16be68a8783e25865a077e519cbe9bc43a3dda2c8997b36cc06976 |

Exact files: `build/package/build-17/release-assets/`. Only the four files above
were uploaded. The local manifest is not uploaded. The published notes are kept at
`build/release-notes-17.md`. Build 16's staged directories were moved to
`build/release-stage-archive/` before staging.

## Verification

Apple accepted the app ZIP (`4318aa54-1e4b-4fb8-91ad-9d3dff63ffdc`) and the final
DMG (`14c622e6-9d28-4ff0-b640-b0a369edaa06`). Each was uploaded once and resumed
from its saved ID. Both were stapled and validated, and `spctl` reported
`Notarized Developer ID`. The app is version 0.1.10, build 17, `x86_64 arm64`, with
`LSMinimumSystemVersion` 15.0, and the feed entry carries
`sparkle:minimumSystemVersion` 15.0, so macOS 14 installs are not offered it.
`stage-assets` verified the binary, the team identifier, and the ZIP contents before
signing the feed with the Keychain Sparkle key. Server-reported digests of all four
assets matched the staged hashes on the draft. Anonymous HTTPS downloads through both
the versioned and the latest URLs matched the staged bytes. The downloaded feed and
archive passed `sign_update --verify`; an archive with one appended byte was
rejected. The DMG and the app on a read-only mount of the downloaded DMG passed
`stapler validate`, and the app passed `spctl`. Files remain in
`build/anonymous-release-verification/v0.1.10/`.

Source checks: CI and Lint passed on `e8bc6cc` and on pull requests 20 and 21. Full
`make check` passed locally before each merge. A security review of
`5c2ade6..ac4bdf6` found no finding at confidence 7 or higher; its one lower-confidence
note (FLAC buffer lifetime) was fixed in pull request 21. An installed Sparkle update
from build 16 and a fresh-Mac install have not been observed yet.

# Publication review: Tok 0.1.11, build 18

Published on 2026-11-26 at 18:08:02Z as the latest release in `adhishthite/tok-releases`, tag
`v0.1.11`, targeting hosting commit `ae0693c5c045bb57ecaf785edd283c10a50a1cb8`.
App source: `17e5ed5f6381` (merge of pull request 33, after pull request 25). It starts each
SMART Live dictation on a fresh connection, so text from earlier turns is no longer pasted
again, keeps a stopped Live client stopped, and keeps a nearly ready connection when a quick
re-press abandons a turn. The owner approved the exact assets below before upload.

| Upload asset | Bytes | SHA-256 |
| --- | ---: | --- |
| Tok.dmg | 3231107 | 5360acbfc3489571e4f60ea1b7a4929194e1373f72048d309e301f1cb395f8aa |
| Tok.zip | 3293853 | 1bf96fd4f66b45600c3d1e4351d7d8a70d093be9d35e2f9bd4bda6277de9f290 |
| appcast.xml | 1180 | 8054b08a8c3b01314aed95a95e3493ef9634b2de7c1d6bad9f0eb8ac8b79e459 |
| checksums.txt | 226 | 3c8a005c8ed3ef261fbe53e7b79a7ce7a6a75667ffe3b1800f3ef4d3c7257779 |

Exact files: `build/release-assets/`. Only the four files above were uploaded. The local
manifest is not uploaded. The published notes are kept at `build/release-notes-18.md`.

## Verification

The first app upload failed with notarytool HTTP 403 (a required agreement was missing or
expired). The owner accepted the reissued Apple Developer Program License Agreement. Apple
history then showed no submission from the failed attempt; its `upload-started` record was
preserved as a `.credential-failure.json` file before one new upload. Apple accepted the app
ZIP (`f0b3db2a-0c53-4a92-980f-4ffc71588ac4`) and the final DMG
(`246256d9-0d00-458a-b7bb-929348f1423b`). Each was uploaded once and resumed from its saved
ID. Both were stapled and validated, and `spctl` reported `Notarized Developer ID`. The app
is version 0.1.11, build 18, `x86_64 arm64`, with `LSMinimumSystemVersion` 15.0, and the
feed entry carries `sparkle:minimumSystemVersion` 15.0. `stage-assets` verified the binary,
the team identifier, and the ZIP contents before signing the feed with the Keychain Sparkle
key. Server-reported digests of all four assets matched the staged hashes on the draft, and
the public tag resolves to the hosting commit. Anonymous HTTPS downloads through both the
versioned and the latest URLs matched the staged bytes. The downloaded feed and archive
passed `sign_update --verify`; an archive with one appended byte was rejected. The DMG and
the app on a read-only mount of the downloaded DMG passed `stapler validate`, and the app
passed `spctl`. Files remain in `build/anonymous-release-verification/v0.1.11/`.

Source checks: CI and Lint passed on `17e5ed5`. Full `make check` passed locally on
`17e5ed5` (208 XCTests with 3 skipped and 0 failures, and 67 Python tests). A security review
of `e8bc6cc..17e5ed5` found no finding at confidence 5 or higher. An installed Sparkle update
from build 17 and a fresh-Mac install have not been observed yet.

# Publication review: Tok 1.0.0, build 19

Published on 2026-12-20 at 10:37:24Z as the latest release in `adhishthite/tok-releases`, tag
`v1.0.0`, targeting hosting commit `ae0693c5c045bb57ecaf785edd283c10a50a1cb8`.
App source: `783c2569a97a` (merge of pull requests 35, 36, 37, and 38). It ships the Tok v2
Gemini model defaults (`gemini-transcribe-live-1`, `gemini-transcribe-1`, `gemini-helium`),
single-pass Metal SDF HUD renderer, non-blocking paste dispatch with fail-closed focus and
clipboard revalidation, optional direct Accessibility insertion, lock-free SPSC audio tap ring
with zero-allocation wakeups, optional post-dictation warm microphone hold, and the Sparkle
2.9.6 relaunch-postponement delegate fix. The owner approved the exact assets below before
upload.

| Upload asset | Bytes | SHA-256 |
| --- | ---: | --- |
| Tok.dmg | 3533390 | 80af2d1e8ccfbf5a4c734b570dad72157a0f88ca28cb5eacb65a4f63e5d1180b |
| Tok.zip | 3585884 | 591fcb3d548f92f83a8882e62fb6cc48cd113a7fa4cf7235421de58ecbd6efd3 |
| appcast.xml | 1177 | 5901d0030d2d36a09fd624888e0084506abe82d187a1a83dccda21a48a44d7c6 |
| checksums.txt | 226 | 59c9c768db007c482c86575759efc2828ddaa8f7a41c4ccad59ed2772106a15a |

Exact files: `build/release-assets/`. Only the four files above were uploaded. The local
manifest is not uploaded. The published notes are kept at `build/release-notes-19.md`.

## Verification

An initial notarization attempt failed before upload because the `TokNotary` Keychain profile
was absent; its `upload-started` state was preserved as a `.credential-failure.json` file
before configuring `TokNotary` and submitting once. Apple accepted the app ZIP
(`3cf74463-40b9-4e6b-89ca-8debca7a891c`) and the final DMG
(`17c5f1ea-3d0d-46ff-a63c-be16c2af9782`). Each was uploaded once and resumed from its saved
ID. Both were stapled and validated, and `spctl` reported `Notarized Developer ID` on both
`Tok.app` and `Tok.dmg`. The app is version 1.0.0, build 19, `x86_64 arm64`, with
`LSMinimumSystemVersion` 15.0, and the feed entry carries `sparkle:minimumSystemVersion` 15.0.
`stage-assets` verified the binary, the team identifier (`ATQ45ZSG3M`), and the ZIP contents
before signing the feed with the Keychain Sparkle key. Server-reported digests of all four
assets matched the staged hashes on the draft, and the public tag `v1.0.0` resolves to
`ae0693c5c045bb57ecaf785edd283c10a50a1cb8`. Anonymous HTTPS downloads through both the
versioned and the latest URLs matched the staged bytes. The downloaded feed and archive
passed `sign_update --verify` and `verify_signature.swift`; an archive with one appended byte
was rejected. The downloaded DMG and the app on a read-only mount of the downloaded DMG
passed `stapler validate`, and the mounted app passed `spctl`. Files remain in
`build/anonymous-release-verification/v1.0.0/`.

Source checks: PRs 36 (`c0a5efe`), 37 (`1ff561b`), and 38 (`55dab63`) passed required Lint
and macOS CI checks; Lint passed on `main` `783c256`. Full `make check` and `make test-tsan`
passed locally (88 AppTests, 541 EngineTests with 3 live skipped, 33 HUDTests, 90 Python
ScriptTests, and 0 Thread Sanitizer reports). Independent pre-merge reviews on PR 36
completed with 0 P0 and 0 P1 findings. Note: post-merge CI run `50610930595` on `2afeaa4`
recorded one test-only async `.diagnostic` log-ordering flake in `TurnArbiterTests.swift:479`.
An installed Sparkle update from build 18, live runtime checks, and a fresh-Mac install have
not been observed yet.

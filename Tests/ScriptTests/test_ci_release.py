# Copyright 2026 Adhish Thite
# SPDX-License-Identifier: Apache-2.0

import hashlib
import importlib.util
import io
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch


def module(name, file):
    spec = importlib.util.spec_from_file_location(name, file)
    result = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(result)
    return result


ROOT = Path(__file__).resolve().parents[2]
release = module("ci_release", ROOT / "Scripts/ci/release.py")
signing = module("ci_signing", ROOT / "Scripts/ci/signing.py")

MINIMUM = f"<sparkle:minimumSystemVersion>{release.MINIMUM_MACOS}</sparkle:minimumSystemVersion>"
ARM64 = "<sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>"


def item(*children, build="20"):
    return f"<item><sparkle:version>{build}</sparkle:version>{''.join(children)}</item>"


def feed(*items):
    return (
        f'<rss xmlns:sparkle="{release.SPARKLE_NAMESPACE}" version="2.0">'
        f"<channel><title>Tok</title>{''.join(items)}</channel></rss>"
    )


class ReleaseFixture:
    """A built app with its containers, and stand-ins for every external command."""

    def __init__(self, root):
        self.root = root
        self.app = root / "build/distribution/Tok.app"
        self.archive = root / "build/package/Tok-distribution.zip"
        self.calls = []
        self.architectures = "arm64"
        self.appcast = feed(item(MINIMUM, ARM64))
        self.image_payload = b"verified"
        self.state = {
            "hosting_repository": "owner/releases",
            "hosting_commit": "d" * 40,
            "source_repository": "owner/source",
            "source_commit": "a" * 40,
            "tag": "v1.2.3",
            "version": "1.2.3",
            "build": "20",
            "stage": "build",
            "feed_url": "https://github.com/owner/releases/releases/latest/download/appcast.xml",
        }
        self.info = plistlib.dumps(
            {
                "CFBundleShortVersionString": "1.2.3",
                "CFBundleVersion": "20",
                "TokSourceRevision": "a" * 12,
                "SUFeedURL": self.state["feed_url"],
                "LSMinimumSystemVersion": release.MINIMUM_MACOS,
                "SURequireSignedFeed": True,
                "SUVerifyUpdateBeforeExtraction": True,
            }
        )
        self.write_app(self.app, b"verified")
        self.archive.parent.mkdir()
        (self.archive.parent / "Tok.dmg").write_bytes(b"synthetic dmg")
        with zipfile.ZipFile(self.archive, "w") as zipped:
            for name in ["Contents/Info.plist", "Contents/payload"]:
                zipped.write(self.app / name, f"Tok.app/{name}")

    def write_app(self, app, payload):
        (app / "Contents").mkdir(parents=True)
        (app / "Contents/Info.plist").write_bytes(self.info)
        (app / "Contents/payload").write_bytes(payload)

    def run(self, args, *unused, **kwargs):
        command = Path(args[0]).name
        self.calls.append([str(argument) for argument in args])
        if command == "ditto":
            with zipfile.ZipFile(args[3]) as zipped:
                zipped.extractall(args[4])
        if command == "hdiutil":
            volume = Path(args[args.index("-mountpoint") + 1])
            self.write_app(volume / "Tok.app", self.image_payload)
        if command == "generate_appcast":
            Path(args[args.index("-o") + 1]).write_text(self.appcast)
        return subprocess.CompletedProcess(
            args,
            0,
            self.architectures if command == "lipo" else "signature",
            "TeamIdentifier=FIXTURE" if command == "codesign" else "",
        )

    def prepare(self, publish):
        with (
            patch.object(release, "ROOT", self.root),
            patch.object(release, "STATE", self.root / "build/release-state.json"),
            patch.object(release, "preflight", return_value=dict(self.state)),
            patch.object(release, "configuration", return_value=dict(self.state)),
            patch.object(release, "verify_destinations"),
            patch.object(release, "verify_tag"),
            patch.object(release, "run", side_effect=self.run),
            patch.dict(
                os.environ,
                {
                    "GITHUB_ACTIONS": "true",
                    "RUNNER_ENVIRONMENT": "github-hosted",
                    "TOK_EXPECTED_TEAM_ID": "FIXTURE",
                },
                clear=True,
            ),
        ):
            release.prepare(publish=publish)

    def commands(self, *names):
        return [call for call in self.calls if call[0] in names]


class CIReleaseTests(unittest.TestCase):
    def test_signing_setup_refuses_local_machine(self):
        with (
            patch.dict(os.environ, {}, clear=True),
            self.assertRaisesRegex(RuntimeError, "disposable"),
        ):
            signing.prepare()

    def test_signing_setup_requires_expected_secret_names(self):
        with (
            tempfile.TemporaryDirectory() as directory,
            patch.dict(
                os.environ,
                {
                    "GITHUB_ACTIONS": "true",
                    "RUNNER_ENVIRONMENT": "github-hosted",
                    "RUNNER_TEMP": directory,
                },
                clear=True,
            ),
            self.assertRaisesRegex(
                RuntimeError,
                "DEVELOPER_ID_CERTIFICATE_BASE64.*SPARKLE_ED_PRIVATE_KEY",
            ),
        ):
            signing.prepare()

    def test_publish_refuses_local_machine(self):
        with (
            patch.dict(os.environ, {}, clear=True),
            patch.object(release, "run") as run,
            self.assertRaisesRegex(RuntimeError, "GitHub-hosted"),
        ):
            release.prepare(publish=True)
        run.assert_not_called()

    def test_publish_configuration_accepts_detached_tag_on_origin_main_and_resolves_hosting(
        self,
    ):
        project = (ROOT / "project.yml").read_text()
        version = project.split("MARKETING_VERSION: '", 1)[1].split("'", 1)[0]
        commit = "c" * 40
        hosting_sha = "d" * 40

        def fake_run(args, *unused, **kwargs):
            if args[:3] == ["gh", "api", "repos/owner/releases/git/ref/heads/main"]:
                return subprocess.CompletedProcess(
                    args, 0, json.dumps({"object": {"sha": hosting_sha}}), ""
                )
            if args == ["git", "rev-parse", "HEAD"]:
                return subprocess.CompletedProcess(args, 0, commit + "\n", "")
            if args == ["git", "status", "--porcelain"]:
                return subprocess.CompletedProcess(args, 0, "", "")
            if args[:3] == ["git", "remote", "get-url"]:
                return subprocess.CompletedProcess(
                    args, 0, "https://github.com/owner/source.git\n", ""
                )
            if args == ["git", "branch", "--show-current"]:
                return subprocess.CompletedProcess(args, 0, "\n", "")
            if args[:3] == ["git", "merge-base", "--is-ancestor"]:
                return subprocess.CompletedProcess(args, 0, "", "")
            raise AssertionError(f"Unexpected command: {args}")

        with (
            patch.dict(
                os.environ,
                {
                    "GITHUB_REPOSITORY": "owner/source",
                    "TOK_RELEASE_REPOSITORY": "owner/releases",
                },
                clear=True,
            ),
            patch.object(release, "run", side_effect=fake_run),
        ):
            state = release.configuration(allow_detached=True, resolve_hosting=True)
        self.assertEqual(state["tag"], "v" + version)
        self.assertEqual(state["hosting_commit"], hosting_sha)
        self.assertEqual(state["source_commit"], commit)

    def test_publish_configuration_rejects_commit_outside_origin_main(self):
        project = (ROOT / "project.yml").read_text()
        version = project.split("MARKETING_VERSION: '", 1)[1].split("'", 1)[0]
        commit = "c" * 40

        def fake_run(args, *unused, **kwargs):
            if args == ["git", "rev-parse", "HEAD"]:
                return subprocess.CompletedProcess(args, 0, commit + "\n", "")
            if args == ["git", "status", "--porcelain"]:
                return subprocess.CompletedProcess(args, 0, "", "")
            if args[:3] == ["git", "remote", "get-url"]:
                return subprocess.CompletedProcess(
                    args, 0, "https://github.com/owner/source.git\n", ""
                )
            if args == ["git", "branch", "--show-current"]:
                return subprocess.CompletedProcess(args, 0, "\n", "")
            if args[:3] == ["git", "merge-base", "--is-ancestor"]:
                return subprocess.CompletedProcess(args, 1, "", "")
            raise AssertionError(f"Unexpected command: {args}")

        with (
            patch.dict(
                os.environ,
                {
                    "GITHUB_REPOSITORY": "owner/source",
                    "TOK_RELEASE_REPOSITORY": "owner/releases",
                    "TOK_RELEASE_TAG": "v" + version,
                    "TOK_RELEASE_HOSTING_COMMIT": "d" * 40,
                },
                clear=True,
            ),
            patch.object(release, "run", side_effect=fake_run),
            self.assertRaisesRegex(RuntimeError, "origin/main"),
        ):
            release.configuration(allow_detached=True)

    def test_publish_builds_notarizes_then_uploads_all_four_assets_as_latest(self):
        with tempfile.TemporaryDirectory() as directory:
            fixture = ReleaseFixture(Path(directory))
            fixture.prepare(publish=True)
            notarize = ["bash", "Scripts/notarize_distribution.sh"]
            *steps, published = fixture.commands("make", "bash", "gh")
            self.assertEqual(
                steps,
                [
                    ["make", "distribute"],
                    [*notarize, "app"],
                    ["make", "containers"],
                    [*notarize, "dmg"],
                ],
            )
            self.assertEqual(published[:4], ["gh", "release", "create", "v1.2.3"])
            self.assertIn("--latest", published)
            for asset in ["Tok.dmg", "Tok.zip", "appcast.xml", "checksums.txt"]:
                self.assertTrue(any(arg.endswith(asset) for arg in published), asset)
            saved = json.loads((fixture.root / "build/release-state.json").read_text())
            self.assertEqual(saved["stage"], "published")

    def test_release_stops_before_publication_when_a_verified_output_is_wrong(self):
        wrong_outputs = [
            ("architectures", "arm64 x86_64", "only arm64 code"),
            ("appcast", feed(item(MINIMUM)), "hardwareRequirements"),
            ("image_payload", b"stale", "Disk image"),
        ]
        for publish in [True, False]:
            for name, value, message in wrong_outputs:
                with (
                    self.subTest(publish=publish, output=name),
                    tempfile.TemporaryDirectory() as directory,
                ):
                    fixture = ReleaseFixture(Path(directory))
                    setattr(fixture, name, value)
                    with self.assertRaisesRegex(RuntimeError, message):
                        fixture.prepare(publish=publish)
                    self.assertEqual(fixture.commands("gh"), [])
                    manifest = fixture.root / "build/release-assets/release-manifest.json"
                    self.assertFalse(manifest.exists())

    def test_untrusted_tag_is_rejected_before_running_commands(self):
        with (
            patch.dict(
                os.environ,
                {
                    "TOK_RELEASE_TAG": "v1.2.3; command",
                    "GITHUB_REPOSITORY": "owner/repo",
                },
            ),
            patch.object(release, "run") as run,
        ):
            with self.assertRaisesRegex(RuntimeError, "version tag"):
                release.configuration()
            run.assert_not_called()

    def test_binary_hosting_must_be_public(self):
        state = {
            "source_repository": "owner/source",
            "hosting_repository": "owner/releases",
        }
        responses = [
            {"private": False, "full_name": "owner/source"},
            {"private": True, "full_name": "owner/releases"},
        ]
        with (
            patch.object(
                release,
                "run",
                side_effect=[
                    subprocess.CompletedProcess([], 0, json.dumps(r), "") for r in responses
                ],
            ),
            self.assertRaisesRegex(RuntimeError, "must be public"),
        ):
            release.verify_destinations(state)

    def test_public_source_is_accepted(self):
        state = {
            "source_repository": "owner/source",
            "hosting_repository": "owner/releases",
            "hosting_commit": "a" * 40,
        }
        responses = [
            {"private": False, "full_name": "owner/source"},
            {"private": False, "full_name": "owner/releases"},
        ]
        with patch.object(
            release,
            "run",
            side_effect=[
                subprocess.CompletedProcess([], 0, json.dumps(r), "") for r in responses
            ]
            + [subprocess.CompletedProcess([], 0, json.dumps({"sha": "a" * 40}), "")],
        ):
            release.verify_destinations(state)

    def test_local_staging_never_creates_draft_before_artifact_validation(self):
        with tempfile.TemporaryDirectory() as directory:
            state = {
                "hosting_repository": "owner/releases",
                "tag": "v1.2.3",
                "feed_url": "https://github.com/owner/releases/releases/latest/download/appcast.xml",
            }
            with (
                patch.object(release, "ROOT", Path(directory)),
                patch.object(release, "configuration", return_value=state),
                patch.object(release, "verify_destinations"),
                patch.object(release, "run") as run,
                self.assertRaises(FileNotFoundError),
            ):
                release.prepare(publish=False)
            run.assert_not_called()

    def test_update_security_flags_must_be_true_booleans(self):
        for key in ["SURequireSignedFeed", "SUVerifyUpdateBeforeExtraction"]:
            for value in [False, None, 1, "true"]:
                info = {
                    "SURequireSignedFeed": True,
                    "SUVerifyUpdateBeforeExtraction": True,
                }
                info[key] = value
                with (
                    self.subTest(key=key, value=value),
                    self.assertRaisesRegex(RuntimeError, "signed feeds"),
                ):
                    release.verify_update_flags(info)

    def test_minimum_macos_follows_the_project_deployment_target(self):
        self.assertEqual(release.MINIMUM_MACOS, "26.0")
        release.verify_platform(["arm64"], {"LSMinimumSystemVersion": "26.0"})
        for architectures, minimum in [
            (["arm64", "x86_64"], "26.0"),
            (["x86_64"], "26.0"),
            ([], "26.0"),
            (["arm64"], "15.0"),
            (["arm64"], None),
        ]:
            with (
                self.subTest(architectures=architectures, minimum=minimum),
                self.assertRaisesRegex(RuntimeError, "only arm64 code and declare macOS 26.0"),
            ):
                release.verify_platform(
                    architectures, {"LSMinimumSystemVersion": minimum}
                )

    def test_appcast_update_must_carry_its_own_minimum_and_arm64_requirement(self):
        older = MINIMUM.replace(release.MINIMUM_MACOS, "15.0")
        intel = ARM64.replace("arm64", "x86_64")
        with tempfile.TemporaryDirectory() as directory:
            appcast = Path(directory) / "appcast.xml"
            for valid in [
                feed(item(MINIMUM, ARM64)) + "<!-- sparkle-signatures: -->",
                feed(item(MINIMUM, ARM64.replace("arm64", "\n  arm64\n"))),
            ]:
                appcast.write_text(valid)
                release.verify_appcast(appcast, "20")
            for case, invalid, message in [
                ("no minimum", feed(item(ARM64)), "minimumSystemVersion"),
                ("older minimum", feed(item(older, ARM64)), "minimumSystemVersion"),
                (
                    "minimum in a comment",
                    feed(item(older, f"<!--{MINIMUM}-->", ARM64)),
                    "minimumSystemVersion",
                ),
                ("no hardware", feed(item(MINIMUM)), "hardwareRequirements"),
                ("Intel", feed(item(MINIMUM, intel)), "hardwareRequirements"),
                (
                    "arm64 in a comment",
                    feed(item(MINIMUM, intel, f"<!--{ARM64}-->")),
                    "hardwareRequirements",
                ),
                (
                    "arm64 in a description",
                    feed(item(MINIMUM, f"<description>{ARM64}</description>")),
                    "hardwareRequirements",
                ),
                (
                    "conflicting hardware",
                    feed(item(MINIMUM, ARM64, intel)),
                    "hardwareRequirements",
                ),
                (
                    "another update",
                    feed(item(MINIMUM), item(MINIMUM, ARM64, build="19")),
                    "exactly one update",
                ),
                ("no update", feed(), "exactly one update"),
                ("another build", feed(item(MINIMUM, ARM64, build="19")), "sparkle:version"),
                ("not XML", "synthetic signed feed", "not valid XML"),
            ]:
                appcast.write_text(invalid)
                with (
                    self.subTest(case=case),
                    self.assertRaisesRegex(RuntimeError, message),
                ):
                    release.verify_appcast(appcast, "20")

    @unittest.skipUnless(shutil.which("hdiutil"), "Disk images need macOS.")
    def test_disk_image_must_contain_the_verified_app_and_is_always_detached(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            app = root / "source/Tok.app"
            app.mkdir(parents=True)
            (app / "payload").write_bytes(b"verified")
            image = root / "Tok.dmg"
            release.run(
                ["hdiutil", "create", "-volname", "TokImageTest", "-srcfolder"]
                + [app.parent, "-fs", "APFS", "-format", "ULFO", image],
                60,
            )
            release.verify_disk_image(app, image)
            (app / "payload").write_bytes(b"rebuilt")
            with self.assertRaisesRegex(RuntimeError, "Disk image"):
                release.verify_disk_image(app, image)
            attached = release.run(["hdiutil", "info"], 30).stdout
            self.assertNotIn(str(image), attached)

    def test_wrong_zip_is_rejected_before_code_verification(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            app = root / "Tok.app"
            app.mkdir()
            (app / "payload").write_bytes(b"current")
            archive = root / "Tok.zip"
            with zipfile.ZipFile(archive, "w") as zipped:
                zipped.writestr("Tok.app/payload", b"stale")

            def run(args, *unused):
                self.assertEqual(args[0], "ditto")
                with zipfile.ZipFile(args[3]) as zipped:
                    zipped.extractall(args[4])
                return subprocess.CompletedProcess(args, 0, "", "")

            with (
                patch.object(release, "run", side_effect=run) as calls,
                self.assertRaisesRegex(RuntimeError, "exact verified"),
            ):
                release.verify_update_archive(app, archive)
            self.assertEqual(calls.call_count, 1)

    def test_local_stage_success_preserves_archive_hash_and_never_mutates_github(self):
        with tempfile.TemporaryDirectory() as directory:
            fixture = ReleaseFixture(Path(directory))
            fixture.prepare(publish=False)
            self.assertEqual(fixture.commands("make", "bash", "gh"), [])
            assets = fixture.root / "build/release-assets"
            manifest = json.loads((assets / "release-manifest.json").read_text())
            self.assertEqual(manifest["stage"], "local-assets-ready")
            self.assertEqual(
                manifest["artifact_sha256"]["Tok.zip"],
                hashlib.sha256(fixture.archive.read_bytes()).hexdigest(),
            )
            self.assertFalse((fixture.root / "build/release-state.json").exists())

    def test_timeout_stops_child_after_parent_exits_on_interrupt(self):
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "child-survived"
            child = (
                "import signal,time; from pathlib import Path; "
                "signal.signal(signal.SIGINT, signal.SIG_IGN); "
                f"time.sleep(1.5); Path({str(marker)!r}).write_text('survived')"
            )
            parent = (
                "import subprocess,sys,time; "
                f"subprocess.Popen([sys.executable, '-c', {child!r}]); time.sleep(20)"
            )
            with self.assertRaisesRegex(RuntimeError, "second limit"):
                release.run([sys.executable, "-c", parent], seconds=0.3, grace=0.5)
            time.sleep(2)
            self.assertFalse(
                marker.exists(), "A descendant survived the timeout cleanup"
            )

    def test_existing_tag_must_resolve_to_recorded_commit(self):
        state = {
            "hosting_repository": "owner/releases",
            "tag": "v1.2.3",
            "hosting_commit": "a" * 40,
        }
        for kind in ["commit", "tag"]:
            with self.subTest(kind=kind):
                first = subprocess.CompletedProcess(
                    [],
                    0,
                    "HTTP/2.0 200 OK\n\n"
                    + json.dumps({"object": {"type": kind, "sha": "b" * 40}}),
                    "",
                )
                annotated = subprocess.CompletedProcess(
                    [],
                    0,
                    json.dumps({"object": {"type": "commit", "sha": "c" * 40}}),
                    "",
                )
                with (
                    patch.object(release, "run", side_effect=[first, annotated]),
                    self.assertRaisesRegex(RuntimeError, "does not match"),
                ):
                    release.verify_tag(state)

    def test_missing_tag_requires_explicit_not_found_response(self):
        state = {
            "hosting_repository": "owner/releases",
            "tag": "v1.2.3",
            "hosting_commit": "a" * 40,
        }
        for status, permitted in [(404, True), (401, False), (500, False)]:
            with (
                self.subTest(status=status),
                patch.object(
                    release,
                    "run",
                    return_value=subprocess.CompletedProcess(
                        [], 1, f"HTTP/2.0 {status} Error\n\n{{}}", ""
                    ),
                ),
            ):
                if permitted:
                    release.verify_tag(state)
                else:
                    with self.assertRaisesRegex(RuntimeError, "Could not verify"):
                        release.verify_tag(state)

    def test_notary_invocation_uses_remaining_poll_budget(self):
        with (
            patch.object(release.time, "monotonic", side_effect=[0, 280]),
            patch.object(
                release, "run", return_value=subprocess.CompletedProcess([], 0)
            ) as run,
        ):
            release.notarize("app")
            self.assertEqual(run.call_args.args[1], 20)

    def test_recovery_bundle_excludes_credentials(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "build/package").mkdir(parents=True)
            (root / "build/package/Tok.dmg").write_bytes(b"fixture")
            state_path = root / "build/release-state.json"
            state_path.write_text('{"stage":"dmg"}')
            (root / "private.key").write_text("not a real key")
            with (
                patch.object(release, "ROOT", root),
                patch.object(release, "STATE", state_path),
            ):
                release.bundle()
                with tarfile.open(root / "build/release-recovery.tar") as archive:
                    self.assertNotIn("private.key", archive.getnames())
                    self.assertIn("build/release-state.json", archive.getnames())

    def test_restore_rejects_traversal_and_external_links(self):
        for name, link in [
            ("build/package/../../escape", None),
            ("build/distribution/link", "../../Scripts"),
        ]:
            with self.subTest(name=name), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                path = root / "fixture.tar"
                with tarfile.open(path, "w") as archive:
                    entry = tarfile.TarInfo(name)
                    if link:
                        entry.type = tarfile.SYMTYPE
                        entry.linkname = link
                        archive.addfile(entry)
                    else:
                        entry.size = 1
                        archive.addfile(entry, io.BytesIO(b"x"))
                with (
                    patch.object(release, "ROOT", root),
                    self.assertRaises(RuntimeError),
                ):
                    release.restore(path)


if __name__ == "__main__":
    unittest.main()

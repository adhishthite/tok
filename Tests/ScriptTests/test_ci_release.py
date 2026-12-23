# Copyright 2026 Adhish Thite
# SPDX-License-Identifier: Apache-2.0

import hashlib
import importlib.util
import io
import json
import os
import plistlib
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

    def test_publish_uploads_all_four_assets_as_latest(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            app = root / "build/distribution/Tok.app"
            (app / "Contents").mkdir(parents=True)
            state = {
                "hosting_repository": "owner/releases",
                "hosting_commit": "d" * 40,
                "source_repository": "owner/source",
                "source_commit": "a" * 40,
                "tag": "v1.2.3",
                "version": "1.2.3",
                "build": "20",
                "stage": "assets",
                "feed_url": "https://github.com/owner/releases/releases/latest/download/appcast.xml",
            }
            info = {
                "CFBundleShortVersionString": "1.2.3",
                "CFBundleVersion": "20",
                "TokSourceRevision": "a" * 12,
                "SUFeedURL": state["feed_url"],
                "LSMinimumSystemVersion": release.MINIMUM_MACOS,
                "SURequireSignedFeed": True,
                "SUVerifyUpdateBeforeExtraction": True,
            }
            (app / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
            package = root / "build/package"
            package.mkdir()
            (package / "Tok.dmg").write_bytes(b"synthetic dmg")
            archive = package / "Tok-distribution.zip"
            with zipfile.ZipFile(archive, "w") as zipped:
                zipped.write(app / "Contents/Info.plist", "Tok.app/Contents/Info.plist")
            published_calls = []

            def fake_run(args, *unused, **kwargs):
                command = str(args[0])
                if command == "gh":
                    published_calls.append([str(a) for a in args])
                if command == "ditto":
                    with zipfile.ZipFile(args[3]) as zipped:
                        zipped.extractall(args[4])
                if Path(command).name == "generate_appcast":
                    Path(args[args.index("-o") + 1]).write_text(
                        "synthetic signed feed <sparkle:minimumSystemVersion>"
                        f"{release.MINIMUM_MACOS}</sparkle:minimumSystemVersion>"
                        "<sparkle:hardwareRequirements>arm64"
                        "</sparkle:hardwareRequirements>"
                    )
                return subprocess.CompletedProcess(
                    args,
                    0,
                    "arm64" if command == "lipo" else "signature",
                    "TeamIdentifier=FIXTURE" if command == "codesign" else "",
                )

            with (
                patch.object(release, "ROOT", root),
                patch.object(release, "STATE", root / "build/release-state.json"),
                patch.object(release, "preflight", return_value=dict(state)),
                patch.object(release, "verify_tag"),
                patch.object(release, "run", side_effect=fake_run),
                patch.dict(
                    os.environ,
                    {
                        "GITHUB_ACTIONS": "true",
                        "RUNNER_ENVIRONMENT": "github-hosted",
                        "TOK_EXPECTED_TEAM_ID": "FIXTURE",
                        "TOK_SPARKLE_KEY_FILE": "/tmp/fake-sparkle.key",
                    },
                    clear=True,
                ),
            ):
                release.prepare(publish=True)
            self.assertEqual(len(published_calls), 1)
            gh_args = published_calls[0]
            self.assertEqual(gh_args[:4], ["gh", "release", "create", "v1.2.3"])
            self.assertIn("--latest", gh_args)
            for asset in ["Tok.dmg", "Tok.zip", "appcast.xml", "checksums.txt"]:
                self.assertTrue(any(arg.endswith(asset) for arg in gh_args), asset)
            saved = json.loads((root / "build/release-state.json").read_text())
            self.assertEqual(saved["stage"], "published")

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

    def test_resuming_dmg_does_not_rebuild_or_resubmit_app(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            state_path = root / "state.json"
            state = {
                "hosting_commit": "a" * 40,
                "source_commit": "b" * 40,
                "source_repository": "owner/repo",
                "feed_url": "https://github.com/owner/releases/releases/latest/download/appcast.xml",
                "version": "1.2.3",
                "build": "7",
                "stage": "dmg",
                "hosting_repository": "owner/releases",
                "tag": "v1.2.3",
            }
            state_path.write_text(json.dumps(state))

            def run(args, *unused, **kwargs):
                result = (
                    "git@github.com:owner/repo.git"
                    if args[:2] == ["git", "remote"]
                    else state["hosting_commit"]
                    if args[0] == "git"
                    else json.dumps(
                        {"isDraft": True, "targetCommitish": state["hosting_commit"]}
                    )
                )
                return subprocess.CompletedProcess(args, 0, result, "")

            with (
                patch.object(release, "STATE", state_path),
                patch.object(release, "require_draft_authorization"),
                patch.object(release, "configuration", return_value=state),
                patch.object(release, "verify_destinations"),
                patch.object(release, "verify_tag"),
                patch.object(release, "run", side_effect=run) as calls,
                patch.object(
                    release, "notarize", side_effect=RuntimeError("pending")
                ) as notarize,
            ):
                with self.assertRaisesRegex(RuntimeError, "pending"):
                    release.prepare(resume=True)
                notarize.assert_called_once_with("dmg")
                self.assertFalse(
                    any(call.args[0][0] == "make" for call in calls.call_args_list)
                )
                self.assertEqual(json.loads(state_path.read_text())["stage"], "dmg")

    def test_prepare_and_resume_require_exact_draft_authorization_before_commands(self):
        for resume in [False, True]:
            with (
                self.subTest(resume=resume),
                patch.dict(
                    os.environ,
                    {
                        "TOK_RELEASE_REPOSITORY": "owner/releases",
                        "TOK_RELEASE_TAG": "v1.2.3",
                        "TOK_RELEASE_HOSTING_COMMIT": "a" * 40,
                        "TOK_RELEASE_DRAFT_AUTHORIZATION": "owner/releases:v1.2.3:wrong",
                    },
                    clear=True,
                ),
                patch.object(release, "run") as run,
                self.assertRaisesRegex(RuntimeError, "Explicit authorization"),
            ):
                release.prepare(resume=resume)
            run.assert_not_called()

    def test_exact_draft_authorization_is_scoped_to_target(self):
        with patch.dict(
            os.environ,
            {
                "TOK_RELEASE_REPOSITORY": "owner/releases",
                "TOK_RELEASE_TAG": "v1.2.3",
                "TOK_RELEASE_HOSTING_COMMIT": "a" * 40,
                "TOK_RELEASE_DRAFT_AUTHORIZATION": "owner/releases:v1.2.3:" + "a" * 40,
            },
            clear=True,
        ):
            release.require_draft_authorization()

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
                release.prepare(local_only=True)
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

    def test_appcast_must_carry_the_minimum_system_version_and_arm64(self):
        minimum = "<sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>"
        older = minimum.replace("26.0", "15.0")
        arm64 = "<sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>"
        with tempfile.TemporaryDirectory() as directory:
            appcast = Path(directory) / "appcast.xml"
            appcast.write_text(f"<item>{minimum}{arm64}</item>")
            release.verify_appcast_minimum(appcast)
            for stale, message in [
                (arm64, "minimum"),
                (older + arm64, "minimum"),
                (minimum, "hardware requirement"),
                (minimum + arm64.replace("arm64", "x86_64"), "hardware requirement"),
            ]:
                appcast.write_text(f"<item>{stale}</item>")
                with (
                    self.subTest(stale=stale),
                    self.assertRaisesRegex(RuntimeError, message),
                ):
                    release.verify_appcast_minimum(appcast)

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
            root = Path(directory)
            app = root / "build/distribution/Tok.app"
            (app / "Contents").mkdir(parents=True)
            state = {
                "hosting_repository": "owner/releases",
                "source_commit": "a" * 40,
                "tag": "v1.2.3",
                "version": "1.2.3",
                "build": "8",
                "feed_url": "https://github.com/owner/releases/releases/latest/download/appcast.xml",
            }
            info = {
                "CFBundleShortVersionString": "1.2.3",
                "CFBundleVersion": "8",
                "TokSourceRevision": "a" * 12,
                "SUFeedURL": state["feed_url"],
                "LSMinimumSystemVersion": release.MINIMUM_MACOS,
                "SURequireSignedFeed": True,
                "SUVerifyUpdateBeforeExtraction": True,
            }
            (app / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
            package = root / "build/package"
            package.mkdir()
            (package / "Tok.dmg").write_bytes(b"synthetic dmg")
            archive = package / "Tok-distribution.zip"
            with zipfile.ZipFile(archive, "w") as zipped:
                zipped.write(app / "Contents/Info.plist", "Tok.app/Contents/Info.plist")

            def run(args, *unused):
                command = str(args[0])
                self.assertNotEqual(command, "gh")
                if command == "ditto":
                    with zipfile.ZipFile(args[3]) as zipped:
                        zipped.extractall(args[4])
                if Path(command).name == "generate_appcast":
                    Path(args[args.index("-o") + 1]).write_text(
                        "synthetic signed feed <sparkle:minimumSystemVersion>"
                        f"{release.MINIMUM_MACOS}</sparkle:minimumSystemVersion>"
                        "<sparkle:hardwareRequirements>arm64"
                        "</sparkle:hardwareRequirements>"
                    )
                return subprocess.CompletedProcess(
                    args,
                    0,
                    "arm64" if command == "lipo" else "signature",
                    "TeamIdentifier=FIXTURE" if command == "codesign" else "",
                )

            with (
                patch.object(release, "ROOT", root),
                patch.object(release, "configuration", return_value=state),
                patch.object(release, "verify_destinations"),
                patch.object(release, "run", side_effect=run),
                patch.dict(os.environ, {"TOK_EXPECTED_TEAM_ID": "FIXTURE"}, clear=True),
            ):
                release.prepare(local_only=True)
            assets = root / "build/release-assets"
            manifest = json.loads((assets / "release-manifest.json").read_text())
            self.assertEqual(manifest["stage"], "local-assets-ready")
            self.assertEqual(
                manifest["artifact_sha256"]["Tok.zip"],
                hashlib.sha256(archive.read_bytes()).hexdigest(),
            )
            self.assertFalse((root / "build/release-state.json").exists())

    def test_timeout_stops_child_after_parent_exits_on_interrupt(self):
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "child-survived"
            child = (
                "import signal,time; from pathlib import Path; "
                "signal.signal(signal.SIGINT, signal.SIG_IGN); "
                f"time.sleep(6); Path({str(marker)!r}).write_text('survived')"
            )
            parent = (
                "import subprocess,sys,time; "
                f"subprocess.Popen([sys.executable, '-c', {child!r}]); time.sleep(20)"
            )
            with self.assertRaisesRegex(RuntimeError, "second limit"):
                release.run([sys.executable, "-c", parent], seconds=0.3)
            time.sleep(1.2)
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

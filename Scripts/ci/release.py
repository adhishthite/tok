# Copyright 2026 Adhish Thite
# SPDX-License-Identifier: Apache-2.0

"""Stage verified local assets, prepare a draft, or publish a CI release."""

import contextlib
import hashlib
import json
import os
import plistlib
import posixpath
import re
import shutil
import signal
import stat
import subprocess
import sys
import tarfile
import tempfile
import time
import zipfile
from pathlib import Path
from urllib.parse import urlparse

ROOT = Path(__file__).resolve().parents[2]
STATE = ROOT / "build/release-state.json"
BIN = ROOT / "build/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin"
MINIMUM_MACOS = re.search(
    r"MACOSX_DEPLOYMENT_TARGET:\s*'([^']+)'", (ROOT / "project.yml").read_text()
).group(1)


def run(arguments, seconds=120, accepted=(0,)):
    environment = os.environ.copy()
    if Path(arguments[0]).name != "gh":
        environment.pop("GH_TOKEN", None)
        environment.pop("GITHUB_TOKEN", None)
    process = subprocess.Popen(
        [str(value) for value in arguments],
        cwd=ROOT,
        env=environment,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        start_new_session=True,
    )
    try:
        stdout, stderr = process.communicate(timeout=seconds)
    except subprocess.TimeoutExpired:
        # Give nested deadline supervisors a chance to forward the interrupt to
        # their own sessions, then kill any members left in this process group.
        with contextlib.suppress(ProcessLookupError):
            os.killpg(process.pid, signal.SIGINT)
        try:
            process.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            pass
        finally:
            with contextlib.suppress(ProcessLookupError):
                os.killpg(process.pid, signal.SIGKILL)
            process.wait(timeout=5)
            process.stdout.close()
            process.stderr.close()
        raise RuntimeError(
            f"{Path(arguments[0]).name} exceeded its {seconds:g}-second limit; command output withheld."
        ) from None
    result = subprocess.CompletedProcess(arguments, process.returncode, stdout, stderr)
    if result.returncode not in accepted:
        raise RuntimeError(
            f"{Path(arguments[0]).name} exited {result.returncode}. Raw output withheld; preserve recovery files."
        )
    return result


def save(state):
    STATE.parent.mkdir(parents=True, exist_ok=True)
    staged = STATE.with_suffix(".tmp")
    staged.write_text(json.dumps(state, indent=2) + "\n")
    staged.replace(STATE)


def checkout_repository():
    remote = run(["git", "remote", "get-url", "origin"], 5).stdout.strip()
    if remote.startswith("git@github.com:"):
        return remote.split(":", 1)[1].removesuffix(".git")
    parsed = urlparse(remote)
    return (
        parsed.path.lstrip("/").removesuffix(".git")
        if parsed.hostname == "github.com"
        else ""
    )


def require_draft_authorization():
    fields = [
        os.environ.get(name, "")
        for name in [
            "TOK_RELEASE_REPOSITORY",
            "TOK_RELEASE_TAG",
            "TOK_RELEASE_HOSTING_COMMIT",
        ]
    ]
    if not all(fields) or os.environ.get("TOK_RELEASE_DRAFT_AUTHORIZATION") != ":".join(
        fields
    ):
        raise RuntimeError(
            "Explicit authorization for this hosting repository, tag, and draft is required."
        )


def verify_destinations(state):
    # The source repository is public too; only its identity is checked.
    for field in ["source_repository", "hosting_repository"]:
        info = json.loads(run(["gh", "api", "repos/" + state[field]], 30).stdout)
        if info.get("full_name", "").lower() != state[field].lower():
            raise RuntimeError("Release repositories do not match the request.")
        if field == "hosting_repository" and info.get("private"):
            raise RuntimeError("Approved binary hosting must be public.")
    target = json.loads(
        run(
            [
                "gh",
                "api",
                f"repos/{state['hosting_repository']}/commits/{state['hosting_commit']}",
            ],
            30,
        ).stdout
    )
    if target.get("sha") != state["hosting_commit"]:
        raise RuntimeError("Public hosting commit could not be verified.")


def resolve_hosting_commit(repository):
    ref = json.loads(
        run(["gh", "api", f"repos/{repository}/git/ref/heads/main"], 30).stdout
    )
    sha = ref.get("object", {}).get("sha", "")
    if not re.fullmatch(r"[0-9a-f]{40}", sha):
        raise RuntimeError("Could not resolve public hosting main commit.")
    return sha


def configuration(allow_detached=False, resolve_hosting=False):
    project = (ROOT / "project.yml").read_text()
    version = re.search(r"MARKETING_VERSION:\s*'([^']+)'", project).group(1)
    build = re.search(r"CURRENT_PROJECT_VERSION:\s*'(\d+)'", project).group(1)
    tag = os.environ.get("TOK_RELEASE_TAG", "")
    if not tag and allow_detached:
        tag = "v" + version
    source_repository = os.environ.get("GITHUB_REPOSITORY", "")
    repository = os.environ.get("TOK_RELEASE_REPOSITORY", "")
    hosting_commit = os.environ.get("TOK_RELEASE_HOSTING_COMMIT", "")
    if not re.fullmatch(r"v\d+\.\d+\.\d+", tag):
        raise RuntimeError("Use a version tag such as v0.1.0.")
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repository):
        raise RuntimeError("A GitHub repository is required.")
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", source_repository):
        raise RuntimeError("An explicit source repository is required.")
    if source_repository.lower() == repository.lower():
        raise RuntimeError("Source and binary hosting repositories must differ.")
    if tag != "v" + version:
        raise RuntimeError(
            "The release tag must match MARKETING_VERSION in project.yml."
        )
    if not hosting_commit and resolve_hosting:
        hosting_commit = resolve_hosting_commit(repository)
    if not re.fullmatch(r"[0-9a-f]{40}", hosting_commit):
        raise RuntimeError("An exact public hosting commit is required.")
    commit = run(["git", "rev-parse", "HEAD"], 5).stdout.strip()
    if run(["git", "status", "--porcelain"], 5).stdout:
        raise RuntimeError("Release from a clean checkout.")
    if checkout_repository().lower() != source_repository.lower():
        raise RuntimeError("Source repository does not match this checkout.")
    branch = run(["git", "branch", "--show-current"], 5).stdout.strip()
    if allow_detached:
        if branch and branch != "main":
            raise RuntimeError("Release from main or a tag on main.")
        ancestor = run(
            ["git", "merge-base", "--is-ancestor", commit, "origin/main"],
            5,
            accepted=(0, 1),
        )
        if ancestor.returncode != 0:
            raise RuntimeError("Release commit must be reachable from origin/main.")
    else:
        if branch != "main":
            raise RuntimeError("Release from main.")
        if run(["git", "rev-parse", "origin/main"], 5).stdout.strip() != commit:
            raise RuntimeError(
                "Release source must match the fetched origin/main exactly."
            )
    feed_url = os.environ.get("TOK_UPDATE_FEED_URL") or (
        f"https://github.com/{repository}/releases/latest/download/appcast.xml"
    )
    parsed_feed = urlparse(feed_url)
    if (
        parsed_feed.scheme != "https"
        or parsed_feed.netloc != "github.com"
        or parsed_feed.query
        or parsed_feed.fragment
        or not parsed_feed.path.startswith(f"/{repository}/releases/")
        or not parsed_feed.path.endswith(".xml")
    ):
        raise RuntimeError(
            "Feed must be credential-free HTTPS XML in the approved hosting repository."
        )
    return {
        "feed_url": feed_url,
        "source_repository": source_repository,
        "hosting_repository": repository,
        "hosting_commit": hosting_commit,
        "tag": tag,
        "version": version,
        "build": build,
        "source_commit": commit,
        "stage": "build",
    }


def verify_tag(state):
    # Query the remote directly: checkout is shallow and may not contain tags.
    result = run(
        [
            "gh",
            "api",
            f"repos/{state['hosting_repository']}/git/ref/tags/{state['tag']}",
            "--include",
        ],
        30,
        accepted=(0, 1),
    )
    if result.returncode:
        # Only an explicit missing-ref response permits a new tag. Authentication
        # and transport failures must not be mistaken for an absent tag.
        if re.search(r"^HTTP/\S+ 404(?: |$)", result.stdout, re.MULTILINE):
            return
        raise RuntimeError("Could not verify the release tag; no release changes made.")
    payload = result.stdout.split("\r\n\r\n", 1)
    if len(payload) == 1:
        payload = result.stdout.split("\n\n", 1)
    reference = json.loads(payload[-1])["object"]
    for _ in range(8):
        if reference["type"] == "commit":
            if reference["sha"] != state["hosting_commit"]:
                raise RuntimeError(
                    "Existing release tag does not match the recorded hosting commit."
                )
            return
        if reference["type"] != "tag":
            break
        reference = json.loads(
            run(
                [
                    "gh",
                    "api",
                    f"repos/{state['hosting_repository']}/git/tags/{reference['sha']}",
                ],
                30,
            ).stdout
        )["object"]
    raise RuntimeError("Release tag does not resolve to a supported commit reference.")


def preflight(allow_detached=False, resolve_hosting=False):
    state = configuration(
        allow_detached=allow_detached, resolve_hosting=resolve_hosting
    )
    verify_destinations(state)
    verify_tag(state)
    repository = json.loads(
        run(["gh", "api", "repos/" + state["hosting_repository"]], 30).stdout
    )
    if repository.get("private"):
        raise RuntimeError(
            "This hosting setup requires a public repository for anonymous Sparkle downloads."
        )
    existing = run(
        [
            "gh",
            "release",
            "view",
            state["tag"],
            "--repo",
            state["hosting_repository"],
            "--json",
            "isDraft",
        ],
        30,
        accepted=(0, 1),
    )
    if existing.returncode == 0:
        raise RuntimeError(
            "This release already exists. Resume its recorded attempt rather than rebuilding it."
        )
    print("Release version, source, and repository checks passed.")
    return state


def notarize(kind, poll_seconds=300):
    deadline = time.monotonic() + poll_seconds
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise RuntimeError(
                "Apple review polling deadline reached; preserve recovery files."
            )
        result = run(
            ["bash", "Scripts/notarize_distribution.sh", kind],
            min(240, remaining),
            accepted=(0, 75),
        )
        if result.returncode == 0:
            print(f"Accepted and stapled {kind}.", flush=True)
            return
        print(
            f"Apple is reviewing {kind}; the same saved submission will be checked again.",
            flush=True,
        )
        if time.monotonic() + 20 >= deadline:
            raise RuntimeError(
                "Apple review remains pending. Download the recovery artifact and resume this attempt; do not start a fresh release."
            )
        time.sleep(20)


def verify_update_flags(info):
    if any(
        info.get(key) is not True
        for key in ["SURequireSignedFeed", "SUVerifyUpdateBeforeExtraction"]
    ):
        raise RuntimeError(
            "Release requires signed feeds and verification before extraction."
        )


def app_inventory(app):
    inventory = {}
    for path in sorted(app.rglob("*")):
        relative = path.relative_to(app).as_posix()
        if path.is_symlink():
            if not path.resolve().is_relative_to(app.resolve()):
                raise RuntimeError("App contains an external symbolic link.")
            inventory[relative] = ("link", os.readlink(path))
        elif path.is_file():
            inventory[relative] = (
                "file",
                path.stat().st_mode & 0o777,
                hashlib.sha256(path.read_bytes()).hexdigest(),
            )
        elif path.is_dir():
            inventory[relative] = ("directory",)
        else:
            raise RuntimeError("App contains an unsupported filesystem entry.")
    return inventory


def verify_platform(architectures, info):
    if (
        set(architectures) != {"arm64"}
        or info.get("LSMinimumSystemVersion") != MINIMUM_MACOS
    ):
        raise RuntimeError(
            f"Release must contain only arm64 code and declare macOS {MINIMUM_MACOS}."
        )


def verify_appcast_minimum(appcast):
    # Sparkle on an older macOS or an Intel Mac must not offer an update it cannot install.
    feed = appcast.read_text()
    element = f"<sparkle:minimumSystemVersion>{MINIMUM_MACOS}</sparkle:minimumSystemVersion>"
    if element not in feed:
        raise RuntimeError(f"The appcast must declare macOS {MINIMUM_MACOS} as its minimum.")
    # generate_appcast adds this for an app without Intel code and a minimum below macOS 27.
    if "<sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>" not in feed:
        raise RuntimeError("The appcast must declare arm64 as its hardware requirement.")


def verify_update_archive(app, archive):
    # Reject unsafe entries before ditto processes framework symlinks or metadata.
    with zipfile.ZipFile(archive) as zipped:
        entries = zipped.infolist()
        if (
            len(entries) > 20000
            or sum(entry.file_size for entry in entries) > 500000000
        ):
            raise RuntimeError("Update archive is unexpectedly large.")
        for entry in entries:
            parts = entry.filename.split("/")
            if (
                entry.filename.startswith("/")
                or ".." in parts
                or parts[0] not in {"Tok.app", "__MACOSX"}
            ):
                raise RuntimeError("Unsafe update archive path.")
            if stat.S_ISLNK(entry.external_attr >> 16):
                target = zipped.read(entry).decode("utf-8")
                destination = posixpath.normpath(
                    posixpath.join(posixpath.dirname(entry.filename), target)
                )
                if target.startswith("/") or not destination.startswith("Tok.app/"):
                    raise RuntimeError("Unsafe update archive symbolic link.")
    with tempfile.TemporaryDirectory(prefix="tok-archive-check-") as directory:
        run(["ditto", "-x", "-k", archive, directory], 30)
        extracted = Path(directory) / "Tok.app"
        if not extracted.is_dir() or app_inventory(extracted) != app_inventory(app):
            raise RuntimeError(
                "Update ZIP does not contain the exact verified application."
            )
        original_info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
        extracted_info = plistlib.loads(
            (extracted / "Contents/Info.plist").read_bytes()
        )
        if extracted_info != original_info:
            raise RuntimeError("Update ZIP application metadata differs.")
        verify_update_flags(extracted_info)
        run(["codesign", "--verify", "--deep", "--strict", extracted], 30)
        run(["xcrun", "stapler", "validate", extracted], 30)
        run(["spctl", "--assess", "--type", "execute", extracted], 30)


def require_hosted_runner():
    if (
        os.environ.get("GITHUB_ACTIONS") != "true"
        or os.environ.get("RUNNER_ENVIRONMENT") != "github-hosted"
    ):
        raise RuntimeError(
            "Automated publication is restricted to GitHub-hosted runners."
        )


def prepare(resume=False, local_only=False, publish=False):
    if publish:
        require_hosted_runner()
    elif not local_only:
        require_draft_authorization()
    if local_only:
        state = configuration()
        verify_destinations(state)
        for name in ["release-assets", "release-updates"]:
            path = ROOT / "build" / name
            if path.exists() and any(path.iterdir()):
                raise RuntimeError(
                    "Preserve existing staged assets before staging another build."
                )
        state["stage"] = "assets"
    elif publish:
        state = preflight(allow_detached=True, resolve_hosting=True)
        save(state)
    elif resume:
        state = json.loads(STATE.read_text())
        current = configuration()
        for field in [
            "source_repository",
            "source_commit",
            "hosting_repository",
            "hosting_commit",
            "tag",
            "version",
            "build",
            "feed_url",
        ]:
            if current[field] != state[field]:
                raise RuntimeError(
                    "Recovery identity does not match the release request."
                )
        verify_destinations(state)
        verify_tag(state)
        release = json.loads(
            run(
                [
                    "gh",
                    "release",
                    "view",
                    state["tag"],
                    "--repo",
                    state["hosting_repository"],
                    "--json",
                    "isDraft,targetCommitish",
                ],
                30,
            ).stdout
        )
        if (
            not release["isDraft"]
            or release["targetCommitish"] != state["hosting_commit"]
        ):
            raise RuntimeError("Only the matching unpublished draft can be resumed.")
    else:
        if STATE.exists():
            raise RuntimeError("Release state exists; resume the recorded attempt.")
        state = preflight()
        notes = ROOT / "build/release-notes.md"
        notes.parent.mkdir(parents=True, exist_ok=True)
        notes.write_text(
            f"Tok {state['version']} (build {state['build']}).\n\nSigned release preparation in progress.\n"
        )
        run(
            [
                "gh",
                "release",
                "create",
                state["tag"],
                "--repo",
                state["hosting_repository"],
                "--draft",
                "--target",
                state["hosting_commit"],
                "--title",
                "Tok " + state["version"],
                "--notes-file",
                notes,
            ],
            30,
        )
        save(state)
    os.environ["TOK_UPDATE_FEED_URL"] = state["feed_url"]
    build_timeout = 420 if publish else 120
    if state["stage"] == "build":
        print("Building signed release.", flush=True)
        run(["make", "distribute"], build_timeout)
        state["stage"] = "app"
        save(state)
    if state["stage"] == "app":
        if publish:
            notarize("app", poll_seconds=900)
        else:
            notarize("app")
        state["stage"] = "containers"
        save(state)
    if state["stage"] == "containers":
        run(["make", "containers"], 120)
        state["stage"] = "dmg"
        save(state)
    if state["stage"] == "dmg":
        if publish:
            notarize("dmg", poll_seconds=900)
        else:
            notarize("dmg")
        state["stage"] = "assets"
        save(state)
    app = ROOT / "build/distribution/Tok.app"
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    verify_update_flags(info)
    expected = (
        state["version"],
        state["build"],
        state["source_commit"][:12],
        os.environ["TOK_UPDATE_FEED_URL"],
    )
    actual = tuple(
        info.get(key)
        for key in [
            "CFBundleShortVersionString",
            "CFBundleVersion",
            "TokSourceRevision",
            "SUFeedURL",
        ]
    )
    if actual != expected:
        raise RuntimeError("App metadata does not match the release request.")
    architectures = run(
        ["lipo", "-archs", app / "Contents/MacOS/Tok"], 10
    ).stdout.split()
    verify_platform(architectures, info)
    team = os.environ.get("TOK_EXPECTED_TEAM_ID")
    signature = run(["codesign", "-d", "--verbose=4", app], 20)
    if not team or f"TeamIdentifier={team}" not in signature.stderr.splitlines():
        raise RuntimeError("Signing team does not match TOK_EXPECTED_TEAM_ID.")
    for target in [app, ROOT / "build/package/Tok.dmg"]:
        run(["codesign", "--verify", "--deep", "--strict", target], 30)
        run(["xcrun", "stapler", "validate", target], 30)
    run(["spctl", "--assess", "--type", "execute", app], 30)
    run(
        [
            "spctl",
            "--assess",
            "--type",
            "open",
            "--context",
            "context:primary-signature",
            "build/package/Tok.dmg",
        ],
        30,
    )
    assets = ROOT / "build/release-assets"
    updates = ROOT / "build/release-updates"
    assets.mkdir(exist_ok=True)
    updates.mkdir(exist_ok=True)
    shutil.copy2(ROOT / "build/package/Tok-distribution.zip", updates / "Tok.zip")
    verify_update_archive(app, updates / "Tok.zip")
    key = os.environ.get("TOK_SPARKLE_KEY_FILE")
    signing = ["--ed-key-file", key] if key else ["--account", "com.adhishthite.tok"]
    run(
        [
            BIN / "generate_appcast",
            *signing,
            "--maximum-deltas",
            "0",
            "--download-url-prefix",
            f"https://github.com/{state['hosting_repository']}/releases/download/{state['tag']}/",
            "-o",
            assets / "appcast.xml",
            updates,
        ],
        60,
    )
    verify_appcast_minimum(assets / "appcast.xml")
    run([BIN / "sign_update", *signing, "--verify", assets / "appcast.xml"], 30)
    signature = run(
        [BIN / "sign_update", *signing, "-p", updates / "Tok.zip"], 30
    ).stdout.strip()
    os.environ["TOK_TEST_SIGNATURE"] = signature
    try:
        run(
            [
                "swift",
                "Scripts/ci/verify_signature.swift",
                app / "Contents/Info.plist",
                updates / "Tok.zip",
            ],
            30,
        )
    finally:
        os.environ.pop("TOK_TEST_SIGNATURE", None)
    shutil.copy2(updates / "Tok.zip", assets / "Tok.zip")
    shutil.copy2(ROOT / "build/package/Tok.dmg", assets / "Tok.dmg")
    (assets / "checksums.txt").write_text(
        "".join(
            hashlib.sha256((assets / name).read_bytes()).hexdigest()
            + "  "
            + name
            + "\n"
            for name in ["Tok.dmg", "Tok.zip", "appcast.xml"]
        )
    )
    state["artifact_sha256"] = {
        name: hashlib.sha256((assets / name).read_bytes()).hexdigest()
        for name in ["Tok.dmg", "Tok.zip", "appcast.xml", "checksums.txt"]
    }
    if local_only:
        state["stage"] = "local-assets-ready"
        (assets / "release-manifest.json").write_text(
            json.dumps(state, indent=2) + "\n"
        )
        print(
            "Verified assets staged locally. No tag, draft, upload, or publication occurred."
        )
        return
    if publish:
        verify_tag(state)
        notes = ROOT / "build/release-notes.md"
        checksums_text = (assets / "checksums.txt").read_text().strip()
        notes.write_text(
            f"Tok {state['version']} (build {state['build']}).\n\n"
            f"Signed, notarized, and stapled for macOS {MINIMUM_MACOS.split('.')[0]} or later, "
            "on Apple silicon.\n\n"
            f"Source: `{state['source_commit']}`.\n\n"
            "Checksums:\n"
            "```text\n"
            f"{checksums_text}\n"
            "```\n"
        )
        run(
            [
                "gh",
                "release",
                "create",
                state["tag"],
                "--repo",
                state["hosting_repository"],
                "--target",
                state["hosting_commit"],
                "--title",
                "Tok " + state["version"],
                "--notes-file",
                notes,
                "--latest",
                *[
                    assets / name
                    for name in ["Tok.dmg", "Tok.zip", "appcast.xml", "checksums.txt"]
                ],
            ],
            120,
        )
        state["stage"] = "published"
        save(state)
        print(
            f"Published Tok {state['version']} (build {state['build']}) to {state['hosting_repository']}."
        )
        return
    current = json.loads(
        run(
            [
                "gh",
                "release",
                "view",
                state["tag"],
                "--repo",
                state["hosting_repository"],
                "--json",
                "isDraft,targetCommitish",
            ],
            30,
        ).stdout
    )
    if not current["isDraft"] or current["targetCommitish"] != state["hosting_commit"]:
        raise RuntimeError(
            "The release changed during preparation; no assets were replaced."
        )
    verify_tag(state)
    run(
        [
            "gh",
            "release",
            "upload",
            state["tag"],
            "--repo",
            state["hosting_repository"],
            "--clobber",
            *[
                assets / name
                for name in ["Tok.dmg", "Tok.zip", "appcast.xml", "checksums.txt"]
            ],
        ],
        120,
    )
    state["stage"] = "draft-ready"
    save(state)
    notes = ROOT / "build/release-notes.md"
    notes.write_text(
        f"Tok {state['version']} (build {state['build']}).\n\n"
        f"Signed, notarized, and stapled for macOS {MINIMUM_MACOS.split('.')[0]} or later, "
        "on Apple silicon.\n\n"
        f"Source: `{state['source_commit']}`.\n\n"
        "Package verification completed. Review this draft before publishing.\n"
    )
    run(
        [
            "gh",
            "release",
            "edit",
            state["tag"],
            "--repo",
            state["hosting_repository"],
            "--notes-file",
            notes,
        ],
        30,
    )
    print(
        "Verified assets uploaded to the draft release. Publication requires an explicit action."
    )


def bundle():
    if not STATE.exists():
        return
    with tarfile.open(ROOT / "build/release-recovery.tar", "w") as archive:
        for name in [
            "build/release-state.json",
            "build/distribution",
            "build/package",
            "build/notary",
        ]:
            path = ROOT / name
            if path.exists():
                archive.add(path, arcname=name)
    print("Saved release recovery bundle; it contains no staged signing credentials.")


def restore(path):
    # Run only in a fresh checkout of the recorded commit. Existing deliverables
    # must not be overwritten by a recovery archive.
    allowed = (
        "build/release-state.json",
        "build/distribution",
        "build/package",
        "build/notary",
    )
    if any((ROOT / name).exists() for name in allowed):
        raise RuntimeError(
            "Restore into a fresh checkout without existing release output."
        )
    with tarfile.open(path, "r") as archive:
        members = archive.getmembers()
        if (
            len(members) > 20_000
            or sum(member.size for member in members) > 500_000_000
        ):
            raise RuntimeError("Recovery archive is unexpectedly large.")
        for member in members:
            if member.name.startswith("/") or ".." in member.name.split("/"):
                raise RuntimeError("Unsafe recovery archive path.")
            if not any(
                member.name == name or member.name.startswith(name + "/")
                for name in allowed
            ):
                raise RuntimeError("Unexpected recovery archive path.")
            if member.issym() or member.islnk():
                destination = posixpath.normpath(
                    posixpath.join(posixpath.dirname(member.name), member.linkname)
                    if member.issym()
                    else member.linkname
                )
                if not destination.startswith("build/distribution/"):
                    raise RuntimeError(
                        "Recovery links must stay within the app distribution."
                    )
        archive.extractall(ROOT, members=members, filter="data")
    print(
        "Restored release state. Verify its repository, tag, and commit before resuming."
    )


if __name__ == "__main__":
    try:
        {
            "preflight": preflight,
            "prepare": prepare,
            "publish": lambda: prepare(publish=True),
            "stage-assets": lambda: prepare(local_only=True),
            "resume": lambda: prepare(True),
            "bundle": bundle,
            "restore": lambda: restore(sys.argv[2]),
        }[sys.argv[1]]()
    except (
        RuntimeError,
        OSError,
        ValueError,
        KeyError,
        AttributeError,
        IndexError,
        subprocess.TimeoutExpired,
    ) as error:
        print(
            str(error)
            if isinstance(error, RuntimeError)
            else "Release stopped; preserve recovery artifacts and inspect the recorded stage.",
            file=sys.stderr,
        )
        sys.exit(1)

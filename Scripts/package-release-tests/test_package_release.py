"""Tests for Scripts/package-release.sh.

They run the real script in a scratch copy of the repository whose run.sh
makes a minimal WorkFlow.app, with stand-ins for the commands that need a
keychain or Apple's services (security, codesign, xcrun, spctl). Every other
command, including ditto, xattr, PlistBuddy and shasum, is the real one.

Intents under test:
- Self-signed releases: WorkFlow ships before it pays for Apple's Developer
  Program, signed only with its own certificate (never another project's), and
  without asking Apple to notarize it.
- The notarized route stays as it was, so it can be switched back on later.
- Every shipped app carries LICENSE and NOTICE, which the MIT and Apache-2.0
  licenses of WorkFlow and the code it bundles require.
- Each release writes a Homebrew cask for picturesuo/homebrew-tap that points
  at that release's archive.
- That cask's full removal (zap) also takes the data of WorkFlow's old names,
  Chat and GlowScribe, and never FluidAudio's folder, which other apps may use.
"""

import hashlib
import os
import re
import shutil
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent.parent
REPO = SCRIPTS.parent
SCRIPT = SCRIPTS / "package-release.sh"
CASK_TEMPLATE = SCRIPTS / "homebrew" / "workflow.rb.in"
ENTITLEMENTS = REPO / "OpenSuperWhisper" / "OpenSuperWhisper.entitlements"


def pinned_fingerprint():
    match = re.search(
        r"^workflow_release_certificate_sha1=([0-9A-F]{40})$",
        SCRIPT.read_text(),
        re.MULTILINE,
    )
    assert match, "package-release.sh must pin a 40-digit SHA-1 fingerprint"
    return match.group(1)


WORKFLOW_CERTIFICATE = "WorkFlow Local Development Code Signing"
OTHER_CERTIFICATE = "Another App Local Development Code Signing"
OTHER_FINGERPRINT = "5D41402ABC4B2A76B9719D911017C592AE0A3B21"
DEVELOPER_ID = "Developer ID Application: Example Maker (AB12CD34EF)"
DEVELOPER_ID_FINGERPRINT = "0F1E2D3C4B5A69788796A5B4C3D2E1F00F1E2D3C"


def find_identity_output(entries, trusted):
    """The layout `security find-identity -p codesigning` prints.

    `trusted` lists the entries this Mac trusts, which alone appear under
    "Valid identities only".
    """
    lines = ["Policy: Code Signing", "  Matching identities"]
    for number, (fingerprint, name) in enumerate(entries, start=1):
        lines.append(f'  {number}) {fingerprint} "{name}"')
    lines.append(f"     {len(entries)} identities found")
    lines.append("")
    lines.append("  Valid identities only")
    lines.extend(valid_identity_lines(trusted))
    return "\n".join(lines) + "\n"


def valid_identity_output(trusted):
    """The layout `security find-identity -v -p codesigning` prints."""
    return "\n".join(valid_identity_lines(trusted)) + "\n"


def valid_identity_lines(trusted):
    lines = [f'  {number}) {fingerprint} "{name}"' for number, (fingerprint, name) in enumerate(trusted, start=1)]
    lines.append(f"     {len(trusted)} valid identities found")
    return lines


STANDIN = textwrap.dedent(
    """\
    #!/bin/zsh
    print -r -- "${0:t} $*" >> "$STANDIN_LOG"
    case "${0:t}" in
        security)
            # Untrusted self-made certificates appear only without -v.
            if [[ " $* " == *" -v "* ]]; then
                cat "$STANDIN_DIR/identities-valid.txt"
            else
                cat "$STANDIN_DIR/identities.txt"
            fi
            ;;
        codesign)
            if [[ " $* " == *" -r- "* ]]; then
                cat "$STANDIN_DIR/requirement.txt"
            fi
            ;;
    esac
    exit 0
    """
)

FAKE_RUN_SH = textwrap.dedent(
    """\
    #!/bin/zsh
    set -euo pipefail
    app="build/Build/Products/Release/WorkFlow.app"
    mkdir -p "$app/Contents/MacOS"
    print -r -- "#!/bin/sh" > "$app/Contents/MacOS/WorkFlow"
    /usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string $FAKE_APP_VERSION" \\
        -c "Add :CFBundleIdentifier string com.picturesuo.WorkFlow" \\
        "$app/Contents/Info.plist" >/dev/null
    mkdir -p "$app/Contents/Resources"
    for notice_file in ${=FAKE_BUNDLED_NOTICES-LICENSE NOTICE}; do
        cp "$notice_file" "$app/Contents/Resources/$notice_file"
    done
    """
)


# Reads a cask's zap list and prints the paths it matches under HOME, without
# removing them. Homebrew also expands "~" and then globs each path.
ZAPPED_PATHS = textwrap.dedent(
    """\
    class CaskStandIn < BasicObject
      def zap(trash:)
        trash.each { |path| ::Kernel.puts ::Dir.glob(path.sub("~", ::Dir.home)) }
      end
      def method_missing(*); end
    end
    def cask(_token, &block)
      CaskStandIn.new.instance_eval(&block)
    end
    load ARGV[0]
    """
)


class PackageReleaseHarness(unittest.TestCase):
    version = "0.5.1"

    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="workflow-package-release-test."))
        self.addCleanup(shutil.rmtree, self.root)
        (self.root / "Scripts" / "homebrew").mkdir(parents=True)
        shutil.copy2(SCRIPT, self.root / "Scripts" / "package-release.sh")
        shutil.copy2(CASK_TEMPLATE, self.root / "Scripts" / "homebrew" / "workflow.rb.in")
        (self.root / "OpenSuperWhisper").mkdir()
        shutil.copy2(ENTITLEMENTS, self.root / "OpenSuperWhisper" / "OpenSuperWhisper.entitlements")
        for notice_file in ("LICENSE", "NOTICE"):
            shutil.copy2(REPO / notice_file, self.root / notice_file)
        run_sh = self.root / "run.sh"
        run_sh.write_text(FAKE_RUN_SH)
        run_sh.chmod(0o755)

        self.standins = self.root / "standins"
        self.standins.mkdir()
        for name in ("security", "codesign", "xcrun", "spctl"):
            path = self.standins / name
            path.write_text(STANDIN)
            path.chmod(0o755)
        self.log = self.root / "standin.log"
        self.log.write_text("")

    def keychain(self, entries, valid=True):
        trusted = entries if valid else []
        (self.standins / "identities.txt").write_text(find_identity_output(entries, trusted))
        (self.standins / "identities-valid.txt").write_text(valid_identity_output(trusted))

    def requirement(self, fingerprint):
        # The layout `codesign -d -r-` prints for a single self-made certificate.
        (self.standins / "requirement.txt").write_text(
            "Executable=/tmp/WorkFlow.app/Contents/MacOS/WorkFlow\n"
            'designated => identifier "com.picturesuo.WorkFlow" and '
            f'certificate root = H"{fingerprint.lower()}"\n'
        )

    def run_script(self, **environment):
        env = {
            "PATH": f"{self.standins}:/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": str(self.root),
            "STANDIN_LOG": str(self.log),
            "STANDIN_DIR": str(self.standins),
            "FAKE_APP_VERSION": self.version,
        }
        env.update(environment)
        return subprocess.run(
            ["/bin/zsh", str(self.root / "Scripts" / "package-release.sh"), self.version],
            env=env,
            capture_output=True,
            text=True,
            timeout=120,
        )

    def calls(self, command):
        return [line for line in self.log.read_text().splitlines() if line.startswith(command + " ")]

    @property
    def archive(self):
        return self.root / "dist" / f"WorkFlow-{self.version}-macOS-arm64.zip"

    @property
    def cask(self):
        return self.root / "dist" / "workflow.rb"


class SelfSignedReleaseTests(PackageReleaseHarness):
    def test_signs_with_workflows_pinned_certificate_and_never_contacts_apple(self):
        fingerprint = pinned_fingerprint()
        # The release Mac never marked the self-made certificate trusted, so
        # `find-identity -v` leaves it out.
        self.keychain(
            [(OTHER_FINGERPRINT, OTHER_CERTIFICATE), (fingerprint, WORKFLOW_CERTIFICATE)],
            valid=False,
        )
        self.requirement(fingerprint)

        result = self.run_script(WORKFLOW_RELEASE_MODE="self-signed")

        self.assertEqual(result.returncode, 0, result.stderr)
        signing = [call for call in self.calls("codesign") if " --sign " in call]
        self.assertEqual(len(signing), 1, signing)
        self.assertIn(f"--sign {fingerprint} ", signing[0])
        self.assertIn("--options runtime", signing[0])
        self.assertIn("--timestamp ", signing[0])
        self.assertNotIn(OTHER_FINGERPRINT, self.log.read_text())
        self.assertEqual(self.calls("xcrun"), [])
        self.assertEqual(self.calls("spctl"), [])
        self.assertTrue(self.archive.is_file())
        self.assertIn("not notarized", result.stdout)

    def test_refuses_a_keychain_with_only_another_apps_certificate(self):
        self.keychain([(OTHER_FINGERPRINT, OTHER_CERTIFICATE)])

        result = self.run_script(
            WORKFLOW_RELEASE_MODE="self-signed",
            WORKFLOW_SIGNING_IDENTITY=OTHER_CERTIFICATE,
        )

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("WorkFlow's own release certificate", result.stderr)
        self.assertEqual(self.calls("codesign"), [])
        self.assertFalse(self.archive.exists())

    def test_refuses_a_recreated_certificate_with_workflows_name(self):
        self.keychain([(OTHER_FINGERPRINT, WORKFLOW_CERTIFICATE)])

        result = self.run_script(WORKFLOW_RELEASE_MODE="self-signed")

        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.calls("codesign"), [])
        self.assertFalse(self.archive.exists())

    def test_refuses_a_signature_that_does_not_name_the_pinned_certificate(self):
        fingerprint = pinned_fingerprint()
        self.keychain([(fingerprint, WORKFLOW_CERTIFICATE)])
        self.requirement(OTHER_FINGERPRINT)

        result = self.run_script(WORKFLOW_RELEASE_MODE="self-signed")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("designated requirement", result.stderr)
        self.assertFalse(self.archive.exists())

    def test_check_builds_may_pin_a_disposable_certificate(self):
        self.keychain([(OTHER_FINGERPRINT, "WorkFlow CI Check Signing")])
        self.requirement(OTHER_FINGERPRINT)

        result = self.run_script(
            WORKFLOW_RELEASE_MODE="self-signed",
            WORKFLOW_SIGNING_IDENTITY="WorkFlow CI Check Signing",
            WORKFLOW_SELF_SIGNED_CERTIFICATE_SHA1=OTHER_FINGERPRINT.lower(),
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        signing = [call for call in self.calls("codesign") if " --sign " in call]
        self.assertIn(f"--sign {OTHER_FINGERPRINT} ", signing[0])

    def test_writes_a_cask_for_this_release_archive(self):
        fingerprint = pinned_fingerprint()
        self.keychain([(fingerprint, WORKFLOW_CERTIFICATE)])
        self.requirement(fingerprint)

        result = self.run_script(WORKFLOW_RELEASE_MODE="self-signed")

        self.assertEqual(result.returncode, 0, result.stderr)
        cask = self.cask.read_text()
        archive_sha256 = hashlib.sha256(self.archive.read_bytes()).hexdigest()
        self.assertIn(f'version "{self.version}"', cask)
        self.assertIn(f'sha256 "{archive_sha256}"', cask)
        self.assertIn(
            'url "https://github.com/picturesuo/WorkFlow/releases/download/'
            'v#{version}/WorkFlow-#{version}-macOS-arm64.zip"',
            cask,
        )
        self.assertIn('"-d", "-r", "com.apple.quarantine", "{{appdir}}/WorkFlow.app"', cask)
        self.assertNotIn("@", cask.replace("{{appdir}}", ""))
        ruby = shutil.which("ruby")
        if ruby:
            syntax = subprocess.run([ruby, "-c", str(self.cask)], capture_output=True, text=True)
            self.assertEqual(syntax.returncode, 0, syntax.stderr)

    def test_the_full_removal_covers_old_names_and_leaves_shared_speech_models(self):
        ruby = shutil.which("ruby")
        if not ruby:
            self.skipTest("Homebrew reads the cask with Ruby")
        fingerprint = pinned_fingerprint()
        self.keychain([(fingerprint, WORKFLOW_CERTIFICATE)])
        self.requirement(fingerprint)
        result = self.run_script(WORKFLOW_RELEASE_MODE="self-signed")
        self.assertEqual(result.returncode, 0, result.stderr)

        library = self.root / "home" / "Library"
        ours = [
            f"{folder}/com.picturesuo.{name}{suffix}"
            for folder, suffix in [("Application Support", ""), ("Caches", ""), ("HTTPStorages", ""), ("Preferences", ".plist")]
            for name in ["Chat", "GlowScribe", "WorkFlow"]
        ]
        others = ["Application Support/FluidAudio", "Application Support/com.picturesuo.Other"]
        for path in ours + others:
            (library / path).mkdir(parents=True)

        found = subprocess.run([ruby, "-e", ZAPPED_PATHS, str(self.cask)], capture_output=True, text=True,
                               env={**os.environ, "HOME": str(library.parent)})
        self.assertEqual(found.returncode, 0, found.stderr)
        self.assertEqual(sorted(found.stdout.splitlines()), sorted(str(library / path) for path in ours))

    def test_refuses_a_version_that_does_not_match_the_app(self):
        fingerprint = pinned_fingerprint()
        self.keychain([(fingerprint, WORKFLOW_CERTIFICATE)])
        self.requirement(fingerprint)

        result = self.run_script(WORKFLOW_RELEASE_MODE="self-signed", FAKE_APP_VERSION="0.5.0")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("does not match app version 0.5.0", result.stderr)
        self.assertFalse(self.archive.exists())


    def test_refuses_an_app_without_the_license_notices(self):
        fingerprint = pinned_fingerprint()
        self.keychain([(fingerprint, WORKFLOW_CERTIFICATE)])
        self.requirement(fingerprint)

        result = self.run_script(WORKFLOW_RELEASE_MODE="self-signed", FAKE_BUNDLED_NOTICES="LICENSE")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("NOTICE", result.stderr)
        self.assertEqual(self.calls("codesign"), [])
        self.assertFalse(self.archive.exists())

    def test_ships_the_repositorys_license_notices_in_the_archive(self):
        fingerprint = pinned_fingerprint()
        self.keychain([(fingerprint, WORKFLOW_CERTIFICATE)])
        self.requirement(fingerprint)

        result = self.run_script(WORKFLOW_RELEASE_MODE="self-signed")

        self.assertEqual(result.returncode, 0, result.stderr)
        unpacked = self.root / "unpacked"
        subprocess.run(["/usr/bin/ditto", "-x", "-k", str(self.archive), str(unpacked)], check=True)
        for notice_file in ("LICENSE", "NOTICE"):
            self.assertEqual(
                (unpacked / "WorkFlow.app" / "Contents" / "Resources" / notice_file).read_bytes(),
                (REPO / notice_file).read_bytes(),
            )


class NotarizedReleaseTests(PackageReleaseHarness):
    def test_without_a_mode_it_still_requires_notarization_credentials(self):
        self.keychain([(pinned_fingerprint(), WORKFLOW_CERTIFICATE)])

        result = self.run_script()

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("WORKFLOW_NOTARY_PROFILE are required", result.stderr)
        self.assertEqual(self.calls("codesign"), [])

    def test_refuses_a_self_made_certificate(self):
        self.keychain([(pinned_fingerprint(), WORKFLOW_CERTIFICATE)])

        result = self.run_script(
            WORKFLOW_SIGNING_IDENTITY=WORKFLOW_CERTIFICATE,
            WORKFLOW_NOTARY_PROFILE="workflow-notary",
        )

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Developer ID Application certificate", result.stderr)
        self.assertEqual(self.calls("codesign"), [])

    def test_signs_notarizes_staples_and_assesses_with_developer_id(self):
        self.keychain([(DEVELOPER_ID_FINGERPRINT, DEVELOPER_ID)])

        result = self.run_script(
            WORKFLOW_SIGNING_IDENTITY=DEVELOPER_ID,
            WORKFLOW_NOTARY_PROFILE="workflow-notary",
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        signing = [call for call in self.calls("codesign") if " --sign " in call]
        self.assertEqual(len(signing), 1, signing)
        self.assertIn("--timestamp ", signing[0])
        self.assertIn(f"--sign {DEVELOPER_ID} ", signing[0])
        xcrun = self.calls("xcrun")
        self.assertTrue(xcrun[0].startswith("xcrun notarytool submit "), xcrun)
        self.assertIn("--keychain-profile workflow-notary", xcrun[0])
        self.assertEqual(
            [call.split()[1:3] for call in xcrun[1:]],
            [["stapler", "staple"], ["stapler", "validate"]],
        )
        self.assertEqual(len(self.calls("spctl")), 1)
        self.assertTrue(self.archive.is_file())
        self.assertTrue(self.cask.is_file())
        self.assertIn("Created notarized release", result.stdout)

    def test_rejects_an_unknown_mode(self):
        result = self.run_script(WORKFLOW_RELEASE_MODE="ad-hoc")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must be notarized or self-signed", result.stderr)
        self.assertEqual(self.calls("codesign"), [])


if __name__ == "__main__":
    unittest.main()

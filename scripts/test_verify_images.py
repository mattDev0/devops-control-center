"""Tests for verify-images.sh, using fake docker and cosign commands."""
import hashlib
import os
from pathlib import Path
import subprocess
import tempfile
import textwrap
import unittest

SCRIPT_PATH = str(Path(__file__).resolve().with_name("verify-images.sh"))
SHA = "a" * 40
OTHER_SHA = "b" * 40
REGISTRY = "ghcr.io/mattdev0/devops-control-center"
SERVICES = ["devops-agent", "devops-spotify", "devops-orchestrator", "devops-frontend"]
VARS = ["DEVOPS_AGENT_IMAGE", "DEVOPS_SPOTIFY_IMAGE", "DEVOPS_ORCHESTRATOR_IMAGE", "DEVOPS_FRONTEND_IMAGE"]

# Resolves "<repo>:<tag>" to a stable fake digest, unless the reference is
# listed in FAKE_UNRESOLVABLE. Records "docker tag" calls.
FAKE_DOCKER = textwrap.dedent("""\
    #!/bin/bash
    if [ "$1 $2 $3" = "buildx imagetools inspect" ]; then
      ref="$4"
      case " ${FAKE_UNRESOLVABLE:-} " in *" $ref "*) exit 1 ;; esac
      printf 'sha256:%s' "$(printf '%s' "$ref" | sha256sum | cut -c1-64)"
      exit 0
    fi
    if [ "$1" = "tag" ]; then
      echo "tag $2 $3" >> "$FAKE_LOG"
      exit 0
    fi
    exit 2
    """)

# Accepts a signature only for the commit in FAKE_SIGNED_SHA, from the
# expected identity and issuer, and not for references in FAKE_UNSIGNED.
FAKE_COSIGN = textwrap.dedent("""\
    #!/bin/bash
    echo "cosign $*" >> "$FAKE_LOG"
    [ "$1" = "verify" ] || exit 2
    shift
    identity="" issuer="" wf_sha="" ref=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --certificate-identity) identity="$2"; shift 2 ;;
        --certificate-oidc-issuer) issuer="$2"; shift 2 ;;
        --certificate-github-workflow-sha) wf_sha="$2"; shift 2 ;;
        *) ref="$1"; shift ;;
      esac
    done
    case " ${FAKE_UNSIGNED:-} " in *" $ref "*) echo "Error: no signatures found" >&2; exit 1 ;; esac
    [ "$identity" = "https://github.com/mattDev0/devops-control-center/.github/workflows/deploy-compose.yml@refs/heads/main" ] || { echo "Error: identity mismatch" >&2; exit 1; }
    [ "$issuer" = "https://token.actions.githubusercontent.com" ] || { echo "Error: issuer mismatch" >&2; exit 1; }
    [ "$wf_sha" = "$FAKE_SIGNED_SHA" ] || { echo "Error: workflow sha mismatch" >&2; exit 1; }
    echo '[{"critical":{}}]'
    """)


def fake_digest(service, sha=SHA):
    ref = f"{REGISTRY}/{service}:{sha}"
    return "sha256:" + hashlib.sha256(ref.encode()).hexdigest()


class VerifyImagesTest(unittest.TestCase):
    def setUp(self):
        self.temp_dir = tempfile.TemporaryDirectory()
        root = Path(self.temp_dir.name)
        self.bin = root / "bin"
        self.bin.mkdir()
        self.log = root / "calls.log"
        self.log.touch()
        for name, body in (("docker", FAKE_DOCKER), ("cosign", FAKE_COSIGN)):
            path = self.bin / name
            path.write_text(body)
            path.chmod(0o755)

    def tearDown(self):
        self.temp_dir.cleanup()

    def run_verify(self, sha=SHA, services=SERVICES, mode=None, signed_sha=SHA,
                   unsigned=(), unresolvable=(), cosign=True, then=""):
        if not cosign:
            (self.bin / "cosign").unlink()
        env = {
            "PATH": f"{self.bin}:/usr/bin:/bin",
            "SCRIPT": SCRIPT_PATH,
            "FAKE_LOG": str(self.log),
            "FAKE_SIGNED_SHA": signed_sha,
            "FAKE_UNSIGNED": " ".join(unsigned),
            "FAKE_UNRESOLVABLE": " ".join(unresolvable),
        }
        if mode is not None:
            env["DCC_IMAGE_VERIFY"] = mode
        script = '. "$SCRIPT"; verify_images "$@" || exit $?; ' + then + \
            ' for v in ' + " ".join(VARS) + '; do echo "$v=${!v:-}"; done'
        return subprocess.run(["bash", "-c", script, "_", sha, *services],
                              env=env, capture_output=True, text=True)

    def exported(self, res):
        lines = [l for l in res.stdout.splitlines() if l.startswith("DEVOPS_")]
        return dict(l.split("=", 1) for l in lines)

    def test_all_signed_images_are_verified_and_pinned_by_digest(self):
        res = self.run_verify(mode="enforce")
        self.assertEqual(res.returncode, 0, res.stderr)
        for service, var in zip(SERVICES, VARS):
            self.assertIn(f"verified {service} {fake_digest(service)}", res.stdout)
            self.assertEqual(self.exported(res)[var], f"{REGISTRY}/{service}@{fake_digest(service)}")
        calls = self.log.read_text()
        self.assertEqual(calls.count("cosign verify"), 4)
        self.assertIn(f"--certificate-github-workflow-sha {SHA}", calls)

    def test_enforce_refuses_an_unsigned_image(self):
        bad = f"{REGISTRY}/devops-frontend@{fake_digest('devops-frontend')}"
        res = self.run_verify(mode="enforce", unsigned=[bad])
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("Refusing to deploy: 1 image(s) failed verification", res.stderr)
        self.assertIn("no signatures found", res.stderr)

    def test_enforce_refuses_a_signature_for_a_different_commit(self):
        res = self.run_verify(mode="enforce", signed_sha=OTHER_SHA)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("4 image(s) failed verification", res.stderr)

    def test_warn_deploys_unsigned_image_by_digest(self):
        bad = f"{REGISTRY}/devops-agent@{fake_digest('devops-agent')}"
        res = self.run_verify(mode="warn", unsigned=[bad])
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("signature check failed for devops-agent", res.stderr)
        self.assertIn("deploying with 1 unverified image(s)", res.stderr)
        self.assertEqual(self.exported(res)["DEVOPS_AGENT_IMAGE"], bad)

    def test_default_mode_is_warn(self):
        res = self.run_verify(mode=None, signed_sha=OTHER_SHA)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("DCC_IMAGE_VERIFY=warn", res.stderr)

    def test_missing_cosign_fails_closed_only_in_enforce(self):
        res = self.run_verify(mode="enforce", cosign=False)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("cosign is not installed", res.stderr)

    def test_missing_cosign_warns_in_warn_mode(self):
        res = self.run_verify(mode="warn", cosign=False)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("deploying with 4 unverified image(s)", res.stderr)
        self.assertEqual(len([v for v in self.exported(res).values() if v]), 4)

    def test_unresolvable_tag_leaves_compose_on_the_tag_in_warn_mode(self):
        missing = f"{REGISTRY}/devops-spotify:{SHA}"
        res = self.run_verify(mode="warn", unresolvable=[missing])
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn(f"could not resolve {missing}", res.stderr)
        self.assertEqual(self.exported(res)["DEVOPS_SPOTIFY_IMAGE"], "")

    def test_unresolvable_tag_is_refused_in_enforce_mode(self):
        missing = f"{REGISTRY}/devops-spotify:{SHA}"
        res = self.run_verify(mode="enforce", unresolvable=[missing])
        self.assertNotEqual(res.returncode, 0)

    def test_rejects_invalid_mode_sha_and_service(self):
        for kwargs in ({"mode": "off"}, {"sha": "abc123"}, {"sha": "g" * 40},
                       {"services": ["devops-unknown"]}):
            with self.subTest(**kwargs):
                res = self.run_verify(**kwargs)
                self.assertNotEqual(res.returncode, 0)
                self.assertIn("Refusing to deploy", res.stderr)
        self.assertNotIn("cosign verify", self.log.read_text())

    def test_tag_verified_images_tags_each_digest_with_the_commit(self):
        res = self.run_verify(mode="enforce", then='tag_verified_images "$1" "${@:2}" || exit $?;')
        self.assertEqual(res.returncode, 0, res.stderr)
        calls = self.log.read_text()
        for service in SERVICES:
            self.assertIn(f"tag {REGISTRY}/{service}@{fake_digest(service)} {REGISTRY}/{service}:{SHA}", calls)


if __name__ == "__main__":
    unittest.main()

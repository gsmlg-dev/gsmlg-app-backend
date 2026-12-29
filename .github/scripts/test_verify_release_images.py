"""Regression checks for the published-image consumer gate."""

import copy
import contextlib
import hashlib
import http.server
import io
import json
import subprocess
import threading
import unittest
from unittest import mock

import verify_release_images as verifier


REPOSITORY = "ghcr.io/example/backend"
ALIAS = "ghcr.io/example/public"
VERSION = "1.2.3"
SHA = "a" * 40


def digest(value):
    return "sha256:" + hashlib.sha256(value.encode()).hexdigest()


class PublishedImages:
    """Registry and Docker responses for six independently published images."""

    def __init__(self):
        self.manifests = {}
        self.images = {}
        self.pulls = []
        self.promotions = []
        self.corrupt_destination = None
        for suffix, release in (
            ("", "gsmlg_app_backend"),
            ("-admin", "gsmlg_app_admin"),
            ("-public", "gsmlg_app"),
        ):
            entries = []
            for architecture in ("amd64", "arm64"):
                child_digest = digest(suffix + architecture)
                reference = REPOSITORY + "@" + child_digest
                config_digest = digest("config" + suffix + architecture)
                self.manifests[reference] = {
                    "schemaVersion": 2,
                    "config": {"digest": config_digest},
                    "layers": [{"digest": digest("layer" + suffix + architecture)}],
                }
                self.images[reference] = {
                    "Id": config_digest,
                    "Architecture": architecture,
                    "Os": "linux",
                    "Config": {
                        "Cmd": ["/app/bin/" + release, "start"],
                        "Labels": {
                            "RELEASE_VERSION": VERSION,
                            "org.opencontainers.image.revision": SHA,
                        },
                    },
                }
                entries.append(
                    {
                        "digest": child_digest,
                        "platform": {"os": "linux", "architecture": architecture},
                    }
                )
            index = {"schemaVersion": 2, "manifests": entries}
            for tag in (VERSION + suffix, "latest" + suffix):
                self.manifests[REPOSITORY + ":" + tag] = copy.deepcopy(index)
        public = self.manifests[REPOSITORY + ":" + VERSION + "-public"]
        for tag in (VERSION, "latest"):
            self.manifests[ALIAS + ":" + tag] = copy.deepcopy(public)
        for entry in public["manifests"]:
            original = REPOSITORY + "@" + entry["digest"]
            alias = ALIAS + "@" + entry["digest"]
            self.manifests[alias] = copy.deepcopy(self.manifests[original])
            self.images[alias] = copy.deepcopy(self.images[original])

    def run(self, arguments, *, timeout=60, check=True):
        if arguments[:3] == ["buildx", "imagetools", "inspect"]:
            reference = arguments[3]
            if reference not in self.manifests:
                raise verifier.VerificationError("MANIFEST_UNKNOWN: " + reference)
            payload = json.dumps(self.manifests[reference])
            if "--raw" in arguments:
                if "@sha256:" not in reference:
                    raise AssertionError("raw manifest read via a mutable tag")
                return payload
            value = digest(payload)
            pinned = reference.rsplit(":", 1)[0] + "@" + value
            self.manifests[pinned] = json.loads(payload)
            return f"Name:   {reference}\nDigest:  {value}\nManifests:\n  Digest:  {digest('child')}\n"
        if arguments[:4] == ["buildx", "imagetools", "create", "--tag"]:
            destination, source = arguments[4:]
            self.promotions.append((destination, source))
            self.manifests[destination] = copy.deepcopy(self.manifests[source])
            if destination == self.corrupt_destination:
                self.manifests[destination]["manifests"].pop()
            return ""
        if arguments[0] == "pull":
            reference = arguments[-1]
            self.pulls.append((arguments[2], reference))
            if reference not in self.images:
                raise verifier.VerificationError("blob unknown: " + reference)
            return "Downloaded newer image"
        if arguments[:2] == ["image", "inspect"]:
            return json.dumps([self.images[arguments[-1]]])
        raise AssertionError("Unexpected Docker command: " + repr(arguments))


class ImageVerificationTests(unittest.TestCase):
    def setUp(self):
        self.docker = PublishedImages()

    def verify(self, **options):
        images, _ = verifier.verify_images(
            self.docker, REPOSITORY, VERSION, SHA, **options
        )
        return images

    def child(self, suffix="-public", architecture="amd64", repository=REPOSITORY):
        return repository + "@" + digest(suffix + architecture)

    def test_every_variant_and_architecture_is_pulled_by_exact_child_digest(self):
        images = self.verify()
        self.assertEqual(set(images), {"backend", "admin", "public"})
        self.assertEqual(len(self.docker.pulls), 6)
        self.assertEqual({p for p, _ in self.docker.pulls}, {"linux/amd64", "linux/arm64"})
        self.assertTrue(all("@sha256:" in ref for _, ref in self.docker.pulls))

    def test_existing_index_with_missing_child_is_rejected(self):
        del self.docker.manifests[self.child()]
        with self.assertRaisesRegex(verifier.VerificationError, "MANIFEST_UNKNOWN"):
            self.verify(target="public")

    def test_wrong_public_release_command_is_rejected(self):
        self.docker.images[self.child()]["Config"]["Cmd"] = [
            "/app/bin/gsmlg_app_backend", "start"
        ]
        with self.assertRaisesRegex(verifier.VerificationError, "Cmd"):
            self.verify(target="public")

    def test_stale_latest_index_is_rejected_before_pulling(self):
        self.docker.manifests[REPOSITORY + ":latest-public"]["manifests"].pop()
        with self.assertRaisesRegex(verifier.VerificationError, "latest"):
            self.verify(target="public")
        self.assertFalse(self.docker.pulls)

    def test_version_only_skips_latest_indexes_but_requires_the_public_version_alias(self):
        for reference in list(self.docker.manifests):
            if ":latest" in reference:
                del self.docker.manifests[reference]
        images = self.verify(version_only=True, public_repository=ALIAS)
        self.assertEqual(set(images), {"admin", "backend", "public", "public_alias"})
        self.docker.manifests[ALIAS + ":" + VERSION]["manifests"].pop()
        with self.assertRaisesRegex(verifier.VerificationError, "alias"):
            self.verify(version_only=True, public_repository=ALIAS)

    def test_admin_image_must_not_supply_a_public_secret(self):
        self.docker.images[self.child("-admin")]["Config"]["Env"] = ["SECRET_KEY_BASE=placeholder"]
        with self.assertRaisesRegex(verifier.VerificationError, "SECRET_KEY_BASE"):
            self.verify(target="admin")

    def test_no_target_can_supply_runtime_credentials_or_print_their_values(self):
        for target, (suffix, _) in verifier.TARGETS.items():
            for key in verifier.SECRET_NAMES:
                with self.subTest(target=target, key=key):
                    config = self.docker.images[self.child(suffix)]["Config"]
                    config["Env"] = ["PATH=/usr/bin", f"{key}=do-not-print-me"]
                    with self.assertRaisesRegex(verifier.VerificationError, key) as error:
                        self.verify(target=target)
                    self.assertNotIn("do-not-print-me", str(error.exception))

    def test_public_alias_mismatch_is_rejected(self):
        self.docker.manifests[ALIAS + ":latest"]["manifests"].pop()
        with self.assertRaisesRegex(verifier.VerificationError, "alias"):
            self.verify(target="public", public_repository=ALIAS)

    def test_public_alias_children_are_also_pulled(self):
        images = self.verify(target="public", public_repository=ALIAS)
        self.assertEqual(set(images), {"public", "public_alias"})
        self.assertEqual(len(self.docker.pulls), 4)
        self.assertEqual(sum(ref.startswith(ALIAS + "@") for _, ref in self.docker.pulls), 2)

    def test_invalid_or_ambiguous_index_digest_cannot_fall_back_to_a_child(self):
        valid = digest("index")
        for report in (f"  Digest: {valid}", "Digest: sha256:abc", f"Digest: {valid}\nDigest: {valid}"):
            with self.subTest(report=report), mock.patch.object(self.docker, "run", return_value=report):
                with self.assertRaisesRegex(verifier.VerificationError, "index digest"):
                    self.verify(target="public")

    def test_missing_layer_fails_even_when_index_and_child_exist(self):
        del self.docker.images[self.child()]
        with self.assertRaisesRegex(verifier.VerificationError, "blob unknown"):
            self.verify(target="public")

    def test_wrong_source_revision_is_rejected(self):
        self.docker.images[self.child()]["Config"]["Labels"][
            "org.opencontainers.image.revision"
        ] = "b" * 40
        with self.assertRaisesRegex(verifier.VerificationError, "revision"):
            self.verify(target="public")

    def test_pulled_config_must_match_child_manifest(self):
        self.docker.images[self.child()]["Id"] = digest("unrelated config")
        with self.assertRaisesRegex(verifier.VerificationError, "config"):
            self.verify(target="public")

    def test_containerd_image_id_can_match_the_child_manifest_digest(self):
        reference = self.child()
        child_digest = reference.split("@", 1)[1]
        self.docker.images[reference].update(
            Id=child_digest, Descriptor={"digest": child_digest}
        )
        self.assertEqual(self.verify(target="public")["public"]["linux/amd64"], reference)

    def test_containerd_image_descriptor_must_match_the_child_manifest(self):
        reference = self.child()
        self.docker.images[reference].update(
            Id=reference.split("@", 1)[1], Descriptor={"digest": digest("unrelated manifest")}
        )
        with self.assertRaisesRegex(verifier.VerificationError, "manifest"):
            self.verify(target="public")

    def test_both_platforms_are_required(self):
        for tag in (VERSION + "-public", "latest-public"):
            self.docker.manifests[REPOSITORY + ":" + tag]["manifests"].pop()
        with self.assertRaisesRegex(verifier.VerificationError, "arm64"):
            self.verify(target="public")

    def add_public_descriptor(self, platform, annotations=None):
        descriptor = {"digest": digest("extra descriptor"), "platform": platform}
        if annotations is not None:
            descriptor["annotations"] = annotations
        for tag in (VERSION + "-public", "latest-public"):
            self.docker.manifests[REPOSITORY + ":" + tag]["manifests"].append(
                copy.deepcopy(descriptor)
            )

    def test_identified_buildx_attestation_is_allowed(self):
        self.add_public_descriptor(
            {"os": "unknown", "architecture": "unknown"},
            {"vnd.docker.reference.type": "attestation-manifest"},
        )
        images = self.verify(target="public")
        self.assertEqual(set(images["public"]), {"linux/amd64", "linux/arm64"})
        self.assertEqual(len(self.docker.pulls), 2)

    def test_extra_runnable_platform_is_rejected(self):
        self.add_public_descriptor({"os": "linux", "architecture": "s390x"})
        with self.assertRaisesRegex(verifier.VerificationError, "unexpected.*linux/s390x"):
            self.verify(target="public")
        self.assertFalse(self.docker.pulls)

    def test_unidentified_unknown_descriptor_is_rejected(self):
        self.add_public_descriptor({"os": "unknown", "architecture": "unknown"})
        with self.assertRaisesRegex(verifier.VerificationError, "unexpected.*unknown/unknown"):
            self.verify(target="public")

    def test_attestation_annotation_cannot_hide_a_runnable_extra_platform(self):
        self.add_public_descriptor(
            {"os": "linux", "architecture": "s390x"},
            {"vnd.docker.reference.type": "attestation-manifest"},
        )
        with self.assertRaisesRegex(verifier.VerificationError, "unexpected.*linux/s390x"):
            self.verify(target="public")

    def test_cli_starts_both_public_repositories_on_both_platforms(self):
        output = io.StringIO()
        with mock.patch.object(verifier, "Docker", return_value=self.docker), mock.patch.object(
            verifier, "smoke_public"
        ) as smoke, contextlib.redirect_stdout(output), contextlib.redirect_stderr(io.StringIO()):
            status = verifier.main([
                "--repository", REPOSITORY, "--version", VERSION,
                "--source-sha", SHA, "--target", "public",
                "--public-repository", ALIAS,
            ])
        self.assertEqual(status, 0)
        started = {(call.args[2], call.args[1]) for call in smoke.call_args_list}
        self.assertEqual(started, set(self.docker.pulls))
        self.assertEqual(len(started), 4)
        self.assertEqual(len(json.loads(output.getvalue())["started_public_images"]), 4)

    def test_cli_starts_only_selected_releases_on_both_architectures(self):
        for target in ("backend", "admin", "all"):
            with self.subTest(target=target):
                self.check_targets(target)

    def check_targets(self, target):
        docker = PublishedImages()
        output = io.StringIO()
        with (
            mock.patch.object(verifier, "Docker", return_value=docker),
            mock.patch.object(verifier, "smoke_public") as public,
            mock.patch.object(verifier, "smoke_admin") as admin,
            contextlib.redirect_stdout(output),
            contextlib.redirect_stderr(io.StringIO()),
        ):
            self.assertEqual(verifier.main([
                "--repository", REPOSITORY, "--version", VERSION, "--source-sha", SHA,
                "--target", target, "--public-repository", ALIAS, "--version-only",
            ]), 0)
        expected = {"backend", "admin"} if target == "all" else {target}
        self.assertEqual(
            {(call.args[3], call.args[2]) for call in admin.call_args_list},
            {(name, platform) for name in expected for platform in verifier.PLATFORMS},
        )
        self.assertEqual(admin.call_count, len(expected) * 2)
        self.assertEqual(public.call_count, 4 if target == "all" else 0)
        started = json.loads(output.getvalue())["started_images"]
        self.assertCountEqual([(item["platform"], item["image"]) for item in started], docker.pulls)
        self.assertFalse(docker.promotions)


class LocalPreflightTests(unittest.TestCase):
    def setUp(self):
        self.docker = PublishedImages()
        self.args = [
            "--local-platform", "linux/amd64", "--repository", "local/backend",
            "--version", VERSION, "--source-sha", SHA,
        ]
        self.ids = {}
        for name, (suffix, _) in verifier.TARGETS.items():
            image = self.docker.images[REPOSITORY + "@" + digest(suffix + "amd64")]
            self.docker.images[f"local/backend:{VERSION}{suffix}"] = image
            self.ids[name] = image["Id"]

    def run_local(self, *flags):
        output = io.StringIO()
        with (
            mock.patch.object(verifier, "Docker", return_value=self.docker),
            mock.patch.object(verifier, "smoke_admin") as admin,
            mock.patch.object(verifier, "smoke_public") as public,
            mock.patch.object(verifier, "verify_images", side_effect=AssertionError("registry access")),
            contextlib.redirect_stdout(output),
            contextlib.redirect_stderr(io.StringIO()),
        ):
            self.assertEqual(verifier.main(self.args + list(flags)), 0)
        self.assertFalse(self.docker.pulls)
        self.assertFalse(self.docker.promotions)
        result = json.loads(output.getvalue())
        self.assertFalse(result["promoted_latest"])
        self.assertEqual(result["verified_indexes"], {})
        return admin, public

    def test_preflight_starts_all_variants_by_local_image_id(self):
        admin, public = self.run_local()
        self.assertCountEqual(
            [call.args[1:] for call in admin.call_args_list],
            [(self.ids[t], "linux/amd64", t) for t in ("backend", "admin")],
        )
        public.assert_called_once_with(self.docker, self.ids["public"], "linux/amd64", readiness_timeout=120)

    def test_local_selection_only_starts_requested_target(self):
        admin, public = self.run_local("--target", "admin")
        public.assert_not_called()
        admin.assert_called_once_with(
            self.docker, self.ids["admin"], "linux/amd64", "admin", readiness_timeout=120
        )

    def test_local_config_and_identity_are_mandatory(self):
        tag = f"local/backend:{VERSION}"
        image = self.docker.images[tag]
        for change, error in (
            ({"Architecture": "arm64"}, "platform"),
            ({"Id": tag}, "image ID"),
            ({"Config": dict(image["Config"], Env=["DATABASE_URL="])}, "DATABASE_URL"),
            ({"Config": dict(image["Config"], Cmd=["sh"])}, "Cmd"),
            ({"Config": dict(image["Config"], Labels={})}, "RELEASE_VERSION"),
        ):
            with self.subTest(error=error):
                self.docker.images[tag] = dict(image, **change)
                with self.assertRaisesRegex(verifier.VerificationError, error):
                    self.run_local()

    def test_local_mode_refuses_all_registry_flags(self):
        for flags in (["--version-only"], ["--public-repository", ALIAS],
                      ["--version-only", "--promote-latest"]):
            with self.subTest(flags=flags), self.assertRaises(SystemExit) as error:
                self.run_local(*flags)
            self.assertEqual(error.exception.code, 2)


class LatestPromotionTests(unittest.TestCase):
    def setUp(self):
        self.docker = PublishedImages()
        self.started = []
        for reference in list(self.docker.manifests):
            if ":latest" in reference:
                del self.docker.manifests[reference]

    def startup(self, docker, reference, platform, *args, **kwargs):
        self.assertFalse(docker.promotions)
        self.started.append((platform, reference))

    def run_cli(self, *flags, startup=None):
        output = io.StringIO()
        with (
            mock.patch.object(verifier, "Docker", return_value=self.docker),
            mock.patch.object(verifier, "smoke_public", side_effect=startup or self.startup),
            mock.patch.object(verifier, "smoke_admin", side_effect=startup or self.startup),
            contextlib.redirect_stdout(output),
            contextlib.redirect_stderr(io.StringIO()),
        ):
            verifier.main([
                "--repository", REPOSITORY, "--public-repository", ALIAS,
                "--version", VERSION, "--source-sha", SHA, "--promote-latest", *flags,
            ])
        return json.loads(output.getvalue())

    def test_promotes_only_the_verified_digest_after_every_smoke_including_public_alias(self):
        result = self.run_cli("--version-only")
        self.assertEqual(len(self.started), 8)
        self.assertCountEqual(self.started, self.docker.pulls)
        self.assertTrue(result["promoted_latest"])
        expected = []
        for name, repo, suffix in (
            ("backend", REPOSITORY, ""), ("admin", REPOSITORY, "-admin"),
            ("public", REPOSITORY, "-public"), ("public_alias", ALIAS, ""),
        ):
            original = self.docker.manifests[f"{repo}:{VERSION}{suffix}"]
            pinned = digest(json.dumps(original))
            self.assertEqual(result["verified_indexes"][name]["digest"], pinned)
            expected.append((f"{repo}:latest{suffix}", f"{repo}@{pinned}"))
        self.assertCountEqual(self.docker.promotions, expected)

    def test_selected_target_does_not_publish_unchecked_variants(self):
        self.run_cli("--version-only", "--target", "admin")
        self.assertEqual(len(self.started), 2)
        self.assertEqual([dest for dest, _ in self.docker.promotions], [REPOSITORY + ":latest-admin"])

    def test_promotion_requires_explicit_version_only(self):
        with self.assertRaises(SystemExit) as error:
            self.run_cli()
        self.assertEqual(error.exception.code, 2)
        self.assertFalse(self.docker.pulls)
        self.assertFalse(self.docker.promotions)

    def test_latest_tags_cannot_be_the_source_of_promotion(self):
        for tag in ("latest", "latest-admin", "latest-public"):
            with self.subTest(tag=tag), self.assertRaises(SystemExit):
                self.run_cli("--version-only", "--version", tag)
        self.assertFalse(self.docker.pulls)
        self.assertFalse(self.docker.promotions)

    def test_last_startup_failure_keeps_all_latest_tags_untouched(self):
        def fail_last(*args, **kwargs):
            self.startup(*args, **kwargs)
            if len(self.started) == 8:
                raise verifier.VerificationError("startup failed")

        with self.assertRaisesRegex(verifier.VerificationError, "startup failed"):
            self.run_cli("--version-only", startup=fail_last)
        self.assertFalse(self.docker.promotions)

    def test_moved_version_alias_aborts_before_writing_any_latest_tags(self):
        def move_alias(*args, **kwargs):
            self.startup(*args, **kwargs)
            if len(self.started) == 8:
                self.docker.manifests[ALIAS + ":" + VERSION]["manifests"].pop()

        with self.assertRaisesRegex(verifier.VerificationError, "version index changed"):
            self.run_cli("--version-only", startup=move_alias)
        self.assertFalse(self.docker.promotions)

    def test_registry_returning_a_different_promoted_alias_digest_is_rejected(self):
        self.docker.corrupt_destination = ALIAS + ":latest"
        with self.assertRaisesRegex(verifier.VerificationError, "promoted index differs"):
            self.run_cli("--version-only", "--target", "public")


class SmokeDocker:
    def __init__(self, address, *, fail_start=False, fail_cleanup=False):
        self.address = address
        self.fail_start = fail_start
        self.fail_cleanup = fail_cleanup
        self.containers = set()
        self.removed = []
        self.start_arguments = []
        self.state = "running"

    def run(self, arguments, *, timeout=60, check=True):
        if arguments[0] == "run":
            self.start_arguments = arguments
            name = arguments[arguments.index("--name") + 1]
            self.containers.add(name)
            if self.fail_start:
                raise verifier.VerificationError("consumer startup failed")
            return "container-id"
        if arguments[0] == "port":
            return self.address
        if arguments[0] == "inspect":
            return self.state
        if arguments[0] == "logs":
            return "consumer logs"
        if arguments[0] == "rm":
            name = arguments[-1]
            self.removed.append(name)
            if self.fail_cleanup:
                raise verifier.VerificationError("cannot remove consumer container")
            self.containers.discard(name)
            return name
        raise AssertionError(arguments)


class SmokeTests(unittest.TestCase):
    def setUp(self):
        self.status = 200
        self.requests = []
        self.snapshot = b'<div class="css-tab-panel" id="panel-all" data-app-count="12"></div>'
        self.content_type = "text/html; charset=utf-8"
        owner = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                owner.requests.append(self.path)
                if self.path == "/apps" and self.headers["Accept"] == "text/html":
                    self.send_response(200)
                    self.send_header("Content-Type", owner.content_type)
                    self.send_header("Content-Length", str(len(owner.snapshot)))
                    self.end_headers()
                    with contextlib.suppress(ConnectionError):
                        self.wfile.write(owner.snapshot)
                    return
                self.send_response(owner.status)
                if owner.status == 302:
                    self.send_header("Location", "http://example.invalid/")
                self.end_headers()

            def log_message(self, *_arguments):
                pass

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.server.serve_forever, args=(0.01,), daemon=True)
        self.thread.start()
        self.docker = SmokeDocker("127.0.0.1:" + str(self.server.server_port))

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=2)

    def smoke(self):
        with contextlib.redirect_stderr(io.StringIO()):
            return verifier.smoke_public(
                self.docker, REPOSITORY + "@" + digest("public"), "linux/arm64",
                readiness_timeout=0.15, poll_interval=0.005,
            )

    def test_ready_consumer_is_removed_and_has_only_public_runtime_environment(self):
        self.smoke()
        self.assertEqual(self.requests, ["/", "/apps"])
        self.assertFalse(self.docker.containers)
        self.assertEqual(len(self.docker.removed), 1)
        args = self.docker.start_arguments
        environment = dict(item.split("=", 1) for item in args if "=" in item)
        self.assertGreaterEqual(len(environment["SECRET_KEY_BASE"]), 64)
        self.assertEqual(set(environment), {"SECRET_KEY_BASE"})
        self.assertEqual(args[args.index("--platform") + 1], "linux/arm64")
        self.assertIn("127.0.0.1::4152", args)

    def test_public_startup_rejects_empty_snapshot_despite_successful_http(self):
        self.snapshot = b'<div id="panel-all" data-app-count="0"></div>'
        with self.assertRaisesRegex(verifier.VerificationError, "snapshot HTTP readiness"):
            self.smoke()
        self.assertFalse(self.docker.containers)

    def test_snapshot_requires_html_with_an_explicit_positive_integer_count(self):
        address = self.docker.address
        self.content_type = "text/plain"
        self.assertFalse(verifier.probe(address, "snapshot", 1))
        self.content_type = "text/html"
        for marker in ("", "0", "-2", "1.2", "3abc", "{app_count}"):
            with self.subTest(marker=marker):
                self.snapshot = f'<div data-app-count="{marker}"></div>'.encode()
                self.assertFalse(verifier.probe(address, "snapshot", 1))
        self.snapshot = b'<div id="panel-all">5</div>'
        self.assertFalse(verifier.probe(address, "snapshot", 1))

    def test_public_uses_the_default_image_command(self):
        self.smoke()
        self.assertEqual(self.docker.start_arguments[-1], REPOSITORY + "@" + digest("public"))

    def test_http_failure_is_bounded_and_removes_consumer(self):
        self.status = 503
        with self.assertRaisesRegex(verifier.VerificationError, "readiness"):
            self.smoke()
        self.assertFalse(self.docker.containers)
        self.assertEqual(len(self.docker.removed), 1)

    def test_redirect_cannot_pass_readiness_using_another_site(self):
        self.status = 302
        with self.assertRaisesRegex(verifier.VerificationError, "readiness"):
            self.smoke()
        self.assertFalse(self.docker.containers)

    def test_partially_started_container_is_removed_after_start_failure(self):
        self.docker.fail_start = True
        with self.assertRaisesRegex(verifier.VerificationError, "startup failed"):
            self.smoke()
        self.assertFalse(self.docker.containers)

    def test_cleanup_failure_prevents_a_successful_gate(self):
        self.docker.fail_cleanup = True
        with self.assertRaisesRegex(verifier.VerificationError, "remove"):
            self.smoke()
        self.assertEqual(len(self.docker.removed), 1)

    def test_crashed_consumer_is_rejected_and_removed(self):
        self.docker.state = "exited"
        with self.assertRaisesRegex(verifier.VerificationError, "exited"):
            self.smoke()
        self.assertFalse(self.docker.containers)

    def test_cleanup_failure_preserves_the_original_readiness_error(self):
        self.status = 503
        self.docker.fail_cleanup = True
        with self.assertRaisesRegex(verifier.VerificationError, "readiness.*cleanup failed"):
            self.smoke()


class DatabaseDocker(SmokeDocker):
    """Record the migration and app commands but serve real HTTP on separate ports."""

    def __init__(self, admin, public):
        super().__init__(admin)
        self.public = public
        self.calls = []
        self.db_state = "running healthy"
        self.fail_migration = False

    def run(self, arguments, *, timeout=60, check=True):
        self.calls.append(arguments)
        if arguments[0] == "exec":
            return "INSERT 0 1"
        if arguments[0] == "inspect" and arguments[-1].endswith("-db"):
            return self.db_state
        if arguments[0] == "port" and arguments[-1] == "4152/tcp":
            return self.public
        if arguments[0] == "logs":
            return "mock error mentioning testsecret"
        output = super().run(arguments, timeout=timeout, check=check)
        if arguments[0] == "run" and "eval" in arguments and self.fail_migration:
            raise verifier.VerificationError("migration failed")
        return output


class DatabaseSmokeTests(unittest.TestCase):
    def setUp(self):
        self.location = "/sign-in?return_to=%2F"
        self.payload = b'{"data":[{"label":"release_smoke"}]}'
        self.public_status = 200
        self.snapshot = b'<div data-app-count="1"></div>'
        self.requests = []
        self.docker = DatabaseDocker(self.serve("admin"), self.serve("public"))

    def serve(self, endpoint):
        owner = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                # The last in-flight retry may be cancelled at the readiness deadline.
                with contextlib.suppress(ConnectionError):
                    self.respond()

            def respond(self):
                owner.requests.append((endpoint, self.path))
                if endpoint == "public":
                    self.send_response(owner.public_status)
                    if self.path == "/apps":
                        self.send_header("Content-Type", "text/html")
                        self.send_header("Content-Length", str(len(owner.snapshot)))
                        self.end_headers()
                        self.wfile.write(owner.snapshot)
                        return
                elif self.path == "/":
                    self.send_response(302)
                    self.send_header("Location", owner.location)
                elif self.path == "/api/apps" and self.headers["Accept"] == "application/json":
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json; charset=utf-8")
                    self.send_header("Content-Length", str(len(owner.payload)))
                    self.end_headers()
                    self.wfile.write(owner.payload)
                    return
                else:
                    self.send_response(404)
                self.end_headers()

            def log_message(self, *_arguments):
                pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever, args=(0.01,), daemon=True)
        thread.start()
        self.addCleanup(thread.join, 2)
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return "127.0.0.1:" + str(server.server_port)

    def smoke(self, target="admin"):
        self.logs = io.StringIO()
        with contextlib.redirect_stderr(self.logs):
            verifier.smoke_admin(
                self.docker, REPOSITORY + "@" + digest(target), "linux/arm64", target,
                readiness_timeout=0.2, poll_interval=0.01,
            )

    def test_admin_runs_migration_then_uses_default_command_without_public_credentials(self):
        self.smoke()
        db, migration, app = [args for args in self.docker.calls if args[0] == "run"]
        self.assertIn("postgres:16", db)
        self.assertIn("listen_addresses=127.0.0.1", db)
        self.assertIn("127.0.0.1::14153", db)
        self.assertNotIn("127.0.0.1::4152", db)
        self.assertEqual(db.count("--publish"), 1)
        database = db[db.index("--name") + 1]
        self.assertEqual(migration[-3:], [
            "/app/bin/gsmlg_app_admin", "eval", "GsmlgAppAdmin.Release.migrate()"
        ])
        self.assertTrue(any(args[0:2] == ["exec", database] and "release_smoke" in args[-1]
                            for args in self.docker.calls))
        for args in [migration, app]:
            self.assertIn("container:" + database, args)
            self.assertIn("linux/arm64", args)
            self.assertIn("ADMIN_PORT=14153", args)
            keys = {arg.partition("=")[0] for arg in args if "=" in arg}
            self.assertEqual(keys, {
                "ADMIN_SECRET_KEY_BASE", "TOKEN_SIGNING_SECRET", "ADMIN_PORT", "DATABASE_URL"
            })
        self.assertEqual(app[-1], REPOSITORY + "@" + digest("admin"))
        self.assertEqual(self.requests, [("admin", "/"), ("admin", "/api/apps")])
        self.assertFalse(self.docker.containers)
        self.assertEqual(len(self.docker.removed), 3)
        self.assertEqual(self.docker.removed[-1], database)

    def test_backend_checks_both_default_listeners(self):
        self.smoke("backend")
        db, migration, app = [args for args in self.docker.calls if args[0] == "run"]
        self.assertIn("127.0.0.1::4152", db)
        self.assertIn("127.0.0.1::4153", db)
        self.assertIn("/app/bin/gsmlg_app_backend", migration)
        self.assertTrue(any(arg.startswith("SECRET_KEY_BASE=") for arg in app))
        self.assertEqual(app[-1], REPOSITORY + "@" + digest("backend"))
        self.assertEqual(self.requests, [
            ("admin", "/"), ("admin", "/api/apps"), ("public", "/"), ("public", "/apps")
        ])
        self.assertFalse(self.docker.containers)

    def test_backend_requires_public_snapshot_even_with_live_admin_catalog(self):
        self.snapshot = b'<div data-app-count="0"></div>'
        with self.assertRaisesRegex(verifier.VerificationError, "snapshot HTTP readiness"):
            self.smoke("backend")
        self.assertFalse(self.docker.containers)

    def test_backend_rejects_failed_public_listener(self):
        self.public_status = 503
        with self.assertRaisesRegex(verifier.VerificationError, "public HTTP readiness"):
            self.smoke("backend")
        self.assertFalse(self.docker.containers)

    def test_rejects_offsite_redirect_without_following(self):
        self.location = "https://example.invalid/sign-in"
        with self.assertRaisesRegex(verifier.VerificationError, "admin HTTP readiness"):
            self.smoke()
        self.assertFalse(self.docker.containers)
        self.assertNotIn(("admin", "/api/apps"), self.requests)

    def test_rejects_empty_or_malformed_catalog(self):
        for payload in (b'{"data":[]}', b'not json'):
            with self.subTest(payload=payload):
                self.payload = payload
                with self.assertRaisesRegex(verifier.VerificationError, "catalog HTTP readiness"):
                    self.smoke()
                self.assertFalse(self.docker.containers)

    def test_failed_database_does_not_attempt_migration(self):
        self.docker.db_state = "exited unhealthy"
        with self.assertRaisesRegex(verifier.VerificationError, "PostgreSQL failed"):
            self.smoke()
        self.assertFalse(self.docker.containers)
        self.assertEqual(len(self.docker.removed), 1)

    def test_app_failure_still_cleans_up_its_database(self):
        self.docker.state = "exited"
        with self.assertRaisesRegex(verifier.VerificationError, "container exited"):
            self.smoke("backend")
        self.assertFalse(self.docker.containers)
        self.assertEqual(len(self.docker.removed), 3)
        self.assertTrue(self.docker.removed[-1].endswith("-db"))

    def test_migration_failure_removes_both_containers_and_redacts_logs(self):
        self.docker.fail_migration = True
        with (
            mock.patch.object(verifier.secrets, "token_urlsafe", return_value="testsecret"),
            self.assertRaisesRegex(verifier.VerificationError, "migration failed"),
        ):
            self.smoke()
        self.assertFalse(self.docker.containers)
        self.assertEqual(len(self.docker.removed), 2)
        self.assertFalse(self.requests)
        self.assertIn("[redacted]", self.logs.getvalue())
        self.assertNotIn("testsecret", self.logs.getvalue())


class DockerTransportTests(unittest.TestCase):
    def test_database_password_stays_out_of_argv_and_docker_error_details(self):
        password = "temporary-db-password"
        url = f"ecto://postgres:{password}@127.0.0.1:5432/postgres"
        args = ["run", "--env", "DATABASE_URL=" + url, "image"]
        result = subprocess.CompletedProcess(args, 1, "", f"failure: {url} ({password})")
        with mock.patch.object(verifier.subprocess, "run", return_value=result) as run:
            with self.assertRaises(verifier.VerificationError) as error:
                verifier.Docker().run(args)
        self.assertNotIn(password, str(run.call_args.args[0]))
        self.assertEqual(run.call_args.kwargs["env"]["DATABASE_URL"], url)
        self.assertNotIn(password, str(error.exception))

    def test_timeout_error_does_not_include_runtime_secrets(self):
        secret = "generated-secret-that-must-not-be-printed"
        args = ["run", "--env", "SECRET_KEY_BASE=" + secret, "image"]
        with mock.patch.object(verifier.subprocess, "run", side_effect=subprocess.TimeoutExpired(args, 1)):
            with self.assertRaises(verifier.VerificationError) as error:
                verifier.Docker().run(args, timeout=1)
        self.assertIn("timed out", str(error.exception))
        self.assertNotIn(secret, str(error.exception))

    def test_docker_failure_redacts_a_secret_echoed_in_stderr(self):
        secret = "generated-secret-that-must-not-be-printed"
        args = ["run", "--env", "SECRET_KEY_BASE=" + secret, "image"]
        result = subprocess.CompletedProcess(args, 1, "", "failure: " + secret)
        with mock.patch.object(verifier.subprocess, "run", return_value=result):
            with self.assertRaises(verifier.VerificationError) as error:
                verifier.Docker().run(args)
        self.assertIn("[redacted]", str(error.exception))
        self.assertNotIn(secret, str(error.exception))


if __name__ == "__main__":
    unittest.main()

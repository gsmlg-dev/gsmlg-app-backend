#!/usr/bin/env python3
"""Check locally loaded releases or verify published multi-platform images.

Requires an authenticated Docker CLI, Buildx, and QEMU for foreign-platform
startup. Each admin or backend probe uses a fresh postgres:16 container.
Use --local-platform for a native preflight with no release registry operations.
"""

import argparse
import contextlib
import http.client
import json
import os
import re
import secrets
import signal
import subprocess
import sys
import time
import urllib.parse
import uuid


PLATFORMS = ("linux/amd64", "linux/arm64")
TARGETS = {
    "backend": ("", "gsmlg_app_backend"),
    "admin": ("-admin", "gsmlg_app_admin"),
    "public": ("-public", "gsmlg_app"),
}
SECRET_NAMES = (
    "SECRET_KEY_BASE", "ADMIN_SECRET_KEY_BASE", "TOKEN_SIGNING_SECRET",
    "POSTGRES_PASSWORD", "DATABASE_URL", "BACKPLANE_AUTH_TOKEN", "BACKPLANE_API_KEY",
)


class VerificationError(RuntimeError):
    """A published image failed a consumer acceptance check."""


def redact(text, environment):
    for key in SECRET_NAMES:
        value = environment.get(key)
        if value:
            text = text.replace(value, "[redacted]")
            if key == "DATABASE_URL":
                password = urllib.parse.urlsplit(value).password
                if password:
                    text = text.replace(password, "[redacted]")
    return text


class Docker:
    """Use Docker's existing registry authentication and consumer transport."""

    def run(self, arguments, *, timeout=60, check=True):
        # Pass generated secrets through the CLI's environment, outside argv.
        arguments = list(arguments)
        environment = {}
        for index, argument in enumerate(arguments):
            if index and arguments[index - 1] == "--env":
                key, separator, value = argument.partition("=")
                if separator and key in SECRET_NAMES:
                    environment[key] = value
                    arguments[index] = key
        try:
            result = subprocess.run(
                ["docker", *arguments], capture_output=True, text=True, timeout=timeout,
                env={**os.environ, **environment},
            )
        except subprocess.TimeoutExpired as error:
            raise VerificationError(
                f"docker {arguments[0]} timed out after {timeout}s"
            ) from error
        except OSError as error:
            raise VerificationError(f"cannot execute docker: {error}") from error
        if check and result.returncode:
            detail = redact(result.stderr.strip() or result.stdout.strip(), environment)
            raise VerificationError(f"docker {arguments[0]} failed: {detail}")
        if arguments[0] == "logs":
            return result.stdout + result.stderr
        return result.stdout


def read_json(docker, arguments):
    output = docker.run(arguments)
    try:
        return json.loads(output)
    except json.JSONDecodeError as error:
        raise VerificationError(f"invalid JSON from docker {arguments[0]}") from error


def manifest(docker, reference):
    document = read_json(docker, ["buildx", "imagetools", "inspect", reference, "--raw"])
    if not isinstance(document, dict):
        raise VerificationError(f"{reference}: expected a manifest object")
    return document


def index_digest(docker, reference):
    """Read the top-level digest, never an indented child descriptor."""
    report = docker.run(["buildx", "imagetools", "inspect", reference])
    matches = re.findall(r"^Digest:[ \t]*(\S+)[ \t]*$", report, re.MULTILINE)
    if len(matches) != 1 or not re.fullmatch(r"sha256:[0-9a-f]{64}", matches[0]):
        raise VerificationError(f"{reference}: missing or invalid index digest")
    return matches[0]


def require_digest(descriptor, reference):
    value = descriptor.get("digest", "") if isinstance(descriptor, dict) else ""
    if not re.fullmatch(r"sha256:[0-9a-f]{64}", value):
        raise VerificationError(f"{reference}: missing or invalid content digest")
    return value


def platform_children(index, reference):
    children = {}
    entries = index.get("manifests")
    if not isinstance(entries, list):
        raise VerificationError(f"{reference}: expected a multi-platform index")
    for entry in entries:
        platform = entry.get("platform", {})
        name = f"{platform.get('os')}/{platform.get('architecture')}"
        annotations = entry.get("annotations") or {}
        if (
            name == "unknown/unknown"
            and annotations.get("vnd.docker.reference.type") == "attestation-manifest"
        ):
            continue
        if name not in PLATFORMS:
            raise VerificationError(f"{reference}: unexpected platform descriptor {name}")
        if name in children:
            raise VerificationError(f"{reference}: duplicate {name} child")
        children[name] = require_digest(entry, reference)
    missing = set(PLATFORMS) - children.keys()
    if missing:
        raise VerificationError(f"{reference}: missing {', '.join(sorted(missing))} child")
    return children


def check_config(image, reference, platform, version, source_sha, release):
    if f"{image.get('Os')}/{image.get('Architecture')}" != platform:
        raise VerificationError(f"{reference}: expected platform {platform}")
    config = image.get("Config") or {}
    for entry in config.get("Env") or []:
        key = entry.partition("=")[0]
        if key in SECRET_NAMES:
            raise VerificationError(f"{reference}: image contains runtime credential {key}")
    labels = config.get("Labels") or {}
    if labels.get("RELEASE_VERSION") != version:
        raise VerificationError(f"{reference}: RELEASE_VERSION differs from {version}")
    if labels.get("org.opencontainers.image.revision") != source_sha:
        raise VerificationError(f"{reference}: source revision differs from {source_sha}")
    expected_command = [f"/app/bin/{release}", "start"]
    if config.get("Cmd") != expected_command:
        raise VerificationError(f"{reference}: Cmd differs from {expected_command}")


def verify_local(docker, repository, platform, version, source_sha, target):
    """Validate loaded images and run their immutable IDs without pulling or pushing."""
    verified = {}
    for name, (suffix, release) in TARGETS.items():
        if target not in ("all", name):
            continue
        reference = f"{repository}:{version}{suffix}"
        images = read_json(docker, ["image", "inspect", reference])
        if not isinstance(images, list) or len(images) != 1 or not isinstance(images[0], dict):
            raise VerificationError(f"{reference}: expected one loaded image")
        image = images[0]
        check_config(image, reference, platform, version, source_sha, release)
        image_id = image.get("Id")
        if not isinstance(image_id, str) or not re.fullmatch(r"sha256:[0-9a-f]{64}", image_id):
            raise VerificationError(f"{reference}: missing or invalid local image ID")
        verified[name] = {platform: image_id}
    return verified


def verify_children(docker, repository, index, version, source_sha, release):
    verified = {}
    for platform, child_digest in platform_children(index, repository).items():
        reference = f"{repository}@{child_digest}"
        child = manifest(docker, reference)
        config_digest = require_digest(child.get("config"), reference)
        layers = child.get("layers")
        if not isinstance(layers, list) or not layers:
            raise VerificationError(f"{reference}: missing filesystem layers")
        for layer in layers:
            require_digest(layer, reference)

        # In a fresh consumer job this fetches and verifies the config and every
        # layer, detecting missing blobs that an existing index cannot expose.
        docker.run(["pull", "--platform", platform, reference], timeout=600)
        images = read_json(docker, ["image", "inspect", reference])
        if not isinstance(images, list) or len(images) != 1:
            raise VerificationError(f"{reference}: expected one pulled image config")
        image = images[0]
        # The classic store identifies the config. The containerd store
        # identifies the manifest that binds the config and layers.
        image_id = image.get("Id")
        descriptor = image.get("Descriptor") or {}
        manifest_matches = image_id == child_digest and descriptor.get("digest") == child_digest
        if image_id != config_digest and not manifest_matches:
            raise VerificationError(f"{reference}: pulled config or manifest digest differs")
        check_config(image, reference, platform, version, source_sha, release)
        verified[platform] = reference
    return verified


def verify_images(docker, repository, version, source_sha, *, target="all",
                  public_repository=None, version_only=False):
    """Return exact runnable children and the source index pinned for each tag."""
    selected = [
        (name, repository, suffix, release)
        for name, (suffix, release) in TARGETS.items()
        if target in ("all", name)
    ]
    if target in ("all", "public") and public_repository:
        selected.append(("public_alias", public_repository, "", TARGETS["public"][1]))

    verified = {}
    indexes = {}
    for name, repo, suffix, release in selected:
        reference = f"{repo}:{version}{suffix}"
        latest_reference = f"{repo}:latest{suffix}"
        digest = index_digest(docker, reference)
        if name == "public_alias" and digest != indexes["public"]["digest"]:
            raise VerificationError(f"{reference}: public alias index differs from public image")
        if not version_only and digest != index_digest(docker, latest_reference):
            raise VerificationError(f"{latest_reference}: {name} latest index differs from {reference}")
        index = manifest(docker, f"{repo}@{digest}")
        verified[name] = verify_children(docker, repo, index, version, source_sha, release)
        indexes[name] = {"version": reference, "latest": latest_reference, "digest": digest}
    return verified, indexes


def promote_latest(docker, indexes):
    """Reject moved version tags before publishing any of the tested indexes."""
    for index in indexes.values():
        reference = index["version"]
        if index_digest(docker, reference) != index["digest"]:
            raise VerificationError(f"{reference}: version index changed during verification")

    for index in indexes.values():
        destination = index["latest"]
        repository = destination.rsplit(":", 1)[0]
        source = f"{repository}@{index['digest']}"
        print(f"Promoting {source} to {destination}", file=sys.stderr)
        docker.run(["buildx", "imagetools", "create", "--tag", destination, source], timeout=300)
        if index_digest(docker, destination) != index["digest"]:
            raise VerificationError(f"{destination}: promoted index differs from {source}")


@contextlib.contextmanager
def managed_container(docker, name, environment):
    """Register cleanup before docker run, including failed starts and timeouts."""
    failure = None
    try:
        yield
    except BaseException as error:
        failure = error
        try:
            logs = docker.run(["logs", "--tail", "80", name], timeout=10, check=False)
            if logs:
                print(redact(logs, environment), file=sys.stderr)
        except VerificationError:
            pass
        raise
    finally:
        try:
            docker.run(["rm", "--force", "--volumes", name], timeout=30)
        except VerificationError as cleanup_error:
            if "No such container" not in str(cleanup_error):
                if failure:
                    raise VerificationError(f"{failure}; cleanup failed: {cleanup_error}") from failure
                raise


def published_address(docker, name, port):
    address = docker.run(["port", name, f"{port}/tcp"], timeout=10).strip()
    if not re.fullmatch(r"127\.0\.0\.1:[0-9]+", address):
        raise VerificationError(f"{name}: expected a localhost-only published port")
    return address


def probe(address, check, timeout):
    """Talk directly to the loopback port without following redirects or proxies."""
    conn = http.client.HTTPConnection(address, timeout=timeout)
    try:
        if check == "catalog":
            conn.request("GET", "/api/apps", headers={"Accept": "application/json"})
        elif check == "snapshot":
            conn.request("GET", "/apps", headers={"Accept": "text/html"})
        else:
            conn.request("GET", "/")
        with conn.getresponse() as response:
            if check == "admin":
                location = response.getheader("Location", "").partition("?")[0]
                return response.status == 302 and location == "/sign-in"
            if response.status != 200:
                return False
            if check == "snapshot":
                # A missing or corrupt bundled cache still renders a 200 empty state.
                if response.headers.get_content_type() != "text/html":
                    return False
                return re.search(rb'<div\b[^>]*\sdata-app-count="[1-9][0-9]*"', response.read(1 << 20)) is not None
            if check == "catalog":
                if response.headers.get_content_type() != "application/json":
                    return False
                payload = json.loads(response.read(65536))
                apps = payload.get("data") if isinstance(payload, dict) else None
                return isinstance(apps, list) and any(
                    isinstance(app, dict) and app.get("label") == "release_smoke" for app in apps
                )
            return True
    except (OSError, http.client.HTTPException, ValueError):
        return False
    finally:
        conn.close()


def wait_for_release(docker, name, checks, readiness_timeout, poll_interval):
    deadline = time.monotonic() + readiness_timeout
    for check, address in checks:
        while time.monotonic() < deadline:
            state = docker.run(
                ["inspect", "--format", "{{.State.Status}}", name], timeout=5
            ).strip()
            if state != "running":
                raise VerificationError(f"{name}: container {state} before HTTP readiness")
            remaining = max(0.001, deadline - time.monotonic())
            if probe(address, check, min(2, remaining)):
                break
            time.sleep(min(poll_interval, max(0, deadline - time.monotonic())))
        else:
            raise VerificationError(
                f"{name}: {check} HTTP readiness timed out after {readiness_timeout}s"
            )


def smoke_public(docker, reference, platform, *, readiness_timeout=120, poll_interval=1):
    """Boot a public release without a database and always remove its container."""
    name = "gsmlg-release-smoke-" + uuid.uuid4().hex[:16]
    environment = {
        "SECRET_KEY_BASE": secrets.token_urlsafe(64),
    }
    arguments = [
        "run", "--detach", "--name", name, "--platform", platform,
        "--pull", "never", "--publish", "127.0.0.1::4152",
    ]
    for key, value in environment.items():
        arguments.extend(["--env", f"{key}={value}"])
    arguments.append(reference)
    with managed_container(docker, name, environment):
        docker.run(arguments)
        address = published_address(docker, name, 4152)
        checks = [("public", address), ("snapshot", address)]
        wait_for_release(docker, name, checks, readiness_timeout, poll_interval)


def wait_for_postgres(docker, name, poll_interval):
    deadline = time.monotonic() + 60
    while time.monotonic() < deadline:
        state = docker.run(
            ["inspect", "--format", "{{.State.Status}} {{.State.Health.Status}}", name],
            timeout=5,
        ).strip()
        if state == "running healthy":
            return
        if state != "running starting":
            raise VerificationError(f"{name}: PostgreSQL failed to start ({state})")
        time.sleep(poll_interval)
    raise VerificationError(f"{name}: PostgreSQL readiness timed out")


def smoke_admin(docker, reference, platform, target, *, readiness_timeout=120, poll_interval=1):
    """Migrate an ephemeral database, then start the exact Admin or Backend image."""
    name = f"gsmlg-{target}-{platform.split('/')[-1]}-" + uuid.uuid4().hex[:16]
    database = name + "-db"
    migration = name + "-migrate"
    password = secrets.token_urlsafe(32)
    # Exercise both the default admin port and a custom ADMIN_PORT.
    admin_port = "14153" if target == "admin" else "4153"
    environment = {
        "ADMIN_SECRET_KEY_BASE": secrets.token_urlsafe(64),
        "TOKEN_SIGNING_SECRET": secrets.token_urlsafe(64),
        "DATABASE_URL": f"ecto://postgres:{password}@127.0.0.1:5432/postgres",
    }
    if target == "backend":
        environment["SECRET_KEY_BASE"] = secrets.token_urlsafe(64)
    else:
        environment["ADMIN_PORT"] = admin_port

    # Only the release and its migration share the database's network namespace.
    # PostgreSQL binds to its private loopback. Publish only the HTTP ports.
    db_args = [
        "run", "--detach", "--name", database, "--tmpfs", "/var/lib/postgresql/data",
        "--env", f"POSTGRES_PASSWORD={password}",
        "--health-cmd", "pg_isready -h 127.0.0.1 -U postgres",
        "--health-interval", "1s", "--health-retries", "45",
        "--publish", f"127.0.0.1::{admin_port}",
    ]
    if target == "backend":
        db_args.extend(["--publish", "127.0.0.1::4152"])
    db_args.extend(["postgres:16", "-c", "listen_addresses=127.0.0.1"])

    app_args = ["--platform", platform, "--pull", "never", "--network", f"container:{database}"]
    for key, value in environment.items():
        app_args.extend(["--env", f"{key}={value}"])
    app_args.append(reference)

    with managed_container(docker, database, {"POSTGRES_PASSWORD": password}):
        docker.run(db_args, timeout=300)
        wait_for_postgres(docker, database, poll_interval)
        with managed_container(docker, migration, environment):
            docker.run([
                "run", "--name", migration, *app_args,
                f"/app/bin/{TARGETS[target][1]}", "eval", "GsmlgAppAdmin.Release.migrate()",
            ], timeout=300)
        # A known row proves that the endpoint queried this database, without
        # running production seeds or creating any user accounts.
        docker.run([
            "exec", database, "psql", "-U", "postgres", "-v", "ON_ERROR_STOP=1", "-c",
            "INSERT INTO apps (name, label, short_description, icon_path, platforms, category) "
            "VALUES ('Smoke', 'release_smoke', 'Smoke', '/smoke.png', ARRAY['ios'], 'utility')",
        ])
        with managed_container(docker, name, environment):
            docker.run(["run", "--detach", "--name", name, *app_args])
            address = published_address(docker, database, admin_port)
            checks = [("admin", address), ("catalog", address)]
            if target == "backend":
                public = published_address(docker, database, 4152)
                checks.extend([("public", public), ("snapshot", public)])
            wait_for_release(docker, name, checks, readiness_timeout, poll_interval)


def repository_argument(value):
    if not re.fullmatch(r"[a-z0-9.-]+(?::[0-9]+)?/[a-z0-9._/-]+", value):
        raise argparse.ArgumentTypeError("expected a registry/repository without a tag or digest")
    return value


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repository", required=True, type=repository_argument)
    parser.add_argument("--version", required=True)
    parser.add_argument("--source-sha", required=True)
    parser.add_argument("--public-repository", type=repository_argument)
    parser.add_argument("--local-platform", choices=PLATFORMS,
                        help="Check native images loaded by Buildx without publishing")
    parser.add_argument("--target", choices=("all", *TARGETS), default="all")
    parser.add_argument("--version-only", action="store_true",
                        help="Check versioned images before promoting the latest tags")
    parser.add_argument("--promote-latest", action="store_true",
                        help="With --version-only, publish the verified indexes after all startup checks")
    parser.add_argument("--readiness-timeout", type=float, default=120)
    args = parser.parse_args(argv)
    if args.local_platform and (args.promote_latest or args.version_only or args.public_repository):
        parser.error("--local-platform cannot be combined with registry verification or promotion flags")
    if args.promote_latest and not args.version_only:
        parser.error("--promote-latest requires --version-only")
    if args.version_only and args.version in {f"latest{suffix}" for suffix, _ in TARGETS.values()}:
        parser.error("version must not be a latest tag")
    if not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}", args.version):
        parser.error("version must be a valid image tag")
    if not re.fullmatch(r"[0-9a-f]{40}", args.source_sha):
        parser.error("source-sha must be the exact 40-character Git commit SHA")
    if not 0 < args.readiness_timeout <= 600:
        parser.error("readiness-timeout must be between 0 and 600 seconds")
    docker = Docker()
    if args.local_platform:
        indexes = {}
        images = verify_local(docker, args.repository, args.local_platform, args.version,
                              args.source_sha, args.target)
    else:
        images, indexes = verify_images(
            docker, args.repository, args.version, args.source_sha,
            target=args.target, public_repository=args.public_repository, version_only=args.version_only,
        )
    started = []
    for name, children in images.items():
        for platform, reference in children.items():
            print(f"Checking {name} {platform} startup ({reference})", file=sys.stderr)
            if name in ("admin", "backend"):
                smoke_admin(docker, reference, platform, name, readiness_timeout=args.readiness_timeout)
            else:
                smoke_public(docker, reference, platform, readiness_timeout=args.readiness_timeout)
            started.append({"target": name, "platform": platform, "image": reference})
    if args.promote_latest:
        promote_latest(docker, indexes)
    public = [entry for entry in started if entry["target"] in ("public", "public_alias")]
    print(json.dumps({"version": args.version, "source_sha": args.source_sha,
                      "verified_indexes": indexes, "promoted_latest": args.promote_latest,
                      "verified_images": images, "started_images": started,
                      "started_public_images": public}))
    return 0


if __name__ == "__main__":
    def interrupted(_signal, _frame):
        raise KeyboardInterrupt("verification interrupted")

    signal.signal(signal.SIGTERM, interrupted)
    try:
        sys.exit(main())
    except VerificationError as error:
        print(f"release image verification failed: {error}", file=sys.stderr)
        sys.exit(1)
    except KeyboardInterrupt:
        print("release image verification interrupted", file=sys.stderr)
        sys.exit(130)

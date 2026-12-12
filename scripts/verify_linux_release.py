#!/usr/bin/env python3
"""Verify release integrity, Linux loaders and runtime bundles in isolation."""

import argparse
import json
from pathlib import Path
import subprocess
import uuid

from build_linux_release import PRODUCTS, sha256, write_json


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("release", type=Path)
    parser.add_argument("--docker-context")
    parser.add_argument("--runtime-image", required=True, help="Packaged image containing this release and its runtime dependencies")
    args = parser.parse_args()
    release = args.release.resolve()
    manifest = json.loads((release / "manifest.json").read_text())
    if manifest["status"] != "verified-linux-release" or manifest["sourceDrift"] != []:
        parser.error("Release build is incomplete or its sources changed")
    if {p["product"] for p in manifest["products"]} != set(PRODUCTS):
        parser.error("Runtime acceptance requires all deployment products")
    for relative, digest in manifest["artifactFiles"].items():
        path = (release / relative).resolve()
        if release not in path.parents or sha256(path) != digest:
            parser.error(f"Release artifact changed: {relative}")
    docker = ["docker"] + (["--context", args.docker_context] if args.docker_context else [])

    def run(arguments, **kwargs):
        return subprocess.check_output(docker + arguments, text=True, timeout=120, **kwargs).strip()

    image = json.loads(run(["image", "inspect", args.runtime_image]))[0]
    if image["Architecture"] != "amd64" or image["Os"] != "linux":
        parser.error("Verification requires a Linux amd64 image")
    container = "im-native-release-verify-" + uuid.uuid4().hex[:12]
    state = {"status": "running", "runtimeImageID": image["Id"],
             "manifestSHA256": sha256(release / "manifest.json"), "products": []}
    created = False
    try:
        run(["create", "--name", container, "--network", "none", "--memory", "512m", "--cpus", "2",
             "--entrypoint", "/bin/sleep", image["Id"], "600"])
        created = True
        run(["start", container])
        binary_root = "/workspace/IMServer/.build/release/"
        expected_files = {binary_root + name[len("bin/"):]: digest
            for name, digest in manifest["artifactFiles"].items() if name.startswith("bin/")}
        shipped = run(["exec", container, "sha256sum", *expected_files])
        actual_files = {line.split(maxsplit=1)[1].lstrip(" *"): line.split(maxsplit=1)[0]
            for line in shipped.splitlines()}
        if expected_files != actual_files:
            raise ValueError("Packaged executables or resources differ from the release")
        for relative, digest in manifest["sdkProvenance"]["runtimeLibrarySHA256"].items():
            actual = run(["exec", container, "sha256sum", "/" + relative]).split()[0]
            if actual != digest:
                raise ValueError(f"Linux runtime differs from SDK: {relative}")
        for product in manifest["products"]:
            binary = binary_root + product["product"]
            actual = actual_files[binary]
            dependencies = run(["exec", container, "ldd", binary])
            if actual != product["sha256"] or "not found" in dependencies:
                raise ValueError(f"Linux binary or loader check failed: {product['product']}")
            state["products"].append({"product": product["product"], "sha256": actual, "librariesResolved": True})
        state.update(status="passed-linux-loader", network="none", serviceEndToEndTest=False)
    except BaseException as error:
        state.update(status="failed", error=str(error))
        raise
    finally:
        write_json(release / "runtime-verification.json", state)
        if created:
            subprocess.run(docker + ["rm", "--force", container], stdout=subprocess.DEVNULL, check=True)
    print(json.dumps(state, indent=2))


if __name__ == "__main__":
    main()

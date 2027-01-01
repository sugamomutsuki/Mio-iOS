"""Check the unsigned iPhone payload and remove only unreferenced Xcode stubs."""
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys


def read_plist(bundle):
    with (bundle / "Info.plist").open("rb") as stream:
        return plistlib.load(stream)


def clean(app):
    frameworks = app / "Frameworks"
    binaries = [app / read_plist(app)["CFBundleExecutable"]]
    stubs = []
    for bundle in frameworks.glob("*.framework"):
        info = read_plist(bundle)
        executable = bundle / info["CFBundleExecutable"]
        binaries.append(executable)
        # Xcode 27 copies small dummy dylibs for these statically linked
        # XCFrameworks. They require a fictitious OS and contain no resources.
        if (info.get("MinimumOSVersion") == "100.0"
                and info["CFBundleIdentifier"].startswith("com.mpvkit.")
                and executable.stat().st_size < 65536
                and set(bundle.iterdir()) == {bundle / "Info.plist", executable}):
            stubs.append(bundle)

    dependencies = set()
    for binary in binaries:
        output = subprocess.check_output(["xcrun", "otool", "-L", str(binary)], text=True)
        for line in output.splitlines():
            if not line.startswith(("\t", " ")):
                continue
            name = line.strip().split(" (compatibility version")[0]
            if ".framework/" in name:
                bundle_name = name.split(".framework/")[0].rsplit("/", 1)[-1] + ".framework"
                if bundle_name != binary.parent.name:
                    dependencies.add(bundle_name)
    for bundle in stubs:
        if bundle.name in dependencies:
            raise RuntimeError(f"unexpected reference to placeholder {bundle.name}")
        shutil.rmtree(bundle)
    if frameworks.is_dir() and not any(frameworks.iterdir()):
        frameworks.rmdir()
    for bundle in frameworks.glob("*.framework"):
        minimum = read_plist(bundle).get("MinimumOSVersion", "0")
        if int(minimum.split(".")[0]) > 27:
            raise RuntimeError(f"{bundle.name} requires iOS {minimum}")
    if not (app / "ThirdPartyNotices.txt").is_file():
        raise RuntimeError("missing third-party notices")
    print(f"Checked {len(binaries)} binaries, removed {len(stubs)} unreferenced placeholders")


if __name__ == "__main__":
    clean(Path(sys.argv[1]))

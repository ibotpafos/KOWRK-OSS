#!/usr/bin/env python3
"""Build a separate Mac fixture, with neither login nor a real call."""
import os
import plistlib
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
desktop = root / "desktop"
dist = root / "dist"
release_core = Path("native/target/swift-core/release/libkowrk_native.a")
app = dist / "KOWRK Swift.app"
with (app / "Contents/Info.plist").open("rb") as info:
    metadata = plistlib.load(info)
    assert metadata["CFBundleDisplayName"] == metadata["CFBundleName"] == "Коврик"


def run(*args, **options):
    return subprocess.run(args, check=True, **options)


with tempfile.TemporaryDirectory(prefix="kowrk-layout-", dir=dist) as directory:
    work = Path(directory)
    sources = desktop / "Sources/KOWRKDesktop"
    route = (sources / "Services/CallAudioDevices.swift").read_text().replace("import LiveKit", "")
    fixture = work / "AudioRoute.swift"
    fixture.write_text(route + "\n" + (root / "tests/fixtures/AudioRouteFixture.swift").read_text())
    run("swiftc", "-parse-as-library", fixture, sources / "Models/CallHandoff.swift", "-o", work / "route")
    run(work / "route", timeout=12)
    package = work / "desktop"
    shutil.copytree(desktop, package, ignore=shutil.ignore_patterns(".build"))
    core = work / release_core
    core.parent.mkdir(parents=True)
    os.link(root / release_core, core)
    build = package / ".build"
    build.mkdir()
    old_build = desktop / ".build"
    for name in ("artifacts", "checkouts", "repositories"):
        if (old_build / name).exists():
            # APFS clones keep the already-resolved LiveKit/Sparkle dependencies local.
            run("cp", "-cR", old_build / name, build / name)
    state = old_build / "workspace-state.json"
    if state.exists():
        (build / state.name).write_text(state.read_text().replace(str(desktop), str(package)))

    sources = package / "Sources/KOWRKDesktop"
    entry = sources / "App/KowrkApp.swift"
    source = entry.read_text()
    assert source.count("store.startListening()") == 1
    entry.write_text(source.replace("store.startListening()", "store.runLayoutFixture()"))
    store = sources / "Stores/WorkspaceStore.swift"
    source = store.read_text()
    decode = "guard let source = CGImageSourceCreateWithURL(url as CFURL, nil)"
    assert source.count(decode) == 1, "Update the probe when thumbnail decoding moves"
    source = source.replace(decode, 'precondition(!Thread.isMainThread, "Chat thumbnail decoded on the main thread")\n        ' + decode)
    store.write_text(source + (root / "tests/fixtures/LayoutFixture.swift").read_text())
    call = sources / "Services/WorkspaceCall.swift"
    call.write_text(call.read_text() + (root / "tests/fixtures/ScreenShareFixture.swift").read_text())
    audio = sources / "Services/CallAudioDevices.swift"
    source = audio.read_text()
    enumerate_inputs = "let inputs = manager.inputDevices"
    assert source.count(enumerate_inputs) == 1, "Update the probe when audio route enumeration moves"
    audio.write_text(source.replace(enumerate_inputs,
        'precondition(!Thread.isMainThread, "LiveKit enumerated audio devices on the main thread")\n        '
        + enumerate_inputs))
    view = sources / "Views/ConversationView.swift"
    source, writes = re.subn(
        r"(nearBottom = value)",
        r"LayoutWriteProbe.sample(); \1",
        view.read_text(),
    )
    # Visible IDs now live in a non-observable reference and do not write SwiftUI state.
    assert writes == 1, "Update the probe when scroll state writers change"
    view.write_text(source)

    run("swift", "build", "--package-path", package, "-c", "release")
    bin_path = run(
        "swift", "build", "--package-path", package, "-c", "release", "--show-bin-path",
        capture_output=True, text=True,
    ).stdout.strip()
    bundle = work / "KOWRK Layout QA.app"
    run("ditto", app, bundle)
    plist = bundle / "Contents/Info.plist"
    run("/usr/libexec/PlistBuddy", "-c", "Set :CFBundleIdentifier ru.generaldigits.kowrk.layoutQA", plist)
    executable = bundle / "Contents/MacOS/KOWRKDesktop"
    shutil.copy2(Path(bin_path) / executable.name, executable)
    run("codesign", "--force", "--deep", "--sign", "-", bundle)
    run(executable, timeout=50)

"""Pin and verify the native iOS + macOS static binaries and offline two-stem model."""
from pathlib import Path
import hashlib
import plistlib
import subprocess
import shutil
import tarfile
import zipfile

root = Path("build/ios").resolve()
root.mkdir(parents=True, exist_ok=True)
cache = root / "stems"
cache.mkdir(exist_ok=True)
assets = root / "audio-resources"
assets.mkdir(exist_ok=True)


def fetch(url, dest, sha=None):
    if not sha or not dest.exists() or hashlib.sha256(dest.read_bytes()).hexdigest() != sha:
        subprocess.run(["curl", "-fsSL", "--proto", "=https", "--retry", "3", "-o", str(dest), url], check=True)
    if sha and hashlib.sha256(dest.read_bytes()).hexdigest() != sha:
        raise ValueError("Invalid digest for " + dest.name)
    return dest


gh = "https://github.com/"
weights = fetch(gh + "k2-fsa/sherpa-onnx/releases/download/source-separation-models/sherpa-onnx-spleeter-2stems-fp16.tar.bz2",
                cache / "models.tar.bz2", "d54561979bd2e08a51e7dbd99ac36bb47564e089eefd403636dbca93e811bba2")
with tarfile.open(weights) as archive:
    for name in ("vocals.fp16.onnx", "accompaniment.fp16.onnx"):
        src = archive.extractfile("sherpa-onnx-spleeter-2stems-fp16/" + name)
        (assets / name).write_bytes(src.read())
        shutil.copyfile(assets / name, root / name)

licenses = {"sherpa-onnx": "k2-fsa/sherpa-onnx/v2.0.3/LICENSE",
            "spleeter": "deezer/spleeter/master/LICENSE",
            "onnxruntime": "microsoft/onnxruntime/v1.28.2/LICENSE"}
for name, url in licenses.items():
    fetch("https://raw.githubusercontent.com/" + url, assets / (name + "-LICENSE.txt"))


def library(platform, name, url, sha):
    folder = cache / (name + "-" + platform)
    with zipfile.ZipFile(fetch(gh + url, folder.with_suffix(".zip"), sha)) as src:
        src.extractall(folder)
    info = next(p for p in folder.rglob("Info.plist") if p.parent.suffix == ".xcframework" and "__MACOSX" not in p.parts)
    meta = plistlib.loads(info.read_bytes())
    result = {}
    for entry in meta["AvailableLibraries"]:
        if entry["SupportedPlatform"] != platform:
            continue
        sdk = ("iphonesimulator" if entry.get("SupportedPlatformVariant") == "simulator"
               else "iphoneos" if platform == "ios" else "macosx")
        base = info.parent / entry["LibraryIdentifier"]
        binary = base / entry["LibraryPath"]
        if binary.suffix == ".framework":
            binary = binary / binary.stem
        versioned = binary.parent / "Versions" / "A" / binary.name
        if versioned.is_file():
            binary = versioned
        if not binary.is_file() or binary.stat().st_size < 1000000:
            raise FileNotFoundError(binary)
        archive = cache / f"lib{name}-{sdk}.a"
        shutil.copyfile(binary, archive)
        result[sdk] = (archive, base)
    return result


for platform, sherpa_hash, ort_hash in [
    ("ios", "36603efc0908a18a3b4b5ec1a81a15accddbe9948720bf4d931ee14506f42481",
     "2c2299acbb461d26d4bac4bc85985d40e7c7177ed6072703ae0846d88b0b4599"),
    ("macos", "f54fb8f2dc19a655e7043fc9f1b260cd4b7e9fd7eceb0136310653ae459a015f",
     "cb0b0bec912c77229517c463e28a3fac9674c521f9599919efff1ef2b42f3da0")
]:
    sherpa = library(platform, "sherpa", "k2-fsa/sherpa-onnx/releases/download/xcframework/"
                     f"sherpa-onnx-v2.0.3-{platform}-static.xcframework.zip", sherpa_hash)
    ort = library(platform, "onnx", "csukuangfj/onnxruntime-libs/releases/download/v1.28.2/"
                  f"onnxruntime-{platform}-static-xcframework-1.28.2.xcframework.zip", ort_hash)
    for sdk in (["iphoneos", "iphonesimulator"] if platform == "ios" else ["macosx"]):
        binary, base = sherpa[sdk]
        header = next(p for p in base.rglob("c-api.h") if "SherpaOnnxOfflineSourceSeparationProcess" in p.read_text())
        flags = [str(binary), str(ort[sdk][0]), "-lc++", "-framework", "Accelerate",
                 "-framework", "CoreML", "-framework", "CoreFoundation", "-lz"]
        if sdk == "macosx":
            flags = ["-D", "WASLORA_STEMS", "-import-objc-header", str(header)] + flags
            (root / "mac-stems.rsp").write_text("\n".join('"' + arg + '"' for arg in flags))
        else:
            (root / (sdk + ".xcconfig")).write_text(
                "SWIFT_ACTIVE_COMPILATION_CONDITIONS = $(inherited) WASLORA_STEMS\n"
                f"SWIFT_OBJC_BRIDGING_HEADER = {header}\n"
                "OTHER_LDFLAGS = $(inherited) " + " ".join(flags) + "\n")

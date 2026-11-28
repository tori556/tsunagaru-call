from __future__ import annotations
import argparse
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

state = {
    "agp_min": "8.9.1",
    "kotlin_min": "2.1.20",
    "gradle_min": "8.11.1",
    "sdk_min": 36,
    "target_sdk_min": 35,
    "min_sdk_min": 24,
    "desugar_lib_ver": "2.1.4",
    "disable_builtin_kotlin": False,
}

def ver_tuple(v: str):
    nums = [int(x) for x in re.findall(r"\d+", str(v))]
    return (nums + [0, 0, 0])[:3]

def ensure_pub_get():
    cmd = ["flutter", "pub", "get"]
    if Path("pubspec.lock").exists():
        cmd.append("--enforce-lockfile")
        print("[security] Enforcing pubspec.lock (--enforce-lockfile)")
    subprocess.run(cmd, check=True)

def run_checks():
    res = subprocess.run(["flutter", "analyze", "--no-fatal-infos", "--no-fatal-warnings"], text=True)
    if res.returncode != 0:
        sys.exit(res.returncode)
    tres = subprocess.run(["flutter", "test"], text=True)
    if tres.returncode != 0:
        sys.exit(tres.returncode)

def find_android_sdk() -> Path | None:
    for key in ("ANDROID_HOME", "ANDROID_SDK_ROOT"):
        val = os.environ.get(key)
        if val and Path(val).exists():
            return Path(val)
    default_sdk = Path("/usr/local/lib/android/sdk")
    return default_sdk if default_sdk.exists() else None

def find_sdkmanager(sdk_root: Path | None) -> str | None:
    if sdk_root:
        for cand in [
            sdk_root / "cmdline-tools/latest/bin/sdkmanager",
            *sorted(sdk_root.glob("cmdline-tools/*/bin/sdkmanager"), reverse=True),
            sdk_root / "tools/bin/sdkmanager",
        ]:
            if cand.exists():
                return str(cand)
    return shutil.which("sdkmanager")

def ensure_android_platform(sdk_ver: int):
    sdk_root = find_android_sdk()
    if not sdk_root:
        return
    platforms_dir = sdk_root / "platforms"
    exact_dir = platforms_dir / f"android-{sdk_ver}"
    if exact_dir.exists():
        return
    sdkmanager = find_sdkmanager(sdk_root)
    if sdkmanager:
        subprocess.run(
            [sdkmanager, "--licenses"],
            input="y\n" * 100,
            text=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        )
        available = subprocess.run([sdkmanager, "--list"], capture_output=True, text=True, check=False).stdout or ""
        pkg_to_install = f"platforms;android-{sdk_ver}" if re.search(rf"platforms;android-{sdk_ver}\b", available) else None
        if not pkg_to_install:
            minors = re.findall(rf"platforms;android-{sdk_ver}\.\d+", available)
            if minors:
                pkg_to_install = sorted(set(minors), key=ver_tuple)[-1]
        if pkg_to_install and re.fullmatch(r"platforms;android-\d+(?:\.\d+)?", pkg_to_install):
            subprocess.run(
                [sdkmanager, pkg_to_install],
                input="y\n" * 50,
                text=True,
                check=False,
            )
    if not exact_dir.exists() and platforms_dir.exists():
        minor_dirs = sorted(platforms_dir.glob(f"android-{sdk_ver}.*"), key=lambda p: ver_tuple(p.name))
        if minor_dirs:
            try:
                exact_dir.symlink_to(minor_dirs[-1])
            except OSError:
                pass

def patch_gradle_file(path: Path):
    txt = path.read_text(encoding="utf-8", errors="ignore")
    orig = txt
    agp_min, kotlin_min = state["agp_min"], state["kotlin_min"]
    sdk_min, target_min, min_sdk = str(state["sdk_min"]), str(state["target_sdk_min"]), str(state["min_sdk_min"])
    desugar_ver = state["desugar_lib_ver"]
    is_kts = path.suffix == ".kts"
    is_app_module = path.parent.name == "app" and path.name in ("build.gradle", "build.gradle.kts")

    def repl_single(pattern, target):
        nonlocal txt
        txt = re.sub(pattern, lambda m: f"{m.group(1)}{target}" if ver_tuple(m.group(2)) < ver_tuple(target) else m.group(0), txt)

    def repl_pair(pattern, target):
        nonlocal txt
        txt = re.sub(pattern, lambda m: f"{m.group(1)}{target}{m.group(3)}" if ver_tuple(m.group(2)) < ver_tuple(target) else m.group(0), txt)

    repl_single(r'(com\.android\.application["\']\s*\)?\s*\.?\s*version\s*\(?\s*["\'])([0-9]+\.[0-9]+(?:\.[0-9]+)?)', agp_min)
    repl_single(r'(com\.android\.library["\']\s*\)?\s*\.?\s*version\s*\(?\s*["\'])([0-9]+\.[0-9]+(?:\.[0-9]+)?)', agp_min)
    repl_single(r'(com\.android\.tools\.build:gradle:)([0-9]+\.[0-9]+(?:\.[0-9]+)?)', agp_min)
    repl_single(r'(org\.jetbrains\.kotlin\.android["\']\s*\)?\s*\.?\s*version\s*\(?\s*["\'])([0-9]+\.[0-9]+(?:\.[0-9]+)?)', kotlin_min)
    repl_single(r'(kotlin-gradle-plugin:)([0-9]+\.[0-9]+(?:\.[0-9]+)?)', kotlin_min)
    repl_pair(r'(ext\.kotlin_version\s*=\s*["\'])([0-9]+\.[0-9]+(?:\.[0-9]+)?)(["\'])', kotlin_min)

    if is_app_module:
        txt = re.sub(r'(compileSdk\s*=?\s*)flutter\.compileSdkVersion\b', rf'\g<1>{sdk_min}', txt)
        txt = re.sub(r'(targetSdk\s*=?\s*)flutter\.targetSdkVersion\b', rf'\g<1>{target_min}', txt)
        txt = re.sub(r'(minSdk\s*=?\s*)flutter\.minSdkVersion\b', rf'\g<1>{min_sdk}', txt)
        txt = re.sub(r'(minSdkVersion\s*\(?\s*)flutter\.minSdkVersion(\s*\)?)', rf'\g<1>{min_sdk}\2', txt)

    repl_pair(r'(compileSdk\s*=?\s*\(?["\']?(?:android-)?)([0-9]+)(["\']?\)?)', sdk_min)
    repl_pair(r'(compileSdkVersion\s*\(?["\']?(?:android-)?)([0-9]+)(["\']?\)?)', sdk_min)
    repl_single(r'(compileSdkVersion\s+)([0-9]+)', sdk_min)
    repl_pair(r'(targetSdk\s*=?\s*\(?["\']?(?:android-)?)([0-9]+)(["\']?\)?)', target_min)
    repl_pair(r'(targetSdkVersion\s*\(?["\']?(?:android-)?)([0-9]+)(["\']?\)?)', target_min)

    if is_app_module:
        repl_pair(r'(minSdk\s*=?\s*\(?)([0-9]+)(\)?)', min_sdk)
        repl_pair(r'(minSdkVersion\s*\(?)([0-9]+)(\)?)', min_sdk)

        if is_kts:
            if "isCoreLibraryDesugaringEnabled" not in txt:
                if re.search(r"compileOptions\s*\{", txt):
                    txt = re.sub(r"(compileOptions\s*\{)", r"\1\n        isCoreLibraryDesugaringEnabled = true", txt, count=1)
                else:
                    txt = re.sub(r"(android\s*\{)", r"\1\n    compileOptions {\n        isCoreLibraryDesugaringEnabled = true\n    }", txt, count=1)
            if "coreLibraryDesugaring(" not in txt:
                dep_line = f'    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:{desugar_ver}")'
                txt = re.sub(r"(?m)^(dependencies\s*\{)", rf"\1\n{dep_line}", txt, count=1) if re.search(r"(?m)^dependencies\s*\{", txt) else txt.rstrip() + f"\n\ndependencies {{\n{dep_line}\n}}\n"
        else:
            if "coreLibraryDesugaringEnabled" not in txt:
                if re.search(r"compileOptions\s*\{", txt):
                    txt = re.sub(r"(compileOptions\s*\{)", r"\1\n        coreLibraryDesugaringEnabled true", txt, count=1)
                else:
                    txt = re.sub(r"(android\s*\{)", r"\1\n    compileOptions {\n        coreLibraryDesugaringEnabled true\n    }", txt, count=1)
            if "coreLibraryDesugaring " not in txt and "coreLibraryDesugaring(" not in txt:
                dep_line = f"    coreLibraryDesugaring 'com.android.tools:desugar_jdk_libs:{desugar_ver}'"
                txt = re.sub(r"(?m)^(dependencies\s*\{)", rf"\1\n{dep_line}", txt, count=1) if re.search(r"(?m)^dependencies\s*\{", txt) else txt.rstrip() + f"\n\ndependencies {{\n{dep_line}\n}}\n"

    if txt != orig:
        path.write_text(txt, encoding="utf-8")

def patch_gradle_properties():
    gp = Path("android/gradle.properties")
    if not gp.exists():
        return
    gtxt = gp.read_text(encoding="utf-8", errors="ignore")
    orig = gtxt
    jvm_line = "org.gradle.jvmargs=-Xmx4g -XX:MaxMetaspaceSize=1g -Dfile.encoding=UTF-8"
    gtxt = re.sub(r"(?m)^org\.gradle\.jvmargs=.*$", jvm_line, gtxt) if re.search(r"(?m)^org\.gradle\.jvmargs=", gtxt) else gtxt.rstrip() + "\n" + jvm_line + "\n"
    if state["disable_builtin_kotlin"] and "android.builtInKotlin" not in gtxt:
        gtxt = gtxt.rstrip() + "\nandroid.builtInKotlin=false\n"
    if gtxt != orig:
        gp.write_text(gtxt, encoding="utf-8")

def patch_all():
    ensure_android_platform(state["sdk_min"])
    android_dir = Path("android")
    if android_dir.exists():
        for path in android_dir.rglob("*"):
            if path.is_file() and (path.suffix in {".gradle", ".kts"} or path.name in ("build.gradle", "settings.gradle")):
                patch_gradle_file(path)
    wrapper = Path("android/gradle/wrapper/gradle-wrapper.properties")
    if wrapper.exists():
        wtxt = wrapper.read_text(encoding="utf-8", errors="ignore")
        gmin = state["gradle_min"]
        new_wtxt = re.sub(
            r"gradle-([0-9]+(?:\.[0-9]+)+)-(bin|all)\.zip",
            lambda m: f"gradle-{gmin if ver_tuple(m.group(1)) < ver_tuple(gmin) else m.group(1)}-{m.group(2)}.zip",
            wtxt,
        )
        if new_wtxt != wtxt:
            wrapper.write_text(new_wtxt, encoding="utf-8")
    patch_gradle_properties()

def run_build() -> tuple[int, str]:
    env = os.environ.copy()
    env["TSUNAGARU_COMPILE_SDK"] = str(state["sdk_min"])
    build_num = os.environ.get("GITHUB_RUN_NUMBER", "1")
    repo_slug = os.environ.get("GITHUB_REPOSITORY", "")

    rel_ks = os.environ.get("TSUNAGARU_RELEASE_KEYSTORE", "")
    is_release = bool(rel_ks and Path(rel_ks).is_file())

    cmd = ["flutter", "build", "apk"]
    if is_release:
        print("[security] Release keystore active: building hardened --release APK with Dart obfuscation")
        cmd.extend(["--release", "--obfuscate", "--split-debug-info=build/app/outputs/symbols"])
    else:
        print("[security-warn] Release signing secrets not set: building --debug APK (configure RELEASE_KEYSTORE_B64 / RELEASE_STORE_PASSWORD / RELEASE_KEY_ALIAS / RELEASE_KEY_PASSWORD for hardened release builds)")
        cmd.append("--debug")

    cmd.extend([
        f"--build-name=1.0.{build_num}",
        f"--build-number={build_num}",
        f"--dart-define=APP_BUILD_NUMBER={build_num}",
        f"--dart-define=GITHUB_REPO={repo_slug}",
    ])

    proc = subprocess.Popen(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        bufsize=1,
        env=env,
    )
    lines = []
    assert proc.stdout is not None
    for line in proc.stdout:
        sys.stdout.write(line)
        sys.stdout.flush()
        lines.append(line.rstrip("\n"))
    return proc.wait(), "\n".join(lines)

def adapt_from_error(log_text: str) -> bool:
    changed = False
    sdk_reqs = [int(x) for pat in (r"compileSdk\s+(?:of\s+at\s+least\s+|version\s+)(\d+)", r"compile against version\s+(\d+)\s+or later", r"minCompileSdk[^\d]*(\d+)") for x in re.findall(pat, log_text, re.IGNORECASE)]
    if sdk_reqs and max(sdk_reqs) > state["sdk_min"]:
        state["sdk_min"] = max(sdk_reqs)
        changed = True
    min_reqs = [int(x) for pat in (r"uses-sdk:minSdkVersion\s+\d+\s+cannot be smaller than version\s+(\d+)", r"minSdk(?:Version)?\s+(?:of\s+at\s+least\s+|version\s+)?(\d+)\s+or\s+(?:higher|later)") for x in re.findall(pat, log_text, re.IGNORECASE)]
    if min_reqs and max(min_reqs) > state["min_sdk_min"]:
        state["min_sdk_min"] = max(min_reqs)
        changed = True
    g_reqs = re.findall(r"Minimum supported Gradle version is\s+([0-9]+(?:\.[0-9]+)+)", log_text)
    if g_reqs and ver_tuple(sorted(g_reqs, key=ver_tuple)[-1]) > ver_tuple(state["gradle_min"]):
        state["gradle_min"] = sorted(g_reqs, key=ver_tuple)[-1]
        changed = True
    if not state["disable_builtin_kotlin"] and re.search(r"builtInKotlin|built-in Kotlin", log_text, re.IGNORECASE):
        state["disable_builtin_kotlin"] = True
        changed = True
    return changed

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--checks-only", action="store_true")
    parser.add_argument("--build-only", action="store_true")
    args = parser.parse_args()

    if args.checks_only and args.build_only:
        print("[error] Cannot specify both --checks-only and --build-only", file=sys.stderr)
        sys.exit(2)

    if not args.build_only:
        patch_all()
        ensure_pub_get()
        run_checks()
        if args.checks_only:
            return

    patch_all()
    for attempt in range(1, 4):
        rc, log_text = run_build()
        if rc == 0:
            return
        if attempt < 3 and adapt_from_error(log_text):
            patch_all()
        else:
            sys.exit(rc)

if __name__ == "__main__":
    main()

import json
import re
import sys
from pathlib import Path

src_main = Path("android/app/src/main")
if src_main.exists():
    for kt in src_main.rglob("MainActivity.kt"):
        txt = kt.read_text(encoding="utf-8", errors="ignore")
        orig = txt
        txt = txt.replace(
            "io.flutter.embedding.android.FlutterActivity",
            "io.flutter.embedding.android.FlutterFragmentActivity",
        )
        txt = re.sub(r":\s*FlutterActivity\s*\(\s*\)", ": FlutterFragmentActivity()", txt)
        if txt != orig:
            kt.write_text(txt, encoding="utf-8")

    for jv in src_main.rglob("MainActivity.java"):
        txt = jv.read_text(encoding="utf-8", errors="ignore")
        orig = txt
        txt = txt.replace(
            "io.flutter.embedding.android.FlutterActivity",
            "io.flutter.embedding.android.FlutterFragmentActivity",
        )
        txt = re.sub(r"extends\s+FlutterActivity\b", "extends FlutterFragmentActivity", txt)
        if txt != orig:
            jv.write_text(txt, encoding="utf-8")

# R8 保護ルールを android/app/ へ配置
pg_src = Path("scripts/proguard-rules.pro")
if pg_src.exists() and Path("android/app").exists():
    Path("android/app/proguard-rules.pro").write_text(pg_src.read_text(encoding="utf-8"), encoding="utf-8")
    print("[patch] Installed android/app/proguard-rules.pro")

# 外部の平文 HTTP は禁止しつつ、just_audio 等の端末内ループバック (127.0.0.1/localhost) のみ許可
xml_dir = Path("android/app/src/main/res/xml")
if Path("android/app/src/main").exists():
    xml_dir.mkdir(parents=True, exist_ok=True)
    (xml_dir / "network_security_config.xml").write_text(
        """<?xml version="1.0" encoding="utf-8"?>
<network-security-config>
    <base-config cleartextTrafficPermitted="false" />
    <domain-config cleartextTrafficPermitted="true">
        <domain includeSubdomains="false">127.0.0.1</domain>
        <domain includeSubdomains="false">localhost</domain>
    </domain-config>
</network-security-config>
""",
        encoding="utf-8",
    )

manifest = Path("android/app/src/main/AndroidManifest.xml")
if manifest.exists():
    mtxt = manifest.read_text(encoding="utf-8", errors="ignore")
    orig_m = mtxt

    # 既存の READ_EXTERNAL_STORAGE に maxSdkVersion="32" が無ければ強制付与
    def enforce_max_sdk32(match: re.Match) -> str:
        tag = match.group(0)
        if "android:maxSdkVersion" in tag:
            return tag
        return tag.replace("/>", ' android:maxSdkVersion="32" />')

    mtxt = re.sub(
        r'<uses-permission\b[^>]*android:name="android\.permission\.READ_EXTERNAL_STORAGE"[^>]*/>',
        enforce_max_sdk32,
        mtxt,
    )

    permissions = [
        ("android.permission.INTERNET", ""),
        ("android.permission.ACCESS_NETWORK_STATE", ""),
        ("android.permission.CAMERA", ""),
        ("android.permission.RECORD_AUDIO", ""),
        ("android.permission.MODIFY_AUDIO_SETTINGS", ""),
        ("android.permission.BLUETOOTH_CONNECT", ""),
        ("android.permission.POST_NOTIFICATIONS", ""),
        ("android.permission.USE_BIOMETRIC", ""),
        ("android.permission.USE_FINGERPRINT", ""),
        ("android.permission.REQUEST_INSTALL_PACKAGES", ""),
        ("android.permission.USE_FULL_SCREEN_INTENT", ""),
        ("android.permission.FOREGROUND_SERVICE", ""),
        ("android.permission.FOREGROUND_SERVICE_MICROPHONE", ""),
        ("android.permission.FOREGROUND_SERVICE_PHONE_CALL", ""),
        ("android.permission.WAKE_LOCK", ""),
        ("android.permission.VIBRATE", ""),
        ("android.permission.READ_MEDIA_IMAGES", ""),
        ("android.permission.READ_MEDIA_VIDEO", ""),
        ("android.permission.READ_MEDIA_AUDIO", ""),
        ("android.permission.READ_EXTERNAL_STORAGE", ' android:maxSdkVersion="32"'),
    ]
    perm_inserts = [
        f'    <uses-permission android:name="{perm}"{extra} />'
        for perm, extra in permissions
        if f'android:name="{perm}"' not in mtxt
    ]
    if perm_inserts:
        mtxt = re.sub(r"(?m)^([ \t]*<application\b)", "\n".join(perm_inserts) + "\n" + r"\1", mtxt, count=1)

    # MainActivity に showWhenLocked と turnScreenOn を個別に保証
    def patch_main_activity(match: re.Match) -> str:
        tag = match.group(0)
        for attr in ("android:showWhenLocked", "android:turnScreenOn"):
            if attr not in tag:
                tag = tag.replace(
                    'android:name=".MainActivity"',
                    f'android:name=".MainActivity"\n            {attr}="true"',
                    1,
                )
        return tag

    mtxt = re.sub(r'<activity\b[^>]*android:name="\.MainActivity"[^>]*>', patch_main_activity, mtxt, count=1, flags=re.S)

    query_items = [
        ("works.jubilee.timetree", '        <package android:name="works.jubilee.timetree" />'),
        ("jp.naver.line.android", '        <package android:name="jp.naver.line.android" />'),
        ('android:scheme="timetree"', '        <intent>\n            <action android:name="android.intent.action.VIEW" />\n            <data android:scheme="timetree" />\n        </intent>'),
        ('android:scheme="line"', '        <intent>\n            <action android:name="android.intent.action.VIEW" />\n            <data android:scheme="line" />\n        </intent>'),
        ('android:scheme="https"', '        <intent>\n            <action android:name="android.intent.action.VIEW" />\n            <data android:scheme="https" />\n        </intent>'),
    ]
    missing_queries = [snippet for key, snippet in query_items if key not in mtxt]
    if missing_queries:
        q_body = "\n".join(missing_queries) + "\n"
        if "</queries>" in mtxt:
            mtxt = mtxt.replace("</queries>", q_body + "    </queries>", 1)
        else:
            mtxt = re.sub(r"(?m)^([ \t]*<application\b)", "    <queries>\n" + q_body + "    </queries>\n" + r"\1", mtxt, count=1)

    # XML コメントを避けて行頭インデント付きの <application ...> タグのみを硬化
    def harden_application_tag(match: re.Match) -> str:
        tag = match.group(0)
        attrs = {
            "android:label": "trancefer",
            "android:allowBackup": "false",
            "android:usesCleartextTraffic": "false",
            "android:networkSecurityConfig": "@xml/network_security_config",
        }
        for attr, val in attrs.items():
            pattern = rf'{re.escape(attr)}="[^"]*"'
            if re.search(pattern, tag):
                tag = re.sub(pattern, f'{attr}="{val}"', tag, count=1)
            else:
                tag = tag.replace("<application", f'<application\n        {attr}="{val}"', 1)
        return tag

    mtxt, app_hits = re.subn(r"(?ms)^[ \t]*<application\b[^>]*>", harden_application_tag, mtxt, count=1)
    if app_hits != 1:
        print("[error] Could not locate <application> tag in AndroidManifest.xml", file=sys.stderr)
        sys.exit(1)

    if mtxt != orig_m:
        manifest.write_text(mtxt, encoding="utf-8")

gs_json = Path("android/app/google-services.json")
if gs_json.exists():
    try:
        gs_data = json.loads(gs_json.read_text(encoding="utf-8", errors="ignore"))
        pkgs = [
            c.get("client_info", {}).get("android_client_info", {}).get("package_name", "")
            for c in gs_data.get("client", [])
        ]
        print(f"[patch] google-services.json packages: {pkgs}")
    except Exception as exc:
        print(f"[error] Failed reading google-services.json: {exc}", file=sys.stderr)
        sys.exit(1)

    app_id = None
    for afile in (Path("android/app/build.gradle.kts"), Path("android/app/build.gradle")):
        if afile.exists():
            atxt = afile.read_text(encoding="utf-8", errors="ignore")
            m = re.search(r'applicationId\s*=?\s*["\']([^"\']+)["\']', atxt)
            if m:
                app_id = m.group(1)
                break
    if app_id and pkgs and app_id not in pkgs:
        print(f"[error] applicationId ({app_id}) not found in google-services.json ({pkgs})", file=sys.stderr)
        sys.exit(1)

    settings_applied = False
    for sfile in (Path("android/settings.gradle.kts"), Path("android/settings.gradle")):
        if sfile.exists():
            stxt = sfile.read_text(encoding="utf-8", errors="ignore")
            if "com.google.gms.google-services" in stxt:
                settings_applied = True
                break
            line = (
                '    id("com.google.gms.google-services") version "4.4.2" apply false'
                if sfile.suffix == ".kts"
                else '    id "com.google.gms.google-services" version "4.4.2" apply false'
            )
            new_stxt, n = re.subn(r"(?m)^(plugins\s*\{)", rf"\1\n{line}", stxt, count=1)
            if n > 0:
                sfile.write_text(new_stxt, encoding="utf-8")
                settings_applied = True
                break

    if not settings_applied:
        for bfile in (Path("android/build.gradle.kts"), Path("android/build.gradle")):
            if bfile.exists() and "com.google.gms:google-services" in bfile.read_text(encoding="utf-8", errors="ignore"):
                settings_applied = True
                break

    app_applied = False
    for afile in (Path("android/app/build.gradle.kts"), Path("android/app/build.gradle")):
        if afile.exists():
            atxt = afile.read_text(encoding="utf-8", errors="ignore")
            if "com.google.gms.google-services" in atxt:
                app_applied = True
                break
            line = (
                '    id("com.google.gms.google-services")'
                if afile.suffix == ".kts"
                else '    id "com.google.gms.google-services"'
            )
            new_atxt, n = re.subn(r"(?m)^(plugins\s*\{)", rf"\1\n{line}", atxt, count=1)
            if n > 0:
                afile.write_text(new_atxt, encoding="utf-8")
                app_applied = True
                break

    if not (settings_applied and app_applied):
        print(
            f"[error] Google Services plugin could not be enabled (settings={settings_applied}, app={app_applied})",
            file=sys.stderr,
        )
        sys.exit(1)
    print("[patch] Google Services plugin verified/enabled.")

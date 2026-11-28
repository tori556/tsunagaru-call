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

manifest = Path("android/app/src/main/AndroidManifest.xml")
if manifest.exists():
    mtxt = manifest.read_text(encoding="utf-8", errors="ignore")
    orig_m = mtxt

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
        ("android.permission.REQUEST_INSTALL_PACKAGES", ""),  # アプリ内更新APKインストール用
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
        if perm not in mtxt
    ]
    if perm_inserts:
        mtxt = re.sub(r"(<application\b)", "\n".join(perm_inserts) + "\n" + r"\1", mtxt, count=1)

    if "android:showWhenLocked" not in mtxt:
        mtxt = re.sub(
            r'(<activity[^>]*android:name="\.MainActivity")',
            r'\1\n            android:showWhenLocked="true"\n            android:turnScreenOn="true"',
            mtxt,
            count=1,
        )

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
            mtxt = re.sub(r"(<application\b)", "    <queries>\n" + q_body + "    </queries>\n" + r"\1", mtxt, count=1)

    # <application> タグ内のラベル設定＋セキュリティ強化属性（バックアップ無効・平文HTTP禁止）
    def harden_application_tag(match: re.Match) -> str:
        tag = match.group(0)
        attrs = {
            "android:label": "trancefer",
            "android:allowBackup": "false",
            "android:usesCleartextTraffic": "false",
        }
        for attr, val in attrs.items():
            pattern = rf'{re.escape(attr)}="[^"]*"'
            if re.search(pattern, tag):
                tag = re.sub(pattern, f'{attr}="{val}"', tag, count=1)
            else:
                tag = tag.replace("<application", f'<application\n        {attr}="{val}"', 1)
        return tag

    mtxt = re.sub(r"<application\b[^>]*>", harden_application_tag, mtxt, count=1, flags=re.S)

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
        print(f"[patch] Error reading google-services.json: {exc}", file=sys.stderr)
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
            # 行頭（列0）のトップレベル plugins { のみに限定して誤爆を防止
            new_stxt, n = re.subn(r"(?m)^(plugins\s*\{)", rf"\1\n{line}", stxt, count=1)
            if n > 0:
                sfile.write_text(new_stxt, encoding="utf-8")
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

    if settings_applied and app_applied:
        print("[patch] Google Services plugin verified/enabled.")
    else:
        print(f"[patch] Warning: Google Services plugin auto-enable incomplete (settings={settings_applied}, app={app_applied})")

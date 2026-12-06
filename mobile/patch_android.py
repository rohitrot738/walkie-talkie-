"""Patches the generated Android project (run after `flutter create .`)."""
import os
import re

FILEPATHS = '''<?xml version="1.0" encoding="utf-8"?>
<paths xmlns:android="http://schemas.android.com/apk/res/android">
    <files-path name="internal_apk_storage" path="ota_update/"/>
</paths>
'''

PERMISSIONS = ['INTERNET', 'RECORD_AUDIO', 'MODIFY_AUDIO_SETTINGS', 'CAMERA', 'FOREGROUND_SERVICE',
               'FOREGROUND_SERVICE_MICROPHONE', 'POST_NOTIFICATIONS', 'WAKE_LOCK', 'ACCESS_NETWORK_STATE',
               'REQUEST_INSTALL_PACKAGES', 'ACCESS_WIFI_STATE', 'CHANGE_WIFI_MULTICAST_STATE']

# Volume / headset / Bluetooth button se PTT, aur offline mode mein Wi-Fi broadcast lock
MAIN_ACTIVITY = '''package {package}

import android.content.Context
import android.content.Intent
import android.media.session.MediaSession
import android.media.session.PlaybackState
import android.net.wifi.WifiManager
import android.os.Build
import android.view.KeyEvent
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {{
    private var channel: MethodChannel? = null
    private var pttEnabled = false
    private var session: MediaSession? = null
    private var multicastLock: WifiManager.MulticastLock? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {{
        super.configureFlutterEngine(flutterEngine)
        channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "walkie/ptt").also {{
            it.setMethodCallHandler {{ call, result ->
                when (call.method) {{
                    "setEnabled" -> {{
                        pttEnabled = call.arguments == true
                        updateSession()
                        result.success(null)
                    }}
                    "lanLock" -> {{
                        setLanLock(call.arguments == true)
                        result.success(null)
                    }}
                    else -> result.notImplemented()
                }}
            }}
        }}
    }}

    private fun isVolumeKey(code: Int) =
        code == KeyEvent.KEYCODE_VOLUME_UP || code == KeyEvent.KEYCODE_VOLUME_DOWN

    private fun isMediaKey(code: Int) =
        code == KeyEvent.KEYCODE_HEADSETHOOK || code == KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE ||
            code == KeyEvent.KEYCODE_MEDIA_PLAY || code == KeyEvent.KEYCODE_MEDIA_PAUSE

    // Volume button: dabaye rakho = bolo. Headset button: ek baar dabao = on/off
    override fun dispatchKeyEvent(event: KeyEvent): Boolean {{
        if (pttEnabled && isVolumeKey(event.keyCode)) {{
            if (event.action == KeyEvent.ACTION_DOWN && event.repeatCount == 0) channel?.invokeMethod("down", null)
            if (event.action == KeyEvent.ACTION_UP) channel?.invokeMethod("up", null)
            return true
        }}
        if (pttEnabled && isMediaKey(event.keyCode)) {{
            if (event.action == KeyEvent.ACTION_DOWN && event.repeatCount == 0) channel?.invokeMethod("toggle", null)
            return true
        }}
        return super.dispatchKeyEvent(event)
    }}

    // Bluetooth headset ke button media session ko milte hain (screen band hone par bhi)
    private fun updateSession() {{
        if (pttEnabled && session == null) {{
            session = MediaSession(this, "walkie").apply {{
                setCallback(object : MediaSession.Callback() {{
                    override fun onMediaButtonEvent(intent: Intent): Boolean {{
                        val ev: KeyEvent? = if (Build.VERSION.SDK_INT >= 33)
                            intent.getParcelableExtra(Intent.EXTRA_KEY_EVENT, KeyEvent::class.java)
                        else @Suppress("DEPRECATION") intent.getParcelableExtra(Intent.EXTRA_KEY_EVENT)
                        if (ev != null && isMediaKey(ev.keyCode) && ev.action == KeyEvent.ACTION_DOWN && ev.repeatCount == 0) {{
                            channel?.invokeMethod("toggle", null)
                        }}
                        return true
                    }}
                }})
                setPlaybackState(PlaybackState.Builder()
                    .setActions(PlaybackState.ACTION_PLAY_PAUSE or PlaybackState.ACTION_PLAY or PlaybackState.ACTION_PAUSE)
                    .setState(PlaybackState.STATE_PLAYING, 0, 1f)
                    .build())
                isActive = true
            }}
        }} else if (!pttEnabled) {{
            session?.release()
            session = null
        }}
    }}

    // Kuch phones lock ke bina Wi-Fi broadcast (offline host discovery) gira dete hain
    private fun setLanLock(on: Boolean) {{
        if (on && multicastLock == null) {{
            val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
            multicastLock = wifi.createMulticastLock("walkie-lan").apply {{
                setReferenceCounted(false)
                acquire()
            }}
        }} else if (!on) {{
            multicastLock?.release()
            multicastLock = null
        }}
    }}

    override fun onDestroy() {{
        session?.release()
        session = null
        setLanLock(false)
        super.onDestroy()
    }}
}}
'''

SERVICE = '''        <service android:name="com.pravera.flutter_foreground_task.service.ForegroundService"
            android:foregroundServiceType="microphone" android:exported="false"/>
        <provider android:name="sk.fourq.otaupdate.OtaUpdateFileProvider"
            android:authorities="${applicationId}.ota_update_provider"
            android:exported="false" android:grantUriPermissions="true">
            <meta-data android:name="android.support.FILE_PROVIDER_PATHS" android:resource="@xml/filepaths"/>
        </provider>
'''

SIGNING = '''val keystorePath = System.getenv("KEYSTORE_PATH")
    signingConfigs {
        if (keystorePath != null) {
            create("release") {
                storeFile = file(keystorePath)
                storePassword = System.getenv("KEYSTORE_PASSWORD")
                keyAlias = System.getenv("KEY_ALIAS")
                keyPassword = System.getenv("KEYSTORE_PASSWORD")
            }
        }
    }

    buildTypes {'''


def patch_manifest():
    p = 'android/app/src/main/AndroidManifest.xml'
    s = open(p).read()
    if 'FOREGROUND_SERVICE_MICROPHONE' in s:
        return
    perms = ''.join(f'    <uses-permission android:name="android.permission.{n}"/>\n' for n in PERMISSIONS)
    s = s.replace('<application', perms + '    <application', 1)
    s = s.replace('</application>', SERVICE + '    </application>', 1)
    # allow http:// servers for testing
    s = s.replace('<application', '<application android:usesCleartextTraffic="true"', 1)
    open(p, 'w').write(s)


def patch_gradle():
    p = 'android/app/build.gradle.kts'
    s = open(p).read()

    def sub(pattern, repl):
        nonlocal s
        s, n = re.subn(pattern, lambda _: repl, s, count=1)
        assert n == 1, f'gradle patch failed: {pattern}'

    sub(r'minSdk\s*=\s*[^\n]+', 'minSdk = 23')
    # ota_update needs core library desugaring
    sub(r'compileOptions \{', 'compileOptions {\n        isCoreLibraryDesugaringEnabled = true')
    sub(r'buildTypes \{', SIGNING)
    sub(r'signingConfig = signingConfigs\.getByName\("debug"\)',
        'signingConfig = signingConfigs.findByName("release") ?: signingConfigs.getByName("debug")')
    s += '\ndependencies {\n    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.5")\n}\n'
    open(p, 'w').write(s)


def write_main_activity():
    for root, _, files in os.walk('android/app/src/main'):
        if 'MainActivity.kt' in files:
            p = os.path.join(root, 'MainActivity.kt')
            package = re.search(r'^package\s+(\S+)', open(p).read(), re.M).group(1)
            open(p, 'w').write(MAIN_ACTIVITY.format(package=package))
            return
    raise SystemExit('MainActivity.kt nahi mila')


def write_filepaths():
    # FileProvider paths used by ota_update to install the downloaded APK
    os.makedirs('android/app/src/main/res/xml', exist_ok=True)
    open('android/app/src/main/res/xml/filepaths.xml', 'w').write(FILEPATHS)


patch_manifest()
patch_gradle()
write_filepaths()
write_main_activity()

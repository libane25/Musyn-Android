# Musyn Android Edition

Android-port of Musyn.
Target devices: OnePlus 15 and Samsung Galaxy S24 Ultra.
Target Android version: Android 16.

The app source lives in `Musyn-Android-port.zip`, with newer source changes in `overlay/` (mirroring the app layout). GitHub Actions unpacks the archive, applies the overlay, and builds an ARM64 release APK. The current install file is `Musyn-arm64.apk`. YouTube Music sign-in uses an in-app browser and saves the session on this device.

Version 0.4.0 adds a video player and video downloader: search YouTube videos from Library > Videos, stream them fullscreen, or download them for offline playback.

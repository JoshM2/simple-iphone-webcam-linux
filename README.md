# iPhone Webcam for Linux

Use an iPhone's camera as a webcam on Linux, over USB or Wi‑Fi. **Nothing to install on Linux.** It only uses what a stock Fedora or Ubuntu desktop already ships: Python 3, GStreamer, PipeWire and usbmuxd.

```
iPhone app ──MJPEG over HTTP :5000──▶ USB (usbmuxd) or Wi‑Fi ──▶ iphone-webcam.py ──▶ PipeWire camera "iPhone Webcam"
```

- **iOS app**: captures the camera, compresses each frame as a JPEG and serves them as an MJPEG stream on port 5000. It only encodes while something is connected. JPEG is used because every Linux system can decode it with no extra codecs.
- **Linux**: `linux/iphone-webcam.py` uses only the Python standard library. It tunnels the port over USB by talking to usbmuxd directly (no `iproxy` needed), decodes the stream with GStreamer, and publishes a PipeWire camera called **iPhone Webcam**.

## 1. Get the files

You need two files: the iOS app and one Python script.

- **iOS app**: download `iPhoneWebcam.ipa` from the [latest release](https://github.com/JoshM2/iphone-webcam-linux/releases/latest). It's **unsigned**. Impactor signs it with your Apple ID in the next step.
- **Linux script**: download [`linux/iphone-webcam.py`](https://raw.githubusercontent.com/JoshM2/iphone-webcam-linux/main/linux/iphone-webcam.py). It's a single file that only uses the Python standard library, so it's easy to read before you run it. No need to clone the repo.

```bash
curl -O https://raw.githubusercontent.com/JoshM2/iphone-webcam-linux/main/linux/iphone-webcam.py
```

The IPA is built from this repo's source by the [Build IPA workflow](.github/workflows/build.yml). To build it yourself instead, fork the repo and run *Actions › Build IPA › Run workflow*, then download `iPhoneWebcam-ipa` from the run's artifacts (you need to be signed in to GitHub) and unzip it.

## 2. Install with Impactor

The app isn't on the App Store, so you have to sideload it: install it yourself, signed with your own Apple ID. Impactor does that from Linux.

Get [Impactor](https://flathub.org/apps/dev.khcrysalis.PlumeImpactor) (formerly Plume Impactor) from Flathub:

```bash
flatpak install flathub dev.khcrysalis.PlumeImpactor
```

1. Open Impactor, sign in with your Apple ID and plug in the iPhone.
2. Drop `iPhoneWebcam.ipa` in and install.
3. On the phone, turn on **Settings › Privacy & Security › Developer Mode** (iOS 16+ needs this for sideloaded apps), then reboot.
4. With a free Apple ID, the app expires after 7 days. Reinstall or refresh it with Impactor when that happens.

## 3. Use it

1. Open the **Webcam** app on the iPhone and keep it in the foreground. iOS doesn't let apps use the camera in the background. Use **Dim screen** to save battery and reduce heat.
2. On Linux, from the folder where you saved the script:

```bash
python3 iphone-webcam.py                      # USB (plug in, unlock, tap Trust)
python3 iphone-webcam.py --wifi 192.168.1.23  # Wi‑Fi (the app shows its IP)
python3 iphone-webcam.py --preview            # just show the stream in a window
```

3. In your app, pick the camera **iPhone Webcam**. The script reconnects on its own if the phone disconnects.

To quickly check the phone side, open `http://<phone-ip>:5000/` in a browser on the same Wi‑Fi.

### Which apps can see it

The camera is a **PipeWire camera**, the modern Linux camera interface. Apps have to support it:

| App | How |
|---|---|
| **OBS** | Add a *Video Capture Device (PipeWire)* source |
| **Firefox** | Works through the camera portal. If it doesn't appear, set `media.webrtc.camera.allow-pipewire` to `true` in `about:config` |
| **Chrome / Chromium** | Enable `chrome://flags/#enable-webrtc-pipewire-camera` |
| Discord, Zoom, Skype and other apps that only look at `/dev/video*` | Won't see it. See below |

**For apps that only look at `/dev/video*`**, you need the `v4l2loopback` kernel module, which does require an install. With it loaded, run `python3 iphone-webcam.py --v4l2 /dev/video10` to write to the loopback device with ffmpeg. Fedora's stock `ffmpeg-free` decodes MJPEG fine, so no codec install is needed.

### Settings in the app

| Setting    | Options |
|------------|---------|
| Camera     | Wide, Ultra Wide, Front |
| Resolution | 540p, 720p (default), 1080p |
| Rotation   | 0° = landscape. Use 90°/270° for portrait, 180° if the image is upside down |

MJPEG uses more bandwidth than video codecs like H.264: roughly 30–60 Mbit/s at 1080p. That's no problem over USB. Over Wi‑Fi, 720p is the safer choice.

## Troubleshooting

- **"usbmuxd isn't running"**: usbmuxd starts automatically when an iPhone is plugged in. Unlock the phone, tap *Trust*, and replug if needed.
- **"iPhone found, but nothing is listening"**: open the Webcam app and keep it on screen.
- **Wi‑Fi doesn't connect**: allow the *Local Network* prompt the first time (Settings › Privacy & Security › Local Network › Webcam). The phone and PC must be on the same network, and client isolation must be off.
- **Port 5000 already in use on the PC (USB mode)**: `--local-port 5050`.

## Project layout

```
project.yml                     XcodeGen spec (the .xcodeproj is generated in CI)
App/Sources/
  CameraManager.swift           AVCaptureSession + settings
  JPEGEncoder.swift             Frame → JPEG (Core Image)
  MJPEGServer.swift             Network.framework HTTP/MJPEG server, drops frames for slow clients
  ContentView.swift             UI
.github/workflows/build.yml     Builds the unsigned IPA
linux/iphone-webcam.py          Linux side: USB tunnel + GStreamer → PipeWire camera
```

To build on a Mac: `brew install xcodegen && xcodegen generate && open iPhoneWebcam.xcodeproj`.

## License

MIT. See [LICENSE](LICENSE).

#!/usr/bin/env python3
"""Turn the iPhone Webcam app's stream into a camera on Linux.

Needs nothing beyond a stock Fedora/Ubuntu desktop: python3, GStreamer with its
PipeWire plugin (pipewiresink) and JPEG decoder, and usbmuxd for USB.

    python3 iphone-webcam.py                    # USB
    python3 iphone-webcam.py --wifi 192.168.1.23 --code abcd2345
    python3 iphone-webcam.py --preview          # show a window instead
    python3 iphone-webcam.py --v4l2 /dev/video10  # optional: write to v4l2loopback via ffmpeg

By default it creates a PipeWire camera called "iPhone Webcam". Apps that use
PipeWire cameras (Firefox, Chrome with the flag on, OBS) can select it.

Wi-Fi has to be turned on in the app, and needs the access code it shows.
"""

import argparse
import plistlib
import shutil
import signal
import socket
import struct
import subprocess
import sys
import threading
import time

USBMUXD_SOCKET = "/var/run/usbmuxd"
BOUNDARY = "frame"
NODE_NAME = "iphone-webcam"
NODE_DESCRIPTION = "iPhone Webcam"

_last_log = None


def log(msg):
    """Print a message, skipping exact repeats (retries would otherwise spam)."""
    global _last_log
    if msg != _last_log:
        print(f"[iphone-webcam] {msg}", file=sys.stderr, flush=True)
        _last_log = msg


# --- USB tunnel via usbmuxd (what `iproxy` does, in pure Python) ---------------

class UsbmuxError(Exception):
    pass


_USBMUX_BASE = {
    "ClientVersionString": "iphone-webcam",
    "ProgName": "iphone-webcam",
    "kLibUSBMuxVersion": 3,
}


def _recv_exact(sock, n):
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise UsbmuxError("usbmuxd closed the connection")
        buf += chunk
    return buf


def _usbmux_request(sock, payload, tag):
    body = plistlib.dumps({**_USBMUX_BASE, **payload})
    # header: total length, protocol version 1, message type 8 (plist), tag
    sock.sendall(struct.pack("<IIII", 16 + len(body), 1, 8, tag) + body)
    length, _version, _type, _tag = struct.unpack("<IIII", _recv_exact(sock, 16))
    return plistlib.loads(_recv_exact(sock, length - 16))


def _usbmux_socket():
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        s.connect(USBMUXD_SOCKET)
    except OSError:
        s.close()
        raise UsbmuxError("usbmuxd isn't running. Plug in the iPhone, unlock it and tap Trust.")
    return s


def _find_usb_device():
    with _usbmux_socket() as s:
        reply = _usbmux_request(s, {"MessageType": "ListDevices"}, 1)
    for dev in reply.get("DeviceList", []):
        if dev.get("Properties", {}).get("ConnectionType") == "USB":
            return dev["DeviceID"]
    raise UsbmuxError("No iPhone found over USB. Plug it in, unlock it and tap Trust.")


def usbmux_connect(port):
    """Open a TCP connection to `port` on the iPhone, tunnelled over USB."""
    device_id = _find_usb_device()
    s = _usbmux_socket()
    reply = _usbmux_request(
        s,
        {"MessageType": "Connect", "DeviceID": device_id, "PortNumber": socket.htons(port)},
        2,
    )
    if reply.get("MessageType") != "Result" or reply.get("Number") != 0:
        s.close()
        raise UsbmuxError("iPhone found, but nothing is listening. Is the Webcam app open?")
    return s


def _pipe(src, dst):
    try:
        while True:
            data = src.recv(65536)
            if not data:
                break
            dst.sendall(data)
    except OSError:
        pass
    finally:
        for s in (src, dst):
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass


def start_usb_forwarder(local_port, device_port):
    """Listen on 127.0.0.1:local_port and tunnel every connection to the phone."""
    try:
        server = socket.create_server(("127.0.0.1", local_port))
    except OSError as e:
        sys.exit(f"Can't listen on 127.0.0.1:{local_port} ({e}). Try --local-port 5050.")

    def accept_loop():
        while True:
            client, _ = server.accept()
            try:
                phone = usbmux_connect(device_port)
            except (UsbmuxError, OSError) as e:
                log(str(e))
                client.close()
                continue
            log("Connected to iPhone over USB")
            threading.Thread(target=_pipe, args=(client, phone), daemon=True).start()
            threading.Thread(target=_pipe, args=(phone, client), daemon=True).start()

    threading.Thread(target=accept_loop, daemon=True).start()


# --- Pipelines ------------------------------------------------------------------

def gst_command(url, preview):
    source = [
        "souphttpsrc", f"location={url}", "is-live=true", "do-timestamp=true", "timeout=5",
        "!", "multipartdemux", f"boundary={BOUNDARY}",
        "!", "queue", "max-size-buffers=2", "leaky=downstream",
        "!", "jpegdec",
        "!", "videoconvert",
    ]
    if preview:
        sink = ["!", "autovideosink", "sync=false"]
    else:
        # gst-launch re-joins argv with spaces, so the whole value must be quoted
        # and the space-containing description escaped inside it.
        props = (
            "props,media.class=Video/Source,media.role=Camera,"
            f'node.name={NODE_NAME},node.description=\\"{NODE_DESCRIPTION}\\"'
        )
        sink = [
            # PipeWire needs a fixed frame rate to schedule a camera node.
            "!", "videorate", "drop-only=false",
            # YUY2, like a real webcam: Chrome's PipeWire camera code (and so
            # Teams/Meet in Chrome) crashes its capture service on I420.
            "!", "video/x-raw,format=YUY2,framerate=30/1",
            # With its own buffer pool, pipewiresink in provide mode stalls after
            # a few frames and consumers see the same frame over and over.
            "!", "pipewiresink", "mode=provide", "sync=false", "use-bufferpool=false",
            f"client-name={NODE_NAME}", f'stream-properties="{props}"',
        ]
    return ["gst-launch-1.0", "-q"] + source + sink


def ffmpeg_v4l2_command(url, device):
    return [
        "ffmpeg", "-hide_banner", "-loglevel", "warning", "-nostdin",
        "-fflags", "nobuffer", "-f", "mpjpeg", "-i", url,
        "-fps_mode", "passthrough", "-pix_fmt", "yuv420p", "-f", "v4l2", device,
    ]


def check_tools(args):
    if args.v4l2:
        if not shutil.which("ffmpeg"):
            sys.exit("--v4l2 needs ffmpeg.")
        return
    if not shutil.which("gst-launch-1.0"):
        sys.exit("gst-launch-1.0 not found (GStreamer tools).")
    needed = ["souphttpsrc", "multipartdemux", "jpegdec", "videoconvert"]
    needed.append("autovideosink" if args.preview else "pipewiresink")
    missing = [e for e in needed
               if subprocess.run(["gst-inspect-1.0", "--exists", e]).returncode != 0]
    if missing:
        sys.exit("Missing GStreamer elements: " + ", ".join(missing))


def wifi_status(args):
    """Ask the app for the stream and return the HTTP status line, then hang up."""
    with socket.create_connection((args.wifi, args.port), timeout=2) as s:
        s.sendall(f"GET /{args.code} HTTP/1.1\r\nHost: {args.wifi}:{args.port}\r\n\r\n".encode())
        return s.makefile("rb").readline(256).decode("latin-1").strip()


def phone_reachable(args):
    """Quietly check the app is reachable before starting the (noisy) pipeline."""
    try:
        if not args.wifi:
            usbmux_connect(args.port).close()
            return True
        status = wifi_status(args)
    except UsbmuxError as e:
        log(str(e))
        return False
    except OSError as e:
        log(f"Can't reach {args.wifi}:{args.port} ({e.strerror or e}). "
            "Is the Webcam app open, with \"Allow Wi-Fi connections\" on?")
        return False
    if " 403 " in f"{status} ":
        sys.exit("The app refused the access code. Use the --code shown in the Webcam app.")
    return True


def main():
    p = argparse.ArgumentParser(description="Use the iPhone Webcam app as a Linux camera.")
    p.add_argument("-w", "--wifi", metavar="IP", help="connect over Wi-Fi to this IP (default: USB)")
    p.add_argument("-c", "--code", help="access code shown in the app (needed for --wifi)")
    p.add_argument("-p", "--port", type=int, default=5000, help="port the app listens on (default 5000)")
    p.add_argument("-l", "--local-port", type=int, default=5000, help="local port for the USB tunnel (default 5000)")
    p.add_argument("--preview", action="store_true", help="show the stream in a window instead")
    p.add_argument("--v4l2", metavar="DEVICE", help="write to a v4l2loopback device with ffmpeg instead of PipeWire")
    args = p.parse_args()
    if args.wifi and not args.code:
        p.error("--wifi needs --code: the access code shown in the app under \"Allow Wi-Fi connections\"")
    if args.code and not args.code.isalnum():
        p.error("--code should be letters and digits only, as shown in the app")

    check_tools(args)

    if args.wifi:
        url = f"http://{args.wifi}:{args.port}/{args.code}"
    else:
        start_usb_forwarder(args.local_port, args.port)
        url = f"http://127.0.0.1:{args.local_port}/"
        print(f"USB tunnel: 127.0.0.1:{args.local_port} -> iPhone:{args.port} "
              f"(browser test: {url})")

    if args.v4l2:
        cmd = ffmpeg_v4l2_command(url, args.v4l2)
        print(f"Writing to {args.v4l2}. Ctrl+C to stop.")
    else:
        cmd = gst_command(url, args.preview)
        if not args.preview:
            print(f'PipeWire camera "{NODE_DESCRIPTION}" is available while streaming. Ctrl+C to stop.')

    # Treat SIGTERM like Ctrl+C so the pipeline is stopped too; an orphaned
    # gst-launch would leave a frozen "iPhone Webcam" node behind.
    def on_sigterm(*_):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, on_sigterm)

    proc = None
    try:
        while True:
            if not phone_reachable(args):
                time.sleep(2)
                continue
            log("Connected, streaming.")
            proc = subprocess.Popen(cmd)
            proc.wait()
            log("Stream ended, reconnecting...")
            time.sleep(1)
    except KeyboardInterrupt:
        print()
    finally:
        if proc and proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()


if __name__ == "__main__":
    main()

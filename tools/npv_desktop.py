"""Desktop controls for a local Xray SOCKS proxy."""

import argparse
from contextlib import suppress
from datetime import datetime
from pathlib import Path
import platform
from queue import Empty, SimpleQueue
import signal
import subprocess
import sys
from threading import Event, Thread
import tkinter as tk
from tkinter import filedialog, ttk

from npv_connect import default_engine, probe_url
from npv_session import Connection, Metrics, SOCKS_PORT, read_profile
from npvt_envelope import MalformedEnvelope, UnsupportedVersion
from xray_profile import ProfileError

TITLE = "Napster Desktop"
BG = "#11191c"
SURFACE = "#1c292d"
LINE = "#3b5055"
TEXT = "#edf5f2"
MUTED = "#b0c1c1"
ACCENT = "#a4edcf"
INACTIVE = "#76908d"
ERROR = "#ffb9ad"

STATES = {
    "idle": ("Disconnected", "Choose a profile file to get started."),
    "loaded": ("Ready to connect", "Configure your apps to use the local SOCKS proxy."),
    "protected": ("Decoder required", "Select a compatible decoder you trust to open this profile."),
    "invalid_file": ("File could not be opened", "Choose a supported NPV or Xray profile file."),
    "validating": ("Validating profile…", "Checking settings with Xray."),
    "starting": ("Starting proxy…", "Waiting for the local SOCKS listener."),
    "verifying": ("Checking connection…", "Requesting the supplied URL through the proxy."),
    "connected": ("Proxy ready", "The SOCKS listener is accepting connections."),
    "verified": ("Proxy verified", "The test URL responded through the SOCKS proxy."),
    "stopping": ("Disconnecting…", "Waiting for Xray and any active checks to finish."),
    "disconnected": ("Disconnected", "The local SOCKS proxy has stopped."),
    "unsupported_version": ("Unsupported version", "Choose a compatible NPV export."),
    "malformed_envelope": ("Invalid NPV file", "The profile file has invalid framing or content."),
    "invalid_profile": ("Unsupported profile settings", "Choose a compatible profile in the file."),
    "invalid_url": ("Invalid test URL", "Enter an HTTP or HTTPS URL without credentials or fragments."),
    "needs_authorized_decoder": ("Decoder required", "Select a compatible decoder you trust."),
    "decoder_not_found": ("Decoder unavailable", "Choose an executable on this computer."),
    "decoder_timeout": ("Decoder timed out", "Check the decoder and try again."),
    "decoder_invalid_output": ("Decoder returned invalid output", "Use a decoder that returns an Xray JSON profile."),
    "decoder_failed": ("Decoder failed", "Check that it supports this file and has the required access."),
    "passphrase_required": ("Passphrase required", "Use an authorized decoder that can access the passphrase."),
    "recipient_key_required": ("Recipient key required", "Use an authorized decoder with the recipient key."),
    "profile_expired": ("Profile expired", "Ask the issuer for an updated profile."),
    "issuer_restricts_export": ("Export restricted", "The issuer restricts exporting this profile."),
    "engine_not_found": ("Xray unavailable", "Install Xray or launch the desktop app with --xray."),
    "engine_validation_timeout": ("Xray validation timed out", "Check the Xray installation and retry."),
    "engine_rejected_profile": ("Xray rejected the profile", "Choose a compatible profile and Xray release."),
    "engine_exited": ("Xray exited", "The local SOCKS proxy has stopped."),
    "socks_startup_timeout": ("Proxy startup timed out", "The SOCKS listener did not become ready."),
    "socks_port_unavailable": ("SOCKS port already in use", f"Free localhost port {SOCKS_PORT} and retry."),
    "curl_not_found": ("curl unavailable", "Install curl or clear the optional test URL."),
    "probe_failed": ("Connection check failed", "Check the test URL and proxy settings."),
    "local_io_error": ("Local access error", "Check the selected file and required executables."),
    "unexpected_error": ("Connection could not start", "Check the profile and try again."),
}
PROGRESS = {"validating", "starting", "verifying", "stopping"}
CONNECTED = {"connected", "verified"}
NEUTRAL = {"idle", "loaded", "protected", "disconnected"}


class Tray(Thread):
    """Keep tray callbacks on an event queue shared with Tk's main loop."""

    def __init__(self, notify):
        super().__init__(name="npv-tray", daemon=True)
        self.notify = notify
        self.closing = Event()
        self.icon = None

    def run(self):
        try:
            if sys.platform != "win32" and not sys.platform.startswith("linux"):
                return
            import pystray
            from PIL import Image, ImageDraw

            image = Image.new("RGBA", (64, 64))
            draw = ImageDraw.Draw(image)
            draw.rounded_rectangle((2, 2, 61, 61), radius=13, fill=ACCENT)
            draw.line([(19, 44), (19, 20), (44, 44), (44, 20)], fill=BG, width=6, joint="curve")
            menu = pystray.Menu(
                pystray.MenuItem("Show window", lambda: self.notify("show"), default=True),
                pystray.MenuItem("Disconnect", lambda: self.notify("disconnect")),
                pystray.MenuItem("Quit", lambda: self.notify("quit")),
            )
            icon = pystray.Icon("napster-desktop", image, TITLE, menu)
            icon.run(setup=self._show)
        except Exception:
            pass
        finally:
            self.notify("tray_unavailable")

    def _show(self, icon):
        self.icon = icon
        if self.closing.is_set():
            icon.stop()
            return
        try:
            if sys.platform.startswith("linux"):
                backend = type(icon).__module__.rsplit(".", 1)[-1]
                if backend == "_xorg":
                    self._watch_xorg(icon)
                    return
                if backend == "_gtk":
                    from gi.repository import GLib

                    GLib.idle_add(self._watch_gtk, icon)
                    icon.visible = True
                    return
                if backend == "_appindicator":
                    icon.visible = True
                    self._watch_appindicator()
                    return
                return
            icon.visible = True
        except Exception:
            icon.stop()
            return
        self.notify("tray_ready")

    def _publish_host(self, available):
        self.notify("tray_ready" if available else "tray_unavailable")

    def _watch_xorg(self, icon):
        from Xlib.display import Display

        display = Display()
        try:
            selection = display.intern_atom(f"_NET_SYSTEM_TRAY_S{display.get_default_screen()}")
            previous = False
            while not self.closing.is_set():
                available = bool(display.get_selection_owner(selection))
                if available != previous:
                    icon.visible = available
                    self._publish_host(available)
                    previous = available
                self.closing.wait(1)
        finally:
            display.close()

    def _watch_gtk(self, icon):
        status = icon._status_icon
        status.connect("notify::embedded", lambda status, _property: self._publish_host(status.is_embedded()))
        self._publish_host(status.is_embedded())
        return False

    def _watch_appindicator(self):
        previous = False
        while not self.closing.is_set():
            try:
                status = subprocess.run(
                    ["gdbus", "call", "--session", "--dest", "org.kde.StatusNotifierWatcher",
                     "--object-path", "/StatusNotifierWatcher", "--method", "org.freedesktop.DBus.Properties.Get",
                     "org.kde.StatusNotifierWatcher", "IsStatusNotifierHostRegistered"],
                    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=1, check=True,
                )
                available = status.stdout.strip() == b"(<true>,)"
            except FileNotFoundError:
                return
            except (OSError, subprocess.SubprocessError):
                available = False
            if available != previous:
                self._publish_host(available)
                previous = available
            self.closing.wait(2)

    def close(self):
        self.closing.set()
        if self.icon is not None:
            with suppress(Exception):
                self.icon.stop()


class Desktop:
    def __init__(self, root, engine):
        self.root = root
        self.engine = engine
        self.events = SimpleQueue()
        self.connection = None
        self.data = None
        self.decoder_path = None
        self.needs_decoder = False
        self.closing = False
        self.tray_ready = False
        self.state = "idle"

        self.file = tk.StringVar(root)
        self.decoder = tk.StringVar(root)
        self.selection = tk.StringVar(root)
        self.url = tk.StringVar(root)

        self._layout()
        self._set_state("idle", log=False)
        self._sync_controls()
        self.tray = Tray(self.events.put)
        self.tray.start()
        self.root.after(70, self._poll)

    def _layout(self):
        root = self.root
        root.title(TITLE)
        root.geometry("466x540")
        root.configure(background=BG)
        root.protocol("WM_DELETE_WINDOW", self.minimize)
        root.bind("<Control-o>", lambda _event: self.open_profile() if self.connection is None else None)
        root.bind("<Control-q>", lambda _event: self.quit())
        root.columnconfigure(0, weight=1)
        root.rowconfigure(0, weight=1)

        style = ttk.Style(root)
        style.theme_use("clam")
        style.configure("TEntry", fieldbackground=BG, foreground=TEXT, insertcolor=TEXT,
                        bordercolor=LINE, lightcolor=BG, darkcolor=BG, padding=6)
        style.map("TEntry", fieldbackground=[("readonly", BG), ("disabled", SURFACE)],
                  foreground=[("disabled", INACTIVE)], bordercolor=[("focus", ACCENT)])
        style.configure("TCombobox", fieldbackground=BG, background=SURFACE,
                        foreground=TEXT, arrowcolor=TEXT, bordercolor=LINE,
                        lightcolor=BG, darkcolor=BG, padding=6)
        style.map("TCombobox", fieldbackground=[("readonly", BG), ("disabled", SURFACE)],
                  foreground=[("disabled", INACTIVE)], selectbackground=[("readonly", BG)],
                  selectforeground=[("readonly", TEXT)], bordercolor=[("focus", ACCENT)])
        style.configure("Vertical.TScrollbar", background=SURFACE, troughcolor=BG,
                        arrowcolor=MUTED, bordercolor=BG, lightcolor=SURFACE, darkcolor=SURFACE)
        root.option_add("*TCombobox*Listbox.background", SURFACE)
        root.option_add("*TCombobox*Listbox.foreground", TEXT)
        root.option_add("*TCombobox*Listbox.selectBackground", ACCENT)
        root.option_add("*TCombobox*Listbox.selectForeground", BG)

        panel = tk.Frame(root, background=BG, padx=20, pady=20)
        panel.grid(sticky="nsew")
        panel.columnconfigure(0, weight=1)
        panel.rowconfigure(5, weight=1)
        heading = tk.Label(panel, text=TITLE, bg=BG, fg=TEXT, font=("TkDefaultFont", 19, "bold"))
        heading.grid(row=0, column=0, sticky="w", pady=(0, 12))

        status = tk.Frame(panel, bg=SURFACE, padx=13, pady=11)
        status.grid(row=1, column=0, sticky="ew", pady=(0, 14))
        status.columnconfigure(0, weight=1)
        self.status = tk.Label(status, bg=SURFACE, anchor="w", font=("TkDefaultFont", 12, "bold"))
        self.status.grid(row=0, column=0, sticky="ew")
        self.detail = tk.Label(status, bg=SURFACE, fg=MUTED, anchor="w", justify="left")
        self.detail.grid(row=1, column=0, sticky="ew", pady=(3, 0))
        status.bind("<Configure>", lambda event: self.detail.configure(wraplength=max(1, event.width - 26)))

        form = tk.Frame(panel, bg=BG)
        form.grid(row=2, column=0, sticky="ew")
        form.columnconfigure(1, weight=1)

        tk.Label(form, text="File", bg=BG, fg=MUTED).grid(row=0, column=0, sticky="w", padx=(0, 10))
        ttk.Entry(form, textvariable=self.file, state="readonly", width=12).grid(row=0, column=1, sticky="ew")
        self.file_button = self._button(form, "Browse…", self.open_profile)
        self.file_button.grid(row=0, column=2, padx=(8, 0), sticky="ew")

        tk.Label(form, text="Profile", bg=BG, fg=MUTED).grid(row=1, column=0, sticky="w", padx=(0, 10))
        self.profile_box = ttk.Combobox(form, textvariable=self.selection, width=12, state="disabled")
        self.profile_box.grid(row=1, column=1, columnspan=2, sticky="ew", pady=(7, 0))

        self.decoder_label = tk.Label(form, text="Decoder", bg=BG, fg=MUTED)
        self.decoder_label.grid(row=2, column=0, sticky="w", padx=(0, 10))
        self.decoder_entry = ttk.Entry(form, textvariable=self.decoder, state="readonly", width=12)
        self.decoder_entry.grid(row=2, column=1, sticky="ew", pady=(7, 0))
        self.decoder_button = self._button(form, "Browse…", self.open_decoder)
        self.decoder_button.grid(row=2, column=2, sticky="ew", padx=(8, 0), pady=(7, 0))

        tk.Label(form, text="Test URL", bg=BG, fg=MUTED).grid(row=3, column=0, sticky="w", padx=(0, 10))
        self.url_box = ttk.Entry(form, textvariable=self.url, width=12)
        self.url_box.grid(row=3, column=1, columnspan=2, sticky="ew", pady=(7, 0))
        tk.Label(form, text="Defaults to Cloudflare for latency", bg=BG, fg=MUTED, anchor="w").grid(
            row=4, column=1, columnspan=2, sticky="ew", pady=(3, 0),
        )

        action = tk.Frame(panel, bg=BG)
        action.grid(row=3, column=0, sticky="ew", pady=(14, 14))
        action.columnconfigure(1, weight=1)
        self.connection_button = self._button(action, "Connect", self.toggle_connection, primary=True)
        self.connection_button.grid(row=0, column=0, sticky="w")
        self.listener = tk.Label(action, bg=BG, fg=MUTED, anchor="e", text=f"SOCKS5  127.0.0.1:{SOCKS_PORT}")
        self.listener.grid(row=0, column=1, sticky="ew", padx=(8, 0))

        traffic = tk.Frame(panel, bg=SURFACE, padx=10, pady=8)
        traffic.grid(row=4, column=0, sticky="ew", pady=(0, 12))
        self.metrics = []
        for column, title in enumerate(("Upload", "Download", "Latency")):
            traffic.columnconfigure(column, weight=1, uniform="metrics")
            tk.Label(traffic, text=title, bg=SURFACE, fg=MUTED).grid(row=0, column=column)
            value = tk.Label(traffic, bg=SURFACE, fg=TEXT, font=("TkDefaultFont", 11, "bold"))
            value.grid(row=1, column=column)
            self.metrics.append(value)
        self._set_metrics(Metrics())

        journal = tk.Frame(panel, bg=BG)
        journal.grid(row=5, column=0, sticky="nsew")
        journal.columnconfigure(0, weight=1)
        journal.rowconfigure(1, weight=1)
        tk.Label(journal, text="Activity", bg=BG, fg=MUTED).grid(row=0, column=0, sticky="w", pady=(0, 4))
        self.tray_button = self._button(journal, "Minimize", self.minimize)
        self.tray_button.grid(row=0, column=1, sticky="e", padx=(0, 6), pady=(0, 4))
        self._button(journal, "Quit", self.quit).grid(row=0, column=2, sticky="e", pady=(0, 4))
        self.log = tk.Text(journal, bg=SURFACE, fg=TEXT, relief="flat", wrap="word", height=4, width=12,
                           state="disabled", padx=8, pady=5, highlightthickness=1,
                           highlightbackground=LINE, highlightcolor=ACCENT, font="TkFixedFont")
        self.log.grid(row=1, column=0, columnspan=3, sticky="nsew")
        scrollbar = ttk.Scrollbar(journal, orient="vertical", command=self.log.yview)
        scrollbar.grid(row=1, column=3, sticky="ns")
        self.log.configure(yscrollcommand=scrollbar.set)
        self.root.update_idletasks()
        root.minsize(360, 510)

    @staticmethod
    def _button(parent, text, command, primary=False):
        return tk.Button(
            parent, text=text, command=command, padx=12, pady=4, relief="flat", bd=0,
            bg=ACCENT if primary else SURFACE, fg=BG if primary else TEXT,
            activebackground="#d3f5e8" if primary else LINE, activeforeground=BG if primary else TEXT,
            disabledforeground="#52645e" if primary else INACTIVE, highlightthickness=1,
            highlightbackground=LINE, highlightcolor=ACCENT, takefocus=True,
        )

    def open_profile(self):
        name = filedialog.askopenfilename(
            parent=self.root, title="Open profile file",
            filetypes=[("Profile files", "*.npv *.npvs *.npvt *.npvo *.json"), ("All files", "*")],
        )
        if not name:
            return
        path = Path(name)
        self.data = None
        self.file.set(path.name)
        self.selection.set("")
        self.profile_box.configure(values=())
        self.needs_decoder = False
        self.decoder_path = None
        self.decoder.set("")
        try:
            self.data, profiles, self.needs_decoder = read_profile(path)
        except UnsupportedVersion:
            self._set_state("unsupported_version")
        except MalformedEnvelope:
            self._set_state("malformed_envelope")
        except (OSError, ProfileError):
            self._set_state("invalid_file")
        else:
            self.profile_box.configure(values=profiles)
            self.profile_box.current(0)
            self._set_state("protected" if self.needs_decoder else "loaded")
        self._sync_controls()

    def open_decoder(self):
        name = filedialog.askopenfilename(parent=self.root, title="Select a trusted local decoder")
        if name:
            path = Path(name)
            self.decoder_path = str(path)
            self.decoder.set(path.name)
            self._set_state("loaded")
            self._sync_controls()

    def _sync_controls(self):
        active = self.connection is not None
        ready = self.data is not None and (not self.needs_decoder or self.decoder_path is not None)
        self.file_button.configure(state="disabled" if active else "normal")
        self.url_box.configure(state="disabled" if active else "normal")
        self.decoder_button.configure(state="disabled" if active else "normal")
        self.profile_box.configure(state="disabled" if active or self.data is None else "readonly")
        for widget in (self.decoder_label, self.decoder_entry, self.decoder_button):
            if self.needs_decoder:
                widget.grid()
            else:
                widget.grid_remove()
        self.connection_button.configure(
            text="Disconnect" if active else "Connect",
            state="normal" if active and self.state != "stopping" or not active and ready else "disabled",
        )

    def toggle_connection(self):
        if self.connection is not None:
            self.disconnect()
            return
        if self.data is None or self.needs_decoder and self.decoder_path is None:
            return
        url = self.url.get().strip()
        if url:
            try:
                url = probe_url(url)
            except argparse.ArgumentTypeError:
                self._set_state("invalid_url")
                self.url_box.focus_set()
                return
        index = self.profile_box.current() + 1 if self.data.startswith(b"NPVO1\n") else None
        self.connection = Connection(self.data, index, self.decoder_path, self.engine, url, self.events.put)
        self._sync_controls()
        self.connection.start()

    def disconnect(self):
        if self.connection is not None and self.state != "stopping":
            self.connection.disconnect()
            self._set_state("stopping")
            self._sync_controls()

    def _set_state(self, state, log=True):
        self.state = state if state in STATES else "unexpected_error"
        if self.state not in CONNECTED:
            self._set_metrics(Metrics())
        title, detail = STATES[self.state]
        color = ACCENT if self.state in CONNECTED else TEXT if self.state in NEUTRAL | PROGRESS else ERROR
        self.status.configure(text=title, fg=color)
        self.detail.configure(text=detail)
        if log:
            self._log(title)

    def _set_metrics(self, metrics):
        def speed(rate):
            if rate is None:
                return "—"
            for unit in ("B/s", "KiB/s", "MiB/s", "GiB/s"):
                if rate < 1024 or unit == "GiB/s":
                    return f"{rate:.0f} {unit}" if unit == "B/s" else f"{rate:.1f} {unit}"
                rate /= 1024

        values = (speed(metrics.upload), speed(metrics.download),
                  "—" if metrics.latency_ms is None else f"{metrics.latency_ms:,.0f} ms")
        for label, value in zip(self.metrics, values):
            label.configure(text=value)

    def _log(self, message):
        self.log.configure(state="normal")
        self.log.insert("end", f"{datetime.now():%H:%M:%S}  {message}\n")
        if int(self.log.index("end-1c").split(".")[0]) > 120:
            self.log.delete("1.0", "2.0")
        self.log.see("end")
        self.log.configure(state="disabled")

    def _poll(self):
        while True:
            try:
                event = self.events.get_nowait()
            except Empty:
                break
            if isinstance(event, Metrics):
                if self.state in CONNECTED:
                    self._set_metrics(event)
            elif event == "show":
                self.root.deiconify()
                self.root.lift()
            elif event == "disconnect":
                self.disconnect()
            elif event == "quit":
                self.quit()
            elif event in {"tray_ready", "tray_unavailable"}:
                self.tray_ready = event == "tray_ready"
                self.tray_button.configure(text="Hide to tray" if self.tray_ready else "Minimize")
                if not self.tray_ready and self.root.state() == "withdrawn":
                    self.root.deiconify()
            elif not (self.state == "stopping" and event in PROGRESS | CONNECTED):
                self._set_state(event)
        if self.connection is not None and not self.connection.is_alive():
            self.connection = None
            self._sync_controls()
        if self.closing and self.connection is None:
            self.tray.close()
            self.root.destroy()
        else:
            self.root.after(70, self._poll)

    def minimize(self):
        if self.tray_ready:
            self.root.withdraw()
        else:
            self.root.iconify()

    def quit(self):
        self.closing = True
        self.disconnect()


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    engine = default_engine()
    if hasattr(sys, "_MEIPASS") and platform.machine().lower() in {"x86_64", "amd64"}:
        engines = Path(sys._MEIPASS) / "vendor" / "engines"
        if sys.platform == "win32":
            bundled = engines / "windows-x64" / "xray.exe"
        else:
            bundled = engines / "linux-x64" / "xray"
        if bundled.is_file():
            engine = str(bundled)
    parser.add_argument("--xray", default=engine, help="Xray executable path")
    args = parser.parse_args(argv)
    try:
        root = tk.Tk()
    except tk.TclError:
        print("Could not open a desktop window. Check that a graphical session is available.", file=sys.stderr)
        return 1
    app = Desktop(root, args.xray)
    previous_interrupt = signal.signal(signal.SIGINT, lambda _signum, _frame: app.events.put("quit"))
    try:
        root.mainloop()
    finally:
        signal.signal(signal.SIGINT, previous_interrupt)
        if app.connection is not None:
            app.connection.disconnect()
            app.connection.join()
        app.tray.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())

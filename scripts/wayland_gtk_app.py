#!/usr/bin/env python3
"""v0.9.250 Wayland GTK3 文本输入探针：把 GtkEntry 的提交内容写到文件。"""
import os
import signal
import sys

import gi

gi.require_version("Gtk", "3.0")
from gi.repository import GLib, Gtk  # noqa: E402

OUT = os.environ.get("WAYLAND_PROBE_OUT", "/tmp/wayland_gtk_out.txt")
TITLE = os.environ.get("WAYLAND_PROBE_TITLE", "wayland-250")


def write_text(text: str) -> None:
    with open(OUT, "w", encoding="utf-8") as fh:
        fh.write(text)
        fh.flush()


def main() -> int:
    write_text("")
    win = Gtk.Window(title=TITLE)
    win.set_default_size(640, 220)
    win.set_position(Gtk.WindowPosition.CENTER)
    box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12)
    box.set_border_width(24)
    entry = Gtk.Entry()
    entry.set_placeholder_text("Wayland text-input probe")
    label = Gtk.Label(label="committed: ")
    label.set_selectable(True)
    box.pack_start(entry, False, False, 0)
    box.pack_start(label, False, False, 0)
    win.add(box)

    def on_changed(widget):
        text = widget.get_text()
        write_text(text)
        label.set_text("committed: " + text)

    entry.connect("changed", on_changed)
    win.connect("destroy", Gtk.main_quit)
    win.show_all()
    entry.grab_focus()
    GLib.timeout_add(200, lambda: (entry.grab_focus(), False)[1])
    signal.signal(signal.SIGTERM, lambda *_: Gtk.main_quit())
    Gtk.main()
    return 0


if __name__ == "__main__":
    sys.exit(main())

#
# Copyright 2026
#
# This work is licensed under the GNU GPLv2 or later.
# See the COPYING file in the top-level directory.
"""Deferred error sink shared by the PCI and USB redirect menus."""

from gi.repository import GLib

from virtinst import log


class MenuErrorSink:
    """Queue errors until the popup closes; a modal would stack over it."""

    def __init__(self, menu):
        self._menu = menu
        self._messages = []

    def show_err(self, msg):
        self._messages.append(msg)
        GLib.idle_add(self._flush_idle)

    def flush(self):
        if self._messages:
            GLib.idle_add(self._flush_idle)

    def _flush_idle(self):
        while self._messages:
            if self._menu.get_mapped():
                return False
            msg = self._messages.pop(0)
            err = getattr(self._menu._parent, "err", None)
            if err is None:
                log.error("%s", msg)
            else:
                err.show_err(msg)
            if self._messages:
                GLib.idle_add(self._flush_idle)
            return False
        return False

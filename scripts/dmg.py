"""Finder layout for the QuotaBar for AI drag-to-Applications installer."""
app = defines["app"]
files = [app]
symlinks = {"Applications": "/Applications"}
icon = app + "/Contents/Resources/AppIcon.icns"
format = "UDZO"
window_rect = ((180, 160), (640, 250))
icon_size = 108
text_size = 14
icon_locations = {"QuotaBar for AI.app": (150, 112), "Applications": (490, 112)}
background = "builtin-arrow"
show_toolbar = False
show_status_bar = False
show_sidebar = False

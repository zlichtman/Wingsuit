"""How the disk image opens in Finder. Never changes the signed app."""
app = defines['app']
files = [app]
symlinks = {'Applications': '/Applications'}
background = defines['background']
icon = app + '/Contents/Resources/AppIcon.icns'
format = 'UDZO'
filesystem = 'APFS'
# The picture is 500 high. The rest is Finder's title bar.
window_rect = ((200, 160), (720, 532))
default_view = 'icon-view'
show_toolbar = show_status_bar = show_pathbar = show_sidebar = show_tab_view = False
arrange_by = None
icon_size = 116
text_size = 13
label_pos = 'bottom'
# The hidden support files sit outside the window.
icon_locations = {'Wingsuit.app': (180, 330), 'Applications': (540, 330),
                  '.background.tiff': (1200, 1200), '.VolumeIcon.icns': (1200, 1200)}
include_icon_view_settings = True
include_list_view_settings = False

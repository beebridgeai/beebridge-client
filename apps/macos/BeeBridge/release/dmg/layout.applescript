on run argv
    set volumePath to item 1 of argv
    set volumeFile to POSIX file volumePath
    set guide to (POSIX file (volumePath & "/.background/install.tiff")) as alias
    tell application "Finder"
        set installVolume to item volumeFile
        set installWindow to make new Finder window to installVolume
        tell installWindow
            set current view to icon view
            set toolbar visible to false
            set statusbar visible to false
            set pathbar visible to false
            set bounds to {160, 120, 760, 448}
        end tell
        set arrangement of icon view options of installWindow to not arranged
        set icon size of icon view options of installWindow to 96
        set text size of icon view options of installWindow to 14
        set label position of icon view options of installWindow to bottom
        set shows item info of icon view options of installWindow to false
        set background picture of icon view options of installWindow to guide
        set position of item "BeeBridge.app" of installVolume to {155, 118}
        set position of item "Applications" of installVolume to {445, 118}
        update installVolume without registering applications
        close installWindow
    end tell
end run

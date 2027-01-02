# StageProto

Stage Manager style windowing tweak for jailbroken iPads (rootless). Developed for an iPad Air 2 on iPadOS 15.8.6. Experimental: keep safe mode in mind.

## Features

- Full Screen, Windowed and Stage Manager modes, with a Control Center toggle
- Move, resize from four corners, snap and tile, double-tap the title bar
- Default, Pill and Mac window controls; Box, Curved and Invisible handles
- Scrolling live thumbnails for minimized windows
- Menu bar and a center pill with timer, call time, music controls, now playing and charging
- Saved layouts, per-app settings, lock screen handling, keyboard shortcuts
- Keyboard drawn outside the window

## Requirements

mobilesubstrate (or compatible), PreferenceLoader, CCSupport. Conflicts with HyperFloat, so install only one.

## Build

Run the "Build StageProto" workflow in the Actions tab and download the artifact, or run `make package FINALPACKAGE=1` with Theos.

## Known limits

Many live apps can exhaust memory on 2 GB devices.

## Credits

StageProto is derived from [HyperFloat](https://github.com/LF-Repo/HyperFloat) by **LF-Repo** and **GodDancing**. Its approach to hosting app scenes, keeping them active, launching them and returning Home was learned from HyperFloat. Thank you to the original developers.

Original repository: https://github.com/LF-Repo/HyperFloat

Published with permission from LF, with credit and a link back as requested.

StageProto is maintained by Shouryasarkar2011 and is not an official HyperFloat release.

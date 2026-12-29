# darktable similarity search

A lighttable panel for [darktable](https://www.darktable.org/) on the Mac that finds photos that look alike.

- **find similar** groups the photos shown that look alike and were taken close together, and steps you through the groups. Useful for culling.
- **more like this** shows the photos of your whole library that look most like the selected one.

The script only filters the collection. It never changes photos, ratings or tags.
The comparison uses the image model that is part of macOS (Apple Vision). Everything runs on your Mac: no upload, no Python, no model download.

## Requirements

- macOS 14 or later (developed on Apple Silicon; Intel is untested)
- darktable with Lua (tested with 5.8.0)

## Install

### With the installer

Download the `.pkg` file from the releases page, open it and follow the steps. Then restart darktable.

It installs into `~/.config/darktable/lua/similarity-search` and adds one line to `~/.config/darktable/luarc`. Do not enable the script in darktable's script manager as well.

### With git

This needs Apple's Command Line Tools (`xcode-select --install`) to build the small helper.

```sh
git clone <URL of this repository> ~/.config/darktable/lua/similarity-search
cd ~/.config/darktable/lua/similarity-search
swiftc -O similarity_search.swift -o similarity_search
```

Then either enable **similarity_search** in darktable's script manager, or add this line to `~/.config/darktable/luarc`, and restart darktable:

```lua
require "similarity-search/similarity_search"
```

To update, run `git pull` and the `swiftc` line again.

### Uninstall

Delete the folder `~/.config/darktable/lua/similarity-search` and the line above from `~/.config/darktable/luarc`.

## Use

The panel **similarity search** is on the right side of the lighttable.

1. Once: under **settings** in the panel, choose your photo folder. Without a choice, the whole library is compared.
2. Open a folder and press **find similar**. The first group is shown.
3. Rate or reject as usual, then press **next**. A group you passed with *next* is not shown again.
4. **back to all photos** restores the collection you started from.

For **more like this**, select one photo and press the button. The first search reads every photo of the library and can take several minutes; later searches take seconds.

You can assign shortcuts to next group, previous group and more like this.

## Settings

Press **settings** in the panel to open or close them.

| Setting | Default | Meaning |
|---|---|---|
| photo folder | whole library | Only photos below this folder are compared |
| find similar: difference | 0.30 | Largest difference within a group. 0.2 = nearly identical, 0.3 = same scene |
| find similar: minutes | 10 | Longest time between the first and last photo of a group |
| more like this: difference | 0.60 | Higher values show photos that are less similar |

The values are saved when you start a search or close the settings. The defaults were tuned on one photo library, yours may need other values.

## Good to know

- Rejected photos are left out. A RAW+JPG pair counts as one photo.
- *find similar* needs a capture time and only groups photos within one folder.
- *more like this* shows at most 24 photos, and at most 4 per folder.
- Filters that are active in darktable's top bar also apply to the results.
- Photos on drives that are not connected, and files that exist only in the cloud, are skipped. They are never downloaded.
- darktable's filter allows only 10 rules. If a group is too large for that, or if namesakes in other folders show up, the panel says so.
- *more like this* reads `library.db` in the darktable config folder, read-only. Libraries opened with `--library` are not supported.

| File format | State |
|---|---|
| Fuji RAF, Sony ARW, DNG, JPG | tested |
| Canon, Nikon and other RAW formats | untested; should work if macOS can open them. Reports are welcome |

Two files are kept in `~/.config/darktable`. Both are safe to delete:

- `similarity_search_prints.bin`: the stored comparison data, about 3 KB per photo
- `similarity_search_seen.txt`: the groups you passed; delete it to see them again

## Development

`./test.sh` builds the helper and checks it with system icons.

`installer/build.sh 0.1.0` builds the installer package in `dist/`. For a package that others can open without a warning, it needs a paid Apple Developer account:

1. Create the certificates *Developer ID Application* and *Developer ID Installer* (Xcode → Settings → Accounts → Manage Certificates).
2. Store the login for Apple's notary service once: `xcrun notarytool store-credentials similarity-search`
3. Build: `NOTARY_PROFILE=similarity-search installer/build.sh 0.1.0`

## License

[GPL-3.0-or-later](LICENSE)

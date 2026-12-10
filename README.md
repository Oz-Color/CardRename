# Card Rename

**[Download Card Rename (DMG)](https://github.com/Oz-Color/CardRename/releases/latest/download/CardRename.dmg)** · [all releases](https://github.com/Oz-Color/CardRename/releases)

The Labroll features are based on **[Labroll Utility](https://github.com/brixybrice/Labroll-Utility) by Brix** ([@brixybrice](https://github.com/brixybrice)).

Open the DMG and drag Card Rename to Applications. Apple Silicon, macOS 14 or later. Signed by Oz Color Shop and notarized by Apple (from version 1.7), so it opens like any downloaded app. At first launch, allow notifications and access to removable volumes.

From 1.7 on, the app checks this page's latest release once a day (and when its panel opens, at most hourly). A newer version shows **Update available** in the panel, with one notification. **Check for updates** in Settings (or Card Rename > Check for Updates… while a window is open) checks right away and says the result. Before installing, **What's new** shows the release notes; after an update, the first launch of the new version shows them too. From 1.9, **Install and Relaunch** downloads it, checks that it is Card Rename, newer, signed by Oz Color and accepted by macOS (notarized), replaces the app and reopens it; nothing is touched if any check fails. Where the app can't replace itself (run from the DMG, or from a folder it can't write to), **Download** opens the DMG in the browser instead.

<p>
  <img src="docs/screenshots/settings.png" width="340" alt="Settings: next reel per camera, volume names, card naming scheme">
</p>

<p>
  <img src="docs/screenshots/labroll.png" width="680" alt="Clip renamer: clips of a GoPro card, before and after their new names">
</p>

Screenshots are drawn from the app's own views with demo data: `./build.sh screens`.

Menu bar app that renames camera cards after the reel ID found in their clip names, as soon as they are mounted. Every card name follows the card naming scheme (see Naming scheme); the examples use the default, `{labroll}_{date:YYYYMMDD}_{cam}`, on an exFAT card.

| Card | Clips | New name |
| --- | --- | --- |
| No reel ID (Sony `C0001.MP4`, DJI, GoPro, Lumix, DCIM) | | Next reel, e.g. `A001_GOPRO`, named directly or suggested in a dialog (see Clip renamer) |

**Camera letter.** The `{letter}` token of the card scheme is the camera letter found in the clip names: `CAM_A_0008` (Sony), `A001C001…`, `A_0001C001…` (Alexa 35), `B003_B012…` (RED), `C007_…` (Blackmagic), or `A_CAM` / `CAM_A` anywhere in the name. The letter most clips carry wins, so a few stray clips from another camera don't change it; with no letter, or two tied, the token is left empty. A card scheme `{letter} CAM` names cards `A CAM`, `B CAM`… (a card named without `{labroll}` doesn't use up the next labroll). Card labels keep spaces.

**Next reel per camera.** Cards without reel ID whose clips carry a camera letter (`CAM_E_0013.MXF` is camera E, clip 13; `A_CAM_0001.MOV`) take that camera's next reel from **Next reel per camera** in Settings (`E004`) instead of the Clip renamer's next reel, and that counter moves on (`E005`). The number in the clip name is a clip number, never the reel. Cards with a reel ID move their camera's counter on too (after `A005`, camera A expects `A006`). Settings lists each camera with its type and next reel: give it a type (`FX6`, `VENICE`…), used by the **Camera type** token, edit the number, remove a camera, or add one by its letter. Cameras can have two letters (`AA`, `AB`…): `CAM_AA_0013` or `AA_CAM_0001` in clip names, reels `AA004`; reel-style names (`A001C001`) keep one letter. A card without reel ID or camera letter (GoPro, drone…) can be given a camera: pick it in its row of the panel, or in the name dialog, and the name follows (that camera's next reel and type). Cameras are also added the first time one of their cards is renamed.

**Gaps.** With **Warn about gaps in reels and clips** on (Settings), a card brings up a red warning, separate from the naming dialog, with a sound and a bouncing Dock icon, when something of its camera looks missing: a reel skipped (`A003`, then `A005`), clip numbers skipped on the card (`0014`, `0016`), or, for clips numbered across cards (`CAM_E_0013`), a first clip that doesn't follow the last card of that camera. The first card of a camera sets the reference without a warning. The rename goes on behind it.

<p>
  <img src="docs/screenshots/gap.png" width="440" alt="Red warning: camera E, clips missing">
</p>

RED clips from any camera (`B003_B012…`, not only `A003_C001…`) and ARRI Alexa 35 / Mini LF clips (`A_0001C001…`, reel `A_0001`) are read as reels.

Only volumes named one of the **Volume names triggering Card Rename** (UNTITLED, NO NAME, NONAME, DJI, editable in Settings; a number after the name counts too: UNTITLED 2, DJI1) are offered for renaming. A card with more than one reel ID is never renamed, an alert says so. Names are cut to the file system limit (FAT32 and exFAT 11 characters, APFS 27).

## Menu

- **Rename cards automatically**: on/off switch. The icon is filled when on.
- **Cards to rename**: each mounted card still carrying a default name, highlighted, with the name it will get (the card naming scheme, same random characters as the rename) in a field you can edit, and **Rename now**. A card that can't be renamed (more than one reel ID, no clips) says why instead. A card without reel ID also has a **Camera** menu. While a rename runs, the row and a status line under the box say what it is doing (reading, renaming, ejecting).
- **Rename all cards now**: rename them all, each with the name shown.
- **Clip renamer…**: opens the Clip renamer window (below).
- **Recent renames** (folds away): Clips (list the card in the Clip renamer) and Undo buttons while the card is mounted. **Clear** empties the list; the log keeps every rename.
- **Settings**: next reel per camera; volume names triggering Card Rename; the card naming scheme (below); cards without reel ID named automatically or asked with the name suggested; warn about gaps; eject the card after renaming, offer to rename clips without reel ID, open at login, show icon in menu bar.
- **Open log**: `~/Library/Logs/CardRename.log` (same format as `rename_card.sh`).

The same panel opens in a window on first launch, and whenever the app is opened again from Applications. Useful when the menu bar icon is hidden: behind the notch on a full menu bar, switched off in System Settings > Menu Bar, or tucked away by Bartender or Ice. While this window or the Clip renamer is open, Card Rename also shows in the Dock and the app switcher. The panel shows the version (e.g. `v1.9`).

Each rename posts a notification with an **Undo** button (hover the banner, or set Card Rename to "Alerts" in System Settings > Notifications to keep the button visible). After an undo, the automation leaves that card alone until it is reformatted.

The menu bar item is saved under the name `CardRename`, so menu bar managers (Ice, Bartender) list it as its own item. A manager may file it in its hidden section at first.

## Eject and reinsert after a rename

A renamed card should be ejected and inserted again before offloading:

- Finder, Spotlight and offload apps (Silverstack, ShotPut Pro, Hedge...) may keep the old name or path of the card until it is mounted again.
- Two volumes with the same name cannot share a mount point: if a card named `E003` is already mounted, macOS mounts the next `E003` as `E003 1`, and a copy can end up reading the wrong card. Card Rename warns before giving a card a name that is already mounted.

With **Eject the card after renaming** on, the card is ejected right after the rename and the notification says *Card renamed E003 and ejected. Please remove it and insert it again.* Undo then becomes available in the menu once the card is back.

## Clip renamer

Cameras without a reel ID (GoPro, DJI, Sony `C0001.MP4`...) get their clips renamed the Labroll Utility way:

```
GX010001.MP4  GX020001.MP4  GX010002.MP4   (shooting order, GoPro chapters kept together)
A001C001_20261102_GOPRO.MP4  A001C002_20261102_GOPRO.MP4  A001C003_20261102_GOPRO.MP4
```

- The card itself is named after the same reel: `A001_20261102_GOPRO`, shortened to fit the label limit (`A001_261102_GOPRO`, then `A001_GOPRO`, then `A001`). The camera part is the Cam ID field, or the camera found on the card. The next reel then moves to `A002`. With "Ask, name suggested" in Settings, a dialog shows the name first and lets you change it. With the Next reel field empty, the old `MODEL_YYMMDD` name is used.
- Once the card is ready (right after the rename, or when it is inserted again if it was ejected), Card Rename asks whether to rename its clips, and **Open Clip Renamer** lists them in the **Clip renamer** window, with their names before and after. Nothing is copied or renamed until you click. Turn **Offer to rename clips without reel ID** off in Settings to skip the question; the Clips button of a recent rename still lists them.
- **Copy + rename**: clips are copied to the destination folder under their new names, each copy read back from disk and checked with xxHash64. A log `A001_YYYY-MM-DD_HHMMSS.log` (old name, new name, hash, Labroll Utility's format) is written next to them. Existing files are never overwritten; Cancel deletes the partial copy, and the same button continues later.
- **Rename only, on the card**: clips are renamed in place. Camera indexes (Sony XML, GoPro LRF/THM) no longer match, so old and new names are kept in `~/Library/Logs/CardRename-clips.log`. **Undo rename** on the roll gives them their original names back (while the roll is still listed), logged there too.
- Clips or folders can also be dropped on the window, or added with **Add clips…**. Order: creation time in the MP4/MOV header, else the file creation date, then GoPro clip and chapter. MP4, MOV, and MXF unless ignored.

### Naming scheme

Clip and card names follow two templates: clips under **Clip naming scheme** in the Labroll window, cards in the panel's **Settings**. The card scheme names every card: with a reel ID, `{labroll}` is the reel (D902) and the camera is left out unless one was recognised (Sony, DJI, GoPro...); without one, it is the next labroll.

| Token | Gives | Example |
| --- | --- | --- |
| `{labroll}` (Reel ID) | reel ID of the card, or the next reel | `A001` |
| `{clip:3}` | clip number, 2 to 4 digits (clips only) | `001` |
| `{date:YYYYMMDD}` | date, format picked in the **Date** menu: YYYYMMDD, YYMMDD, YYYY-MM-DD, DDMMYY, DDMMYYYY, MMDDYY | `20261102` |
| `{cam}` | Cam ID, or the camera found on the card | `GOPRO` |
| `{name}` | original clip name, without extension (clips only) | `GX010001` |
| `{random:4}` | random characters (A-Z 2-9, no 0/O 1/I), against duplicate names | `RQWZ` |
| `{letter}` | camera letter most clips on the card carry (cards only, see below) | `A` |
| `{type}` | camera type of that letter, set in Next reel per camera (cards only) | `FX6` |

Defaults: clips `{labroll}C{clip:3}_{date:YYYYMMDD}_{cam}`, cards `{labroll}_{date:YYYYMMDD}_{cam}`. Each name is a token field: drag a token chip into the name (or click it to add it at the end), drag tokens to move them, and use the arrow on a token to change it: Clip digits, date format, Random length, or only the first or last 1 to 6 characters of Reel ID, Cam ID and Name (`{cam:3}` gives `GOP`, `{cam:-3}` gives `PRO`). Text typed between tokens is kept as is. An empty token takes its separator with it (no Cam ID gives `A001C001_20261102`). The date is the day of the copy or rename, or the recording date (cards: oldest clip on the card). A live example shows the result, and card labels are shortened to fit 11 characters (FAT32, exFAT): YYYY becomes YY, then the date, camera and original name are left out, random characters kept.

**Proxies.** In the Clip renamer, turn on **Detect proxies** (under Clip naming scheme). A clip is then a proxy when its name holds one of the **Proxy names** (comma separated, default `Proxy, S03`), when it sits in a folder with one of those names or `Proxy`, `Proxies`, `Sub` (Sony), or when it is named like another clip plus a suffix and is under half its size (`A2_0002S03.MP4` next to `A2_0002.MP4`). Proxies are listed after the other clips and marked *proxy*, and take the Clip # of their clip. The **Raw/Proxy** token, shown only with detection on, writes the raw name (default `RAW`) for full-resolution clips and the proxy name (default `Proxy`) for proxies: `{labroll}C{clip:3}_{proxy}` gives `PUC002_RAW.MP4` for `A2_0002.MP4` and `PUC002_Proxy.MP4` for its proxy.

<p>
  <img src="docs/screenshots/proxies.png" width="680" alt="Clip renamer with Detect proxies on: Sony proxies listed after their clips, Raw/Proxy token">
</p>

## Build

Command Line Tools are enough, no Xcode.

```bash
./build.sh            # build/Card Rename.app
./build.sh test       # naming rule tests on fake cards
./build.sh install    # copy to /Applications and open
```

The build is signed with the first certificate found in the keychain: Developer ID Application (the only one other Macs accept, once notarized), else Apple Development (macOS then keeps the app's permissions from one build to the next), else ad hoc. `SIGN_ID="..." ./build.sh` picks one. First launch: macOS asks to allow notifications and access to removable volumes; both are needed.

## Shell script

`scripts/rename_card.sh` applies the same rules from Terminal or an Automator Quick Action, without the app:

```bash
DRY_RUN=1 bash scripts/rename_card.sh /Volumes/UNTITLED   # show what would happen
bash scripts/rename_card.sh                               # rename every card in /Volumes
bash scripts/rename_card.sh undo                          # give the last renamed card its old name back
```

## Credits

Card Rename by [Oz Color](https://shop.oz-color.fr/).

The Labroll features are based on [Labroll Utility](https://github.com/brixybrice/Labroll-Utility) by Brix.

Both appear in the app under **About** (panel footer, or Card Rename > About Card Rename while a window is open).

## License

[MIT](LICENSE), © 2026 Oz Color. The Labroll features keep Labroll Utility's MIT notice, © 2026 Brix.

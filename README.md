# Song Metadata Creator

A Windows PowerShell script that fills in **missing** audio tags based on your
folder layout. It never overwrites tags that already have a value, so it is safe
to run repeatedly.

## Expected folder layout

```
<RootPath>\
    <Artist>\                         <- recording artist
        <Album>\                      <- album name
            01 First Song.mp3         <- NN Song Name.ext
            02 Second Song.mp3
            ...
```

Example:

```
M:\Music\Martina McBride\Waking Up Laughing\04 This One's For The Girls.mp3
```

## What it writes

For every audio file, only the **empty** tags below are filled in:

| Tag                    | Source                                            |
| ---------------------- | ------------------------------------------------- |
| Title                  | The song-name part of the file name (`NN ` stripped) |
| Track number           | The leading `NN` in the file name                 |
| Album                  | The album (2nd-level) folder name                 |
| Contributing artists   | The artist (1st-level) folder name (ID3 `TPE1`)   |
| Album artist           | The artist (1st-level) folder name (ID3 `TPE2`)   |

Any **ALL-CAPS word** in a value the script writes is tidied so only its first
letter stays capitalised (e.g. `MORE THAN A FEELING` becomes `More Than A Feeling`,
`DON'T RAIN` becomes `Don't Rain`). Words that are already mixed case (like
`MacArthur`) are left alone. Note this also lower-cases acronyms (`YMCA` → `Ymca`).

Tags that already contain a value are left untouched — with one exception:
a **Title of `Track N`** (e.g. `Track 1`, `Track 07`) is a generic placeholder
some rippers stamp in, so it is treated as empty and replaced with the real song
name from the file name. Genuine titles are never overwritten.

## Usage

```powershell
# Preview everything that would change, save nothing:
.\Set-SongMetadata.ps1 -RootPath "M:\Music" -WhatIf

# Apply changes:
.\Set-SongMetadata.ps1 -RootPath "M:\Music"

# Only artist folders created on or after a date, plus a CSV change log:
.\Set-SongMetadata.ps1 -RootPath "M:\Music" -Date 2026-08-01 -LogPath .\changes.csv
```

### Parameters

| Parameter   | Required | Description                                                                 |
| ----------- | -------- | --------------------------------------------------------------------------- |
| `-RootPath` | Yes      | Root folder (local path, mapped drive, or UNC). Its subfolders are artists. |
| `-Date`     | No       | Process only artist folders whose **creation date is on or after** this date. |
| `-WhatIf`   | No       | Preview mode — report intended changes without saving.                      |
| `-LogPath`  | No       | Write a CSV (`File, Field, OldValue, NewValue`) of every field written.      |

Supported extensions: `.mp3 .flac .m4a .wav .wma .aac .ogg .opus`
(edit `$AudioExtensions` at the top of the script to change this).

## Dependency: TagLib#

Tagging uses the [TagLib#](https://github.com/mono/taglib-sharp) library
(`TagLibSharp.dll`). On first run the script looks for `.\lib\TagLibSharp.dll`
next to itself and, if it is missing, downloads the NuGet package and extracts
the DLL automatically. No installation is required.

### Manual / offline install

If the machine has no internet access, download the package yourself and place
the DLL at `.\lib\TagLibSharp.dll`:

1. Download `https://www.nuget.org/api/v2/package/TagLibSharp` (a `.nupkg` file).
2. A `.nupkg` is a ZIP archive — rename it to `.zip` and extract it.
3. Copy `lib\netstandard2.0\TagLibSharp.dll` into a `lib` folder next to the script.

## Notes

- Run from PowerShell. If script execution is blocked, start with:
  `powershell -ExecutionPolicy Bypass -File .\Set-SongMetadata.ps1 -RootPath ... -WhatIf`
- The script only descends exactly three levels (Root → Artist → Album → files).
  Audio files placed directly under an artist or root folder are ignored.
- Files that TagLib# cannot read are reported as warnings and skipped; they do
  not stop the run.
```

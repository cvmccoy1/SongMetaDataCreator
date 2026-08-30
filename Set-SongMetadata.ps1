<#
.SYNOPSIS
    Fills in missing audio tags based on a Root\Artist\Album\NN Song Name.ext folder layout.

.DESCRIPTION
    Walks a fixed three-level folder structure:

        <RootPath>\<Artist>\<Album>\<NN Song Name>.ext

    For each audio file it fills in ONLY the tags that are currently empty
    (existing values are never overwritten):

        Title                -> the "Song Name" part of the file name (leading track number stripped)
        Track number         -> the leading "NN" in the file name
        Album                -> the album (2nd-level) folder name
        Contributing artists -> the artist (1st-level) folder name  (ID3 Performers / TPE1)
        Album artist         -> the artist (1st-level) folder name  (ID3 AlbumArtists / TPE2)

    Tagging is done with the TagLib# library. If TagLibSharp.dll is not found
    next to this script (in a .\lib folder) it is downloaded from NuGet automatically.

.PARAMETER RootPath
    Path to the root folder (local, mapped drive, or UNC). Its immediate
    subfolders are treated as recording-artist names.

.PARAMETER Date
    Optional. When supplied, only artist-level folders whose creation date is
    ON OR AFTER this date are processed (i.e. recently created folders).

.PARAMETER WhatIf
    Preview mode. Reports the tags that would be written but saves nothing.

.PARAMETER LogPath
    Optional. Path to a CSV file that will receive one row per field written:
    File, Field, OldValue, NewValue.

.EXAMPLE
    .\Set-SongMetadata.ps1 -RootPath "M:\Music" -WhatIf

.EXAMPLE
    .\Set-SongMetadata.ps1 -RootPath "M:\Music" -Date 2026-08-01 -LogPath .\changes.csv
#>

param(
    [Parameter(Mandatory = $true)]
    [string] $RootPath,

    [datetime] $Date,

    [switch] $WhatIf,

    [string] $LogPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Audio file extensions to process (lower-case, with leading dot).
$AudioExtensions = @('.mp3', '.flac', '.m4a', '.wav', '.wma', '.aac', '.ogg', '.opus')

# ------------------------------------------------------------------ helpers ---

function Import-TagLibSharp {
    <#
        Ensures the TagLib# assembly is loaded. Looks for .\lib\TagLibSharp.dll
        next to the script; if missing, downloads the NuGet package and extracts
        the DLL. Returns nothing; throws on failure.
    #>
    if ('TagLib.File' -as [type]) { return }   # already loaded in this session

    $scriptRoot = $PSScriptRoot
    if ([string]::IsNullOrEmpty($scriptRoot)) { $scriptRoot = (Get-Location).Path }

    $libDir = Join-Path $scriptRoot 'lib'
    $dll    = Join-Path $libDir 'TagLibSharp.dll'

    if (-not (Test-Path -LiteralPath $dll)) {
        Write-Host "TagLibSharp.dll not found - downloading from NuGet..." -ForegroundColor Yellow
        if (-not (Test-Path -LiteralPath $libDir)) {
            New-Item -ItemType Directory -Path $libDir | Out-Null
        }

        $tmp    = Join-Path ([System.IO.Path]::GetTempPath()) ("taglib_" + [guid]::NewGuid().ToString('N'))
        $nupkg  = "$tmp.nupkg.zip"          # .nupkg is a zip; give Expand-Archive a .zip name
        $extract = $tmp

        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            Invoke-WebRequest -Uri 'https://www.nuget.org/api/v2/package/TagLibSharp' `
                              -OutFile $nupkg -UseBasicParsing

            Expand-Archive -LiteralPath $nupkg -DestinationPath $extract -Force

            # Prefer netstandard2.0, fall back to any TagLibSharp.dll in the package.
            $found = Get-ChildItem -LiteralPath $extract -Recurse -Filter 'TagLibSharp.dll' |
                     Sort-Object { $_.FullName -notmatch 'netstandard2\.0' } |
                     Select-Object -First 1
            if (-not $found) { throw "TagLibSharp.dll not found inside the downloaded package." }

            Copy-Item -LiteralPath $found.FullName -Destination $dll -Force
            Write-Host "Installed TagLibSharp.dll -> $dll" -ForegroundColor Green
        }
        catch {
            throw "Failed to obtain TagLibSharp.dll automatically. " +
                  "Download it manually (see README.md) and place it at '$dll'. " +
                  "Underlying error: $($_.Exception.Message)"
        }
        finally {
            Remove-Item -LiteralPath $nupkg   -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $extract -Recurse -ErrorAction SilentlyContinue
        }
    }

    Add-Type -Path $dll
}

function Test-EmptyString {
    param([string] $Value)
    return [string]::IsNullOrWhiteSpace($Value)
}

function Test-EmptyArray {
    param([string[]] $Values)
    if ($null -eq $Values -or $Values.Count -eq 0) { return $true }
    foreach ($v in $Values) { if (-not [string]::IsNullOrWhiteSpace($v)) { return $false } }
    return $true
}

function ConvertTo-NiceCase {
    <#
        Title-cases any ALL-CAPS word so only its first letter stays capitalised
        (e.g. "MORE THAN A FEELING" -> "More Than A Feeling",
        "DON'T RAIN ON MY PARADE" -> "Don't Rain On My Parade").
        Words that are already mixed/lower case (e.g. "MacArthur") are left as-is.
    #>
    param([string] $Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $Text }

    $evaluator = {
        param([System.Text.RegularExpressions.Match] $m)
        $w = $m.Value
        # Only transform words that are entirely upper case.
        if ($w -ceq $w.ToUpperInvariant()) {
            return $w.Substring(0, 1).ToUpperInvariant() + $w.Substring(1).ToLowerInvariant()
        }
        return $w
    }
    # A "word" is a letter followed by any letters/apostrophes (keeps "DON'T" whole).
    return [regex]::Replace($Text, "\p{L}[\p{L}']*", $evaluator)
}

function Test-UnsetTitle {
    <#
        A Title counts as "unset" if it is blank OR a generic ripper placeholder
        like "Track 1" / "Track 07" — those are overwritten with the real song
        name derived from the file name. Genuine titles are left untouched.
    #>
    param([string] $Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $true }
    return ($Value -match '^\s*Track\s*\d+\s*$')
}

# --------------------------------------------------------------- validation ---

if (-not (Test-Path -LiteralPath $RootPath -PathType Container)) {
    throw "RootPath '$RootPath' does not exist or is not a folder."
}

Import-TagLibSharp

# Regex separating an optional leading track number from the song title.
$nameRegex = [regex]'^\s*(?<num>\d+)\s*[-\.\)]?\s*(?<title>.+?)\s*$'

# ---------------------------------------------------------------- counters ----

$scanned   = 0
$updated   = 0
$fields    = 0
$skipped   = 0
$errored   = 0
$logRows   = New-Object System.Collections.Generic.List[object]

# ------------------------------------------------------------- enumeration ----

$artistFolders = Get-ChildItem -LiteralPath $RootPath -Directory
if ($PSBoundParameters.ContainsKey('Date')) {
    $artistFolders = $artistFolders | Where-Object { $_.CreationTime.Date -ge $Date.Date }
    Write-Host "Date filter: artist folders created on or after $($Date.ToString('yyyy-MM-dd'))" -ForegroundColor Cyan
}

foreach ($artist in $artistFolders) {
    $artistName = $artist.Name

    foreach ($album in (Get-ChildItem -LiteralPath $artist.FullName -Directory)) {
        $albumName = $album.Name

        $songs = Get-ChildItem -LiteralPath $album.FullName -File |
                 Where-Object { $AudioExtensions -contains $_.Extension.ToLowerInvariant() }

        foreach ($song in $songs) {
            $scanned++
            $rel = Join-Path (Join-Path $artistName $albumName) $song.Name

            try {
                $tagFile = [TagLib.File]::Create($song.FullName)
            }
            catch {
                Write-Warning "SKIP (unreadable): $rel  -  $($_.Exception.Message)"
                $errored++
                continue
            }

            try {
                $tag = $tagFile.Tag
                $changed = $false

                # Parse the file name (without extension) into number + title.
                $baseName  = [System.IO.Path]::GetFileNameWithoutExtension($song.Name)
                $m         = $nameRegex.Match($baseName)
                if ($m.Success) {
                    $songTitle = $m.Groups['title'].Value.Trim()
                    $trackNum  = [int] $m.Groups['num'].Value
                }
                else {
                    $songTitle = $baseName.Trim()
                    $trackNum  = 0
                }

                # Tidy ALL-CAPS words in the values we write (Title, Album, artist).
                $songTitle  = ConvertTo-NiceCase $songTitle
                $albumNice  = ConvertTo-NiceCase $albumName
                $artistNice = ConvertTo-NiceCase $artistName

                $applied = @()

                # Title -----------------------------------------------------------
                # Blank titles and "Track N" placeholders are (over)written.
                if ((Test-UnsetTitle $tag.Title) -and -not (Test-EmptyString $songTitle)) {
                    $logRows.Add([pscustomobject]@{ File = $rel; Field = 'Title'; OldValue = $tag.Title; NewValue = $songTitle })
                    $tag.Title = $songTitle
                    $applied += "Title='$songTitle'"; $changed = $true; $fields++
                }

                # Track number ----------------------------------------------------
                if ($tag.Track -eq 0 -and $trackNum -gt 0) {
                    $logRows.Add([pscustomobject]@{ File = $rel; Field = 'Track'; OldValue = $tag.Track; NewValue = $trackNum })
                    $tag.Track = [uint32] $trackNum
                    $applied += "Track=$trackNum"; $changed = $true; $fields++
                }

                # Album -----------------------------------------------------------
                if (Test-EmptyString $tag.Album) {
                    $logRows.Add([pscustomobject]@{ File = $rel; Field = 'Album'; OldValue = $tag.Album; NewValue = $albumNice })
                    $tag.Album = $albumNice
                    $applied += "Album='$albumNice'"; $changed = $true; $fields++
                }

                # Contributing artists (Performers / TPE1) ------------------------
                if (Test-EmptyArray $tag.Performers) {
                    $logRows.Add([pscustomobject]@{ File = $rel; Field = 'Performers'; OldValue = ($tag.Performers -join ';'); NewValue = $artistNice })
                    $tag.Performers = @($artistNice)
                    $applied += "Performers='$artistNice'"; $changed = $true; $fields++
                }

                # Album artist (AlbumArtists / TPE2) ------------------------------
                if (Test-EmptyArray $tag.AlbumArtists) {
                    $logRows.Add([pscustomobject]@{ File = $rel; Field = 'AlbumArtists'; OldValue = ($tag.AlbumArtists -join ';'); NewValue = $artistNice })
                    $tag.AlbumArtists = @($artistNice)
                    $applied += "AlbumArtists='$artistNice'"; $changed = $true; $fields++
                }

                if ($changed) {
                    if ($WhatIf) {
                        Write-Host "WOULD UPDATE $rel" -ForegroundColor Yellow
                    }
                    else {
                        $tagFile.Save()
                        Write-Host "UPDATED      $rel" -ForegroundColor Green
                    }
                    Write-Host ("             " + ($applied -join ', ')) -ForegroundColor DarkGray
                    $updated++
                }
                else {
                    Write-Host "no change    $rel" -ForegroundColor DarkGray
                }
            }
            catch {
                Write-Warning "ERROR: $rel  -  $($_.Exception.Message)"
                $errored++
            }
            finally {
                $tagFile.Dispose()
            }
        }
    }
}

# ------------------------------------------------------------------ summary ----

if ($LogPath -and $logRows.Count -gt 0) {
    $logRows | Export-Csv -LiteralPath $LogPath -NoTypeInformation -Encoding UTF8
    Write-Host "Wrote change log ($($logRows.Count) rows) -> $LogPath" -ForegroundColor Cyan
}

Write-Host ""
Write-Host "==================== Summary ====================" -ForegroundColor White
Write-Host ("  Mode          : {0}" -f ($(if ($WhatIf) { 'WhatIf (no files saved)' } else { 'Applied' })))
Write-Host ("  Files scanned : {0}" -f $scanned)
Write-Host ("  Files updated : {0}" -f $updated)
Write-Host ("  Fields written: {0}" -f $fields)
Write-Host ("  Skipped/errors: {0}" -f ($skipped + $errored))
Write-Host "=================================================" -ForegroundColor White

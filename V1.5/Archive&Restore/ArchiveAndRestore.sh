#!/usr/bin/env bash
# Archive&Restore (part of UrlstoneDiskArchiver)
#
# 1. Archive: copy a disc to disk. The type is detected automatically: DVD-Video, Blu-ray,
#    audio CD and data discs. Damaged discs can be rescued into an image first. Every archive
#    command runs through DiskFix.sh (next to this script), which does the key handshake for
#    protected DVDs.
# 2. Restore: field matching / deinterlacing, rainbow and dot crawl removal, grain and noise
#    removal, dropout removal and classic upscaling. Audio is analysed per track.
#    While a title is encoded the screen shows a progress bar and, every few seconds, the
#    original next to the restored picture. Everything the helper programs print goes into a
#    log file, never onto the screen.
#
# Fully interactive. Temporary files are removed on exit.
# Only user settings are kept in the data folder. The private Python environment
# with VapourSynth and its plugins also lives there and stays installed.
#
# Optional AI tools (off by default, switch them on under Settings; the AI options only appear
# after that):
#   - Video: any ONNX model (upscaler, denoiser, deblocker) runs through onnxruntime.
#     The AnimeJaNai models can be downloaded from the menu. Tested with one of them.
#   - Video: RIFE frame interpolation through the vsrife package (needs PyTorch). Not tested.
#   - Audio: DeepFilterNet noise cleanup and AudioSR bandwidth extension in a separate
#     private environment. Not tested. AudioSR needs an older Python (3.11 or older).
# Only features that work for PAL and NTSC are included (no NTSC-only filters).

ScriptDir=""
DiskFixLoaded=false
ArchiveTarget=""
FailedTitles=()
DataDir=""
ConfigFile=""
VenvDir=""
PyBin="python3"
HelperFile=""
TempRoot=""
WorkDir=""
OutputDir=""
ArchiveDir=""
InputPath=""
Answer=""
EnvScope="all"

CleanupStack=()
MenuChoice=0
MenuStart=0
KeyName=""
InitialFlags=()
CheckedFlags=()
DiscPaths=()
DriveDevs=()
TitleIxList=()
TitleSelList=()
TitleLabelList=()
SelectedTitles=()
NeedSys=()
NeedPy=0
NeedCss=0
NeedAi=0
AiAudioFiles=()
ModelFiles=()
AudioAiEnv=""
SudoCmd=()
HaveDvdvideo=false
DiscDevice=""
BgPid=""
StepLog=""
StepSizePath=""
ArchiveLog=""
RestoreLog=""
RestoreSummary=()
WatchTotal=0
WatchLabel="Working"
ProgPct=0; ProgFps=0; ProgSpeed=0; ProgEta=0; ProgSec=0
LiveOn=false; LiveDir=""; LiveSrc=""; LiveProg=""; LiveTotal=0; LiveW=560; LiveH=420; LiveStep=2
MenuHelp=()
DiscShown=""
EncodeNote=""
ChafaAsked=false

DiscName=""
ProbeKey=""

# Settings (remembered in the config file)
Upscale=true
Height=1080
Resizer="spline36"
Sharpen="off"
Denoise="normal"
Spots="on"
Rainbow="off"
KeepBorders=false
Deint="auto"
DoubleRate=false
AudioMode="copy"
Codec="x265"
Crf=18
Preset="slow"
KeepTemp=false
Overwrite=false
# Advanced settings
DenoiseValue=0
ChromaPercent=70
SpotsValue=400
RumbleHz=0
NoiseMedium=8
NoiseStrong=14
LiveInterval=10
PreviewInterval=60
PreviewMax=12
ColorTags="auto"
Container="mkv"
RescueRetries=3
StallMinutes=3
# AI tools (only visible when AiTools is on)
AiTools=false
AiModel=""
AiProvider="auto"
AiTile=256
AiInterpolate=0
AiAudio="off"
SettingNames=(AiTools AiModel AiProvider AiTile AiInterpolate AiAudio Upscale Height Resizer Sharpen Denoise Spots Rainbow KeepBorders Deint DoubleRate
              AudioMode Codec Crf Preset KeepTemp Overwrite DenoiseValue ChromaPercent SpotsValue
              RumbleHz NoiseMedium NoiseStrong LiveInterval
              PreviewInterval PreviewMax ColorTags Container RescueRetries StallMinutes)

# Values reported by the probe step for the current title
SrcWidth=0; SrcHeight=0; Duration=0; Fps=25; SarSrc=1
FieldMode="progressive"; Tff=true
CropLeft=0; CropRight=0; CropTop=0; CropBottom=0
Dar=1; OutWidth=0; OutHeight=0; VideoOffset=0; AudioCount=0

PyPackages=(vapoursynth vapoursynth-bestsource vapoursynth-lsmas vapoursynth-tivtc vapoursynth-mvtools
            "vapoursynth-mvutensils==9" vapoursynth-znedi3 vapoursynth-eedi3 vapoursynth-zsmooth
            vapoursynth-sangnom vapoursynth-resize2 vapoursynth-decross
            havsfunc vsjetpack numpy)

Bold=$'\e[1m'; Dim=$'\e[2m'; Reverse=$'\e[7m'; Reset=$'\e[0m'
Red=$'\e[31m'; Green=$'\e[32m'; Yellow=$'\e[33m'
case ${LC_ALL:-${LC_CTYPE:-${LANG:-}}} in
    *[Uu][Tt][Ff]*) BarFull="█"; BarEmpty="░"; OkMark="✓"; BadMark="✗"; Spin=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏) ;;
    *)              BarFull="#"; BarEmpty="-"; OkMark="+"; BadMark="x"; Spin=('|' '/' '-' '\\') ;;
esac

set -o pipefail

# ------------------------------------------------------------
# Basic helpers
# ------------------------------------------------------------

Info() { printf '%s[*]%s %s\n' "$Green" "$Reset" "$*"; }
Warn() { printf '%s[!]%s %s\n' "$Yellow" "$Reset" "$*"; }
Fail() { printf '%s[x]%s %s\n' "$Red" "$Reset" "$*"; }
Good() { printf '%s %s%s%s %s\n' " " "$Green" "$OkMark" "$Reset" "$*"; }
Bad()  { printf '%s %s%s%s %s\n' " " "$Red" "$BadMark" "$Reset" "$*"; }

# While a job runs, typed keys must neither show up on the screen nor reach the next menu
TtyQuiet() { stty -echo 2>/dev/null; printf '\e[?25l'; }
TtyBack()  { local K; stty echo 2>/dev/null; printf '\e[?25h'; while read -rsn1 -t 0.01 K; do :; done; }

TermCols() { tput cols 2>/dev/null || echo 80; }
TermRows() { tput lines 2>/dev/null || echo 24; }

# Bar <percent> <width>  -> a progress bar made of BarFull / BarEmpty
Bar() {
    local Pct=$1 Width=$2 Fill I Out=""
    (( Pct < 0 )) && Pct=0
    (( Pct > 100 )) && Pct=100
    Fill=$(( Pct * Width / 100 ))
    for (( I = 0; I < Width; I++ )); do
        if (( I < Fill )); then Out+="$BarFull"; else Out+="$BarEmpty"; fi
    done
    printf '%s' "$Out"
}

# FmtTime <seconds>  -> M:SS or H:MM:SS
FmtTime() {
    local S=${1%.*}
    S=${S:-0}
    (( S < 0 )) && S=0
    if (( S >= 3600 )); then
        printf '%d:%02d:%02d' $(( S / 3600 )) $(( S % 3600 / 60 )) $(( S % 60 ))
    else
        printf '%d:%02d' $(( S / 60 )) $(( S % 60 ))
    fi
}

# FmtSize <bytes>  -> 1.4 GB / 350 MB
FmtSize() {
    awk -v B="${1:-0}" 'BEGIN {
        if (B >= 1073741824) printf "%.1f GB", B / 1073741824
        else if (B >= 1048576) printf "%.0f MB", B / 1048576
        else printf "%.0f KB", B / 1024 }'
}

# Short one-line reason for the last problem noted in a log (for failure messages)
LastError() {
    local Reason Tail
    Tail=$(tail -n 60 "$1" 2>/dev/null)
    Reason=$(grep -E '^[A-Za-z.]*(Error|Exception):' <<< "$Tail" | tail -n 1)
    [[ -n $Reason ]] || Reason=$(grep -iE 'error|failed|missing|not found|cannot|could not' <<< "$Tail" | grep -v '^Encoding of title' | tail -n 1)
    printf "%s" "${Reason:0:80}"
}

Pause() {
    printf '\n%sPress any key to continue...%s' "$Dim" "$Reset"
    IFS= read -rsn1
    printf '\n'
}

# AskText <prompt> [default]  -> sets Answer (the default can be edited)
AskText() {
    Answer=""
    read -e -r -p "$1 " -i "${2:-}" Answer
    [[ -n $Answer ]] || Answer=${2:-}
}

HasCmd() { command -v "$1" >/dev/null 2>&1; }

# Register a command that runs (in reverse order) when the script ends
Defer() { CleanupStack+=("$*"); }

Cleanup() {
    local I
    trap - EXIT INT TERM
    stty echo 2>/dev/null
    printf '\e[?25h'
    if [[ -n $BgPid ]]; then
        KillTree "$BgPid"
        sleep 0.3
        kill -KILL "$BgPid" 2>/dev/null
    fi
    for (( I = ${#CleanupStack[@]} - 1; I >= 0; I-- )); do
        eval "${CleanupStack[$I]}" >/dev/null 2>&1
    done
    printf '\n'
}

Header() {
    printf '\e[H\e[2J'
    printf '%s Archive&Restore %s| archive and restore DVDs%s\n' "$Bold" "$Dim" "$Reset"
    printf '%s----------------------------------------------%s\n\n' "$Dim" "$Reset"
}

# ------------------------------------------------------------
# Persistent user settings
# ------------------------------------------------------------

ResolveDataDir() {
    local User Home
    if [[ $EUID -eq 0 ]]; then User=${SUDO_USER:-root}; else User=$(id -un); fi
    Home=$(getent passwd "$User" | cut -d: -f6)
    Home=${Home:-$HOME}
    DataDir="$Home/.local/share/TrafkHopEntertainment/UrlstoneDiskArchiver"
    ConfigFile="$DataDir/ArchiveAndRestore.conf"
    VenvDir="$DataDir/ArchiveAndRestore-env"
    AudioAiEnv="$DataDir/ArchiveAndRestore-audio-ai-env"
    mkdir -p "$DataDir/models"
    [[ $EUID -eq 0 && $User != root ]] && chown -R "$User:" "$Home/.local/share/TrafkHopEntertainment"
    [[ $EUID -ne 0 ]] && SudoCmd=(sudo)
}

GetConfig() { grep -m1 "^$1=" "$ConfigFile" 2>/dev/null | cut -d= -f2-; }

SetConfig() {
    local Tmp
    Tmp=$(mktemp)
    grep -v "^$1=" "$ConfigFile" 2>/dev/null > "$Tmp"
    echo "$1=$2" >> "$Tmp"
    mv "$Tmp" "$ConfigFile"
    chmod 644 "$ConfigFile"
    [[ $EUID -eq 0 && -n ${SUDO_USER:-} ]] && chown "$SUDO_USER:" "$ConfigFile"
}

SetDefaultSettings() {
    Upscale=true; Height=1080; Resizer="spline36"; Sharpen="off"; Denoise="normal"; Spots="on"
    Rainbow="off"; KeepBorders=false; Deint="auto"; DoubleRate=false; AudioMode="copy"; Codec="x265"
    Crf=18; Preset="slow"; KeepTemp=false; Overwrite=false; LiveInterval=10
    AiTools=false; AiModel=""; AiProvider="auto"; AiTile=256; AiInterpolate=0; AiAudio="off"
    SetDefaultAdvanced
}

SetDefaultAdvanced() {
    DenoiseValue=0; ChromaPercent=70; SpotsValue=400; RumbleHz=0; NoiseMedium=8; NoiseStrong=14
    PreviewInterval=60; PreviewMax=12; ColorTags="auto"; Container="mkv"; RescueRetries=3; StallMinutes=3
}

# Read every remembered setting, keep the built-in default where nothing is saved
LoadSettings() {
    local Name Value
    for Name in "${SettingNames[@]}"; do
        Value=$(GetConfig "$Name")
        [[ -n $Value ]] && printf -v "$Name" '%s' "$Value"
    done
    [[ $AudioMode == upsample || $AudioMode == fixed ]] && AudioMode="copy"     # removed modes
}

SaveSettings() {
    local Name
    for Name in "${SettingNames[@]}"; do SetConfig "$Name" "${!Name}"; done
}

SettingsSummary() {
    local UpText="no" Border="remove automatically" Level=$Denoise
    [[ $Upscale == true ]] && UpText="yes, ${Height}p with $Resizer, sharpening: $Sharpen"
    [[ $KeepBorders == true ]] && Border="keep"
    (( DenoiseValue > 0 )) && [[ $Denoise != off ]] && Level="$Denoise (custom value $DenoiseValue)"
    printf '  Upscale      : %s\n' "$UpText"
    printf '  Noise        : %s    Dropouts/streaks: %s    Rainbows: %s\n' "$Level" "$Spots" "$Rainbow"
    printf '  Fields       : %s%s\n' "$Deint" "$([[ $DoubleRate == true ]] && echo ' (true interlace to 50 fps)')"
    printf '  Black borders: %s\n' "$Border"
    case $AudioMode in
        copy) printf '  Audio        : original, unchanged\n' ;;
        *)    printf '  Audio        : processing on (%s)\n' "$AudioMode" ;;
    esac
    printf '  Video        : %s, CRF %s, preset %s, container %s\n' "$Codec" "$Crf" "$Preset" "$Container"
    if [[ $AiTools == true ]]; then
        printf '  AI (on)      : video model %s, interpolation %s, audio %s\n' \
            "${AiModel:+${AiModel##*/}}" "$([[ $AiInterpolate == 0 ]] && echo off || echo "${AiInterpolate}x")" "$AiAudio"
    fi
}

# ------------------------------------------------------------
# TUI widgets
# ------------------------------------------------------------

ReadKey() {
    local Key Rest Rc
    IFS= read -rsn1 ${KeyTimeout:+-t "$KeyTimeout"} Key; Rc=$?
    if (( Rc > 128 )); then KeyName=Tick; return; fi
    (( Rc )) && { KeyName=Quit; return; }
    case $Key in
        $'\e')
            Rest=""
            read -rsn2 -t 0.05 Rest
            case $Rest in
                '[A') KeyName=Up ;;
                '[B') KeyName=Down ;;
                '')   KeyName=Quit ;;
                *)    KeyName=Other ;;
            esac ;;
        '')    KeyName=Enter ;;
        ' ')   KeyName=Space ;;
        q|Q)   KeyName=Quit ;;
        k)     KeyName=Up ;;
        j)     KeyName=Down ;;
        *)     KeyName=Other ;;
    esac
}

# Menu <title> <items...>  -> sets MenuChoice, returns 1 on back/quit
# MenuStart (set by the caller) preselects an item.
# Menu <title> <items...>  -> sets MenuChoice, returns 1 on back/quit
# MenuStart (set by the caller) preselects an item.
# MenuHelp (set by the caller, one text per item) shows an explanation of the selected item.
Menu() {
    local Title=$1; shift
    local Items=("$@") Count=$# Selected=$MenuStart I Redraw=1 NewTitle Help=("${MenuHelp[@]}") Wrapped
    MenuStart=0; MenuHelp=()
    (( Selected >= Count )) && Selected=0
    printf '\e[?25l'
    while true; do
        if (( Redraw )); then
            [[ -n ${MenuTitleFn:-} ]] && Title=$("$MenuTitleFn")
            Header
            printf '%b\n\n' "$Title"
            for I in "${!Items[@]}"; do
                if (( I == Selected )); then
                    printf '  %s> %s %s\n' "$Reverse" "${Items[$I]}" "$Reset"
                else
                    printf '    %s\n' "${Items[$I]}"
                fi
            done
            if [[ -n ${Help[$Selected]:-} ]]; then
                Wrapped=$(printf '%b' "${Help[$Selected]}" | fold -s -w $(( $(TermCols) - 6 )) | sed 's/^/    /')
                printf '\n%s%s%s\n' "$Dim" "$Wrapped" "$Reset"
            fi
            printf '\n%s  Up/Down: move   Enter: select   q: back%s\n' "$Dim" "$Reset"
            Redraw=0
        fi
        ReadKey
        case $KeyName in
            Up)    Selected=$(( (Selected + Count - 1) % Count )); Redraw=1 ;;
            Down)  Selected=$(( (Selected + 1) % Count )); Redraw=1 ;;
            Enter) MenuChoice=$Selected; printf '\e[?25h'; return 0 ;;
            Quit)  printf '\e[?25h'; return 1 ;;
            Tick)
                [[ -n ${MenuTickFn:-} ]] && "$MenuTickFn"
                if [[ -n ${MenuTitleFn:-} ]]; then
                    NewTitle=$("$MenuTitleFn")
                    [[ $NewTitle != "$Title" ]] && Redraw=1
                fi ;;
        esac
    done
}

# Checklist <title> <items...>  -> fills CheckedFlags, returns 1 on back
# InitialFlags (set by the caller) holds the preselection, default is "all checked".
Checklist() {
    local Title=$1; shift
    local Items=("$@") Count=$# Cursor=0 I Mark
    CheckedFlags=()
    for (( I = 0; I < Count; I++ )); do
        if (( ${#InitialFlags[@]} == Count )); then CheckedFlags[I]=${InitialFlags[$I]}; else CheckedFlags[I]=1; fi
    done
    InitialFlags=()
    printf '\e[?25l'
    while true; do
        Header
        printf '%b\n\n' "$Title"
        for I in "${!Items[@]}"; do
            Mark=" "; (( CheckedFlags[I] )) && Mark="x"
            if (( I == Cursor )); then
                printf '  %s> [%s] %s %s\n' "$Reverse" "$Mark" "${Items[$I]}" "$Reset"
            else
                printf '    [%s] %s\n' "$Mark" "${Items[$I]}"
            fi
        done
        printf '\n%s  Up/Down: move   Space: toggle   Enter: confirm   q: back%s\n' "$Dim" "$Reset"
        ReadKey
        case $KeyName in
            Up)    Cursor=$(( (Cursor + Count - 1) % Count )) ;;
            Down)  Cursor=$(( (Cursor + 1) % Count )) ;;
            Space) CheckedFlags[Cursor]=$(( 1 - CheckedFlags[Cursor] )) ;;
            Enter) printf '\e[?25h'; return 0 ;;
            Quit)  printf '\e[?25h'; return 1 ;;
        esac
    done
}

# PickOption <VarName> <title> <"value|label"...>  -> sets the variable, preselects its current value
# PickOption <VarName> <title> <"value|label[|explanation]"...>
# Sets the variable, preselects its current value. The explanation is shown under the list
# while its entry is selected.
PickOption() {
    local Var=$1 Title=$2; shift 2
    local Options=("$@") Labels=() Helps=() I Rest
    MenuStart=0
    for I in "${!Options[@]}"; do
        Rest=${Options[$I]#*|}
        Labels+=("${Rest%%|*}")
        if [[ $Rest == *'|'* ]]; then Helps+=("${Rest#*|}"); else Helps+=(""); fi
        [[ ${Options[$I]%%|*} == "${!Var}" ]] && MenuStart=$I
    done
    MenuHelp=("${Helps[@]}")
    Menu "$Title" "${Labels[@]}" || return 1
    printf -v "$Var" '%s' "${Options[$MenuChoice]%%|*}"
}

# AskNumber <VarName> <prompt> [min] [max]  -> keeps the old value on invalid input
AskNumber() {
    local Var=$1 Min=${3:-0} Max=${4:-999999}
    Header
    printf '%b\n\n' "$2"
    AskText "Value:" "${!Var}"
    if [[ $Answer =~ ^[0-9]+$ ]] && (( Answer >= Min && Answer <= Max )); then
        printf -v "$Var" '%s' "$Answer"
    else
        Warn "Invalid value (allowed: $Min to $Max). Kept ${!Var}."
        Pause
    fi
}

# AskYesNo <question> [default: yes|no]  -> returns 0 for yes, 1 for no or back
AskYesNo() {
    MenuStart=0
    [[ ${2:-yes} == no ]] && MenuStart=1
    Menu "$1" "Yes" "No" || return 1
    (( MenuChoice == 0 ))
}

# ------------------------------------------------------------
# Settings dialogs
# ------------------------------------------------------------

CustomizeSettings() {
    local Default=16
    PickOption Upscale "Upscale the video?" \
        "true|Yes|DVDs are only 720x576 pixels. Enlarging them here, with a good method, gives a clean picture on a modern screen instead of leaving the job to your TV or player.\nIt does not add real detail; it enlarges the picture smoothly. The next questions decide how." \
        "false|No - keep the original size|Fastest and smallest files. Only the cleaning steps are applied; the picture stays 720x576 and your player enlarges it." || return 1
    if [[ $Upscale == true ]]; then
        PickOption Height "Target height (the width follows the real picture shape, 4:3 stays 4:3)" \
            "720|720p|Smallest files and fastest. Fine for small screens." \
            "1080|1080p - Full HD (recommended)|Good balance of sharpness, file size and speed." \
            "1440|1440p|More pixels than Full HD. Larger files and slower; a DVD hardly shows any more detail." \
            "2160|2160p - 4K|Very large files and very slow. Only useful if your 4K screen scales DVDs badly." || return 1
        PickOption Resizer "Scaling method: how the new pixels are calculated (none of them invents detail)" \
            "spline36|Spline36 - clean (recommended)|Each new pixel is a smooth blend of the 6x6 nearest old pixels. Edges stay clean and natural, with almost no halos. The best all-round choice for DVD." \
            "lanczos|Lanczos - a bit sharper|Blends the 6x6 nearest pixels with a sharper curve. Edges look crisper, but a thin light or dark halo (ringing) can appear beside strong edges such as outlines and text." \
            "spline64|Spline64 - sharper still|Like Spline36, but blends 8x8 pixels. Slightly crisper and slightly more ringing. The difference is small." \
            "bicubic|Bicubic - soft|Blends only the 4x4 nearest pixels. Smooth and free of halos, but the picture looks a little soft." \
            "nearest|Nearest neighbor - blocky|No blending: every old pixel simply becomes a bigger square. Edges turn into hard stairs and the picture looks like pixel art. Only sensible for old game footage, not for video." || return 1
        PickOption Sharpen "Sharpen after scaling" \
            "off|Off|Keep the scaled picture as it is." \
            "0.3|Light|Adds a little contrast along edges so the enlarged picture looks crisper." \
            "0.6|Medium|Clearly crisper edges. Too much sharpening causes halos and makes noise visible again." || return 1
    else
        Sharpen="off"
    fi
    PickOption Denoise "Noise and grain removal" \
        "off|Off|Keep the noise as it is on the disc." \
        "light|Light|Barely changes the picture. Removes only the most visible speckles." \
        "normal|Normal (recommended)|Each frame is compared with the frames before and after it: what flickers randomly is averaged away, what moves is kept. Clearly less speckle and fuzz around edges; detail stays." \
        "strong|Strong|For very noisy or poor sources. Faces and textures can start to look smooth and waxy." || return 1
    PickOption Spots "Dropouts and short streaks" \
        "on|On (recommended)|Removes short white or black flecks and thin streaks (tape or disc damage). A speck that shows up in only one frame is replaced by the picture from the neighbouring frames." \
        "off|Off|Leave them." || return 1
    PickOption Rainbow "Rainbow artifacts (colored shimmer on fine patterns)" \
        "off|Off (recommended)|Turn it on only if you see colored shimmer on stripes, shirts or text. Otherwise it only costs time." \
        "decross|Remove rainbows|Separates the false colors that analog video creates on fine patterns and removes them. Works for PAL and NTSC." || return 1
    PickOption Deint "Fields and interlacing. A DVD stores video as two half-pictures (fields); paired wrongly they show comb lines on movement." \
        "auto|Detect automatically (recommended)|Measures several scenes of every title and picks the right one of the options below. Works for nearly all discs." \
        "off|Do nothing|Use only if the picture is already clean." \
        "match|Re-pair the fields|For film and animation that was stored as interlaced video (common for anime). Both halves belong to the same moment but are shifted; putting them back together restores the full sharpness without losing any frame." \
        "bob|Deinterlace|For video shot as interlaced (TV shows, concerts, sports): every field becomes its own frame and the missing lines are rebuilt by estimating the motion (QTGMC). Very slow, but the best quality." || return 1
    DoubleRate=false
    if [[ $Deint == auto || $Deint == bob ]]; then
        PickOption DoubleRate "If real interlaced video is found: keep all 50 moments per second?" \
            "false|No - 25 fps (recommended)|The normal look. Smaller files, faster." \
            "true|Yes - 50 fps|Smoother in fast motion, but the files are larger and encoding takes longer. Only video-shot material (TV, concerts, sports) gains from it; animation and film do not." || return 1
    fi
    PickOption KeepBorders "Black borders" \
        "false|Remove automatically (recommended)|Finds black bars at the edges and cuts them off so the picture fills the frame." \
        "true|Keep|Leave the picture exactly as it is on the disc." || return 1
    PickOption AudioMode "Audio" \
        "copy|Original audio, unchanged (default)|An exact copy of the DVD sound. No quality loss." \
        "auto|Smart repair|Every track is measured and only real problems are fixed: hiss, mains hum, clipped peaks, fake stereo. A track without problems stays unchanged. Saved losslessly (FLAC), so files get larger." \
        "clean|Clean all tracks|The same noise filter is applied to all tracks, whether they need it or not. Saved losslessly (FLAC)." || return 1
    PickOption Codec "Video format" \
        "x265|x265 / HEVC (recommended)|Usually about a third smaller than H.264 at the same quality; slower to encode. Plays on all modern devices. 10 bit avoids banding in smooth areas." \
        "x264|x264 / H.264|Plays on practically every device, but files are larger. 10 bit, so very old TVs may refuse it." || return 1
    [[ $Codec == x265 ]] && Default=18
    AskNumber Crf "Quality (CRF): lower is better and bigger. 18 is visually near-perfect for DVD material, 20-22 saves space with a slight loss. Suggested: $Default" 0 51
    PickOption Preset "Encoder speed" \
        "medium|Medium - faster|Quicker, files a bit larger for the same quality." \
        "slow|Slow (recommended)|Good compression at a reasonable time." \
        "slower|Slower - a bit smaller|Slightly smaller files for the same quality; takes noticeably longer." || return 1
    PickOption LiveInterval "Live preview while encoding" \
        "10|Every 10 seconds (recommended)|While a title is encoded, the original and the restored picture of the part being worked on are shown side by side, refreshed every 10 seconds. Needs the chafa package to draw images in the terminal." \
        "5|Every 5 seconds|Same, refreshed more often." \
        "0|Off - progress bar only|No pictures during encoding." || return 1
    PickOption KeepTemp "Keep temporary files after each disc?" \
        "false|No|Frees the disk space (several GB per disc) when the disc is done." \
        "true|Yes|Keeps the extracted titles, so running the same disc again with other settings skips the extraction. Needs a lot of space." || return 1
    PickOption Overwrite "Results that already exist" \
        "false|Skip them (recommended)|Finished episodes are not made again." \
        "true|Overwrite|Make them again." || return 1
    if [[ $AiTools == true ]]; then CustomizeAi || return 1; fi
}

# The .onnx models in the models folder
ScanModels() {
    ModelFiles=()
    while IFS= read -r Item; do ModelFiles+=("$Item"); done < <(find "$DataDir/models" -maxdepth 2 -name '*.onnx' 2>/dev/null | sort)
}

# Download the AnimeJaNai models (ONNX, about 6 MB) from the vs-mlrt release page
DownloadModels() {
    local Url="https://github.com/AmusementClub/vs-mlrt/releases/download/v14/contrib-models.v14.7z" Tmp
    HasCmd curl || { Fail "curl is needed for the download."; Pause; return 1; }
    "$PyBin" -c "import py7zr" 2>/dev/null || { Fail "py7zr is missing. Use 'Check environment / install missing parts' with AI tools on."; Pause; return 1; }
    mkdir -p "$DataDir/models"
    Tmp=$(mktemp --suffix=.7z)
    Header
    Info "Downloading the AnimeJaNai models (about 6 MB)..."
    if ! curl -fL --progress-bar -o "$Tmp" "$Url"; then
        Fail "Download failed."; rm -f "$Tmp"; Pause; return 1
    fi
    "$PyBin" - "$Tmp" "$DataDir/models" <<'ARMODELEOF'
import sys, os, shutil, tempfile, py7zr
Archive, Dest = sys.argv[1], sys.argv[2]
with tempfile.TemporaryDirectory() as Tmp:
    with py7zr.SevenZipFile(Archive) as Z:
        Z.extractall(Tmp)
    for Root, _, Files in os.walk(Tmp):
        for Name in Files:
            if Name.endswith(".onnx"):
                shutil.move(os.path.join(Root, Name), os.path.join(Dest, Name))
ARMODELEOF
    rm -f "$Tmp"
    Info "Models saved in $DataDir/models"
    Pause
}

# AI options (video model, runtime, interpolation, audio)
CustomizeAi() {
    local Labels=() Helps=() I Choice
    while true; do
        ScanModels
        Labels=("Off (no AI model)")
        Helps=("Use the classic scaling method chosen above.")
        for I in "${!ModelFiles[@]}"; do
            Labels+=("${ModelFiles[$I]##*/}   ($(du -h "${ModelFiles[$I]}" | cut -f1))")
            Helps+=("Use this model. Its scale (1x, 2x, 4x) is detected automatically.")
        done
        Labels+=("Download the AnimeJaNai models (about 6 MB)" "Enter the path of an .onnx model...")
        Helps+=("Anime upscalers trained on drawn art: instead of just enlarging, they redraw lines and flat colors sharply. Much slower than classic scaling; a GPU helps a lot." "Use any ONNX upscaler, denoiser or deblocker you already have.")
        MenuStart=0
        for I in "${!ModelFiles[@]}"; do [[ ${ModelFiles[$I]} == "$AiModel" ]] && MenuStart=$(( I + 1 )); done
        MenuHelp=("${Helps[@]}")
        Menu "AI video model (upscaler, denoiser or deblocker)" "${Labels[@]}" || return 1
        Choice=$MenuChoice
        if (( Choice == 0 )); then AiModel=""; break
        elif (( Choice <= ${#ModelFiles[@]} )); then AiModel=${ModelFiles[$(( Choice - 1 ))]}; break
        elif (( Choice == ${#ModelFiles[@]} + 1 )); then DownloadModels
        else
            Header
            AskText "Path of the .onnx file:" ""
            Answer=${Answer//\'/}; Answer=${Answer/#\~/$HOME}
            if [[ -f $Answer && $Answer == *.onnx ]]; then AiModel=$Answer; break; fi
            Fail "Not an .onnx file: $Answer"; Pause
        fi
    done
    PickOption AiProvider "AI processing device" \
        "auto|Automatic (recommended)|Uses an NVIDIA graphics card if there is one, otherwise the processor." \
        "cuda|NVIDIA graphics card" \
        "rocm|AMD graphics card" \
        "cpu|Processor only|Works everywhere, but is very slow with AI models." || return 1
    PickOption AiTile "Tile size (the picture is processed in pieces)" \
        "0|Whole picture|Fastest, but needs a lot of memory." \
        "128|128|Least memory, a bit slower." \
        "256|256 (recommended)|Good balance." \
        "512|512|More memory, a bit faster." || return 1
    PickOption AiInterpolate "AI frame interpolation (RIFE). Experimental and untested; downloads about 2 GB." \
        "0|Off (recommended)|Keep the original frame rate." \
        "2|2x frame rate|Invents in-between frames for smoother motion. Often looks like a soap opera and is usually unwanted for anime and film." || return 1
    PickOption AiAudio "AI audio processing (experimental, untested, mono and stereo only)" \
        "off|Off (recommended)" \
        "denoise|Noise cleanup (DeepFilterNet)|A neural network removes background noise from speech." \
        "superres|Bandwidth extension (AudioSR)|Invents the missing high frequencies of old, dull-sounding audio. Needs Python 3.11 or older and a very large download." || return 1
}

# Every advanced value as "label|variable|kind|explanation"; kind is "num:min:max" or "pick:a,b,c"
AdvancedItems=(
    "Noise removal strength (0 = use the preset)|DenoiseValue|num:0:2000|A number instead of the preset (Light 70, Normal 130, Strong 220). Higher removes more noise and also more fine detail."
    "Color noise removal, % of the above|ChromaPercent|num:0:300|Strength of the color-noise removal relative to the brightness-noise removal. Raise it if colored speckles remain; lower it if colors look washed out."
    "Dropout detection threshold|SpotsValue|num:1:5000|How much motion is trusted when looking for dropouts. Higher finds more flecks but can wrongly touch fast action. Default 400."
    "Audio rumble filter in Hz (0 = off)|RumbleHz|num:0:200|Cuts very low rumble below this frequency from the audio. Turning it on re-encodes every track."
    "Audio noise filter, medium noise (dB)|NoiseMedium|num:1:40|How strongly hiss is reduced on tracks measured as medium noisy. Only used with audio processing on."
    "Audio noise filter, strong noise (dB)|NoiseStrong|num:1:40|How strongly hiss is reduced on tracks measured as very noisy. Too high can damage speech. Only used with audio processing on."
    "Preview: one frame every N seconds|PreviewInterval|num:5:3600|Spacing of the still frames in the before/after preview."
    "Preview: maximum frames per title|PreviewMax|num:1:200|Upper limit of still frames per title in the before/after preview."
    "Color tags in the video file|ColorTags|pick:auto,off|auto writes the color standard (BT.709 after upscaling) into the file so players show correct colors. off writes nothing."
    "Container|Container|pick:mkv,mp4|mkv keeps everything (chapters, DVD subtitles). mp4 plays on more devices but drops the DVD's picture-based subtitles."
    "Rescue copy: retries for bad spots|RescueRetries|num:0:20|How often unreadable spots are read again in rescue mode. More retries can recover more, and take longer."
    "Archive: stop after N minutes without progress|StallMinutes|num:1:120|If a disc stops responding, the copy is stopped after this many minutes and the rescue method takes over."
)

AdvancedSettings() {
    local Labels=() Helps=() Item Label Var Kind Help Choices Options=() Values=() Min Max I Pos=0
    while true; do
        Labels=(); Helps=()
        for Item in "${AdvancedItems[@]}"; do
            IFS='|' read -r Label Var Kind Help <<< "$Item"
            Labels+=("$(printf '%-52s %s' "$Label" "[${!Var}]")")
            Helps+=("$Help")
        done
        Labels+=("Reset all advanced values to the defaults")
        Helps+=("")
        MenuStart=$Pos
        MenuHelp=("${Helps[@]}")
        Menu "Advanced settings. Enter changes a value." "${Labels[@]}" || return 0
        Pos=$MenuChoice
        if (( MenuChoice == ${#AdvancedItems[@]} )); then
            SetDefaultAdvanced; SaveSettings; continue
        fi
        Item=${AdvancedItems[$MenuChoice]}
        IFS='|' read -r Label Var Kind Help <<< "$Item"
        case $Kind in
            num:*)
                IFS=: read -r _ Min Max <<< "$Kind"
                AskNumber "$Var" "$Label\n\n${Dim}$Help${Reset}" "$Min" "$Max" ;;
            pick:*)
                Choices=${Kind#pick:}
                Options=()
                IFS=, read -ra Values <<< "$Choices"
                for I in "${!Values[@]}"; do Options+=("${Values[$I]}|${Values[$I]}"); done
                PickOption "$Var" "$Label" "${Options[@]}" ;;
        esac
        SaveSettings
    done
}

# ------------------------------------------------------------
# Environment: check and install
# ------------------------------------------------------------

HasDvdvideoDemuxer() { grep -qw dvdvideo < <(ffmpeg -hide_banner -demuxers 2>/dev/null); }

HasLibdvdcss() { grep -q libdvdcss < <(ldconfig -p 2>/dev/null); }

# Prefer the private environment, otherwise use the system Python (VapourSynth scripts run under it directly)
UseVenv() {
    if [[ -x "$VenvDir/bin/python3" ]]; then PyBin="$VenvDir/bin/python3"; else PyBin="python3"; fi
}

# CheckEnv [show]  uses EnvScope (archive, repair, restore or all).
# Fills NeedSys (missing system tools) and NeedPy (1 if the Python side is incomplete).
CheckEnv() {
    local Show=${1:-} Tool Report Tools=() PyNeeded=0 Lib
    NeedSys=(); NeedPy=0; NeedCss=0; NeedAi=0
    Say() { [[ $Show == show ]] && printf '%s\n' "$*"; }
    case $EnvScope in
        archive) Tools=(dvdbackup ddrescue lsdvd udisksctl) ;;
        restore) Tools=(ffmpeg ffprobe lsdvd); PyNeeded=1 ;;
        *)       Tools=(dvdbackup ddrescue lsdvd udisksctl cdparanoia cdrdao bluraybackup ffmpeg ffprobe chafa gcc); PyNeeded=1 ;;
    esac
    for Tool in "${Tools[@]}"; do
        if HasCmd "$Tool"; then Say "  ok       $Tool"; else Say "  missing  $Tool"; NeedSys+=("$Tool"); fi
    done
    if [[ $EnvScope == restore || $EnvScope == all ]]; then
        if HasCmd ffmpeg && HasDvdvideoDemuxer; then
            Say "  ok       ffmpeg can read DVD titles directly (dvdvideo)"
        elif HasCmd mpv; then
            Say "  ok       mpv (reads DVD titles and makes disc previews)"
        else
            Say "  missing  mpv (or ffmpeg 7.1+ with libdvdnav) to read DVD titles"; NeedSys+=("mpv")
        fi
    fi
    if HasLibdvdcss; then
        Say "  ok       libdvdcss (encrypted discs)"
    else
        Say "  note     libdvdcss not found: encrypted discs cannot be read (Arch: libdvdcss, Debian: libdvd-pkg, Fedora: RPM Fusion)"
        HasCmd pacman && NeedCss=1
    fi
    if [[ $EnvScope == archive || $EnvScope == all ]]; then
        if [[ $DiskFixLoaded == true ]]; then Say "  ok       DiskFix.sh (key handshake for protected DVDs)"
        else Say "  missing  DiskFix.sh: put it in the same folder as this script ($ScriptDir), otherwise protected DVDs may fail"; fi
    fi
    if [[ $EnvScope == all ]]; then
        for Lib in libaacs libbluray libbdplus; do
            if HasLib "$Lib"; then Say "  ok       $Lib"; else Say "  missing  $Lib"; NeedSys+=("lib:$Lib"); fi
        done
    fi
    (( PyNeeded )) || return 0
    if [[ -x "$VenvDir/bin/python3" ]]; then
        Say "  ok       private Python environment: $VenvDir"
    else
        Say "  missing  private Python environment with VapourSynth and plugins (installed with pip)"
    fi
    Report=$("$PyBin" - <<'ARCHECKEOF' 2>&1
import importlib
Bad = 0
try:
    import vapoursynth as Vs
    Core = Vs.core
except Exception:
    print("  missing  python-vapoursynth"); print("RESULT=1"); raise SystemExit
print("  ok       VapourSynth")
Sources = [N for N in ("bs", "lsmas", "ffms2") if hasattr(Core, N)]
print(f"  {'ok      ' if Sources else 'missing '} source filter ({', '.join(Sources) or 'bs/lsmas/ffms2'})")
Bad += not Sources
for Name, Why in [("tivtc", "TIVTC (field matching / IVTC)"), ("mv", "MVTools (dropouts + denoising)"),
                  ("mvu", "MVTools-Utensils (QTGMC)"), ("znedi3", "znedi3 (QTGMC)"), ("eedi3m", "eedi3 (QTGMC)"),
                  ("resize2", "resize2 (QTGMC)"), ("zsmooth", "zsmooth (QTGMC)"),
                  ("decross", "DeCross (rainbows)")]:
    Ok = hasattr(Core, Name)
    Bad += not Ok
    print(f"  {'ok      ' if Ok else 'missing '} plugin {Name:8} {Why}")
for Name, Why in (("vsdeinterlace", "QTGMC (true interlacing)"), ("numpy", "field and audio analysis")):
    try:
        importlib.import_module(Name)
        print(f"  ok       Python module {Name}")
    except Exception:
        print(f"  missing  Python module {Name} ({Why})")
        Bad += 1
print(f"RESULT={1 if Bad else 0}")
ARCHECKEOF
)
    [[ $Show == show ]] && printf '%s\n' "$Report" | grep -v '^RESULT='
    grep -q '^RESULT=0' <<< "$Report" || NeedPy=1
    [[ $AiTools == true ]] || return 0
    if "$PyBin" -c "import onnxruntime, py7zr" 2>/dev/null; then
        Say "  ok       AI video runtime (onnxruntime, py7zr)"
    else
        Say "  missing  AI video runtime (onnxruntime, py7zr)"; NeedAi=1
    fi
    if [[ $AiInterpolate != 0 ]]; then
        if "$PyBin" -c "import vsrife" 2>/dev/null; then Say "  ok       vsrife (RIFE)"; else Say "  missing  vsrife (RIFE, downloads PyTorch)"; NeedAi=1; fi
    fi
    if [[ $AiAudio == denoise ]]; then
        if [[ -x $AudioAiEnv/bin/deepFilter ]]; then Say "  ok       DeepFilterNet"; else Say "  missing  DeepFilterNet (own environment)"; NeedAi=1; fi
    elif [[ $AiAudio == superres ]]; then
        if [[ -x $AudioAiEnv/bin/python3 ]] && "$AudioAiEnv/bin/python3" -c "import audiosr" 2>/dev/null; then
            Say "  ok       AudioSR"
        else
            Say "  missing  AudioSR (own environment, needs Python 3.11 or older)"; NeedAi=1
        fi
    fi
}

# The vapoursynth wheels need Python 3.12 or newer
PickPython() {
    local Candidate
    for Candidate in python3.13 python3.12 python3.14 python3; do
        if HasCmd "$Candidate" &&
           "$Candidate" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 12) else 1)' 2>/dev/null; then
            echo "$Candidate"; return 0
        fi
    done
    return 1
}

# PackageFor <manager> <tool>  -> package name for that tool
PackageFor() {
    case $2 in
        ddrescue)    if [[ $1 == apt || $1 == zypper ]]; then echo gddrescue; else echo ddrescue; fi ;;
        ffprobe)     echo ffmpeg ;;
        udisksctl)   echo udisks2 ;;
        lib:libaacs) if [[ $1 == apt ]]; then echo libaacs0; else echo libaacs; fi ;;
        lib:libbluray) if [[ $1 == apt ]]; then echo libbluray2; else echo libbluray; fi ;;
        lib:libbdplus) if [[ $1 == apt ]]; then echo libbdplus0; elif [[ $1 == pacman ]]; then echo libbdplus; fi ;;
        *)           echo "$2" ;;
    esac
}

InstallEnv() {
    local Manager="" Pkgs=() Cmd=() Tool Pkg Py Aur=() Official=() Helper=""
    if HasCmd pacman; then Manager=pacman
    elif HasCmd apt-get; then Manager=apt
    elif HasCmd dnf; then Manager=dnf
    elif HasCmd zypper; then Manager=zypper
    fi
    for Tool in "${NeedSys[@]}"; do
        Pkg=$(PackageFor "$Manager" "$Tool")
        [[ -n $Pkg && " ${Pkgs[*]} " != *" $Pkg "* ]] && Pkgs+=("$Pkg")
    done
    if (( NeedCss )) && [[ $Manager == pacman ]]; then Pkgs+=(libdvdcss); fi
    if [[ $Manager == pacman ]]; then          # a few packages only exist in the AUR
        for Pkg in "${Pkgs[@]}"; do
            case $Pkg in bluraybackup|libbdplus) Aur+=("$Pkg") ;; *) Official+=("$Pkg") ;; esac
        done
        Pkgs=("${Official[@]}")
    fi
    if [[ $Manager == apt ]] && (( NeedPy )) && ! "$(PickPython || echo python3)" -m venv --help >/dev/null 2>&1; then
        Pkgs+=(python3-venv)
    fi
    if (( ${#Pkgs[@]} )); then
        case $Manager in
            pacman) Cmd=("${SudoCmd[@]}" pacman -S --needed "${Pkgs[@]}") ;;
            apt)    Cmd=("${SudoCmd[@]}" apt-get install -y "${Pkgs[@]}") ;;
            dnf)    Cmd=("${SudoCmd[@]}" dnf install -y "${Pkgs[@]}") ;;
            zypper) Cmd=("${SudoCmd[@]}" zypper install -y "${Pkgs[@]}") ;;
            *)      Warn "Package manager not recognised. Please install: ${Pkgs[*]}"; Pause ;;
        esac
        if (( ${#Cmd[@]} )); then
            if AskYesNo "System packages are missing: ${Pkgs[*]}\n\nCommand: ${Cmd[*]}\n\nRun it now? (it may ask for your password)"; then
                Header
                "${Cmd[@]}" || { Warn "The installation failed (on Fedora mpv/ffmpeg often need RPM Fusion). Please install them by hand."; Pause; }
            fi
        fi
    fi
    if (( ${#Aur[@]} )); then
        HasCmd yay && Helper=yay
        [[ -z $Helper ]] && HasCmd paru && Helper=paru
        if [[ -z $Helper ]]; then
            Warn "These packages come from the AUR: ${Aur[*]}. Install an AUR helper (for example yay) or build them with makepkg."
            Pause
        elif AskYesNo "AUR packages are missing: ${Aur[*]}\n\nCommand: $Helper -S --needed ${Aur[*]}\n\nRun it now?"; then
            Header
            "$Helper" -S --needed "${Aur[@]}" || { Warn "The AUR installation failed. Please install them by hand."; Pause; }
        fi
    fi
    if (( NeedPy )); then
        Py=$(PickPython) || { Warn "Python 3.12 or newer is needed for the VapourSynth packages."; Pause; return 0; }
        if [[ $(uname -m) != x86_64 ]]; then
            Warn "Ready-made plugin packages exist for x86_64 only. Please install VapourSynth and the plugins with your distribution."
            Pause; return 0
        fi
        if AskYesNo "A private Python environment with VapourSynth and all plugins will be installed (a few hundred MB).\n\n  Location: $VenvDir\n\nYour system is not touched, and you can delete the folder at any time. Install now?"; then
            Header
            mkdir -p "$DataDir"
            if [[ ! -x "$VenvDir/bin/python3" ]]; then
                "$Py" -m venv "$VenvDir" || { Fail "Could not create the environment (Debian/Ubuntu: package python3-venv)."; Pause; return 0; }
            fi
            "$VenvDir/bin/pip" install --upgrade pip >/dev/null 2>&1
            "$VenvDir/bin/pip" install "${PyPackages[@]}" || { Fail "pip install failed (internet connection?)."; Pause; return 0; }
        fi
    fi
    UseVenv
    if (( NeedAi )); then InstallAi; fi
}

HasNvidia() { HasCmd nvidia-smi && nvidia-smi -L >/dev/null 2>&1; }

PickOldPython() {
    local Candidate
    for Candidate in python3.11 python3.10 python3.9; do
        HasCmd "$Candidate" && { echo "$Candidate"; return 0; }
    done
    return 1
}

# Install the optional AI parts that the current settings need
InstallAi() {
    local Py Pkg Old
    Py=$(PickPython) || { Warn "Python 3.12 or newer is needed."; Pause; return 0; }
    if ! "$PyBin" -c "import onnxruntime, py7zr" 2>/dev/null && [[ -x $VenvDir/bin/pip ]]; then
        Pkg=onnxruntime; HasNvidia && Pkg=onnxruntime-gpu
        if AskYesNo "Install the AI video runtime ($Pkg and py7zr) into the private environment?"; then
            Header
            "$VenvDir/bin/pip" install "$Pkg" py7zr || { Fail "pip install failed."; Pause; }
        fi
    fi
    if [[ $AiInterpolate != 0 ]] && ! "$PyBin" -c "import vsrife" 2>/dev/null; then
        if AskYesNo "RIFE frame interpolation needs vsrife and PyTorch (about 2 GB). Install it now?" no; then
            Header
            "$VenvDir/bin/pip" install vsrife || { Fail "pip install failed."; Pause; }
        fi
    fi
    if [[ $AiAudio == denoise && ! -x $AudioAiEnv/bin/deepFilter ]]; then
        if AskYesNo "DeepFilterNet needs its own environment with PyTorch (about 2 GB). Install it now?" no; then
            Header
            "$Py" -m venv "$AudioAiEnv" && "$AudioAiEnv/bin/pip" install --upgrade pip >/dev/null 2>&1
            "$AudioAiEnv/bin/pip" install deepfilternet || { Fail "pip install failed."; Pause; }
        fi
    elif [[ $AiAudio == superres ]] && ! { [[ -x $AudioAiEnv/bin/python3 ]] && "$AudioAiEnv/bin/python3" -c "import audiosr" 2>/dev/null; }; then
        Old=$(PickOldPython) || { Warn "AudioSR needs Python 3.11 or older (it pins numpy 1.23). None is installed."; Pause; return 0; }
        if AskYesNo "AudioSR needs its own environment with $Old and PyTorch (several GB). Install it now?" no; then
            Header
            "$Old" -m venv "$AudioAiEnv" && "$AudioAiEnv/bin/pip" install --upgrade pip >/dev/null 2>&1
            "$AudioAiEnv/bin/pip" install audiosr || { Fail "pip install failed."; Pause; }
        fi
    fi
}

# EnsureEnv <scope>: check, offer the installation if something is missing.
# Returns 0 when everything is there. Missing libdvdcss alone is only a note.
EnsureEnv() {
    EnvScope=$1
    CheckEnv
    (( ${#NeedSys[@]} == 0 && NeedPy == 0 && NeedAi == 0 )) && return 0
    if AskYesNo "Some required parts are missing.\n\nInstall them automatically now?"; then
        InstallEnv
        CheckEnv
    fi
    (( ${#NeedSys[@]} == 0 && NeedPy == 0 && NeedAi == 0 ))
}

ShowEnvironment() {
    EnvScope=all
    Header
    Info "Checking the environment..."
    echo
    CheckEnv show
    if (( ${#NeedSys[@]} || NeedPy || NeedCss || NeedAi )); then
        if AskYesNo "Something is missing.\n\nInstall the missing parts automatically now?"; then
            InstallEnv
            Header
            CheckEnv show
        fi
    else
        printf '\n'; Info "Everything is installed."
    fi
    Pause
}

# ------------------------------------------------------------
# Drives and discs
# ------------------------------------------------------------

NormalizeRoot() {
    local Path=${1%/}
    if [[ ${Path##*/} =~ ^[Vv][Ii][Dd][Ee][Oo]_[Tt][Ss]$ ]]; then dirname "$Path"; else echo "$Path"; fi
}

# DiscoverDiscs <path>  -> prints disc roots or ISO files
DiscoverDiscs() {
    local Path=$1 Root
    if [[ -f $Path && ${Path,,} == *.iso ]]; then
        echo "$Path"
    elif [[ -d $Path ]]; then
        Root=$(NormalizeRoot "$Path")
        if [[ -d $Root/VIDEO_TS || -d $Root/video_ts ]]; then
            echo "$Root"
        else
            find "$Path" -maxdepth 3 \( -type d -iname VIDEO_TS -printf '%h\n' \) -o \( -type f -iname '*.iso' -print \) | sort
        fi
    fi
}

SafeName() {
    local Name=${1##*/}
    Name=${Name%.[iI][sS][oO]}
    echo "${Name//[\/:*?\"<>|&]/_}"
}

DriveLabel() {
    local Dev=$1 Name=${1##*/} Model Mp Disc Label
    Model=$(cat "/sys/class/block/$Name/device/vendor" "/sys/class/block/$Name/device/model" 2>/dev/null | xargs)
    Mp=$(findmnt -rno TARGET "$Dev" 2>/dev/null | head -1)
    if (( $(cat "/sys/class/block/$Name/size" 2>/dev/null || echo 0) == 0 )); then
        Disc="  [no disc]"
    else
        Label=$(lsblk -dno LABEL "$Dev" 2>/dev/null | xargs)
        Disc="  [disc: ${Label:-unlabeled}]"
    fi
    printf '%s  %s%s%s' "$Dev" "${Model:-unknown drive}" "$Disc" "${Mp:+  [mounted: $Mp]}"
}

DetectDrives() {
    local Dev
    DriveDevs=()
    for Dev in /dev/sr*; do
        [[ -b $Dev ]] && DriveDevs+=("$Dev")
    done
}

# SelectDrive  -> sets DiscDevice (a drive, an ISO file or a disc folder)
SelectDrive() {
    local Labels=() I
    DetectDrives
    for I in "${!DriveDevs[@]}"; do Labels+=("$(DriveLabel "${DriveDevs[$I]}")"); done
    Labels+=("Other path (ISO file or disc folder)...")
    Menu "Select the DVD drive" "${Labels[@]}" || return 1
    if (( MenuChoice == ${#DriveDevs[@]} )); then
        Header
        AskText "Path to an ISO file or a disc folder:" ""
        DiscDevice=${Answer//\'/}
        DiscDevice=${DiscDevice/#\~/$HOME}
        [[ -e $DiscDevice ]] || { Fail "Not found: $DiscDevice"; Pause; return 1; }
    else
        DiscDevice=${DriveDevs[$MenuChoice]}
    fi
}

# Read the titles of a disc into TitleIxList / TitleSelList / TitleLabelList
ScanDisc() {
    local Src=$1 Ix Sel Label
    TitleIxList=(); TitleSelList=(); TitleLabelList=()
    lsdvd -x -Ox "$Src" 2>/dev/null > "$WorkDir/lsdvd.xml"
    while IFS=$'\t' read -r Ix Sel Label; do
        [[ -n $Ix ]] || continue
        TitleIxList+=("$Ix"); TitleSelList+=("$Sel"); TitleLabelList+=("$Label")
    done < <("$PyBin" "$HelperFile" titles "$WorkDir/lsdvd.xml" --out "$WorkDir/titles.json")
    (( ${#TitleIxList[@]} ))
}

# Show an image in the terminal when chafa is installed
# Draw an image in the terminal with chafa (it picks sixel, kitty or plain blocks by itself)
ShowImage() {
    local Cols Rows
    HasCmd chafa || return 1
    Cols=$(tput cols 2>/dev/null || echo 100)
    Rows=$(tput lines 2>/dev/null || echo 40)
    chafa --size="${Cols}x$(( Rows - 6 ))" "$1" 2>/dev/null
}

# BrowsePreview <folder> <pattern> <caption>  -> shows the images one after the other in the terminal
BrowsePreview() {
    local List=() I Count Key
    mapfile -t List < <(find "$1" -name "$2" | sort)
    Count=${#List[@]}
    if (( Count == 0 )); then Warn "No preview frames were made."; Pause; return 1; fi
    for I in "${!List[@]}"; do
        Header
        Info "Frame $(( I + 1 )) of $Count: ${List[$I]##*/}   ($3)"
        ShowImage "${List[$I]}" || Warn "chafa could not draw the image."
        printf '\n%s  Any key: next frame   q: stop%s' "$Dim" "$Reset"
        IFS= read -rsn1 Key
        [[ $Key == q || $Key == Q ]] && break
    done
    printf '\n'
    Info "The images are saved in: $1"
    Pause
}

HasLib() { grep -q "$1" < <(ldconfig -p 2>/dev/null); }

# EnsureTools <tool...>: install what is missing (asks first). "lib:name" checks a library.
# Returns 0 when everything is there.
EnsureTools() {
    local Tool Missing=()
    for Tool in "$@"; do
        case $Tool in
            lib:*) HasLib "${Tool#lib:}" || Missing+=("$Tool") ;;
            *)     HasCmd "$Tool" || Missing+=("$Tool") ;;
        esac
    done
    (( ${#Missing[@]} )) || return 0
    if AskYesNo "Missing for this job: ${Missing[*]}\n\nInstall them now?"; then
        NeedSys=("${Missing[@]}"); NeedPy=0; NeedAi=0; NeedCss=0
        InstallEnv
    fi
    for Tool in "${Missing[@]}"; do
        case $Tool in
            lib:*) HasLib "${Tool#lib:}" || { Fail "Still missing: $Tool"; Pause; return 1; } ;;
            *)     HasCmd "$Tool" || { Fail "Still missing: $Tool"; Pause; return 1; } ;;
        esac
    done
}

# ------------------------------------------------------------
# Archive
# ------------------------------------------------------------
# AskDiscName <device>  -> DiscName (every disc gets its own folder)
AskDiscName() {
    local Label Default
    Label=$(lsblk -dno LABEL "$1" 2>/dev/null | xargs)
    [[ -n $Label ]] || Label=$(blkid -o value -s LABEL "$1" 2>/dev/null)
    Default=$(SafeName "${Label:-Disc-$(date +%Y%m%d-%H%M%S)}")
    Header
    printf 'Name for this disc. It becomes the folder name; every disc gets its own folder.\n\n'
    AskText "Name:" "$Default"
    DiscName=$(SafeName "$Answer")
    [[ -n $DiscName ]]
}

# AskArchiveFolder  -> ArchiveDir, ArchiveTarget (<ArchiveDir>/<DiscName>) and ResumeImage
AskArchiveFolder() {
    local Saved
    Saved=$(GetConfig ArchiveDir)
    [[ $Saved == /* ]] || Saved=""
    printf '\nWhere should the archive go? A folder for the disc is created inside.\n\n'
    AskText "Archive folder:" "${Saved:-$DataDir/Archive}"
    ArchiveDir=${Answer/#\~/$HOME}
    [[ $ArchiveDir == /* ]] || ArchiveDir="$PWD/$ArchiveDir"
    mkdir -p "$ArchiveDir" || { Fail "Cannot create $ArchiveDir"; Pause; return 1; }
    SetConfig ArchiveDir "$ArchiveDir"
    ArchiveTarget="$ArchiveDir/$DiscName"
    if [[ -e $ArchiveTarget ]]; then
        if ! { [[ -f $ArchiveTarget/disc.map ]] &&
               AskYesNo "There is an unfinished copy in\n  $ArchiveTarget\n\nContinue it?"; }; then
            ArchiveTarget="$ArchiveDir/$DiscName-$(date +%Y%m%d-%H%M%S)"
        fi
    fi
    DiscName=${ArchiveTarget##*/}
}

# CheckSpace <device>  -> 1 if the archive folder is too small and the user stops
CheckSpace() {
    local Need Free
    Need=$(blockdev --getsize64 "$1" 2>/dev/null)
    [[ -n $Need ]] || return 0
    Free=$(df --output=avail -B1 "$ArchiveDir" 2>/dev/null | tail -1 | tr -dc '0-9')
    [[ -n $Free ]] || return 0
    if (( Free < Need )); then
        Warn "The disc holds up to $(( Need / 1073741824 )) GB, but only $(( Free / 1073741824 )) GB are free in $ArchiveDir."
        AskYesNo "Continue anyway?" no
    fi
}

PathSize() { du -sb "$1" 2>/dev/null | cut -f1; }

# SourceBytes <drive, image file or folder>  -> size in bytes (0 if unknown)
SourceBytes() {
    local Size=""
    if [[ -b $1 ]]; then Size=$(blockdev --getsize64 "$1" 2>/dev/null)
    elif [[ -f $1 ]]; then Size=$(stat -c %s "$1" 2>/dev/null)
    elif [[ -d $1 ]]; then Size=$(PathSize "$1")
    fi
    echo "${Size:-0}"
}

KillTree() {
    local Child
    for Child in $(pgrep -P "$1" 2>/dev/null); do KillTree "$Child"; done
    kill -TERM "$1" 2>/dev/null
}

# CountErrors <logfile>  -> number of error lines in the output of a tool (started with LC_ALL=C)
CountErrors() {
    local N
    N=$(grep -ciE 'error|failed' "$1" 2>/dev/null)
    echo "${N:-0}"
}

# RunWatched <progress path> <logfile> <command...>
# Runs the command, shows and logs its output, and stops it only when the progress path has not
# grown for StallMinutes minutes (a disc that no longer reads). Returns the exit code of the
# command, or 124 when it was stopped for lack of progress.
# RunWatched <progress path> <logfile> <command...>
# Runs the command with all its output going to the log, and shows a single status line instead:
# percent, amount, speed and time left (WatchTotal = total bytes, 0 when unknown; WatchLabel = text).
# The output of this run is also left in StepLog for the caller to inspect.
# An empty progress path shows a spinner with the elapsed time and never stops the command.
# Otherwise the command is stopped when the path has not changed for StallMinutes minutes.
# Returns the exit code of the command, or 124 when it was stopped for lack of progress.
RunWatched() {
    local Path=$1 Log=$2 Size Last=0 Idle=0 Limit Rc Start=$SECONDS Rate=0 Now Prev Step Inst Pct Eta Line Cols Wide Tick=0
    shift 2
    Limit=$(( StallMinutes * 60 ))
    StepLog="$TempRoot/step.log"
    : > "$StepLog"
    printf '\n--- %s: %s\n' "$(date '+%F %T')" "$*" >> "$Log"
    [[ -n $Path ]] && { Last=$(PathSize "$Path"); Last=${Last:-0}; }
    "$@" >> "$StepLog" 2>&1 </dev/null &
    BgPid=$!
    Prev=$SECONDS
    TtyQuiet
    while kill -0 "$BgPid" 2>/dev/null; do
        sleep 1
        Now=$SECONDS; Step=$(( Now - Prev )); (( Step < 1 )) && Step=1; Prev=$Now
        Tick=$(( Tick + 1 )); Cols=$(TermCols)
        if [[ -z $Path ]]; then
            printf -v Line '  %s %s  %s' "${Spin[Tick % ${#Spin[@]}]}" "$WatchLabel" "$(FmtTime $(( Now - Start )))"
        else
            Size=$(PathSize "$Path"); Size=${Size:-0}
            if [[ $Size != "$Last" ]]; then
                Inst=$(( (Size - Last) / Step )); (( Inst < 0 )) && Inst=0
                if (( Rate == 0 )); then Rate=$Inst; else Rate=$(( (Rate * 7 + Inst) / 8 )); fi
                Last=$Size; Idle=0
            else
                Idle=$(( Idle + Step )); Rate=$(( Rate * 7 / 8 ))
            fi
            if (( Idle >= Limit )); then
                KillTree "$BgPid"; sleep 2; kill -KILL "$BgPid" 2>/dev/null
                wait "$BgPid" 2>/dev/null
                BgPid=""
                printf '\r\e[K'; TtyBack
                cat "$StepLog" >> "$Log"
                sleep 0.3
                return 124
            fi
            if (( WatchTotal > 0 )); then
                Pct=$(( Size * 100 / WatchTotal )); (( Pct > 99 )) && Pct=99
                Wide=$(( Cols - ${#WatchLabel} - 54 )); (( Wide > 30 )) && Wide=30; (( Wide < 8 )) && Wide=8
                Eta=""
                (( Rate > 0 && WatchTotal > Size )) && Eta="   $(FmtTime $(( (WatchTotal - Size) / Rate ))) left"
                printf -v Line '  %s  [%s] %3d%%  %s of %s  %s/s%s' "$WatchLabel" "$(Bar "$Pct" "$Wide")" "$Pct" \
                    "$(FmtSize "$Size")" "$(FmtSize "$WatchTotal")" "$(FmtSize "$Rate")" "$Eta"
            else
                printf -v Line '  %s  %s  %s/s  %s' "$WatchLabel" "$(FmtSize "$Size")" "$(FmtSize "$Rate")" "$(FmtTime $(( Now - Start )))"
            fi
        fi
        printf '\r\e[K%s' "${Line:0:Cols-1}"
    done
    wait "$BgPid"; Rc=$?
    BgPid=""
    printf '\r\e[K'; TtyBack
    cat "$StepLog" >> "$Log"
    sleep 0.3
    return $Rc
}

# ImageDisc <device> <folder>  -> bit-exact image (disc.iso + disc.map). Returns 0 when no bad areas are left.
# The files stay in place on failure so the run can be resumed.
# ImageDisc <device> <folder>  -> bit-exact image (disc.iso + disc.map). Returns 0 when no bad areas are left.
# The files stay in place on failure so the run can be resumed.
ImageDisc() {
    local Dev=$1 Dir=$2 Iso="$2/disc.iso" Map="$2/disc.map" Readable
    mkdir -p "$Dir"
    WatchLabel="Reading the disc"; WatchTotal=$(SourceBytes "$Dev")
    RunWatched "$Iso" "$ArchiveLog" FixRun "$Dev" ddrescue -q -b 2048 -n -T "${StallMinutes}m" "$Dev" "$Iso" "$Map"
    if ! ddrescuelog -D "$Map" >/dev/null 2>&1; then
        WatchLabel="Retrying unreadable areas"; WatchTotal=0
        RunWatched "" "$ArchiveLog" FixRun "$Dev" ddrescue -q -b 2048 -d -r"$RescueRetries" -T "${StallMinutes}m" "$Dev" "$Iso" "$Map"
    fi
    if ddrescuelog -D "$Map" >/dev/null 2>&1; then
        return 0
    fi
    ddrescuelog -t "$Map" >> "$ArchiveLog" 2>&1
    Readable=$(ddrescuelog -t "$Map" 2>/dev/null | awk '/rescued:/ { gsub(/[()%]/, "", $(NF)); print $(NF); exit }')
    Warn "Some areas could not be read${Readable:+ ($Readable% of the disc was read)}. They stay as gaps; the unfinished copy is kept so the run can be resumed."
    return 1
}

ArchiveDvdPlain() {
    local Rc=0 Errors
    WatchLabel="Copying the DVD"; WatchTotal=$(SourceBytes "$DiscDevice")
    RunWatched "$ArchiveTarget" "$ArchiveLog" \
        FixRun "$DiscDevice" env LC_ALL=C dvdbackup -i "$DiscDevice" -M -v -o "$ArchiveDir" -n "$DiscName" || Rc=$?
    Errors=$(CountErrors "$StepLog")
    (( Rc == 0 && Errors == 0 )) && return 0
    if (( Rc == 124 )); then
        Warn "The disc stopped responding (no progress for $StallMinutes minutes)."
    else
        Warn "The disc has read errors."
    fi
    Info "Trying the rescue method: the disc is read into an image first, then the copy is made from the image."
    ArchiveDvdFromImage
}

# Image the disc with ddrescue, then let dvdbackup read the image (no read errors are possible there)
# Image the disc, then build the DVD copy from the image (no read errors are possible there)
ArchiveDvdFromImage() {
    local Iso="$ArchiveTarget/disc.iso" Map="$ArchiveTarget/disc.map" Complete=0 Rc=0 Part
    CheckSpace "$DiscDevice" || return 1
    Info "Step 1/3: preparing the drive..."
    FixRun "$DiscDevice" dvdbackup -i "$DiscDevice" -I >> "$ArchiveLog" 2>&1
    Info "Step 2/3: reading the disc into an image..."
    ImageDisc "$DiscDevice" "$ArchiveTarget" && Complete=1
    if (( ! Complete )); then
        AskYesNo "Part of the disc could not be read.\n\nBuild the copy from the incomplete image anyway?" || return 1
        Header
    fi
    Info "Step 3/3: building the copy from the image..."
    for Part in VIDEO_TS AUDIO_TS; do          # the partial result of the failed first try
        [[ -d $ArchiveTarget/$Part ]] && mv "$ArchiveTarget/$Part" "$ArchiveTarget/partial-$Part"
    done
    WatchLabel="Building the copy"; WatchTotal=$(SourceBytes "$Iso")
    RunWatched "$ArchiveTarget/VIDEO_TS" "$ArchiveLog" \
        FixRun "$Iso" env LC_ALL=C dvdbackup -i "$Iso" -M -v -o "$ArchiveDir" -n "$DiscName" || Rc=$?
    if (( Rc == 0 )); then
        rm -rf "$ArchiveTarget"/partial-VIDEO_TS "$ArchiveTarget"/partial-AUDIO_TS
        if (( Complete )); then
            rm -f "$Iso" "$Map"
        else
            Warn "The image was kept: $Iso"
        fi
    else
        for Part in VIDEO_TS AUDIO_TS; do
            [[ -d $ArchiveTarget/partial-$Part && ! -d $ArchiveTarget/$Part ]] && mv "$ArchiveTarget/partial-$Part" "$ArchiveTarget/$Part"
        done
        Warn "The image was kept: $Iso"
    fi
    return $Rc
}

# BdCopy <source> <keydb> <log>  -> whole-disc copy with bluraybackup into ArchiveTarget (source: drive or image)
# BdCopy <source> <keydb> <log>  -> decrypted whole-disc copy into ArchiveTarget (source: drive or image)
BdCopy() {
    local Source=$1 Db=$2 Log=$3 Style Rc=0
    mkdir -p "$ArchiveTarget"
    if grep -qE -- '(--device|-d[[:space:],=])' < <(bluraybackup -h 2>&1); then Style=options; else Style=positional; fi
    WatchLabel="Copying the disc"; WatchTotal=$(SourceBytes "$Source")
    if [[ $Style == options ]]; then
        RunWatched "$ArchiveTarget/BDMV" "$Log" \
            FixRun "$Source" env -C "$ArchiveTarget" LC_ALL=C bluraybackup -d "$Source" -k "$Db" || Rc=$?
    else
        RunWatched "$ArchiveTarget/BDMV" "$Log" \
            FixRun "$Source" env -C "$ArchiveTarget" LC_ALL=C bluraybackup "$Source" "$Db" || Rc=$?
    fi
    [[ -d $ArchiveTarget/BDMV ]] || Rc=1
    return $Rc
}

ArchiveBluray() {
    local Content=$1 Mode=$2 Choice Db Rc=0 Reason ImageDone=0 Iso="$ArchiveTarget/disc.iso" Part
    if [[ $Content == uhd ]]; then
        Fail "Ultra HD Blu-ray is not supported (AACS 2.0 and drive firmware restrictions)."
        return 1
    fi
    Db=$(KeydbPath)
    BlurayKeyState "$DiscDevice"
    # KeyState and DiscId are set by BlurayKeyState (DiskFix.sh)
    # shellcheck disable=SC2154
    case $KeyState in
        ok)        Reason="" ;;
        no-aacs)   Reason="This disc has no copy protection data." ;;
        no-file)   Reason="There is no key file ($Db)." ;;
        lowercase) Reason="The key file is named keydb.cfg. It must be named KEYDB.cfg." ;;
        no-entry)  Reason="The key file has no entry for this disc." ;;
        no-keys)   Reason="The entry for this disc contains no keys." ;;
        *)         Reason="The disc could not be read for the key check." ;;
    esac
    [[ -n $DiscId ]] && printf '%s Disc ID: %s\n' " " "$DiscId" >> "$ArchiveLog"
    if [[ $KeyState == ok && $Mode != repair ]]; then
        MenuStart=0
        MenuHelp=("Copies the whole disc into a folder and removes the copy protection, so the files play anywhere. A Blu-ray copy always means the complete disc, not just the main film." \
                  "A bit-exact image that stays encrypted. It needs no key to make, but it needs the key again whenever you play it." \
                  "Makes both.")
        Menu "Blu-ray: a key entry exists for this disc." \
            "Decrypted folder copy (recommended)" \
            "Encrypted image copy" \
            "Both" || return 1
        Choice=$MenuChoice
    else
        [[ -n $Reason ]] && Warn "$Reason A decrypted copy is not possible."
        if [[ $Mode == repair ]]; then Info "The rescue copy makes an encrypted image."; fi
        AskYesNo "Make an encrypted image copy? It stays encrypted and needs a key entry for playback." || return 1
        Choice=1
    fi
    Header
    if (( Choice == 0 || Choice == 2 )); then
        EnsureTools bluraybackup lib:libaacs lib:libbluray || return 1
        Info "Copying the whole disc (decrypted)..."
        BdCopy "$DiscDevice" "$Db" "$ArchiveLog" || Rc=$?
        if (( Rc != 0 )); then
            if (( Rc == 124 )); then
                Warn "The disc stopped responding (no progress for $StallMinutes minutes)."
            else
                Warn "The decrypted copy did not work."
            fi
            Info "Trying the rescue method: the disc is read into an image first, then the copy is made from the image."
            CheckSpace "$DiscDevice" || return 1
            if ImageDisc "$DiscDevice" "$ArchiveTarget"; then ImageDone=1; fi
            if [[ -s $Iso ]]; then
                for Part in BDMV CERTIFICATE; do [[ -d $ArchiveTarget/$Part ]] && mv "$ArchiveTarget/$Part" "$ArchiveTarget/partial-$Part"; done
                Rc=0
                BdCopy "$Iso" "$Db" "$ArchiveLog" || Rc=$?
                if (( Rc == 0 )); then
                    rm -rf "$ArchiveTarget"/partial-BDMV "$ArchiveTarget"/partial-CERTIFICATE
                    (( Choice == 0 && ImageDone )) && rm -f "$Iso" "$ArchiveTarget/disc.map"
                else
                    Warn "The decrypted copy is not possible from the image either."
                    if (( ImageDone )); then
                        Warn "The encrypted image is complete and was kept: $Iso"
                        Rc=0
                    else
                        Warn "The image is incomplete and was kept: $Iso"
                        Rc=1
                    fi
                fi
            fi
        fi
    fi
    if (( Choice == 1 || Choice == 2 )) && (( ! ImageDone )); then
        CheckSpace "$DiscDevice" || return 1
        ImageDisc "$DiscDevice" "$ArchiveTarget" || Rc=1
    fi
    return $Rc
}

ArchiveAudioCd() {
    local Type=$1 Rc=0 Choice Errors TrackRc=0
    MenuStart=0
    MenuHelp=("One exact copy of the whole disc (disc.bin and disc.toc). Best for archiving; it can be burned back or converted later." \
              "One WAV file per track. Ready to listen to or to convert to FLAC or MP3." \
              "Makes both.")
    Menu "Audio CD" \
        "Exact image" \
        "WAV tracks" \
        "Both" || return 1
    Choice=$MenuChoice
    mkdir -p "$ArchiveTarget"
    Header
    WatchTotal=0
    if (( Choice == 0 || Choice == 2 )); then
        EnsureTools cdrdao || return 1
        WatchLabel="Reading the exact image"
        RunWatched "$ArchiveTarget" "$ArchiveLog" FixRun "$DiscDevice" env LC_ALL=C cdrdao read-cd --read-raw \
            --datafile "$ArchiveTarget/disc.bin" --device "$DiscDevice" "$ArchiveTarget/disc.toc" || Rc=$?
        Errors=$(CountErrors "$StepLog")
        if (( Rc != 0 || Errors > 0 )); then
            if (( Rc == 124 )); then Warn "The disc stopped responding (no progress for $StallMinutes minutes)."
            else Warn "The disc has read errors."; fi
            Info "Trying again with careful re-reading of bad spots."
            rm -f "$ArchiveTarget/disc.bin" "$ArchiveTarget/disc.toc"
            Rc=0
            WatchLabel="Reading the exact image (careful)"
            RunWatched "$ArchiveTarget" "$ArchiveLog" FixRun "$DiscDevice" env LC_ALL=C cdrdao read-cd --read-raw --paranoia-mode 3 \
                --datafile "$ArchiveTarget/disc.bin" --device "$DiscDevice" "$ArchiveTarget/disc.toc" || Rc=$?
        fi
    fi
    if (( Choice == 1 || Choice == 2 )); then
        EnsureTools cdparanoia || return 1
        WatchLabel="Reading the tracks"
        RunWatched "$ArchiveTarget/track01.cdda.wav" "$ArchiveLog" FixRun "$DiscDevice" env -C "$ArchiveTarget" LC_ALL=C cdparanoia -B -d "$DiscDevice" || TrackRc=$?
        if (( TrackRc != 0 )); then
            if (( TrackRc == 124 )); then Warn "The disc stopped responding (no progress for $StallMinutes minutes)."
            else Warn "The disc has read errors."; fi
            Info "Trying again in strict mode (up to 30 re-reads per spot)."
            TrackRc=0
            WatchLabel="Reading the tracks (strict)"
            RunWatched "$ArchiveTarget/track01.cdda.wav" "$ArchiveLog" FixRun "$DiscDevice" env -C "$ArchiveTarget" LC_ALL=C cdparanoia -B -z=30 -d "$DiscDevice" || TrackRc=$?
            (( TrackRc == 0 )) || Rc=$TrackRc
        fi
    fi
    if [[ $Type == cd-mixed ]] && AskYesNo "This is a mixed-mode CD. Also save the data session as an image?" no; then
        ImageDisc "$DiscDevice" "$ArchiveTarget/data" || Rc=1
    fi
    return $Rc
}

DescribeDisc() {
    case $1:$2 in
        dvd:dvd-video) echo "DVD-Video" ;;
        dvd:*)         echo "data DVD" ;;
        bd:uhd)        echo "Ultra HD Blu-ray (not supported)" ;;
        bd:bd-aacs)    echo "Blu-ray with AACS protection" ;;
        bd:*)          echo "Blu-ray" ;;
        cd-audio:*)    echo "audio CD" ;;
        cd-mixed:*)    echo "mixed-mode CD (audio and data)" ;;
        cd-data:*)     echo "data CD" ;;
        *)             echo "unknown disc type, treated as a data disc" ;;
    esac
}

# RunArchive <auto|repair>
# RunArchive <auto|repair>
RunArchive() {
    local Mode=$1 Type Content="" Status=0 Started Reason
    EnvScope=archive
    EnsureEnv archive || { Fail "Some required parts are still missing. Use 'Check environment' for details."; Pause; return 1; }
    SelectDrive || return 1
    Header
    Info "Looking at the disc (this can take a few seconds)..."
    if [[ -b $DiscDevice ]]; then
        Type=$(DiscType "$DiscDevice")
        if [[ $Type == dvd || $Type == bd ]]; then Content=$(DiscContent "$DiscDevice"); fi
    else
        Type=dvd; Content=data
        if [[ -d $DiscDevice/VIDEO_TS || ( -f $DiscDevice && ${DiscDevice,,} == *.iso ) ]]; then Content=dvd-video; fi
        if [[ -d $DiscDevice/BDMV ]]; then Type=bd; Content=bd; fi
    fi
    case $Type in
        none)  Fail "There is no disc in $DiscDevice."; Pause; return 1 ;;
        blank) Fail "The disc in $DiscDevice is blank."; Pause; return 1 ;;
    esac
    Info "Detected: $(DescribeDisc "$Type" "$Content")"
    AskDiscName "$DiscDevice" || return 1
    AskArchiveFolder || return 1
    ArchiveLog="$ArchiveDir/$DiscName.log"
    {
        printf 'Archive of %s (%s), mode %s, %s\n' "$DiscDevice" "$(DescribeDisc "$Type" "$Content")" "$Mode" "$(date '+%F %T')"
        printf 'Target: %s\n' "$ArchiveTarget"
    } > "$ArchiveLog"
    [[ $DiskFixLoaded == true ]] && { EnsureFix || true; }
    Header
    Started=$SECONDS
    case $Type:$Content in
        dvd:dvd-video)
            if [[ $Mode == repair ]]; then ArchiveDvdFromImage || Status=$?; else ArchiveDvdPlain || Status=$?; fi ;;
        bd:*)
            ArchiveBluray "$Content" "$Mode" || Status=$? ;;
        cd-audio:*|cd-mixed:*)
            ArchiveAudioCd "$Type" || Status=$? ;;
        *)
            if CheckSpace "$DiscDevice"; then ImageDisc "$DiscDevice" "$ArchiveTarget" || Status=$?; else Status=1; fi ;;
    esac
    # a drive that only root can read leaves files that belong to root
    if [[ -d $ArchiveTarget && -n $(find "$ArchiveTarget" ! -user "$(id -un)" -print -quit 2>/dev/null) ]]; then
        "${SudoCmd[@]}" chown -R "$(id -un):" "$ArchiveTarget" 2>/dev/null
    fi
    Header
    if (( Status != 0 )); then
        Reason=$(LastError "$ArchiveLog")
        Bad "The copy did not finish.${Reason:+ ($Reason)}"
        printf '     Details: %s\n' "$ArchiveLog"
        Pause; return 1
    fi
    Good "Archive finished: $ArchiveTarget"
    printf '     %s, %s\n     Log: %s\n' "$(FmtSize "$(PathSize "$ArchiveTarget")")" "$(FmtTime $(( SECONDS - Started )))" "$ArchiveLog"
    if [[ -d $ArchiveTarget/VIDEO_TS ]]; then SetConfig LastInput "$ArchiveTarget"; fi
    if [[ -b $DiscDevice ]] && AskYesNo "Eject the disc?"; then eject "$DiscDevice" 2>/dev/null; fi
    if [[ -d $ArchiveTarget/VIDEO_TS ]] && AskYesNo "Restore this archive now? (the path is prefilled)" no; then
        RunRestore
    fi
}

ArchiveMenu() {
    while true; do
        MenuStart=0
        MenuHelp=("Copies the disc as it is: video DVDs, Blu-rays, audio CDs and data discs. The disc type is detected automatically. If the disc turns out to have read errors, the rescue method is tried automatically." \
                  "Reads the whole disc into an image first and retries unreadable spots several times, then builds the copy from the image. Much slower. Use it for scratched discs, or when the normal copy stops or reports errors.")
        Menu "Archive - copy a disc to your computer" \
            "Archive       - copy the disc" \
            "Rescue copy   - for scratched or hanging discs" || return 0
        case $MenuChoice in
            0) RunArchive auto ;;
            1) RunArchive repair ;;
        esac
    done
}

# ------------------------------------------------------------
# Restore
# ------------------------------------------------------------

# TitleSeconds <title number>  -> length of the title in seconds (from the title list of the disc)
TitleSeconds() {
    local I
    for I in "${!TitleIxList[@]}"; do
        if [[ ${TitleIxList[$I]} == "$1" && ${TitleLabelList[$I]} =~ ([0-9]+):([0-9]{2}) ]]; then
            echo $(( 10#${BASH_REMATCH[1]} * 60 + 10#${BASH_REMATCH[2]} ))
            return
        fi
    done
    echo 0
}

# ReadProgress <ffmpeg progress file> <total seconds>
# Fills ProgPct, ProgFps, ProgSpeed, ProgEta (seconds left) and ProgSec (seconds done).
ReadProgress() {
    read -r ProgPct ProgFps ProgSpeed ProgEta ProgSec < <(tail -n 14 "$1" 2>/dev/null | awk -F= -v D="$2" '
        /^out_time_us=/ { t = $2 + 0 }
        /^fps=/         { f = $2 + 0 }
        /^speed=/       { s = $2 + 0 }
        END { t /= 1000000; p = (D > 0) ? t * 100 / D : 0; if (p > 100) p = 100
              e = (s > 0 && D > t) ? (D - t) / s : 0
              printf "%d %.1f %.2f %d %.1f\n", p, f, s, e, t }')
    ProgPct=${ProgPct:-0}; ProgFps=${ProgFps:-0}; ProgSpeed=${ProgSpeed:-0}; ProgEta=${ProgEta:-0}; ProgSec=${ProgSec:-0}
}

# RunStep <label> <ffmpeg progress file or -> <total seconds or 0> <command...>
# Runs the command in the background with all its output going to RestoreLog, and shows one line:
# a bar when the progress file and the total are known, otherwise a spinner with the elapsed time
# (and the size of StepSizePath, if set).
RunStep() {
    local Label=$1 Prog=$2 Total=$3 Rc Start=$SECONDS Tick=0 Cols Wide Line Extra
    shift 3
    printf '\n--- %s: %s\n' "$(date '+%F %T')" "$Label" >> "$RestoreLog"
    "$@" >> "$RestoreLog" 2>&1 </dev/null &
    BgPid=$!
    TtyQuiet
    while kill -0 "$BgPid" 2>/dev/null; do
        Tick=$(( Tick + 1 )); Cols=$(TermCols); Extra=""
        if [[ $Prog != - ]] && (( Total > 0 )); then
            ReadProgress "$Prog" "$Total"
            Wide=$(( Cols - ${#Label} - 34 )); (( Wide > 30 )) && Wide=30; (( Wide < 8 )) && Wide=8
            printf -v Line '  %s  [%s] %3d%%' "$Label" "$(Bar "$ProgPct" "$Wide")" "$ProgPct"
            (( ProgEta > 0 )) && Line+="   $(FmtTime "$ProgEta") left"
        else
            [[ -n $StepSizePath ]] && Extra="  $(FmtSize "$(PathSize "$StepSizePath")")"
            printf -v Line '  %s %s%s  %s' "${Spin[Tick % ${#Spin[@]}]}" "$Label" "$Extra" "$(FmtTime $(( SECONDS - Start )))"
        fi
        printf '\r\e[K%s' "${Line:0:Cols-1}"
        sleep 0.5
    done
    wait "$BgPid"; Rc=$?
    BgPid=""
    printf '\r\e[K'; TtyBack
    return $Rc
}

# Read one title losslessly (chapters, audio tracks and subtitles are kept)
ExtractTitle() {
    local Src=$1 Ix=$2 Dst=$3 Meta="$WorkDir/chapters_$2.txt" Raw="$WorkDir/raw_$2.vob" Prog="$WorkDir/extract_$2.prog" Scheme Len Label
    Len=$(TitleSeconds "$Ix"); Label="Title $Ix: reading from the disc"
    "$PyBin" "$HelperFile" chapters "$WorkDir/titles.json" "$Ix" "$Meta" 2>>"$RestoreLog"
    if [[ $HaveDvdvideo == true ]]; then
        : > "$Prog"
        if RunStep "$Label" "$Prog" "$Len" ffmpeg -nostdin -hide_banner -v error -nostats -progress "$Prog" -stats_period 1 -y \
               -f dvdvideo -title "$Ix" -i "$Src" -f ffmetadata -i "$Meta" \
               -map 0:v:0 -map '0:a?' -map '0:s?' -map_chapters 1 -c copy "$Dst" && [[ -s $Dst ]]; then
            return 0
        fi
        printf 'ffmpeg could not read title %s, trying the other reader\n' "$Ix" >> "$RestoreLog"
    fi
    if HasCmd mpv; then
        rm -f "$Raw"
        for Scheme in dvd dvdnav; do
            StepSizePath=$Raw
            RunStep "$Label" - 0 mpv --no-config --msg-level=all=v --no-input-terminal --dvd-device="$Src" "$Scheme://$Ix" --stream-dump="$Raw"
            StepSizePath=""
            [[ -s $Raw ]] && break
        done
        [[ -s $Raw ]] || return 1
        : > "$Prog"
        RunStep "Title $Ix: packing" "$Prog" "$Len" ffmpeg -nostdin -hide_banner -v error -nostats -progress "$Prog" -stats_period 1 -y \
            -fflags +genpts -probesize 200M -analyzeduration 200M -i "$Raw" -f ffmetadata -i "$Meta" \
            -map 0:v:0 -map '0:a?' -map '0:s?' -map_chapters 1 -c copy "$Dst"
        rm -f "$Raw"
        [[ -s $Dst ]]
        return
    fi
    printf 'Cannot read the titles: ffmpeg 7.1+ with libdvdnav or mpv is needed.\n' >> "$RestoreLog"
    return 1
}

# WriteJob <source> <job file> [plain]  -> settings of the current title as JSON for VapourSynth.
# "plain" switches every cleaning filter off (used for the "before" preview).
WriteJob() {
    local Src=$1 Dst=$2 Plain=${3:-} Strength=0 Chroma=0 Spot=0 Matrix="470bg" Amount=0 Rain=$Rainbow
    local Model="" Interp=0
    case $Denoise in light) Strength=70 ;; normal) Strength=130 ;; strong) Strength=220 ;; esac
    [[ $Denoise != off ]] && (( DenoiseValue > 0 )) && Strength=$DenoiseValue
    Chroma=$(( Strength * ChromaPercent / 100 ))
    [[ $Spots == on ]] && Spot=$SpotsValue
    [[ $Sharpen != off ]] && Amount=$Sharpen
    (( SrcHeight != 576 )) && Matrix="170m"
    if [[ $Plain == plain ]]; then Strength=0; Chroma=0; Spot=0; Amount=0; Rain="off"; fi
    if [[ $AiTools == true && $Plain != plain ]]; then
        [[ -f $AiModel ]] && Model=$AiModel
        Interp=$AiInterpolate
    fi
    cat > "$Dst" <<JOBEOF
{"src": "$Src", "tff": $Tff, "field_mode": "$FieldMode", "double_rate": $DoubleRate,
 "crop": [$CropLeft, $CropRight, $CropTop, $CropBottom], "spots": $Spot, "denoise": $Strength,
 "denoise_chroma": $Chroma, "rainbow": "$Rain", "dar": $Dar,
 "ai_model": "$Model", "ai_provider": "$AiProvider", "ai_tile": $AiTile, "ai_interpolate": $Interp,
 "upscale": $Upscale, "resizer": "$Resizer", "sharpen": $Amount, "matrix": "$Matrix",
 "out": [$OutWidth, $OutHeight]}
JOBEOF
}

# OutputFps  -> frame rate of the restored video (for frame number calculations)
OutputFps() {
    local Rate=$Fps
    [[ $FieldMode == bob && $DoubleRate == true ]] && Rate=$(awk -v F="$Fps" 'BEGIN { print F * 2 }')
    [[ $AiTools == true && $AiInterpolate != 0 ]] && Rate=$(awk -v F="$Rate" -v I="$AiInterpolate" 'BEGIN { print F * I }')
    echo "$Rate"
}

# Run the AI audio tool on every mono or stereo track. Fills AiAudioFiles (track number -> file).
# One track through the AI audio tool: AiAudioOne <source> <track> <wav in> <output folder>
AiAudioOne() {
    ffmpeg -nostdin -v error -y -i "$1" -map "0:a:$2" -ar 48000 -c:a pcm_s16le "$3" || return 1
    case $AiAudio in
        denoise)  "$AudioAiEnv/bin/deepFilter" "$3" -o "$4" ;;
        superres) "$AudioAiEnv/bin/python3" -m audiosr -i "$3" -s "$4" --device auto ;;
    esac
}

# Run the AI audio tool on every mono or stereo track. Fills AiAudioFiles (track number -> file).
AiAudioProcess() {
    local Src=$1 K Channels In OutDir Result
    AiAudioFiles=()
    for (( K = 0; K < AudioCount; K++ )); do
        Channels=$(ffprobe -v error -select_streams "a:$K" -show_entries stream=channels -of csv=p=0 "$Src" 2>>"$RestoreLog")
        if (( ${Channels:-2} > 2 )); then
            printf 'Audio track %s: surround is left untouched (the AI tools handle mono and stereo)\n' "$(( K + 1 ))" >> "$RestoreLog"
            continue
        fi
        In="$WorkDir/ai_in_$K.wav"; OutDir="$WorkDir/ai_out_$K"
        mkdir -p "$OutDir"
        RunStep "Audio track $(( K + 1 )): AI processing (can take long)" - 0 AiAudioOne "$Src" "$K" "$In" "$OutDir"
        Result=$(find "$OutDir" -name '*.wav' -type f | head -1)
        if [[ -n $Result ]]; then AiAudioFiles[K]=$Result; else printf 'Audio track %s: AI processing failed, the original is kept\n' "$(( K + 1 ))" >> "$RestoreLog"; fi
    done
}

# AudioAnalyse <source> <output file>  -> one filter chain (or COPY) per audio track
AudioAnalyse() {
    "$PyBin" "$HelperFile" audio "$1" --rumble "$RumbleHz" --nr-medium "$NoiseMedium" --nr-strong "$NoiseStrong" > "$2"
}

# The live view. While a title is encoded, the encoder also writes one small picture of the restored
# video every LiveStep seconds of video time. Every LiveInterval seconds the newest finished one is put
# next to the original picture from the same moment and drawn in the terminal with chafa.

# LiveShot  -> builds LiveDir/side.png (original left, restored right), prints the video time; 1 = nothing yet
LiveShot() {
    local Files=() After N T Old Cw Ch
    mapfile -t Files < <(ls -1 "$LiveDir"/after_*.png 2>/dev/null | sort)
    (( ${#Files[@]} >= 2 )) || return 1
    After=${Files[-2]}                              # the newest file may still be written
    N=${After##*after_}; N=$(( 10#${N%.png} ))
    T=$(( (N - 1) * LiveStep ))
    for Old in "${Files[@]:0:${#Files[@]}-2}"; do rm -f "$Old"; done
    Cw=$(( SrcWidth - CropLeft - CropRight )); Ch=$(( SrcHeight - CropTop - CropBottom ))
    ffmpeg -nostdin -v error -y -ss "$T" -i "$LiveSrc" -an -sn -frames:v 1 \
        -vf "crop=$Cw:$Ch:$CropLeft:$CropTop,scale=$LiveW:$LiveH:flags=bicubic:in_color_matrix=bt601,format=rgb24" \
        "$LiveDir/before.png" 2>>"$RestoreLog" || return 1
    ffmpeg -nostdin -v error -y -i "$LiveDir/before.png" -i "$After" \
        -filter_complex "[0]pad=iw+8:ih:0:0:color=black[a];[a][1]hstack" "$LiveDir/side.png" 2>>"$RestoreLog" || return 1
    echo "$T"
}

# MonitorEncode <title> <position> <count> <disc name>
# Draws the live screen while the background job (BgPid) runs.
MonitorEncode() {
    local Ix=$1 Pos=$2 Count=$3 Name=$4 Cols Rows ImgRow=7 ImgRows=0 ProgRow Started=$SECONDS Last=-1000 Wide Line Tz Shot Left Fps Speed
    Cols=$(TermCols); Rows=$(TermRows)
    if [[ $LiveOn == true ]]; then
        ImgRows=$(( Rows - 14 )); (( ImgRows > 24 )) && ImgRows=24
        if (( ImgRows < 6 )); then LiveOn=false; ImgRows=0; fi
    fi
    ProgRow=$ImgRow
    (( ImgRows > 0 )) && ProgRow=$(( ImgRow + ImgRows + 2 ))
    Tz="original size"; [[ $Upscale == true ]] && Tz="${OutWidth}x${OutHeight}"
    TtyQuiet
    Header
    printf 'Restoring: %s\n' "${Name:0:Cols-12}"
    printf 'Title %s (%s of %s)   fields: %s   size: %s\n' "$Ix" "$Pos" "$Count" "$FieldMode" "$Tz"
    if (( ImgRows > 0 )); then
        printf '\e[%d;1H%s  The preview appears in a few seconds...%s' "$ImgRow" "$Dim" "$Reset"
    fi
    while kill -0 "$BgPid" 2>/dev/null; do
        ReadProgress "$LiveProg" "$LiveTotal"
        if [[ $LiveOn == true ]] && (( SECONDS - Last >= LiveInterval )); then
            Last=$SECONDS
            if Shot=$(LiveShot); then
                printf '\e[%d;1H\e[J' "$ImgRow"
                chafa --size="${Cols}x${ImgRows}" "$LiveDir/side.png" 2>/dev/null
                printf '\e[%d;1H%s  Left: original   Right: restored   (picture at %s)%s' "$(( ImgRow + ImgRows ))" "$Dim" "$(FmtTime "$Shot")" "$Reset"
            fi
        fi
        Wide=$(( Cols - 12 )); (( Wide > 50 )) && Wide=50; (( Wide < 10 )) && Wide=10
        if [[ $ProgSpeed != 0.00 ]]; then
            Fps="$ProgFps fps"; Speed="${ProgSpeed}x"
            Left="about $(FmtTime "$ProgEta") left"
        else
            Fps="starting..."; Speed=""; Left=""
        fi
        printf -v Line '  [%s] %3d%%' "$(Bar "$ProgPct" "$Wide")" "$ProgPct"
        printf '\e[%d;1H\e[K%s' "$ProgRow" "${Line:0:Cols-1}"
        printf -v Line '  %s   %s   elapsed %s   %s' "$Fps" "$Speed" "$(FmtTime $(( SECONDS - Started )))" "$Left"
        printf '\e[%d;1H\e[K%s' "$(( ProgRow + 1 ))" "${Line:0:Cols-1}"
        printf '\e[%d;1H\e[K%s  Ctrl+C stops the job. Details: %s%s' "$(( ProgRow + 3 ))" "$Dim" "${RestoreLog##*/}" "$Reset"
        sleep 1
    done
    TtyBack
}

# EncodePipeline: VapourSynth -> ffmpeg. Uses the variables of EncodeEpisode (it is started from there).
EncodePipeline() {
    "$PyBin" "$Vpy" 2>>"$RestoreLog" |
        ffmpeg -nostdin -hide_banner -v error -nostats -progress "$Prog" -stats_period 1 -y "${OffsetArgs[@]}" \
            -f yuv4mpegpipe -i - -i "$Src" "${AiInputs[@]}" \
            -map 0:v:0 "${MapArgs[@]}" "${VideoArgs[@]}" "${FilterArgs[@]}" "${ColorArgs[@]}" "${ExtraArgs[@]}" "$Part" \
            "${LiveArgs[@]}" 2>>"$RestoreLog"
}

# EncodeEpisode <title> <source> <result file> <position> <count> <disc name>
EncodeEpisode() {
    local Ix=$1 Src=$2 Final=$3 Pos=${4:-1} Count=${5:-1} Name=${6:-} Vpy="$WorkDir/T$1.vpy" Job="$WorkDir/T$1.json"
    local VideoArgs=() FilterArgs=() OffsetArgs=() ColorArgs=() MapArgs=() ExtraArgs=() LiveArgs=()
    local AudioMaps=() AudioCodecs=() AiInputs=() J=0 InIdx=2 Chains=()
    local K Order Tz Part Prog="$WorkDir/encode_$1.prog" Rc=0 LiveMatrix OutDur
    local RumbleFilter=""
    Part="${Final%.*}.part.${Final##*.}"
    EncodeNote=""
    WriteJob "$Src" "$Job"
    "$PyBin" "$HelperFile" vpy "$Job" "$Vpy" 2>>"$RestoreLog" || return 1

    case $Codec in
        x265) VideoArgs=(-c:v libx265 -preset "$Preset" -crf "$Crf" -pix_fmt yuv420p10le
                         -x265-params "aq-mode=3:deblock=-1,-1" -tag:v hvc1) ;;
        x264) VideoArgs=(-c:v libx264 -preset "$Preset" -crf "$Crf" -tune animation -pix_fmt yuv420p10le) ;;
    esac
    if [[ $Upscale == true ]]; then
        ColorArgs=(-colorspace bt709 -color_primaries bt709 -color_trc bt709)
        FilterArgs=(-vf "setsar=1")
    else
        if (( SrcHeight == 576 )); then
            ColorArgs=(-colorspace bt470bg -color_primaries bt470bg -color_trc gamma28)
        else
            ColorArgs=(-colorspace smpte170m -color_primaries smpte170m -color_trc smpte170m)
        fi
        FilterArgs=(-vf "setsar=$SarSrc")
    fi
    [[ $ColorTags == off ]] && ColorArgs=()
    (( RumbleHz > 0 )) && RumbleFilter="highpass=f=$RumbleHz,"
    AiAudioFiles=(); AiInputs=()
    if (( AudioCount > 0 )); then
        if [[ $AiTools == true && $AiAudio != off ]]; then AiAudioProcess "$Src"; fi
        if [[ $AudioMode == auto ]]; then
            RunStep "Title $Ix: measuring the audio" - 0 AudioAnalyse "$Src" "$WorkDir/audio_$Ix.chains" ||
                printf 'The audio analysis failed, the tracks are copied\n' >> "$RestoreLog"
            mapfile -t Chains < "$WorkDir/audio_$Ix.chains" 2>/dev/null
        fi
        for (( K = 0; K < AudioCount; K++ )); do
            if [[ -n ${AiAudioFiles[$K]:-} ]]; then
                AiInputs+=(-i "${AiAudioFiles[$K]}")
                AudioMaps+=(-map "$InIdx:a:0")
                InIdx=$(( InIdx + 1 ))
                AudioCodecs+=("-c:a:$J" flac "-compression_level:a:$J" 8 "-sample_fmt:a:$J" s32)
            else
                AudioMaps+=(-map "1:a:$K")
                case $AudioMode in
                    copy)     AudioCodecs+=("-c:a:$J" copy) ;;
                    clean)    AudioCodecs+=("-c:a:$J" flac "-compression_level:a:$J" 8 "-sample_fmt:a:$J" s32
                                            "-filter:a:$J" "${RumbleFilter}afftdn=nr=6:nf=-45") ;;
                    auto)
                        if [[ ${Chains[$K]:-COPY} == COPY ]]; then
                            AudioCodecs+=("-c:a:$J" copy)
                        else
                            AudioCodecs+=("-c:a:$J" flac "-compression_level:a:$J" 8 "-sample_fmt:a:$J" s32 "-filter:a:$J" "${Chains[$K]}")
                        fi ;;
                esac
            fi
            J=$(( J + 1 ))
        done
    fi
    [[ $VideoOffset != "0.0000" ]] && OffsetArgs=(-itsoffset "$VideoOffset")
    if [[ $Container == mp4 ]]; then
        MapArgs=("${AudioMaps[@]}" -sn -map_chapters 1 "${AudioCodecs[@]}")
        ExtraArgs=(-movflags +faststart -strict -2)
    else
        MapArgs=("${AudioMaps[@]}" -map '1:s?' -map_chapters 1 "${AudioCodecs[@]}" -c:s copy)
    fi
    Order="BFF"; [[ $Tff == true ]] && Order="TFF"
    Tz="original size"; [[ $Upscale == true ]] && Tz="${OutWidth}x${OutHeight}"
    printf 'Title %s: fields=%s (%s), aspect=%s, crop L%s R%s T%s B%s, target %s\n' "$Ix" "$FieldMode" "$Order" "$Dar" \
        "$CropLeft" "$CropRight" "$CropTop" "$CropBottom" "$Tz" >> "$RestoreLog"

    # live view: a second, small output of the same encoder (needs a terminal and chafa).
    # "select" takes the exact frame every LiveStep seconds (the fps filter would pick a frame about a second late)
    LiveOn=false
    if (( LiveInterval > 0 )) && [[ -t 1 ]] && HasCmd chafa; then
        LiveOn=true
        LiveDir="$WorkDir/live_$Ix"; rm -rf "$LiveDir"; mkdir -p "$LiveDir"
        LiveH=$(awk -v W="$LiveW" -v D="$Dar" 'BEGIN { h = int(W / D / 2 + 0.5) * 2; if (h < 2) h = 2; print h }')
        LiveMatrix=bt601; [[ $Upscale == true ]] && LiveMatrix=bt709
        LiveArgs=(-map 0:v:0 -an -sn -vf "select='isnan(prev_selected_t)+gte(t-prev_selected_t,$LiveStep)',scale=$LiveW:$LiveH:flags=bicubic:in_color_matrix=$LiveMatrix,format=rgb24"
                  -fps_mode passthrough -c:v png -f image2 "$LiveDir/after_%06d.png")
    fi
    LiveSrc=$Src; LiveProg=$Prog; LiveTotal=$Duration
    : > "$Prog"
    rm -f "$Part"
    Defer "rm -f $(printf '%q' "$Part")"

    EncodePipeline &
    BgPid=$!
    if [[ -t 1 ]]; then MonitorEncode "$Ix" "$Pos" "$Count" "$Name"; fi
    wait "$BgPid"; Rc=$?
    BgPid=""
    rm -rf "$LiveDir"
    if (( Rc != 0 )) || [[ ! -s $Part ]]; then
        rm -f "$Part"
        printf 'Encoding of title %s failed (exit code %s)\n' "$Ix" "$Rc" >> "$RestoreLog"
        return 1
    fi
    mv -f "$Part" "$Final"
    OutDur=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$Final" 2>/dev/null)
    if awk -v A="$Duration" -v B="${OutDur:-0}" 'BEGIN { D = A - B; if (D < 0) D = -D; exit !(D > 1.5) }'; then
        EncodeNote="length differs: source $(FmtTime "$Duration"), result $(FmtTime "${OutDur:-0}")"
        printf 'Title %s: %s\n' "$Ix" "$EncodeNote" >> "$RestoreLog"
    fi
    return 0
}

# ProbeTitle <mkv> <title> <meta file>  (uses CropFlag of PrepareTitles)
ProbeTitle() {
    "$PyBin" "$HelperFile" probe "$1" --json "$WorkDir/titles.json" --ix "$2" --deint "$Deint" \
        --height "$Height" "${CropFlag[@]}" > "$3"
}

# Probe (and extract) every selected title. Probing is repeated when a setting that
# influences it has changed.
PrepareTitles() {
    local Src=$1 Ix Mkv Key CropFlag=() Ready=() Shown=0
    Key="$Deint|$KeepBorders|$Height"
    [[ $KeepBorders == true ]] && CropFlag=(--no-crop)
    for Ix in "${SelectedTitles[@]}"; do
        Mkv="$WorkDir/T$Ix.src.mkv"
        if [[ ! -s $Mkv ]] || [[ $Key != "$ProbeKey" || ! -s $WorkDir/T$Ix.meta ]]; then
            if (( ! Shown )); then Header; printf 'Preparing the titles of %s\n\n' "$DiscShown"; Shown=1; fi
        fi
        if [[ ! -s $Mkv ]]; then
            if ! ExtractTitle "$Src" "$Ix" "$Mkv"; then
                Bad "Title $Ix could not be read and is skipped."
                rm -f "$Mkv"; FailedTitles+=("$Ix"); continue
            fi
        fi
        if [[ $Key != "$ProbeKey" || ! -s $WorkDir/T$Ix.meta ]]; then
            if ! RunStep "Title $Ix: analysing fields, borders and aspect ratio" - 0 ProbeTitle "$Mkv" "$Ix" "$WorkDir/T$Ix.meta"; then
                Bad "Title $Ix could not be analysed and is skipped."
                rm -f "$WorkDir/T$Ix.meta"; FailedTitles+=("$Ix"); continue
            fi
        fi
        (( Shown )) && Good "Title $Ix ready"
        Ready+=("$Ix")
    done
    SelectedTitles=("${Ready[@]}")
    ProbeKey=$Key
    if (( ${#SelectedTitles[@]} == 0 )); then Fail "No title could be read. Details: $RestoreLog"; return 1; fi
}

# Render one frame of a job (VapourSynth under Python) with ffmpeg: RenderFrame <job> <frame> <png>
# Render one frame of a job (VapourSynth under Python) with ffmpeg: RenderFrame <job> <frame> <png>
RenderFrame() {
    local Vpy="${1%.json}.vpy"
    "$PyBin" "$HelperFile" vpy "$1" "$Vpy" 2>>"$RestoreLog"
    env ARCHIVE_START="$2" ARCHIVE_END="$2" "$PyBin" "$Vpy" 2>>"$RestoreLog" |
        ffmpeg -nostdin -v error -y -f yuv4mpegpipe -i - -frames:v 1 "$3" 2>>"$RestoreLog"
}

# Preview frames of every selected title: one frame every PreviewInterval seconds,
# before (fields and scaling only) next to after (all filters)
# Preview frames of every selected title: one frame every PreviewInterval seconds,
# before (fields and scaling only) next to after (all filters)
MakePreview() {
    local Dest=$1 Dir="$1/Preview" Ix Rate Times T K N Base Done Total=0 Seen
    EnsureTools chafa || { Warn "The preview is shown in the terminal and needs chafa."; Pause; return 1; }
    rm -f "$Dir"/*_compare.png
    mkdir -p "$Dir"
    Header
    printf 'Making preview pictures. This takes a little while.\n\n'
    for Ix in "${SelectedTitles[@]}"; do
        # shellcheck disable=SC1090
        source "$WorkDir/T$Ix.meta"
        Rate=$(OutputFps)
        Times=()
        if awk -v D="$Duration" -v I="$PreviewInterval" 'BEGIN { exit !(D > I * 3) }'; then
            for (( K = 0; K < PreviewMax; K++ )); do
                T=$(( K * PreviewInterval + 10 ))
                awk -v D="$Duration" -v T="$T" 'BEGIN { exit !(T < D - 2) }' || break
                Times+=("$T")
            done
        else
            for K in 25 50 75; do Times+=("$(awk -v D="$Duration" -v P="$K" 'BEGIN { printf "%d", D * P / 100 }')"); done
        fi
        WriteJob "$WorkDir/T$Ix.src.mkv" "$WorkDir/P${Ix}_before.json" plain
        WriteJob "$WorkDir/T$Ix.src.mkv" "$WorkDir/P${Ix}_after.json"
        Done=0
        for T in "${Times[@]}"; do
            Seen=$(( Done + 1 ))
            printf '\r\e[K  Title %s: picture %s of %s...' "$Ix" "$Seen" "${#Times[@]}"
            N=$(awk -v T="$T" -v R="$Rate" 'BEGIN { printf "%d", T * R }')
            Base="$Dir/Title$(printf '%02d' "$Ix")_$(printf '%05d' "$T")s"
            RenderFrame "$WorkDir/P${Ix}_before.json" "$N" "$Base.before.png"
            RenderFrame "$WorkDir/P${Ix}_after.json" "$N" "$Base.after.png"
            if [[ -s $Base.before.png && -s $Base.after.png ]]; then
                ffmpeg -nostdin -v error -y -i "$Base.before.png" -i "$Base.after.png" \
                    -filter_complex "[0]scale=960:-2[a];[1]scale=960:-2[b];[a][b]hstack" "${Base}_compare.png" 2>>"$RestoreLog"
                rm -f "$Base.before.png" "$Base.after.png"
                Done=$(( Done + 1 ))
            fi
        done
        Total=$(( Total + Done ))
    done
    printf '\r\e[K'
    BrowsePreview "$Dir" '*_compare.png' "left: before, right: after"
}

ProcessDisc() {
    local Src=$1 Name Dest Ix Final I Pos Count T0 Size
    FailedTitles=()
    Name=$(SafeName "$Src")
    DiscShown=$Name
    Dest="$OutputDir/$Name"
    WorkDir="$Dest/.work"
    mkdir -p "$WorkDir"
    [[ $KeepTemp == true ]] || Defer "rm -rf $(printf '%q' "$WorkDir")"
    RestoreLog="$Dest/${Name}_restore.log"
    { printf 'Restore of %s, %s\n' "$Src" "$(date '+%F %T')"; SettingsSummary; } > "$RestoreLog"

    Header
    Info "Reading the title list of $Name..."
    if ! ScanDisc "$Src"; then
        Fail "No titles found on this disc."; Pause; return 1
    fi
    InitialFlags=("${TitleSelList[@]}")
    Checklist "Select the titles to process: $Name\n${Dim}  Preselected: everything except play-all titles${Reset}" \
        "${TitleLabelList[@]}" || return 1
    SelectedTitles=()
    for I in "${!TitleIxList[@]}"; do
        (( CheckedFlags[I] )) && SelectedTitles+=("${TitleIxList[$I]}")
    done
    (( ${#SelectedTitles[@]} )) || { Warn "Nothing selected."; Pause; return 1; }

    ProbeKey=""
    while true; do
        PrepareTitles "$Src" || { Pause; return 1; }
        MenuStart=0
        MenuHelp=("Starts the restoration of all selected titles. A progress bar and a live before/after picture are shown while it runs." \
                  "Makes still pictures of the selected titles, original next to restored, so you can judge the settings before the long encode." \
                  "Change the settings, then look at the preview again." \
                  "Do not process this disc.")
        Menu "Disc: $Name  (${#SelectedTitles[@]} title(s) ready)\n\n$(SettingsSummary)" \
            "Encode now" \
            "Preview pictures (original next to restored)" \
            "Change settings" \
            "Skip this disc" || return 0
        case $MenuChoice in
            0) break ;;
            1) MakePreview "$Dest" ;;
            2) CustomizeSettings && SaveSettings ;;
            3) return 0 ;;
        esac
    done

    RestoreSummary+=("$Name")
    for Ix in "${FailedTitles[@]}"; do RestoreSummary+=("  $BadMark Title $Ix: could not be read or analysed"); done
    Count=${#SelectedTitles[@]}; Pos=0
    for Ix in "${SelectedTitles[@]}"; do
        Pos=$(( Pos + 1 ))
        # shellcheck disable=SC1090
        source "$WorkDir/T$Ix.meta"
        Final="$Dest/${Name}_Title$(printf '%02d' "$Ix").$Container"
        if [[ -s $Final && $Overwrite != true ]]; then
            RestoreSummary+=("  - Title $Ix: result already exists, skipped"); continue
        fi
        T0=$SECONDS
        if EncodeEpisode "$Ix" "$WorkDir/T$Ix.src.mkv" "$Final" "$Pos" "$Count" "$Name"; then
            Size=$(stat -c %s "$Final" 2>/dev/null)
            RestoreSummary+=("  $OkMark Title $Ix: $(FmtSize "${Size:-0}") in $(FmtTime $(( SECONDS - T0 )))${EncodeNote:+   ($EncodeNote)}")
        else
            FailedTitles+=("$Ix")
            Size=$(LastError "$RestoreLog")
            RestoreSummary+=("  $BadMark Title $Ix: failed${Size:+ - $Size}")
        fi
    done
    RestoreSummary+=("  Log: $RestoreLog")
    [[ $KeepTemp == true ]] || rm -rf "$WorkDir"
}

RunRestore() {
    local Found Last I Names=() Chosen=() Source

    EnvScope=restore
    EnsureEnv restore || { Fail "Required parts are still missing. Use 'Check environment' for details."; Pause; return 1; }
    HaveDvdvideo=false
    HasDvdvideoDemuxer && HaveDvdvideo=true

    Header
    printf 'Path to the DVD: a folder containing VIDEO_TS, an ISO file, or a folder with several discs.\n'
    printf '%sTab completes paths.%s\n\n' "$Dim" "$Reset"
    Last=$(GetConfig LastInput)
    AskText "Path:" "$Last"
    InputPath=${Answer//\'/}
    InputPath=${InputPath%\"}; InputPath=${InputPath#\"}; InputPath=${InputPath/#\~/$HOME}
    [[ -n $InputPath ]] || return 1
    mapfile -t Found < <(DiscoverDiscs "$InputPath")
    if (( ${#Found[@]} == 0 )); then
        Fail "No DVD (VIDEO_TS folder or ISO) found in: $InputPath"; Pause; return 1
    fi
    SetConfig LastInput "$InputPath"

    DiscPaths=("${Found[@]}")
    if (( ${#Found[@]} > 1 )); then
        for I in "${!Found[@]}"; do Names+=("$(SafeName "${Found[$I]}")"); done
        Checklist "Several discs found. Select the ones to process" "${Names[@]}" || return 1
        for I in "${!Found[@]}"; do (( CheckedFlags[I] )) && Chosen+=("${Found[$I]}"); done
        (( ${#Chosen[@]} )) || { Warn "Nothing selected."; Pause; return 1; }
        DiscPaths=("${Chosen[@]}")
    fi

    Header
    printf 'Where should the restored episodes go?\n\n'
    Last=$(GetConfig OutputDir)
    [[ $Last == /* ]] || Last=""
    AskText "Output folder (a folder per disc is created inside):" "${Last:-$DataDir/Restored}"
    OutputDir=${Answer/#\~/$HOME}
    [[ -n $OutputDir ]] || return 1
    [[ $OutputDir == /* ]] || OutputDir="$PWD/$OutputDir"
    SetConfig OutputDir "$OutputDir"

    MenuStart=0
    local Items=("Use these settings" "Use the recommended settings" "Customize" "Advanced settings"
                 "AI tools: $([[ $AiTools == true ]] && echo on || echo off)  (switch)")
    [[ $AiTools == true ]] && Items+=("AI options")
    MenuHelp=("Continue with the settings shown above." \
              "Reset everything to the recommended values and continue." \
              "Go through the picture, audio and video options one by one. Every option is explained." \
              "Fine-tune single values (noise strength, audio filters, preview, container, ...)." \
              "Switch the optional AI features on or off. They are off by default." \
              "Choose the AI model and AI options.")
    Menu "How should the discs be restored?\n\n$(SettingsSummary)" "${Items[@]}" || return 1
    case $MenuChoice in
        1) SetDefaultSettings ;;
        2) CustomizeSettings || return 1 ;;
        3) AdvancedSettings ;;
        4) ToggleAi ;;
        5) CustomizeAi ;;
    esac
    SaveSettings

    if (( LiveInterval > 0 )) && ! HasCmd chafa && [[ $ChafaAsked != true ]]; then
        ChafaAsked=true
        EnsureTools chafa || true
    fi

    mkdir -p "$OutputDir"
    RestoreSummary=()
    for Source in "${DiscPaths[@]}"; do ProcessDisc "$Source"; done
    Header
    printf 'Restore finished\n\n'
    printf '%s\n' "${RestoreSummary[@]}"
    printf '\n  Results: %s\n' "$OutputDir"
    Pause
}

ToggleAi() {
    if [[ $AiTools == true ]]; then AiTools=false; else AiTools=true; fi
    SaveSettings
}

EditSettings() {
    local Items Help Pos=0
    while true; do
        Items=("Customize" "Advanced settings" "AI tools: $([[ $AiTools == true ]] && echo on || echo off)  (switch)")
        Help=("Go through the picture, audio and video options one by one. Every option is explained."
              "Fine-tune single values (noise strength, audio filters, preview, container, ...)."
              "Switch the optional AI features on or off. They are off by default.")
        [[ $AiTools == true ]] && { Items+=("AI options"); Help+=("Choose the AI model and AI options."); }
        Items+=("Reset everything to the recommended defaults"); Help+=("Back to the values the program recommends.")
        MenuStart=$Pos
        MenuHelp=("${Help[@]}")
        Menu "Saved settings\n\n$(SettingsSummary)" "${Items[@]}" || return 0
        Pos=$MenuChoice
        case ${Items[$MenuChoice]} in
            Customize) CustomizeSettings && SaveSettings ;;
            Advanced*) AdvancedSettings ;;
            "AI tools"*) ToggleAi ;;
            "AI options") CustomizeAi && SaveSettings ;;
            Reset*) SetDefaultSettings; SaveSettings; Info "Defaults restored."; Pause ;;
        esac
    done
}

# ------------------------------------------------------------
# Embedded helper (analysis, planning, VapourSynth script generator)
# ------------------------------------------------------------

WriteHelper() {
    cat > "$HelperFile" <<'ARHELPEREOF'
#!/usr/bin/env python3
# Helper for Archive&Restore: analysis, planning and the VapourSynth script generator
import sys, re, json, shlex, subprocess, argparse
import xml.etree.ElementTree as ET


def Run(Cmd):
    # stdin is closed so ffmpeg never swallows keystrokes that belong to the menus
    return subprocess.run(Cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)


def Out(Key, Value):
    print(f"{Key}={shlex.quote(str(Value))}")


def Frac(Text, Default=None):
    try:
        if Text in (None, "", "N/A", "0:1", "0/0"):
            return Default
        A, B = re.split(r"[:/]", Text)
        A, B = float(A), float(B)
        return A / B if B else Default
    except Exception:
        return Default


# ------------------------------------------------------------ Titles
def ChannelName(Count):
    return {"1": "mono", "2": "stereo", "6": "5.1"}.get(str(Count), f"{Count}ch")


def CmdTitles(Args):
    Raw = open(Args.xml, encoding="utf-8", errors="replace").read()
    Start = Raw.find("<?xml")
    End = Raw.rfind("</lsdvd>")
    if Start < 0 or End < 0:
        sys.exit("lsdvd returned no XML (disc not readable?)")
    # lsdvd writes raw ampersands (for example "P&S")
    Xml = re.sub(r"&(?!amp;|lt;|gt;|quot;|apos;|#)", "&amp;", Raw[Start:End + 8])
    Root = ET.fromstring(Xml)
    Titles = []
    for T in Root.findall("track"):
        G = lambda Name, Default="": (T.findtext(Name) or Default).strip()
        Titles.append(dict(
            ix=int(G("ix", "0")), length=float(G("length", "0") or 0),
            vts=int(G("vts", "0") or 0), fps=float(G("fps", "25") or 25),
            format=G("format"), aspect=G("aspect"),
            width=int(G("width", "0") or 0), height=int(G("height", "0") or 0),
            chapters=[float(C.findtext("length") or 0) for C in T.findall("chapter")],
            audio=[dict(lang=X.findtext("langcode") or "", fmt=X.findtext("format") or "",
                        ch=X.findtext("channels") or "") for X in T.findall("audio")],
            subp=[dict(lang=X.findtext("langcode") or "") for X in T.findall("subp")]))
    Cand = [T for T in Titles if T["length"] >= 1]
    PlayAll = set()
    for T in Cand:                      # a play-all title equals the sum of several shorter titles
        Target = int(round(T["length"]))
        Items = [int(round(O["length"])) for O in Cand if O is not T and 5 <= O["length"] <= 0.9 * T["length"]]
        if len(Items) < 2:
            continue
        Tol = max(3, int(0.03 * Target))
        Reach = bytearray(Target + Tol + 1)
        Reach[0] = 1
        for L in Items:                 # subset sum over whole seconds
            for S in range(Target + Tol, L - 1, -1):
                if Reach[S - L]:
                    Reach[S] = 1
        if any(Reach[S] for S in range(max(1, Target - Tol), Target + Tol + 1)):
            PlayAll.add(T["ix"])
    Selected = [T["ix"] for T in Cand if T["ix"] not in PlayAll]
    json.dump(dict(titles=Titles, selected=Selected, playall=sorted(PlayAll)), open(Args.out, "w"))
    for T in Titles:
        Mark = " (play-all)" if T["ix"] in PlayAll else ""
        Minutes, Seconds = divmod(int(T["length"]), 60)
        Audio = ",".join(f"{X['lang'] or '??'}/{X['fmt']}/{ChannelName(X['ch'])}" for X in T["audio"]) or "-"
        Subs = ",".join(X["lang"] or "??" for X in T["subp"]) or "-"
        Label = (f"Title {T['ix']:>2}  {Minutes:>3}:{Seconds:02d}  {T['format']:>4} {T['aspect']:>4} "
                 f"{T['width']}x{T['height']}  {len(T['chapters']):>2} ch  audio {Audio}  subs {Subs}{Mark}")
        print(f"{T['ix']}\t{1 if T['ix'] in Selected else 0}\t{Label}")


def CmdChapters(Args):
    Data = json.load(open(Args.json))
    T = next(X for X in Data["titles"] if X["ix"] == Args.ix)
    Lines, Pos = [";FFMETADATA1"], 0.0
    for N, Length in enumerate(T["chapters"], 1):
        Lines += ["[CHAPTER]", "TIMEBASE=1/1000", f"START={int(Pos * 1000)}",
                  f"END={int((Pos + Length) * 1000)}", f"title=Chapter {N}"]
        Pos += Length
    open(Args.out, "w").write("\n".join(Lines) + "\n")


# ------------------------------------------------------------ Video analysis
FieldLabels = ["A", "B", "C", "D", "E"]


def Comb(Plane, Threshold=10):
    import numpy as np
    Y = Plane.astype(np.int16)
    D1 = Y[1:-1] - Y[:-2]
    D2 = Y[1:-1] - Y[2:]
    return float(((D1 * D2 > 0) & (np.minimum(abs(D1), abs(D2)) > Threshold)).mean())


def FieldStats(Video, Width, Height, Duration, Fps, Samples=6, NumFrames=150):
    import numpy as np
    Counts = {K: 0 for K in FieldLabels}
    Informative = Matchable = Total = 0
    Span = max(Duration - NumFrames / Fps - 5, 1)
    for S in range(Samples):
        Seek = min(3 + Span * (S + .5) / Samples, max(Duration - 2, 0))
        Raw = Run(["ffmpeg", "-v", "error", "-ss", f"{Seek:.2f}", "-i", Video, "-an", "-sn",
                   "-frames:v", str(NumFrames), "-vf", "format=gray", "-f", "rawvideo", "-"]).stdout
        N = len(Raw) // (Width * Height)
        if N < 3:
            continue
        F = np.frombuffer(Raw[:N * Width * Height], np.uint8).reshape(N, Height, Width)
        for I in range(1, N - 1):
            Total += 1
            Cur = F[I]
            B = Cur.copy(); B[1::2] = F[I - 1][1::2]    # top(i) + bottom(i-1)
            C = Cur.copy(); C[0::2] = F[I + 1][0::2]    # top(i+1) + bottom(i)
            D = Cur.copy(); D[0::2] = F[I - 1][0::2]    # top(i-1) + bottom(i)
            E = Cur.copy(); E[1::2] = F[I + 1][1::2]    # top(i) + bottom(i+1)
            Scores = [Comb(X) for X in (Cur, B, C, D, E)]
            High = max(Scores)
            if High < 0.004:
                continue
            Informative += 1
            Low = min(Scores)
            if Low < 0.3 * High:
                Matchable += 1
                Counts[FieldLabels[Scores.index(Low)]] += 1
    Result = dict(total=Total, informative=Informative, matchable=Matchable, counts=Counts)
    if Informative:
        Result["frac_match"] = Matchable / Informative
    if Matchable:
        Result["frac_A"] = Counts["A"] / Matchable
        Result["shift_tff"] = (Counts["B"] + Counts["C"]) / Matchable
        Result["shift_bff"] = (Counts["D"] + Counts["E"]) / Matchable
    return Result


def Idet(Video, Duration):
    Tff = Bff = Prog = 0
    for K in (0.2, 0.5, 0.8):
        Err = Run(["ffmpeg", "-hide_banner", "-ss", f"{Duration * K:.1f}", "-i", Video, "-an", "-sn",
                   "-frames:v", "300", "-vf", "idet", "-f", "null", "-"]).stderr.decode(errors="replace")
        M = re.findall(r"Multi frame detection: TFF:\s*(\d+) BFF:\s*(\d+) Progressive:\s*(\d+)", Err)
        if M:
            T, B, P = map(int, M[-1])
            Tff += T; Bff += B; Prog += P
    return Tff, Bff, Prog


def AutoCrop(Video, Width, Height, Duration):
    L = T = R = B = None
    Ok = 0
    for K in range(8):
        Seek = Duration * (K + 1) / 9
        Err = Run(["ffmpeg", "-hide_banner", "-ss", f"{Seek:.1f}", "-i", Video, "-an", "-sn", "-frames:v", "40",
                   "-vf", "cropdetect=limit=24:round=2:reset=0", "-f", "null", "-"]).stderr.decode(errors="replace")
        M = re.findall(r"crop=(\d+):(\d+):(\d+):(\d+)", Err)
        if not M:
            continue
        Cw, Ch, X, Y = map(int, M[-1])
        Ok += 1
        Vals = (X, Y, Width - Cw - X, Height - Ch - Y)
        Cur = (L, T, R, B)
        L, T, R, B = [V if C is None else min(C, V) for C, V in zip(Cur, Vals)]   # keep the smallest crop
    if Ok < 4:
        return (0, 0, 0, 0)
    L, T, R, B = [(max(V, 0) // 2) * 2 for V in (L, T, R, B)]
    if (L + R) > 0.2 * Width or (T + B) > 0.3 * Height:
        return (0, 0, 0, 0)             # implausible, ignore
    return (L, R, T, B)


StdRatios = [4 / 3, 16 / 9, 1.85, 2.0, 2.2, 2.35, 2.39, 2.40, 1.0]


def Snap(Ratio):
    for S in StdRatios:
        if abs(Ratio - S) / S < 0.015:
            return S
    return Ratio


def CmdProbe(Args):
    Info = json.loads(Run(["ffprobe", "-v", "error", "-show_streams", "-show_format", "-of", "json", Args.video]).stdout)
    V = next((S for S in Info.get("streams", []) if S["codec_type"] == "video"), None)
    if V is None:
        sys.exit("no video stream found in " + Args.video)
    W, H = int(V["width"]), int(V["height"])
    Duration = float(Info["format"].get("duration") or 0)
    Fps = Frac(V.get("avg_frame_rate"), None) or Frac(V.get("r_frame_rate"), 25.0)
    DarSrc = Frac(V.get("display_aspect_ratio"), None)
    Sar = Frac(V.get("sample_aspect_ratio"), None)
    Aspect = ""
    if Args.json and Args.ix:
        try:
            T = next(X for X in json.load(open(Args.json))["titles"] if X["ix"] == Args.ix)
            Aspect = T["aspect"]
        except Exception:
            pass
    IfoDar = Frac(Aspect, None) if Aspect else None      # the aspect ratio from the disc has priority
    if IfoDar and 1.2 < IfoDar < 2.0:
        DarSrc = IfoDar
        Sar = DarSrc * H / W
    if Sar is None:
        Sar = (DarSrc * H / W) if DarSrc else 1.0
    if DarSrc is None:
        DarSrc = W * Sar / H
    FieldOrder = V.get("field_order", "unknown")
    VStart = float(V.get("start_time") or 0)
    FStart = float(Info["format"].get("start_time") or 0)
    NumAudio = sum(1 for S in Info["streams"] if S["codec_type"] == "audio")
    NumSub = sum(1 for S in Info["streams"] if S["codec_type"] == "subtitle")

    # Field structure
    Mode = Args.deint
    Tff = None
    Stats = {}
    if Mode == "auto":
        Stats = FieldStats(Args.video, W, H, Duration, Fps)
        Fm = Stats.get("frac_match", 0.0)
        Fa = Stats.get("frac_A", 0.0)
        if Stats["informative"] < 40:
            T_, B_, P_ = Idet(Args.video, Duration)
            Mode = "progressive" if P_ > 0.8 * max(T_ + B_ + P_, 1) else "match"
        elif Fm >= 0.9:
            if Fa >= 0.95:
                Mode = "progressive"
            else:
                Mode = "match"
        elif Fm >= 0.5:
            Mode = "match"
        else:
            Mode = "bob"
    # Field order
    if "shift_tff" in Stats and Stats.get("matchable", 0) and (Stats["shift_tff"] + Stats["shift_bff"]) > 0.3:
        Tff = Stats["shift_tff"] >= Stats["shift_bff"]
    if Tff is None and Mode != "progressive":
        T_, B_, P_ = Idet(Args.video, Duration)
        if T_ + B_ > 20:
            Tff = T_ >= B_
    if Tff is None:
        Tff = {"tt": True, "tb": True, "bb": False, "bt": False}.get(FieldOrder, True)

    # Crop, display aspect ratio and target size
    Crop = (0, 0, 0, 0) if Args.no_crop else AutoCrop(Args.video, W, H, Duration)
    L, R, T, B = Crop
    Cw, Ch = W - L - R, H - T - B
    Dar = Snap(Cw * Sar / Ch)
    OutHeight = Args.height
    OutWidth = round(OutHeight * Dar / 2) * 2
    Out("SrcWidth", W); Out("SrcHeight", H); Out("Duration", f"{Duration:.3f}"); Out("Fps", f"{Fps:.5f}")
    Out("SarSrc", f"{Sar:.6f}"); Out("DarSrc", f"{DarSrc:.5f}")
    Out("FieldMode", Mode); Out("Tff", "true" if Tff else "false")
    Out("CropLeft", L); Out("CropRight", R); Out("CropTop", T); Out("CropBottom", B)
    Out("Dar", f"{Dar:.5f}"); Out("OutWidth", OutWidth); Out("OutHeight", OutHeight)
    Out("VideoOffset", f"{VStart - FStart:.4f}"); Out("AudioCount", NumAudio); Out("SubCount", NumSub)


# ------------------------------------------------------------ Audio analysis
def DecodeAudio(Video, Index, Seek, Duration, Channels):
    import numpy as np
    Raw = Run(["ffmpeg", "-v", "error", "-ss", f"{Seek:.1f}", "-t", f"{Duration:.1f}", "-i", Video,
               "-map", f"0:a:{Index}", "-vn", "-sn", "-ac", str(Channels), "-ar", "48000", "-f", "f32le", "-"]).stdout
    N = len(Raw) // (4 * Channels)
    return np.frombuffer(Raw[:N * 4 * Channels], np.float32).reshape(N, Channels)


def EstimateKbps(Video, Index, Duration):
    Lines = Run(["ffprobe", "-v", "error", "-select_streams", f"a:{Index}", "-read_intervals", "%+60",
                 "-show_entries", "packet=size,pts_time", "-of", "csv=p=0", Video]).stdout.decode().split()
    Size = 0
    First = Last = None
    for Line in Lines:
        try:
            Pts, Bytes = Line.split(",")[:2]
            Pts = float(Pts)
            Bytes = int(Bytes)
        except Exception:
            continue
        Size += Bytes
        First = Pts if First is None else First
        Last = Pts
    if First is None or Last is None or Last - First < 5:
        return 0
    return int(Size * 8 / (Last - First) / 1000)


def Spectrum(Signal, Size):
    import numpy as np
    Count = len(Signal) // Size
    Frames = Signal[:Count * Size].reshape(Count, Size) * np.hanning(Size)
    Keep = np.sqrt((Frames ** 2).mean(axis=1)) > 1e-3
    if Keep.sum() < 3:
        Keep[:] = True
    Power = (np.abs(np.fft.rfft(Frames[Keep], axis=1)) ** 2).mean(axis=0)
    return 10 * np.log10(Power + 1e-20), np.fft.rfftfreq(Size, 1 / 48000)


def AnalyzeTrack(Video, Index, Channels, Total):
    import numpy as np
    Chn = 2 if Channels == 2 else 1
    Segments, SegLen = 6, 15.0
    Parts = []
    for S in range(Segments):
        Seek = max(0.0, (Total - SegLen) * (S + .5) / Segments) if Total > 2 * SegLen else 0.0
        Part = DecodeAudio(Video, Index, Seek, min(SegLen, Total), Chn)
        if len(Part):
            Parts.append(Part)
        if Total <= 2 * SegLen:
            break
    if not Parts:
        return None
    X = np.concatenate(Parts)
    Mono = X.mean(axis=1)
    Res = dict(active=False)
    if np.sqrt(np.mean(Mono ** 2)) < 3e-4:
        return Res
    Res["active"] = True
    Ls, F = Spectrum(Mono, 4096)
    Ls = np.convolve(Ls, np.ones(9) / 9, mode="same")
    Ref = float(np.median(Ls[(F >= 500) & (F <= 4000)]))
    Top = float(np.median(Ls[(F >= 21000) & (F <= 23500)]))
    Res["hf_snr"] = Ref - Top
    # Useful bandwidth: loud blocks against quiet blocks (hiss does not count as signal)
    N4 = 4096
    M4 = len(Mono) // N4
    Fr = Mono[:M4 * N4].reshape(M4, N4) * np.hanning(N4)
    R4 = np.sqrt((Fr ** 2).mean(axis=1))
    Ok = R4 > 1e-4
    if Ok.sum() >= 10:
        Lo, Hi = np.percentile(R4[Ok], 20), np.percentile(R4[Ok], 70)
        P = np.abs(np.fft.rfft(Fr, axis=1)) ** 2
        Pl = P[R4 >= Hi].mean(axis=0) + 1e-20
        Pq = P[Ok & (R4 <= Lo)].mean(axis=0) + 1e-20
        PlDb = np.convolve(10 * np.log10(Pl), np.ones(9) / 9, mode="same")
        RefLoud = np.median(PlDb[(F >= 500) & (F <= 4000)])
        Sig = (Pl > 4 * Pq) & (PlDb > RefLoud - 65)
        PqDb = 10 * np.log10(Pq)
        Res["hf_snr"] = float(RefLoud - np.median(PqDb[(F >= 500) & (F <= 4000)]))   # pause level against loud level
    else:
        Sig = Ls > max(Top + 8, Ref - 65)
    Run5 = np.convolve(Sig.astype(int), np.ones(5, int), mode="same") == 5
    Idx = np.where(Run5)[0]
    Res["bw"] = float(F[Idx[-1]]) if len(Idx) else 0.0
    # Noise floor from quiet 50 ms blocks
    N = 2400
    M = len(Mono) // N
    Rms = np.sqrt((Mono[:M * N].reshape(M, N) ** 2).mean(axis=1))
    Db = 20 * np.log10(Rms + 1e-9)
    Db = Db[Db > -90]
    Res["noise_db"] = float(np.percentile(Db, 10)) if len(Db) else -90.0
    # Mains hum
    Lh, Fh = Spectrum(Mono, 16384)
    Hum = []
    for F0 in (50.0, 60.0):
        Center = F0
        Peak = Lh[(Fh >= Center - 1.5) & (Fh <= Center + 1.5)].max()
        Base = np.median(np.concatenate([Lh[(Fh >= Center - 40) & (Fh <= Center - 10)],
                                         Lh[(Fh >= Center + 10) & (Fh <= Center + 40)]]))
        if Peak - Base >= 12:
            Hum.append((F0, Peak - Base))
    Res["hum"] = max(Hum, key=lambda T: T[1])[0] if Hum else 0.0
    # Clipping
    Hit = np.abs(Mono) >= 0.985
    Res["clip_pct"] = float((Hit[1:] & Hit[:-1]).mean() * 100)
    # Dual mono stored as stereo
    Res["dual_mono"] = False
    if Chn == 2:
        Diff = X[:, 0] - X[:, 1]
        Sum = X[:, 0] + X[:, 1]
        Ratio = np.sqrt((Diff ** 2).mean()) / (np.sqrt((Sum ** 2).mean()) + 1e-9)
        Res["dual_mono"] = bool(20 * np.log10(Ratio + 1e-9) < -40)
    return Res


def NoiseClass(NoiseDb, HfSnr):
    SevN = 3 if NoiseDb > -42 else 2 if NoiseDb > -50 else 1 if NoiseDb > -58 else 0
    SevH = 3 if HfSnr < 30 else 2 if HfSnr < 40 else 1 if HfSnr < 50 else 0
    return ["none", "light", "medium", "strong"][min(SevN, SevH)]      # both indicators must agree


def CmdAudio(Args):
    Info = json.loads(Run(["ffprobe", "-v", "error", "-show_streams", "-show_format", "-of", "json", Args.video]).stdout)
    Total = float(Info["format"].get("duration") or 0)
    Tracks = [S for S in Info["streams"] if S["codec_type"] == "audio"]
    for K, S in enumerate(Tracks):
        Channels = int(S.get("channels", 2))
        Lang = (S.get("tags") or {}).get("language", "??")
        Kbps = EstimateKbps(Args.video, K, Total) or (int(S.get("bit_rate") or 0) // 1000)
        Head = (f"  Track {K + 1}: {Lang}, {S.get('codec_name')}, {ChannelName(Channels)}, "
                f"{Kbps or '?'} kbit/s, {int(S.get('sample_rate', 48000)) // 1000} kHz")
        R = AnalyzeTrack(Args.video, K, Channels, Total)
        if R is None or not R["active"]:
            print(Head + "\n    -> silent or not measurable: original is copied", file=sys.stderr)
            print("COPY")
            continue
        Bw = R["bw"]
        if Bw < 2000:                   # measurement unusable (test tone, almost only silence): do not risk anything
            print(Head + "\n    -> measurement not meaningful (hardly any signal): original is copied", file=sys.stderr)
            print("COPY")
            continue
        Noise = NoiseClass(R["noise_db"], R["hf_snr"])
        Quality = "good" if (Bw >= 17000 and Noise == "none") else \
                  ("medium" if (Bw >= 12000 and Noise in ("none", "light")) else "poor")
        Chain, Plan = [], []
        if R["dual_mono"]:
            Chain.append("pan=mono|c0=0.5*c0+0.5*c1")
            Plan.append("dual mono -> mono (same sound, half the size)")
        if R["clip_pct"] > 0.05:
            Chain.append("adeclip")
            Plan.append("repair clipping")
        if R["hum"]:
            for H in (1, 2, 3):
                Chain.append(f"bandreject=f={int(R['hum'] * H)}:width_type=q:w=25")
            Plan.append(f"remove {int(R['hum'])} Hz hum")
        if Args.rumble > 0:
            Chain.append(f"highpass=f={Args.rumble}")
            Plan.append(f"rumble filter {Args.rumble} Hz")
        Nr = {"none": 0, "light": 0, "medium": Args.nr_medium, "strong": Args.nr_strong}[Noise]   # "light" is left alone
        if Nr:
            Nf = int(max(-80, min(-25, R["noise_db"])))
            Chain.append(f"afftdn=nr={Nr}:nf={Nf}:tn=1")
            Plan.append(f"noise filter {Nr} dB")
        print(Head, file=sys.stderr)
        Hum = f"yes, {int(R['hum'])} Hz" if R["hum"] else "no"
        Note = " (left untouched)" if Noise == "light" else ""
        print(f"    measured: bandwidth {Bw / 1000:.1f} kHz | noise {Noise}{Note} ({R['noise_db']:.0f} dBFS) | "
              f"hum {Hum} | clipping {R['clip_pct']:.2f}% | quality: {Quality}", file=sys.stderr)
        if not Chain:
            print("    -> no problems found: the original is copied unchanged", file=sys.stderr)
            print("COPY")
            continue
        Plan.append("lossless FLAC 24 bit (sample rate kept)")
        print("    -> " + ", ".join(Plan), file=sys.stderr)
        print(",".join(Chain))


# ------------------------------------------------------------ VapourSynth script
VpyTemplate = r'''# generated by Archive&Restore
import vapoursynth as vs, json
core = vs.core
Cfg = json.loads(r"""__CFG__""")


def Load(Path):
    Errors = []
    for Source in (lambda: core.bs.VideoSource(Path), lambda: core.lsmas.LWLibavSource(Path),
                   lambda: core.ffms2.Source(Path)):
        try:
            return Source()
        except Exception as E:
            Errors.append(str(E))
    raise RuntimeError("No source filter (bs/lsmas/ffms2) worked: " + " | ".join(Errors))


def Need(Namespace, Hint):
    if not hasattr(core, Namespace):
        raise RuntimeError(f"VapourSynth plugin '{Namespace}' is missing: {Hint}")


def SetFieldBased(Clip, Value):
    return core.std.SetFrameProp(Clip, prop="_FieldBased", intval=Value)


def Qtgmc(Clip, Tff, Double=False):
    # New interface (vsjetpack/vsdeinterlace) with the old havsfunc.QTGMC as fallback
    try:
        from vsdeinterlace import QTempGaussMC
    except ImportError:
        QTempGaussMC = None
    if QTempGaussMC is not None:
        Q = QTempGaussMC()
        if not Double:
            Q = Q.motion_blur(fps_divisor=2)        # 25 instead of 50 frames per second
        return Q.deinterlace(Clip, tff=Tff)
    try:
        import havsfunc as Haf
        return Haf.QTGMC(Clip, Preset="Slower", TFF=Tff, FPSDivisor=1 if Double else 2)
    except Exception as E:
        raise RuntimeError("QTGMC is missing (pip: vsjetpack, vapoursynth-znedi3, vapoursynth-eedi3, "
                           "vapoursynth-zsmooth, vapoursynth-sangnom): " + str(E))


def OnnxLoad(Path, Provider):
    try:
        import onnxruntime as Ort
    except ImportError:
        raise RuntimeError("onnxruntime is missing (pip install onnxruntime, or onnxruntime-gpu for NVIDIA)")
    Available = Ort.get_available_providers()
    if Provider == "cuda":
        Order = ["CUDAExecutionProvider"]
    elif Provider == "rocm":
        Order = ["ROCMExecutionProvider"]
    elif Provider == "cpu":
        Order = []
    else:
        Order = [P for P in ("CUDAExecutionProvider", "ROCMExecutionProvider") if P in Available]
    Order = [P for P in Order if P in Available] + ["CPUExecutionProvider"]
    return Ort.InferenceSession(Path, providers=Order)


def OnnxRun(Session, Array, Tile):
    # Array has the shape 1 x 3 x H x W (float32, 0..1). Large frames are processed in padded tiles.
    import numpy as np
    Name = Session.get_inputs()[0].name
    H, W = Array.shape[2], Array.shape[3]
    if Tile <= 0 or (H <= Tile and W <= Tile):
        return np.clip(Session.run(None, {Name: Array})[0], 0, 1)
    Pad = 16
    Padded = np.pad(Array, ((0, 0), (0, 0), (Pad, Pad), (Pad, Pad)), mode="reflect")
    Out = None
    for Y in range(0, H, Tile):
        for X in range(0, W, Tile):
            Y1, X1 = min(Y + Tile, H), min(X + Tile, W)
            Piece = np.ascontiguousarray(Padded[:, :, Y:Y1 + 2 * Pad, X:X1 + 2 * Pad])
            Res = Session.run(None, {Name: Piece})[0]
            S = Res.shape[2] // Piece.shape[2]
            if Out is None:
                Out = np.zeros((1, 3, H * S, W * S), np.float32)
            Out[:, :, Y * S:Y1 * S, X * S:X1 * S] = Res[:, :, Pad * S:Res.shape[2] - Pad * S, Pad * S:Res.shape[3] - Pad * S]
    return np.clip(Out, 0, 1)


def OnnxScale(Session):
    import numpy as np
    Name = Session.get_inputs()[0].name
    Probe = Session.run(None, {Name: np.zeros((1, 3, 64, 64), np.float32)})[0]
    return Probe.shape[2] // 64


def OnnxApply(Rgb, Session, Scale, Tile):
    import numpy as np, threading
    Lock = threading.Lock()
    Dst = core.std.BlankClip(Rgb, width=Rgb.width * Scale, height=Rgb.height * Scale)

    def Process(n, f):      # VapourSynth passes these two arguments by keyword (n, f)
        Out = f[1].copy()
        Src = np.stack([np.asarray(f[0][P]) for P in range(3)])[None].astype(np.float32)
        with Lock:
            Res = OnnxRun(Session, Src, Tile)
        for P in range(3):
            np.copyto(np.asarray(Out[P]), Res[0, P])
        return Out
    return core.std.ModifyFrame(Dst, [Rgb, Dst], Process)


Clip = Load(Cfg["src"])
Tff, Mode = Cfg["tff"], Cfg["field_mode"]

# 0. Rainbows (cross color): must run right after the source, before any field handling
if Cfg.get("rainbow") == "decross":
    Need("decross", "pip install vapoursynth-decross")
    Clip = core.decross.DeCross(Clip)

# 1. Fields: only touch what is really interlaced or shifted
if Mode == "progressive":
    Clip = SetFieldBased(Clip, 0)
elif Mode == "match":
    Need("tivtc", "pip install vapoursynth-tivtc")
    Clip = SetFieldBased(Clip, 2 if Tff else 1)
    Fallback = None
    if Mode == "match":
        Fallback = Qtgmc(Clip, Tff)
    Kw = dict(order=1 if Tff else 0, mode=1, PP=6)
    if Fallback is not None:
        Kw["clip2"] = Fallback
    Clip = core.tivtc.TFM(Clip, **Kw)
    Clip = SetFieldBased(Clip, 0)
elif Mode == "bob":
    Clip = SetFieldBased(Clip, 2 if Tff else 1)
    Clip = Qtgmc(Clip, Tff, bool(Cfg.get("double_rate")))
    Clip = SetFieldBased(Clip, 0)

# 2. Crop (after deinterlacing, so no field problems)
Left, Right, Top, Bottom = Cfg["crop"]
if Left or Right or Top or Bottom:
    Clip = core.std.Crop(Clip, left=Left, right=Right, top=Top, bottom=Bottom)
Clip = core.resize.Point(Clip, format=vs.YUV420P16)


def MvSuper(Source, Pel=2):
    return core.mv.Super(Source, pel=Pel, sharp=2)


def Vectors(Super, Delta, BlockSize):
    Kw = dict(delta=Delta, blksize=BlockSize, overlap=BlockSize // 2, search=4, truemotion=True)
    return core.mv.Analyse(Super, isb=True, **Kw), core.mv.Analyse(Super, isb=False, **Kw)


# 3. Dropouts and short streaks: motion compensated temporal median
if Cfg["spots"] > 0:
    Need("mv", "pip install vapoursynth-mvtools")
    Super = MvSuper(Clip)
    Back, Forward = Vectors(Super, 1, 8)
    CompBack = core.mv.Compensate(Clip, Super, Back, thsad=Cfg["spots"])
    CompForward = core.mv.Compensate(Clip, Super, Forward, thsad=Cfg["spots"])
    Clip = core.std.Expr([CompBack, Clip, CompForward], "x y min x y max z min max")   # median of three

# 4. Grain and MPEG-2 noise: MDegrain2 with the analysis done on a slightly blurred copy
if Cfg["denoise"] > 0:
    Need("mv", "pip install vapoursynth-mvtools")
    Block = 8 if Clip.width <= 1000 else 16
    Pre = core.std.Convolution(Clip, [1, 2, 1, 2, 4, 2, 1, 2, 1])
    SuperAnalyse = MvSuper(Pre)
    SuperRender = core.mv.Super(Clip, pel=2, sharp=2, levels=1)
    Back1, Forward1 = Vectors(SuperAnalyse, 1, Block)
    Back2, Forward2 = Vectors(SuperAnalyse, 2, Block)
    Strength = Cfg["denoise"]
    Clip = core.mv.Degrain2(Clip, SuperRender, Back1, Forward1, Back2, Forward2,
                            thsad=Strength, thsadc=Cfg["denoise_chroma"], plane=4)

# 5. Upscale: classic kernel (one resize step, color matrix 601 -> 709) or an AI model (ONNX)
AiModel = Cfg.get("ai_model") or ""
if AiModel:
    Session = OnnxLoad(AiModel, Cfg.get("ai_provider", "auto"))
    Scale = OnnxScale(Session)
    Target = (Cfg["out"][0], Cfg["out"][1]) if Cfg["upscale"] else (Clip.width, Clip.height)
    Matrix = "709" if Cfg["upscale"] else Cfg["matrix"]
    if Scale > 1:
        # square pixels first (true aspect ratio), then the model, then down to the target size
        SqHeight = Clip.height
        SqWidth = int(round(SqHeight * Cfg.get("dar", Clip.width / Clip.height) / 2) * 2)
        Rgb = core.resize.Spline36(Clip, width=SqWidth, height=SqHeight, format=vs.RGBS,
                                   matrix_in_s=Cfg["matrix"], range_in_s="limited")
    else:
        Rgb = core.resize.Bicubic(Clip, format=vs.RGBS, matrix_in_s=Cfg["matrix"], range_in_s="limited")
    Rgb = OnnxApply(Rgb, Session, Scale, Cfg.get("ai_tile", 256))
    Clip = core.resize.Spline36(Rgb, width=Target[0], height=Target[1], format=vs.YUV420P16,
                                matrix_s=Matrix, range_s="limited", dither_type="error_diffusion")
    if Cfg["upscale"]:
        Clip = core.std.SetFrameProps(Clip, _Matrix=1, _Transfer=1, _Primaries=1)
elif Cfg["upscale"]:
    Kernels = {"spline36": core.resize.Spline36, "spline64": core.resize.Spline64,
               "lanczos": core.resize.Lanczos, "bicubic": core.resize.Bicubic,
               "nearest": core.resize.Point}
    Clip = Kernels[Cfg["resizer"]](Clip, width=Cfg["out"][0], height=Cfg["out"][1],
                                   matrix_in_s=Cfg["matrix"], matrix_s="709",
                                   range_in_s="limited", range_s="limited", dither_type="error_diffusion")
    Clip = core.std.SetFrameProps(Clip, _Matrix=1, _Transfer=1, _Primaries=1)

# 6. Optional light sharpening (unsharp mask, luma only)
if Cfg["sharpen"] > 0:
    Blur = core.std.Convolution(Clip, [1, 2, 1, 2, 4, 2, 1, 2, 1])
    Clip = core.std.Expr([Clip, Blur], ["x x y - %s * +" % Cfg["sharpen"], ""])

# 7. Optional AI frame interpolation (RIFE through the vsrife package, needs PyTorch)
if Cfg.get("ai_interpolate"):
    try:
        from vsrife import rife
    except ImportError:
        raise RuntimeError("vsrife is missing (pip install vsrife; it downloads PyTorch)")
    Matrix = "709" if Cfg["upscale"] else Cfg["matrix"]
    Rgb = core.resize.Bicubic(Clip, format=vs.RGBS, matrix_in_s=Matrix, range_in_s="limited")
    Rgb = rife(Rgb, model="4.25", factor_num=int(Cfg["ai_interpolate"]))
    Clip = core.resize.Bicubic(Rgb, format=vs.YUV420P16, matrix_s=Matrix, range_s="limited",
                               dither_type="error_diffusion")

Clip = core.resize.Point(Clip, format=vs.YUV420P10, dither_type="error_diffusion")

# Output: Archive&Restore runs this file with the Python of the private environment and pipes the
# frames to ffmpeg. A frame range (test clips, previews) comes through the environment.
import os, sys
if os.environ.get("ARCHIVE_START") is not None:
    Clip = Clip[int(os.environ["ARCHIVE_START"]):int(os.environ["ARCHIVE_END"]) + 1]
Clip.output(sys.stdout.buffer, y4m=True)
'''


def CmdVpy(Args):
    Cfg = json.load(open(Args.cfg))
    open(Args.out, "w").write(VpyTemplate.replace("__CFG__", json.dumps(Cfg)))


if __name__ == "__main__":
    Parser = argparse.ArgumentParser()
    Sub = Parser.add_subparsers(dest="command", required=True)
    P = Sub.add_parser("titles"); P.add_argument("xml")
    P.add_argument("--out", required=True); P.set_defaults(func=CmdTitles)
    P = Sub.add_parser("chapters"); P.add_argument("json"); P.add_argument("ix", type=int); P.add_argument("out")
    P.set_defaults(func=CmdChapters)
    P = Sub.add_parser("probe"); P.add_argument("video"); P.add_argument("--json", default="")
    P.add_argument("--ix", type=int, default=0); P.add_argument("--deint", default="auto")
    P.add_argument("--no-crop", action="store_true"); P.add_argument("--height", type=int, default=1080)
    P.set_defaults(func=CmdProbe)
    P = Sub.add_parser("audio"); P.add_argument("video"); P.add_argument("--rumble", type=int, default=0)
    P.add_argument("--nr-medium", type=int, default=8); P.add_argument("--nr-strong", type=int, default=14)
    P.set_defaults(func=CmdAudio)
    P = Sub.add_parser("vpy"); P.add_argument("cfg"); P.add_argument("out"); P.set_defaults(func=CmdVpy)
    Parsed = Parser.parse_args()
    Parsed.func(Parsed)
ARHELPEREOF
}

# ------------------------------------------------------------
# Entry point
# ------------------------------------------------------------

# When started with sudo, continue as the normal user. Root is only needed for installing
# packages (sudo asks for that when it happens), and files made by root cause trouble later.
DropRoot() {
    if [[ $EUID -eq 0 && -n ${SUDO_USER:-} && $SUDO_USER != root ]]; then
        Info "Started with sudo: continuing as $SUDO_USER. Root is only used for installing packages."
        exec sudo -u "$SUDO_USER" -H bash "$(readlink -f "${BASH_SOURCE[0]}")"
    fi
}

# Files that an earlier run with sudo left behind block the private environment
FixOwnership() {
    local Odd
    [[ $EUID -eq 0 ]] && return 0
    Odd=$(find "$DataDir" -maxdepth 5 ! -user "$(id -un)" -print -quit 2>/dev/null)
    [[ -n $Odd ]] || return 0
    if AskYesNo "Some files in the data folder belong to root (left over from a run with sudo):\n\n  $Odd\n\nFix the ownership now? (needs sudo)"; then
        "${SudoCmd[@]}" chown -R "$(id -un):" "$DataDir" || { Warn "Could not change the ownership."; Pause; }
    fi
}

Main() {
    local Items MainHelp Pos=0
    DropRoot
    ScriptDir=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
    # DiskFix first, so that it does not touch what is registered afterwards
    if [[ -f $ScriptDir/DiskFix.sh ]]; then
        # shellcheck disable=SC1091
        source "$ScriptDir/DiskFix.sh"
        DiskFixLoaded=true
    else
        FixRun() { shift; "$@"; }
    fi
    ResolveDataDir
    TempRoot=$(mktemp -d /tmp/ArchiveAndRestore.XXXXXX)
    HelperFile="$TempRoot/helper.py"
    Defer "rm -rf '$TempRoot'"
    trap Cleanup EXIT
    trap 'exit 130' INT TERM
    WriteHelper
    SetDefaultSettings
    LoadSettings
    FixOwnership
    UseVenv
    while true; do
        Items=("1. Archive   - copy a disc to your computer"
               "2. Restore   - improve archived DVDs"
               "Settings")
        MainHelp=("Copies a DVD, Blu-ray or CD to your computer. The disc type is detected automatically. A rescue mode helps with scratched discs."
                  "Cleans up noise, dropouts, interlacing and rainbow artifacts of an archived DVD and can upscale it to HD. Shows a live before/after picture while it works."
                  "Look at and change the saved settings for Restore.")
        if [[ $DiskFixLoaded == true ]]; then
            Items+=("Disk fix tools")
            MainHelp+=("Tools for reading copy-protected discs on drives where this is blocked (for example drives shared over RiftLink).")
        fi
        Items+=("Check environment" "Quit")
        MainHelp+=("Shows which required programs are installed and offers to install what is missing." "")
        MenuStart=$Pos
        MenuHelp=("${MainHelp[@]}")
        Menu "What do you want to do?" "${Items[@]}" || exit 0
        Pos=$MenuChoice
        case ${Items[$MenuChoice]} in
            1.*)         ArchiveMenu ;;
            2.*)         RunRestore ;;
            Settings)    EditSettings ;;
            "Disk fix"*) DiskFixMenu ;;
            Check*)      ShowEnvironment ;;
            Quit)        exit 0 ;;
        esac
    done
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then Main; fi

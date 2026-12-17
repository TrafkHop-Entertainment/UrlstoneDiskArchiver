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
# Keys (the only ones the program reacts to): W/S or Up/Down move, A/D or Left/Right move sideways,
# Enter, Space or < confirm, Esc or X go back, Q/E switch tabs (before/after in the picture window).
# Pictures are only shown in their own window, never inside the terminal.
#
# Keys (the only ones the program reacts to): W/S or Up/Down move, A/D or Left/Right move sideways,
# Enter, Space or < confirm, Esc or X go back, Q/E switch tabs (before/after in the picture window).
# Pictures are only shown in their own window, never inside the terminal.
#
# Fully interactive. Temporary files are removed on exit.
# Only user settings are kept in the data folder. The private Python environment
# with VapourSynth and its plugins also lives there and stays installed.
#
# Upscaling is done by AI models (ONNX, through onnxruntime): "anime" for drawn material, "real" for
# real footage. A plain Spline36 resize is the fallback for computers without a usable graphics card.
#
# TODO: the audio enhancer was removed on purpose and will be designed again from scratch.
#       Until then the audio of every title is copied unchanged.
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
NeedQtgmc=0
QtgmcReason=""
NeedCss=0
NeedAi=0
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
LiveOn=false; LiveDir=""; LiveProg=""; LiveTotal=0; LiveW=1280; LiveH=960
MenuHelp=()
LabItems=()
ViewerFile=""
ViewerReady=""
BenchKey=""
RepairPasses=1
RepairMix=100
LabMoment=0
AiSlow=0
AiNote=""
AiHint=""
AiDeviceNote=""
BenchLimit=90
DiscFrom=""
DamagedFiles=()
DiscShown=""
EncodeNote=""

DiscName=""
ProbeKey=""

# Settings (remembered in the config file)
Scaler="anime-clean"   # anime-clean, anime, real-smooth, real, classic (Spline36) or none
Repair="strong65"      # strong AI repair of artifacts before the upscaling: off, strong85, strong65, strong45 or strong2
RepairLight="on"       # a light AI repair in front of it (DeJPEG v2): on or off
Height=1080
Denoise="normal"       # off, normal or strong
Spots="on"
Rainbow="decross"      # off or decross
KeepBorders=false
Deint="auto"
DoubleRate=false
Codec="x265"
Crf=18
Preset="slow"
KeepTemp=false
Overwrite=false
# Advanced settings
DenoiseValue=0
ChromaPercent=70
SpotsValue=400
LiveView="on"
LiveAudio="off"
PreviewCount=1
CutBottom="auto"
PreviewClip="off"
PresetUsed=0
KeepPreviews=false
ColorTags="auto"
Container="mkv"
RescueRetries=3
StallMinutes=3
AiProvider="auto"
AiTile=256
# Derived from Scaler (never saved)
Upscale=true
AiModel=""
RepairModel=""
LightModel=""
SettingNames=(Scaler Repair Height Denoise Spots Rainbow KeepBorders Deint DoubleRate Codec Crf Preset KeepTemp Overwrite
              DenoiseValue ChromaPercent SpotsValue LiveView LiveAudio RepairLight PreviewCount PreviewClip CutBottom KeepPreviews ColorTags Container
              RescueRetries StallMinutes AiProvider AiTile)

# Values reported by the probe step for the current title
SrcWidth=0; SrcHeight=0; Duration=0; Fps=25; SarSrc=1
FieldMode="progressive"; Tff=true
CropLeft=0; CropRight=0; CropTop=0; CropBottom=0
Dar=1; OutWidth=0; OutHeight=0; VideoOffset=0

PyPackages=(vapoursynth vapoursynth-bestsource vapoursynth-lsmas vapoursynth-tivtc vapoursynth-mvtools
            vapoursynth-mvutensils vapoursynth-znedi3 vapoursynth-eedi3 vapoursynth-zsmooth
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
# shellcheck disable=SC2034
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
    printf '\n%sPress Enter, Space or < to continue...%s' "$Dim" "$Reset"
    while true; do
        ReadKey
        case $KeyName in Enter|Back) break ;; esac
    done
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
    Scaler="anime-clean"; Repair="strong65"; RepairLight="on"; Height=1080; Denoise="normal"; Spots="on"; Rainbow="decross"; KeepBorders=false
    Deint="auto"; DoubleRate=false; Codec="x265"; Crf=18; Preset="slow"; KeepTemp=false; Overwrite=false
    SetDefaultAdvanced
}

SetDefaultAdvanced() {
    DenoiseValue=0; ChromaPercent=70; SpotsValue=400; LiveView="on"; LiveAudio="off"; PreviewCount=1; PreviewClip="off"; CutBottom="auto"; KeepPreviews=false
    ColorTags="auto"; Container="mkv"; RescueRetries=3; StallMinutes=3; AiProvider="auto"; AiTile=256
}

# Read every remembered setting, keep the built-in default where nothing is saved
LoadSettings() {
    local Name Value
    for Name in "${SettingNames[@]}"; do
        Value=$(GetConfig "$Name")
        [[ -n $Value ]] && printf -v "$Name" '%s' "$Value"
    done
    case $Repair in                                      # older names of the repair levels
        gentle|medium) Repair=strong65 ;; strong|strong100) Repair=strong85 ;; weak) Repair=strong45 ;;
        light) Repair=off; RepairLight=on ;;
    esac
    [[ $Scaler == real-fast ]] && Scaler=classic        # real-fast is gone: classic does the same
    [[ $Denoise == light ]] && Denoise=normal
    ApplyScaler
}

SaveSettings() {
    local Name
    for Name in "${SettingNames[@]}"; do SetConfig "$Name" "${!Name}"; done
}

# ApplyScaler  -> sets Upscale and AiModel from Scaler (and the noise level for real footage)
# ApplyScaler  -> sets Upscale, AiModel and RepairModel from the settings
ApplyScaler() {
    local M="$DataDir/models"
    Upscale=true; AiModel=""; RepairModel=""; LightModel=""; RepairPasses=1; RepairMix=100
    case $Scaler in
        none)        Upscale=false ;;
        anime)       AiModel="$M/realesrgan/RealESRGANv2-animevideo-xsx2.onnx" ;;
        anime-clean) AiModel="$M/realesrgan/realesr-animevideov3.onnx" ;;
        anime6b)     AiModel="$M/realesrgan/RealESRGAN_x4plus_anime_6B.onnx" ;;
        x4plus)      AiModel="$M/realesrgan/RealESRGAN_x4plus.onnx" ;;
        general)     AiModel="$M/realesrgan/realesr-general-x4v3.onnx" ;;
        real)        AiModel="$M/swinir/003_realSR_BSRGAN_DFO_s64w8_SwinIR-M_x2_GAN.onnx" ;;
        real-smooth) AiModel="$M/swinir/003_realSR_BSRGAN_DFO_s64w8_SwinIR-M_x2_PSNR.onnx" ;;
    esac
    local Swin="$M/swinir/006_colorCAR_DFWB_s126w7_SwinIR-M_jpeg20.onnx"
    case $Repair in
        strong85) RepairModel=$Swin; RepairMix=85 ;;
        strong65) RepairModel=$Swin; RepairMix=65 ;;
        strong45) RepairModel=$Swin; RepairMix=45 ;;
        strong2)  RepairModel=$Swin; RepairPasses=2 ;;
    esac
    [[ $RepairLight == on ]] && LightModel="$M/dejpeg/dejpeg-v2.onnx"
}

SettingsSummary() {
    local UpText Fix Clean="" Border="cropped" Item
    ApplyScaler
    case $Scaler in
        anime)       UpText="AI for anime, sharp (RealESRGAN animevideo), ${Height}p" ;;
        anime-clean) UpText="AI for anime, clean (realesr-animevideov3), ${Height}p" ;;
        anime6b)     UpText="AI for anime, big (Real-ESRGAN x4plus anime 6B), ${Height}p" ;;
        x4plus)      UpText="AI general, big (Real-ESRGAN x4plus), ${Height}p" ;;
        general)     UpText="AI general, small (Real-ESRGAN general v3), ${Height}p" ;;
        real)        UpText="AI for real footage, detailed (SwinIR real-SR GAN), ${Height}p" ;;
        real-smooth) UpText="AI for real footage, smooth (SwinIR real-SR PSNR), ${Height}p" ;;
        classic)     UpText="classic Spline36 resize, ${Height}p" ;;
        none)        UpText="not enlarged, original size" ;;
    esac
    local Strg=""
    case $Repair in
        strong85) Strg="strong, 85 percent" ;; strong65) Strg="strong, 65 percent" ;; strong45) Strg="strong, 45 percent" ;;
        strong2)  Strg="strongest (strong repair twice)" ;;
    esac
    if [[ -n $Strg && $RepairLight == on ]]; then Fix="AI repair of artifacts: light (DeJPEG v2), then $Strg"
    elif [[ -n $Strg ]]; then Fix="AI repair of artifacts (halos, ringing, blotches): $Strg"
    elif [[ $RepairLight == on ]]; then Fix="AI repair of artifacts: light (DeJPEG v2)"
    else Fix="no AI repair"; fi
    for Item in "$AiModel" "$LightModel" "$RepairModel"; do
        [[ -n $Item && ! -f $Item ]] && { UpText+="   (model not downloaded yet)"; break; }
    done
    [[ $Denoise == off ]] && Clean+="noise off" || Clean+="noise on"
    Clean+=", dropouts $Spots, rainbows $([[ $Rainbow == off ]] && echo off || echo on)"
    [[ $KeepBorders == true ]] && Border="kept"
    printf '  Repair       : %s\n' "$Fix"
    printf '  Upscaling    : %s\n' "$UpText"
    [[ -n $AiDeviceNote && ( -n $AiModel || -n $LightModel || -n $RepairModel ) ]] && printf '  AI device    : %s\n' "$AiDeviceNote"
    printf '  Cleaning     : %s\n' "$Clean"
    printf '  Fields       : %s%s    Black borders: %s\n' "$Deint" "$([[ $DoubleRate == true ]] && echo ' (true interlace to 50 fps)')" "$Border"
    printf '  Audio        : unchanged\n'
    printf '  Video file   : %s, CRF %s, preset %s, %s\n' "$Codec" "$Crf" "$Preset" "$Container"
}

# ------------------------------------------------------------
# TUI widgets
# ------------------------------------------------------------

# The keys of the whole program (nothing else reacts):
#   W S or Up Down      move up / down        A D or Left Right   move left / right
#   Enter, Space or <   confirm / select      Esc or X            back
#   Q E                 previous / next tab, or before / after in the picture window
# ReadKey sets KeyName to Up, Down, Left, Right, Enter, Back, TabPrev, TabNext, Tick (timeout) or Other (ignored).

ReadKey() {
    local Key Rest Rc
    IFS= read -rsn1 ${KeyTimeout:+-t "$KeyTimeout"} Key; Rc=$?
    if (( Rc > 128 )); then KeyName=Tick; return; fi
    (( Rc )) && { KeyName=Back; return; }
    case $Key in
        $'\e')
            Rest=""
            read -rsn2 -t 0.05 Rest
            case $Rest in
                '[A'|'OA') KeyName=Up ;;
                '[B'|'OB') KeyName=Down ;;
                '[C'|'OC') KeyName=Right ;;
                '[D'|'OD') KeyName=Left ;;
                '')        KeyName=Back ;;
                *)         KeyName=Other
                           while read -rsn1 -t 0.01 Rest; do [[ $Rest == [A-Za-z~] ]] && break; done ;;
            esac ;;
        ''|' '|'<') KeyName=Enter ;;
        x|X)        KeyName=Back ;;
        w|W)        KeyName=Up ;;
        s|S)        KeyName=Down ;;
        a|A)        KeyName=Left ;;
        d|D)        KeyName=Right ;;
        q|Q)        KeyName=TabPrev ;;
        e|E)        KeyName=TabNext ;;
        *)          KeyName=Other ;;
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
            printf '\n%s  W/S or Up/Down: move   Enter, Space or <: select   Esc or X: back%s\n' "$Dim" "$Reset"
            Redraw=0
        fi
        ReadKey
        case $KeyName in
            Up)    Selected=$(( (Selected + Count - 1) % Count )); Redraw=1 ;;
            Down)  Selected=$(( (Selected + 1) % Count )); Redraw=1 ;;
            Enter) MenuChoice=$Selected; printf '\e[?25h'; return 0 ;;
            Back)  printf '\e[?25h'; return 1 ;;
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
        printf '\n'
        if (( Cursor == Count )); then
            printf '  %s> Continue %s\n' "$Reverse" "$Reset"
        else
            printf '    Continue\n'
        fi
        printf '\n%s  W/S or Up/Down: move   Enter, Space or <: tick / untick (on "Continue": go on)   Esc or X: back%s\n' "$Dim" "$Reset"
        ReadKey
        case $KeyName in
            Up)    Cursor=$(( (Cursor + Count) % (Count + 1) )) ;;
            Down)  Cursor=$(( (Cursor + 1) % (Count + 1) )) ;;
            Enter)
                if (( Cursor == Count )); then printf '\e[?25h'; return 0; fi
                CheckedFlags[Cursor]=$(( 1 - CheckedFlags[Cursor] )) ;;
            Back)  printf '\e[?25h'; return 1 ;;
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

# QuickSetup  -> offers the tested combinations; Esc keeps the current settings
QuickSetup() {
    PresetUsed=0
    MenuHelp=("Deinterlacing and field repair, light noise remover, dropouts, rainbows, light AI repair plus the strong AI repair at 65 percent, black borders cut, the clean AI upscaler (change it to Anime 6B or 'do not enlarge' as you like)." \
              "The same for real footage, with the smooth AI upscaler (or none, as you like)." \
              "Real footage without AI repair: the strong noise remover instead." \
              "Go through every question with your current settings.")
    Menu "Start from a recommended setup?" "Anime (recommended for drawn material)" "Real footage (recommended)" "Real footage: strong noise remover instead of AI repair" "No, choose everything myself" || return 0
    (( MenuChoice < 3 )) && PresetUsed=1
    case $MenuChoice in
        0) Scaler="anime-clean"; Repair="strong65"; RepairLight="on";  Denoise="normal"; Spots="on"; Rainbow="decross"; KeepBorders=false; Deint="auto" ;;
        1) Scaler="real-smooth"; Repair="strong65"; RepairLight="on";  Denoise="normal"; Spots="on"; Rainbow="decross"; KeepBorders=false; Deint="auto" ;;
        2) Scaler="real-smooth"; Repair="off";      RepairLight="off"; Denoise="strong"; Spots="on"; Rainbow="decross"; KeepBorders=false; Deint="auto" ;;
    esac
    ApplyScaler
}

CustomizeSettings() {
    QuickSetup
    PickOption Scaler "How should the picture be enlarged? A DVD is only 720x576 pixels." \
        "anime-clean|AI for anime and cartoons, clean (recommended for anime)|The best result in tests with a 1990s anime: it keeps the soft look of the original and cleans it, instead of sharpening the blur of the source. Far away details can lose a little. Fast." \
        "anime6b|AI for anime, big model (Real-ESRGAN anime 6B, to test)|A larger anime network from the Real-ESRGAN project (4x, scaled down to your size). Heavier than the clean one and untested here, so compare it in the comparison lab. About 18 MB to download." \
        "real-smooth|AI for real footage, smooth (recommended for real footage)|SwinIR real-world super-resolution, trained for fidelity. A little less detail than the detailed one, but the brightness is exactly right. Slow." \
        "real|AI for real footage, detailed|Slightly more detail than the smooth one, but shadows get a little darker and highlights a little brighter. Slow." \
        "x4plus|AI general, big (Real-ESRGAN x4plus, to test)|The standard Real-ESRGAN model for photos (23 blocks, 67 MB). Made for real footage, not for anime. Heavy and slow. Compare it with the SwinIR choices in the comparison lab." \
        "general|AI general, small (Real-ESRGAN general v3, to test)|A small, fast general model (5 MB, 4x scaled down to your size) for photos and videos, with some denoising built in. Quick to try." \
        "anime|AI for anime and cartoons, sharp (much worse)|Sharpens everything for no reason: the picture becomes too sharp and loses details and colors. Only kept for comparison." \
        "classic|Classic resize (Spline36)|No AI: every new pixel is a smooth blend of the 6x6 nearest old pixels. Very fast and runs on any computer, but nothing is repaired: the picture just becomes bigger and softer." \
        "none|Do not enlarge|Keep 720x576. Only the repair and cleaning steps are applied; your player does the enlarging." || return 1
    if (( ! PresetUsed )); then
    PickOption RepairLight "Light AI repair (first step of the AI repair)" \
        "on|On (recommended)|A small network (DeJPEG v2) that takes away a part of the artifacts and keeps the details. Cheap. It runs first, the strong repair works on its result." \
        "off|Off|Skip the light repair." || return 1
    PickOption Repair "Strong AI repair of artifacts (halos, ringing, blotches, stray marks). The percentage is the share of the repaired picture in the result; the rest stays as on the disc." \
        "strong65|65 percent (recommended)|A good mix of removing artifacts and keeping details. Costs a lot of time." \
        "strong85|85 percent|Removes more, but sometimes takes a little too much detail away." \
        "strong45|45 percent|Keeps more detail and leaves some artifacts." \
        "strong2|Strongest (strong repair twice)|Too strong on the puppet film in tests, meant for anime only. Doubles the time of the repair." \
        "off|Off|No strong AI repair. On real footage a strong noise remover alone can be the better choice." || return 1
    fi
    if [[ $Scaler != none ]]; then
        PickOption Height "Target height (the width follows the real picture shape, 4:3 stays 4:3)" \
            "720|720p|Small files, fast." \
            "1080|1080p - Full HD (recommended)|The usual choice. Sharp on every screen." \
            "1440|1440p|Larger files, slower. A DVD has hardly more detail to show." \
            "2160|2160p - 4K|Very large files, very slow. Only useful on a 4K screen." || return 1
    fi
    if (( ! PresetUsed )); then
    PickOption Denoise "Remove noise and grain" \
        "normal|On (recommended for anime)|Every frame is compared with the frames before and after it, and what flickers randomly is averaged away. Light and safe: on anime it is enough, a stronger level showed no visible gain." \
        "strong|Strong (for real footage)|A much stronger version for real footage, where it smooths grain and noise like a repair would. On fast movement and on small, low-contrast things (a shoe on a floor) it can make them fainter, so check a busy scene." \
        "off|Off|Keep the noise exactly as it is on the disc." || return 1
    PickOption Spots "Remove dropouts and streaks" \
        "on|On (recommended)|Removes short white or black flecks and thin streaks (tape or disc damage). A speck that appears in only one frame is replaced by the picture from the neighbouring frames." \
        "off|Off|Leave them." || return 1
    PickOption Rainbow "Remove rainbows (colored shimmer on fine patterns)" \
        "off|Off (recommended)|Turn it on only if you see colored shimmer on stripes, shirts or text. Otherwise it only costs time." \
        "decross|On|Separates the false colors that analog video creates on fine patterns and removes them." || return 1
    PickOption Deint "Fix interlacing. A DVD stores video as two half-pictures (fields); paired wrongly they show comb lines on movement." \
        "auto|On (recommended)|Measures several scenes of every title and picks the right method: re-pair the fields (film and anime stored as video) or rebuild the missing lines (video shot interlaced)." \
        "off|Off|Use only if the picture is already clean." || return 1
    PickOption KeepBorders "Cut off black borders" \
        "false|On (recommended)|Finds black bars at the edges and cuts them off, so the picture fills the frame." \
        "true|Off|Leave the picture exactly as it is on the disc." || return 1
    ApplyScaler
    fi
    if [[ -n $AiModel || -n $LightModel || -n $RepairModel ]]; then
        if EnsureScaler; then CheckAiDevice; else Pause; fi
    fi
    return 0
}

# The .onnx models in the models folder
# DownloadScaler <anime|real>  -> puts the AI models into the data folder (shows a progress line)
# DownloadScaler <models|swinir>  -> puts the needed AI models into the data folder (with a progress line)
DownloadScaler() {
    local Url Name Total Tmp Want
    HasCmd curl || { Fail "curl is needed for the download."; Pause; return 1; }
    case $1 in
        x4plus|general)
                if [[ $1 == x4plus ]]; then File=RealESRGAN_x4plus.onnx; Total=67051616; else File=realesr-general-x4v3.onnx; Total=4866394; fi
                Url=https://github.com/ketaevweb/ai-video-enhancer/releases/download/models-v1/$File
                Tmp="$TempRoot/$File"; mkdir -p "$DataDir/models/realesrgan"
                WatchLabel="Downloading $File"; WatchTotal=$Total
                if RunWatched "$Tmp" "$TempRoot/download.log" curl -fsSL --connect-timeout 20 -o "$Tmp" "$Url" && [[ $(stat -c %s "$Tmp" 2>/dev/null || echo 0) -gt 1000000 ]]; then
                    mv -f "$Tmp" "$DataDir/models/realesrgan/$File"; return 0
                fi
                Fail "The download of $File failed."; rm -f "$Tmp"; Pause; return 1 ;;
        anime6b) Url=https://huggingface.co/relax123666/clearpic-models/resolve/main/RealESRGAN_x4plus_anime_6B.onnx
                Tmp="$TempRoot/RealESRGAN_x4plus_anime_6B.onnx"; mkdir -p "$DataDir/models/realesrgan"
                WatchLabel="Downloading the anime 6B model"; WatchTotal=18000000
                if RunWatched "$Tmp" "$TempRoot/download.log" curl -fsSL --connect-timeout 20 -o "$Tmp" "$Url" && [[ $(stat -c %s "$Tmp" 2>/dev/null || echo 0) -gt 10000000 ]]; then
                    mv -f "$Tmp" "$DataDir/models/realesrgan/RealESRGAN_x4plus_anime_6B.onnx"; return 0
                fi
                Fail "The download failed (it comes from huggingface.co/relax123666/clearpic-models)."; rm -f "$Tmp"; Pause; return 1 ;;
        dejpeg) Url=https://github.com/Miosp/dejpeg/releases/download/v2.0.0/dejpeg-v2.onnx
                Tmp="$TempRoot/dejpeg-v2.onnx"; mkdir -p "$DataDir/models/dejpeg"
                WatchLabel="Downloading the light repair model"; WatchTotal=15376612
                if RunWatched "$Tmp" "$TempRoot/download.log" curl -fsSL --connect-timeout 20 -o "$Tmp" "$Url"; then
                    mv -f "$Tmp" "$DataDir/models/dejpeg/dejpeg-v2.onnx"; return 0
                fi
                Fail "The download failed."; rm -f "$Tmp"; Pause; return 1 ;;
        models) Url=https://github.com/AmusementClub/vs-mlrt/releases/download/v15.16/models.v15.16.7z
                Want="RealESRGANv2/RealESRGANv2-animevideo-xsx2.onnx RealESRGANv2/realesr-animevideov3.onnx upconv_7_photo/noise0_scale2.0x_model.onnx upconv_7_photo/noise1_scale2.0x_model.onnx upconv_7_photo/noise2_scale2.0x_model.onnx upconv_7_photo/noise3_scale2.0x_model.onnx" ;;
        swinir) Url=https://github.com/AmusementClub/vs-mlrt/releases/download/external-models/swinir_v1.7z
                Want="swinir/006_colorCAR_DFWB_s126w7_SwinIR-M_jpeg20.onnx swinir/006_colorCAR_DFWB_s126w7_SwinIR-M_jpeg40.onnx swinir/003_realSR_BSRGAN_DFO_s64w8_SwinIR-M_x2_GAN.onnx swinir/003_realSR_BSRGAN_DFO_s64w8_SwinIR-M_x2_PSNR.onnx" ;;
        *)      return 0 ;;
    esac
    Name=${Url##*/}; Tmp="$TempRoot/$Name"
    Total=$(curl -sIL --connect-timeout 15 --max-time 30 "$Url" | awk 'tolower($1) == "content-length:" { v = $2 } END { gsub(/\r/, "", v); print v + 0 }')
    mkdir -p "$DataDir/models"
    WatchLabel="Downloading AI models"; WatchTotal=${Total:-0}
    if ! RunWatched "$Tmp" "$TempRoot/download.log" curl -fsSL --connect-timeout 20 -o "$Tmp" "$Url"; then
        Fail "The download failed."; rm -f "$Tmp"; Pause; return 1
    fi
    WatchLabel="Unpacking"; WatchTotal=0
    # shellcheck disable=SC2086
    RunWatched "" "$TempRoot/download.log" "$PyBin" -c '
import sys, os, shutil, tempfile, py7zr
Archive, Dest, *Want = sys.argv[1:]
Groups = (("RealESRGANv2", "realesrgan"), ("upconv_7_photo", "waifu2x_upconv_photo"), ("swinir", "swinir"))
with tempfile.TemporaryDirectory() as Tmp:
    with py7zr.SevenZipFile(Archive) as Z:
        Names = [N for N in Z.getnames() if any(("/" + N).endswith("/" + W) for W in Want)]
        Z.extract(path=Tmp, targets=Names)
    for Root, _, Files in os.walk(Tmp):
        for F in Files:
            Full = os.path.join(Root, F)
            if any(Full.endswith("/" + W) for W in Want):
                Group = next((G for K, G in Groups if K in Root), "other")
                os.makedirs(os.path.join(Dest, Group), exist_ok=True)
                shutil.move(Full, os.path.join(Dest, Group, F))
' "$Tmp" "$DataDir/models" $Want
    rm -f "$Tmp"
}

# EnsureScaler  -> makes sure the AI runtime and the model of the chosen scaler are there.
# When the user declines, the scaler falls back to "classic" and 1 is returned.
# EnsureScaler  -> makes sure the AI runtime and all models of the current settings are on disk.
# When something is declined or fails, the settings fall back (no AI upscaler, no repair) and 1 is returned.
EnsureScaler() {
    local Item Packs=() Pack Size=0 Missing=0
    ApplyScaler
    [[ -z $AiModel && -z $LightModel && -z $RepairModel ]] && return 0
    if ! "$PyBin" -c "import onnxruntime, py7zr" 2>/dev/null; then InstallAi; fi
    if ! "$PyBin" -c "import onnxruntime, py7zr" 2>/dev/null; then
        Warn "The AI runtime is missing, so AI is switched off (classic resize, no repair)."
        Scaler=classic; Repair=off; RepairLight=off; ApplyScaler; return 1
    fi
    for Item in "$AiModel" "$LightModel" "$RepairModel"; do
        [[ -z $Item || -f $Item ]] && continue
        Missing=1
        case $Item in
            */RealESRGAN_x4plus.onnx) Pack=x4plus; [[ " ${Packs[*]} " == *" x4plus "* ]] || { Packs+=(x4plus); Size=$(( Size + 70 )); } ;;
            */realesr-general-x4v3.onnx) Pack=general; [[ " ${Packs[*]} " == *" general "* ]] || { Packs+=(general); Size=$(( Size + 5 )); } ;;
            */RealESRGAN_x4plus_anime_6B.onnx) Pack=anime6b; [[ " ${Packs[*]} " == *" anime6b "* ]] || { Packs+=(anime6b); Size=$(( Size + 20 )); } ;;
            */dejpeg/*) Pack=dejpeg;  [[ " ${Packs[*]} " == *" dejpeg "* ]] || { Packs+=(dejpeg);  Size=$(( Size + 15 )); } ;;
            */swinir/*) Pack=swinir;  [[ " ${Packs[*]} " == *" swinir "* ]] || { Packs+=(swinir);  Size=$(( Size + 1100 )); } ;;
            *)          Pack=models;  [[ " ${Packs[*]} " == *" models "* ]] || { Packs+=(models);  Size=$(( Size + 850 )); } ;;
        esac
    done
    if (( Missing )); then
        if AskYesNo "Some AI models for these settings are not on this computer yet.\n\nDownload them now? (about $Size MB; the programs keep only the few files they need)"; then
            for Pack in "${Packs[@]}"; do DownloadScaler "$Pack"; done
        fi
    fi
    for Item in "$AiModel" "$LightModel" "$RepairModel"; do
        if [[ -n $Item && ! -f $Item ]]; then
            Warn "An AI model is missing, so AI is switched off (classic resize, no repair)."
            Scaler=classic; Repair=off; RepairLight=off; ApplyScaler; return 1
        fi
    done
    return 0
}

# BenchScaler  -> finds out on which device the AI runs and roughly how long one picture takes. It fills
# AiDeviceNote (short), AiNote (long) and AiSlow (1 when the AI runs on the processor or needs hours per episode).
# It uses one small test piece per model, shows a spinner, stops after BenchLimit seconds per model and can be
# skipped with Esc or X. The result is remembered for the same models and device settings.
BenchScaler() {
    local Item Total=0 Device="" Result Dev Sec Avail Hours Key Out="$TempRoot/bench.out" Pid Rc Tick=0 N=0 Count=0 Start Skipped=0 Slow=0 Frames=34500 Reason UpT=0 RepT=0 Detail=""
    local KeyTimeout=0.25
    ApplyScaler
    Key="$AiModel|$LightModel|$RepairModel|$AiProvider|$AiTile"
    for Item in "$AiModel" "$LightModel" "$RepairModel"; do [[ -n $Item && -f $Item ]] && Count=$(( Count + 1 )); done
    (( Count )) || { AiSlow=0; AiNote=""; AiDeviceNote=""; return 0; }
    [[ $Key == "$BenchKey" ]] && return 0
    AiSlow=0; AiNote=""; AiDeviceNote=""; AiHint=""
    cat > "$TempRoot/bench.py" <<'ARBENCHEOF'
import sys, time
import numpy as np, onnxruntime as Ort
Model, Prov, Tile = sys.argv[1], sys.argv[2], int(sys.argv[3])
try:
    Ort.preload_dlls()      # the CUDA/cuDNN libraries that pip brings are not found by the Linux loader otherwise
except Exception as E:
    print("preload_dlls: %s" % E, file=sys.stderr)
Avail = Ort.get_available_providers()
Order = {"cuda": ["CUDAExecutionProvider"], "rocm": ["ROCMExecutionProvider"], "cpu": []}.get(
    Prov, [P for P in ("CUDAExecutionProvider", "ROCMExecutionProvider") if P in Avail])
Order = [P for P in Order if P in Avail] + ["CPUExecutionProvider"]
S = Ort.InferenceSession(Model, providers=Order)
Name = S.get_inputs()[0].name
X = np.zeros((1, 3, 96, 96), np.float32)
S.run(None, {Name: X})
T = time.time(); S.run(None, {Name: X}); Dt = time.time() - T
Frame = Dt * (720 * 576) / (96 * 96) * 1.2
if S.get_providers()[0] != "CPUExecutionProvider":
    import math
    T0 = Tile if Tile > 0 else 256
    X = np.zeros((1, 3, T0 + 32, T0 + 32), np.float32)
    S.run(None, {Name: X})
    T = time.time(); S.run(None, {Name: X}); Dt = time.time() - T
    Frame = Dt * math.ceil(720 / T0) * math.ceil(576 / T0)
print(S.get_providers()[0].replace("ExecutionProvider", ""), "%.3f" % Frame, ",".join(P.replace("ExecutionProvider", "") for P in Avail))
ARBENCHEOF
    TtyQuiet
    for Item in "$AiModel" "$LightModel" "$RepairModel"; do
        [[ -n $Item && -f $Item ]] || continue
        N=$(( N + 1 )); : > "$Out"
        timeout "$BenchLimit" "$PyBin" "$TempRoot/bench.py" "$Item" "$AiProvider" "$AiTile" > "$Out" 2> "$TempRoot/bench.err" </dev/null &
        Pid=$!; BgPid=$Pid; Start=$SECONDS
        while kill -0 "$Pid" 2>/dev/null; do
            Tick=$(( Tick + 1 ))
            printf '\r\e[K  %s Checking where the AI runs (%s of %s), %s s of at most %s s.   Esc or X skips.' \
                "${Spin[Tick % ${#Spin[@]}]}" "$N" "$Count" "$(( SECONDS - Start ))" "$BenchLimit"
            ReadKey
            if [[ $KeyName == Back ]]; then Skipped=1; kill "$Pid" 2>/dev/null; break; fi
        done
        wait "$Pid" 2>/dev/null; Rc=$?
        BgPid=""
        (( Skipped )) && break
        if (( Rc == 124 )); then Slow=1; break; fi
        Result=$(cat "$Out" 2>/dev/null)
        [[ -n $Result ]] || continue
        read -r Dev Sec Avail <<< "$Result"
        if [[ $Item == "$AiModel" ]]; then UpT=$Sec; else RepT=$Sec; fi
        Device=$Dev; Total=$(awk -v A="$Total" -v B="$Sec" 'BEGIN { printf "%.3f", A + B }')
    done
    printf '\r\e[K'; TtyBack
    if (( Skipped )); then BenchKey=""; return 0; fi
    AiHint="'Classic' or 'not enlarged' without AI repair is the practical choice on this computer."
    BenchKey=$Key
    if (( Slow )); then
        AiSlow=1; AiDeviceNote="PROCESSOR (too slow to even test)"
        AiNote="The AI needs more than $BenchLimit seconds for a tiny test piece. It surely runs on the processor, which is far too slow: probably days for one episode."
        return 0
    fi
    [[ -n $Device ]] || return 0
    Hours=$(awk -v S="$Total" -v F="$Frames" 'BEGIN { printf "%.1f", S * F / 3600 }')
    if [[ $Device == CPU ]]; then
        AiSlow=1
        AiDeviceNote="PROCESSOR, about $Total s per picture (roughly $Hours h per episode)"
        AiNote="The AI runs on the processor, not on a graphics card: about $Total s per picture, roughly $Hours hours for one 23-minute episode. onnxruntime offers: ${Avail//,/, }."
        Reason=$(grep -i -m1 'cannot open shared\|failed to create\|error\|no kernel image\|driver version' "$TempRoot/bench.err" 2>/dev/null | cut -c1-230)
        [[ -n $Reason ]] && AiNote+=$'\n\nWhy the graphics card is not used (message of the AI runtime):\n'"$Reason"
    else
        AiDeviceNote="graphics card ($Device), about $Total s per picture (roughly $Hours h per episode)"
        AiNote="The AI runs on the graphics card ($Device): about $Total s per picture, roughly $Hours hours for one 23-minute episode."
        if awk -v H="$Hours" 'BEGIN { exit !(H > 48) }'; then
            AiSlow=1
            Detail=$(awk -v U="$UpT" -v R="$RepT" 'BEGIN { s = ""; if (U > 0) s = s sprintf(" Enlarging %.2f s", U); if (R > 0) s = s sprintf("%sAI repair %.2f s", (s == "" ? " " : ", "), R); print s " per picture." }')
            AiNote+="$Detail"
            if awk -v R="$RepT" -v T="$Total" 'BEGIN { exit !(R > 0 && R > T / 2) }'; then
                AiHint="The AI repair (SwinIR) is the heavy part. With the repair off one episode would take about $(awk -v U="$UpT" -v F="$Frames" 'BEGIN { printf "%.1f", U * F / 3600 }') hours."
            else
                AiHint="Try a smaller output size, or 'classic' enlarging."
            fi
        fi
    fi
}

# Every advanced value as "label|variable|kind|explanation"; kind is "num:min:max" or "pick:a,b,c"
AdvancedItems=(
    "Noise removal strength (0 = standard)|DenoiseValue|num:0:2000|A number instead of the standard strength (130). Higher removes more noise and also more fine detail. For real footage 200 and above selects the strongest AI noise removal."
    "Color noise removal, % of the above|ChromaPercent|num:0:300|Strength of the color-noise removal relative to the brightness-noise removal. Raise it if colored speckles remain; lower it if colors look washed out."
    "Dropout detection threshold|SpotsValue|num:1:5000|How much motion is trusted when looking for dropouts. Higher finds more flecks but can wrongly touch fast action. Default 400."
    "Field handling|Deint|pick:auto,off,match,bob|auto measures every title. match re-pairs the fields (film, anime). bob rebuilds the lines of real video (slow). off does nothing."
    "Real interlaced video: 50 fps instead of 25|DoubleRate|pick:false,true|Only for video shot interlaced (TV, concerts, sports): keeps all 50 moments per second. Larger files, slower. Animation and film gain nothing."
    "Video format|Codec|pick:x265,x264|x265 (HEVC) makes files about a third smaller at the same quality but encodes slower. x264 plays on practically every device."
    "Video quality (CRF)|Crf|num:0:51|Lower is better and bigger. 18 is visually near-perfect for DVD material, 20 to 22 saves space with a slight loss."
    "Encoder speed|Preset|pick:medium,slow,slower|Slower gives smaller files for the same quality and takes longer."
    "Container|Container|pick:mkv,mp4|mkv keeps everything (chapters, DVD subtitles). mp4 plays on more devices but drops the picture-based DVD subtitles."
    "Color tags in the video file|ColorTags|pick:auto,off|auto writes the color standard (BT.709 after upscaling) into the file so players show correct colors. off writes nothing."
    "AI: graphics card to use|AiProvider|pick:auto,cuda,rocm,cpu|auto picks an NVIDIA or AMD card if there is one. cpu works everywhere but is very slow."
    "AI: tile size|AiTile|num:0:2048|The picture is processed in pieces of this size. Smaller needs less graphics memory. 0 = the whole picture at once."
    "Live window while encoding|LiveView|pick:on,off|A window opens when a title starts and shows EVERY finished picture: the original (Q) and the restored one (E) of the same moment. It needs a desktop session and costs a little speed. Esc or X closes it."
    "Live sound (just for fun)|LiveAudio|pick:off,on|Plays the sound of the original together with the live pictures: every picture plays the slice of sound that belongs to it. At a few pictures per second this sounds like a broken record, but it is exactly in step with the pictures. Needs the live window and a sound card."
    "Pictures per title in the preview|PreviewCount|num:1:8|How many different moments of a title the preview and the comparison lab show (before and after each). The moments are spread evenly over the title, each one a sharp, well lit picture."
    "VHS: lines to cut at the bottom|CutBottom|pick:auto,0,6,8,10,12,16|Tapes show a band of disturbed lines at the very bottom of the picture (the head switching noise of the video recorder). It cannot be repaired, but it can be cut off. auto looks at 14 pictures of the title and cuts the band when it finds one, and nothing otherwise. 0 never cuts anything extra, a number cuts exactly that many lines. The picture gets a little smaller, the aspect ratio stays right."
    "Preview as video clips (length in seconds)|PreviewClip|pick:off,30,15,10,5|off shows single pictures. A number renders clips of that length instead (one per moment, see the number of pictures above): the original on the left, the restored video on the right, with sound, opened in mpv, VLC or ffplay. Short clips are quick, a 30 second clip can take many minutes with the AI repair."
    "Keep the preview pictures|KeepPreviews|pick:false,true|false deletes the comparison pictures after you looked at them (they can be 100 MB or more). true saves them next to the results."
    "Keep temporary files after each disc|KeepTemp|pick:false,true|true keeps the extracted titles so running the same disc again skips the extraction. Needs a lot of space."
    "Existing results|Overwrite|pick:false,true|false skips episodes that already exist. true makes them again."
    "Rescue copy: retries for bad spots|RescueRetries|num:0:20|How often unreadable spots are read again in rescue mode. More retries can recover more and take longer."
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
    NeedSys=(); NeedPy=0; NeedCss=0; NeedAi=0; NeedQtgmc=0
    Say() { [[ $Show == show ]] && printf '%s\n' "$*"; }
    case $EnvScope in
        archive) Tools=(dvdbackup ddrescue lsdvd udisksctl) ;;
        restore) Tools=(ffmpeg ffprobe lsdvd); PyNeeded=1 ;;
        *)       Tools=(dvdbackup ddrescue lsdvd udisksctl cdparanoia cdrdao bluraybackup ffmpeg ffprobe gcc); PyNeeded=1 ;;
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
    if grep -q '^RESULT=0' <<< "$Report"; then
        # everything is installed, but do the packages fit together? (vsjetpack and the MVTools plugin must match)
        if QtgmcTest; then
            Say "  ok       QTGMC runs (field matching and deinterlacing)"
        else
            Say "  broken   QTGMC does not run: $QtgmcReason"; NeedQtgmc=1
        fi
    else
        NeedPy=1
    fi
    ApplyScaler
    [[ -n $AiModel || -n $LightModel || -n $RepairModel ]] || return 0
    if "$PyBin" -c "import onnxruntime, py7zr" 2>/dev/null; then
        Say "  ok       AI runtime (onnxruntime, py7zr)"
    else
        Say "  missing  AI runtime (onnxruntime, py7zr)"; NeedAi=1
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
    if (( NeedQtgmc )); then RepairQtgmc; fi
    if (( NeedAi )); then InstallAi; fi
}

# QtgmcTest  -> 0 when QTGMC (QTempGaussMC from vsjetpack) builds and renders a frame on a tiny test clip.
# A newer vsjetpack needs a newer MVTools plugin (and the other way round); a pip upgrade of only one of
# them breaks QTGMC with errors like "Degrain: Function does not take argument(s) named centersuper".
QtgmcTest() {
    local Out
    cat > "$TempRoot/qtgmc_test.py" <<'ARQTEOF'
import vapoursynth as vs
core = vs.core
from vsdeinterlace import QTempGaussMC
Clip = core.std.BlankClip(width=128, height=96, format=vs.YUV420P8, length=8, fpsnum=25)
Clip = core.std.SetFrameProp(Clip, prop="_FieldBased", intval=2)
QTempGaussMC().motion_blur(fps_divisor=2).deinterlace(Clip, tff=True).get_frame(2)
ARQTEOF
    if Out=$(timeout 120 "$PyBin" "$TempRoot/qtgmc_test.py" 2>&1); then
        QtgmcReason=""; return 0
    fi
    QtgmcReason=$(printf '%s\n' "$Out" | grep -v '^\s' | tail -n 1 | cut -c1-200)
    return 1
}

# RepairQtgmc  -> brings vsjetpack and the MVTools plugin onto versions that work together. Tries the newest
# pair first, then a pair that was tested to work, and checks QTGMC after each try.
RepairQtgmc() {
    local Set Label Pkgs
    [[ -x $VenvDir/bin/pip ]] || return 1
    if ! AskYesNo "QTGMC (field matching and deinterlacing) does not run with the installed package versions:\n\n  $QtgmcReason\n\nTry to fix it by updating two packages (vsjetpack, vapoursynth-mvutensils) in the private environment?"; then
        return 1
    fi
    for Set in "the newest versions|-U vsjetpack vapoursynth-mvutensils" "a pair that was tested together|vsjetpack==2.2.7 vapoursynth-mvutensils==9"; do
        Label=${Set%%|*}; Pkgs=${Set#*|}
        Header
        WatchLabel="Installing $Label"; WatchTotal=0
        # shellcheck disable=SC2086
        RunWatched "" "$TempRoot/qtgmc_fix.log" "$VenvDir/bin/pip" install -q $Pkgs || continue
        if QtgmcTest; then
            Header; Good "QTGMC works now ($Label)."; Pause
            return 0
        fi
    done
    Header
    Fail "QTGMC still does not run: $QtgmcReason"
    Info "Restoring still works: field matching then runs without QTGMC, and interlaced material falls back to a simple deinterlacer. Details: $TempRoot/qtgmc_fix.log"
    Pause
    return 1
}

HasNvidia() { HasCmd nvidia-smi && nvidia-smi -L >/dev/null 2>&1; }
# Install the optional AI parts that the current settings need
# Install the AI runtime (onnxruntime, or onnxruntime-gpu with an NVIDIA card)
InstallAi() {
    local Pkg="onnxruntime"
    [[ -x $VenvDir/bin/pip ]] || return 0
    HasNvidia && Pkg="onnxruntime-gpu[cuda,cudnn]"
    if AskYesNo "AI upscaling needs the runtime ($Pkg and py7zr).\n\nInstall it into the private environment now?"; then
        Header
        WatchLabel="Installing the AI runtime"; WatchTotal=0
        RunWatched "" "$TempRoot/ai_install.log" "$VenvDir/bin/pip" install -q "$Pkg" py7zr || { Fail "pip install failed. Details: $TempRoot/ai_install.log"; Pause; }
    fi
}

# GpuRuntimeFix  -> swaps the AI runtime for the GPU version. A plain "onnxruntime-gpu" does not bring the CUDA and
# cuDNN libraries and then silently runs on the processor, so they are installed as pip packages ([cuda,cudnn]).
# The normal onnxruntime has to go first, the two cannot live side by side.
GpuRuntimeFix() {
    [[ -x $VenvDir/bin/pip ]] || { Warn "The private Python environment is missing."; Pause; return 1; }
    Header
    WatchLabel="Removing the processor-only AI runtime"; WatchTotal=0
    RunWatched "" "$TempRoot/gpu_install.log" "$VenvDir/bin/pip" uninstall -y onnxruntime onnxruntime-gpu || true
    WatchLabel="Installing the GPU AI runtime (CUDA and cuDNN, a few GB)"; WatchTotal=0
    if ! RunWatched "" "$TempRoot/gpu_install.log" "$VenvDir/bin/pip" install -q "onnxruntime-gpu[cuda,cudnn]" py7zr; then
        Fail "The installation failed. Details: $TempRoot/gpu_install.log"
        tail -n 5 "$TempRoot/gpu_install.log" 2>/dev/null
        Pause; return 1
    fi
    BenchKey=""
    return 0
}

# SlowAiOffer  -> for an NVIDIA card that is not used: offers the GPU runtime. 0 = installed (check again).
SlowAiOffer() {
    HasNvidia || return 1
    AskYesNo "$AiNote\n\nAn NVIDIA graphics card was found, so the processor is only used because the GPU libraries are missing.\n\nInstall the GPU version of the AI runtime now? (several GB, a few minutes)" || return 1
    GpuRuntimeFix
}

# CheckAiDevice [ask]  -> checks where the AI runs and deals with a slow result. With "ask" it returns 1 when the
# person decides not to go on (used before a restore).
CheckAiDevice() {
    BenchScaler
    (( AiSlow )) || return 0
    if [[ $AiDeviceNote == PROCESSOR* ]] && SlowAiOffer; then
        BenchScaler
        if (( ! AiSlow )); then Header; Good "The AI now runs on the graphics card."; Info "$AiDeviceNote"; Pause; return 0; fi
    fi
    if [[ ${1:-} == ask ]]; then
        AskYesNo "$AiNote\n\n$AiHint\n\nA restore like this would take extremely long. Continue anyway?" no
    else
        Warn "$AiNote"; Info "$AiHint"; Pause
    fi
}

# EnsureEnv <scope>: check, offer the installation if something is missing.
# Returns 0 when everything is there. Missing libdvdcss alone is only a note.
EnsureEnv() {
    EnvScope=$1
    CheckEnv
    (( ${#NeedSys[@]} == 0 && NeedPy == 0 && NeedAi == 0 && NeedQtgmc == 0 )) && return 0
    if AskYesNo "Some required parts are missing.\n\nInstall them automatically now?"; then
        InstallEnv
        CheckEnv
    fi
    (( ${#NeedSys[@]} == 0 && NeedPy == 0 && NeedAi == 0 && NeedQtgmc == 0 ))
}

ShowEnvironment() {
    EnvScope=all
    Header
    Info "Checking the environment..."
    echo
    CheckEnv show
    if (( ${#NeedSys[@]} || NeedPy || NeedCss || NeedAi || NeedQtgmc )); then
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
    Info "Asking the disc structure (lsdvd, waits at most 3 minutes)..."
    timeout 180 lsdvd -x -Ox "$Src" 2>/dev/null > "$WorkDir/lsdvd.xml" < /dev/null \
        || printf 'lsdvd did not finish (stopped after 3 minutes or failed) for %s\n' "$Src" >> "$RestoreLog"
    while IFS=$'\t' read -r Ix Sel Label; do
        [[ -n $Ix ]] || continue
        TitleIxList+=("$Ix"); TitleSelList+=("$Sel"); TitleLabelList+=("$Label")
    done < <("$PyBin" "$HelperFile" titles "$WorkDir/lsdvd.xml" --out "$WorkDir/titles.json")
    (( ${#TitleIxList[@]} ))
}

# The picture window: a small program (pygame, in the private environment) that opens its own window and shows
# one picture at a time in full resolution. It works on every display server and desktop and does not depend
# on what the terminal can draw.
JsonStr() { local V=${1//\\/\\\\}; V=${V//\"/\\\"}; printf '"%s"' "$V"; }

# PictureWindowWanted  -> 0 when a desktop session is there, so the picture window can be opened.
# Pictures are never drawn inside the terminal.
PictureWindowWanted() {
    [[ -n ${DISPLAY:-}${WAYLAND_DISPLAY:-} ]]
}

# EnsureViewer  -> 0 when the picture window can be started (offers to install pygame-ce once)
EnsureViewer() {
    [[ $ViewerReady == yes ]] && return 0
    [[ $ViewerReady == no ]] && return 1
    if ! "$PyBin" -c "import pygame" 2>/dev/null; then
        if [[ ! -x $VenvDir/bin/pip ]]; then
            Warn "The picture window needs the private Python environment (use 'Check environment' to install it)."
            Pause; ViewerReady=no; return 1
        fi
        if AskYesNo "The picture window needs the small package pygame-ce (about 15 MB) in the private environment.\n\nInstall it now?"; then
            Header
            WatchLabel="Installing the picture window"; WatchTotal=0
            RunWatched "" "$TempRoot/pip.log" "$VenvDir/bin/pip" install -q pygame-ce || true
        fi
    fi
    if "$PyBin" -c "import pygame" 2>/dev/null; then ViewerReady=yes; return 0; fi
    ViewerReady=no; return 1
}

WriteViewer() {
    cat > "$ViewerFile" <<'ARVIEWEREOF'
import argparse, json, os, sys, time
import pygame

# One picture at a time, as large as the screen allows and never smoothed up.
# Keys (nothing else is used):
#   A D or Left Right, W S or Up Down   previous / next picture
#   Q  before      E  after
#   Esc or X        back (close without a choice)


def Alive(Pid):
    if not Pid:
        return True
    try:
        os.kill(Pid, 0)
        return True
    except OSError:
        return False


def Mtime(Path):
    try:
        return os.stat(Path).st_mtime_ns
    except OSError:
        return 0


def Load(Path):
    try:
        return pygame.image.load(Path).convert()
    except Exception:
        return None


def LivePlay(Item, Args):
    # Live view while encoding. The encoder writes every finished picture pair as live_000001.png, live_000002.png, ...
    # (original left, restored right). Pictures arrive in bursts, so they are buffered (about two seconds worth) and
    # shown at an even pace that follows the average speed of the encoder. Shown files are deleted.
    # With sound on, every shown picture plays the slice of the original sound that belongs to it.
    import math, re
    from collections import deque
    Dir, Fps = Item["livedir"], float(Item.get("fps") or 25.0)
    Every = max(1, int(Item.get("every") or 1))
    AudioPath = Item.get("audio") or ""
    pygame.display.init()
    pygame.font.init()
    Screen = pygame.display.set_mode((1280, 800), pygame.RESIZABLE)
    pygame.display.set_caption("Archive&Restore")
    Small = pygame.font.Font(None, 26)
    Clock = pygame.time.Clock()
    Pattern = re.compile(r"live_(\d+)\.png$")
    Queue, Arrivals = deque(), deque(maxlen=80)
    St = {"seen": 0, "playing": False, "started": False, "next": 0.0, "after": True, "cur": None,
          "dirty": True, "shown": 0, "samples": None, "rin": 4.0, "rout": 4.0}
    Rate, AudioOn = 22050, False
    if AudioPath:
        try:
            pygame.mixer.init(frequency=Rate, size=-16, channels=1, buffer=512)
            AudioOn = True
        except Exception:
            AudioOn = False

    def PlayAudio(Idx):
        if not AudioOn or St["samples"] is False:
            return
        try:
            import numpy as np
            if St["samples"] is None:
                if not os.path.exists(AudioPath):
                    return
                import wave
                W = wave.open(AudioPath, "rb")
                St["samples"] = np.frombuffer(W.readframes(W.getnframes()), dtype=np.int16)
                W.close()
            T = (Idx - 1) * Every / Fps
            Seg = St["samples"][int(T * Rate):int((T + Every / Fps) * Rate)]
            if len(Seg) < 64:
                return
            Seg = Seg.astype(np.float32)
            K = min(48, len(Seg) // 2)
            Seg[:K] *= np.linspace(0.0, 1.0, K)
            Seg[-K:] *= np.linspace(1.0, 0.0, K)
            pygame.mixer.Sound(buffer=Seg.astype(np.int16).tobytes()).play()
        except Exception:
            St["samples"] = False

    def Scan(Now):
        try:
            Names = os.listdir(Dir)
        except OSError:
            return
        New = []
        for N in Names:
            M = Pattern.match(N)
            if M and int(M.group(1)) > St["seen"]:
                New.append((int(M.group(1)), N))
        for Idx, N in sorted(New):
            Queue.append((Idx, os.path.join(Dir, N)))
            Arrivals.append(Now)
            St["seen"] = Idx

    def Show(Entry):
        Idx, Path = Entry
        Img = Load(Path)
        try:
            os.remove(Path)
        except OSError:
            pass
        if Img is None:
            return
        Half, H = Img.get_width() // 2, Img.get_height()
        St["cur"] = (Idx, Img.subsurface((0, 0, Half, H)).copy(), Img.subsurface((Half, 0, Half, H)).copy())
        St["shown"] += 1
        St["dirty"] = True
        PlayAudio(Idx)

    def Draw(Now):
        Screen.fill((0, 0, 0))
        W, H = Screen.get_size()
        Cur = St["cur"]
        if Cur is None:
            Msg = "Waiting for the first picture... (Esc or X closes this window)"
            Screen.blit(Small.render(Msg, True, (230, 230, 230)), (20, 20))
        else:
            Idx, Pa, Pb = Cur
            Img = Pb if St["after"] else Pa
            Room = (W, H - 70)
            Sc = min(Room[0] / Img.get_width(), Room[1] / Img.get_height(), 1.0)
            if Sc < 1.0:
                Img = pygame.transform.smoothscale(Img, (max(1, int(Img.get_width() * Sc)), max(1, int(Img.get_height() * Sc))))
            Screen.blit(Img, ((W - Img.get_width()) // 2, 36 + (Room[1] - Img.get_height()) // 2))
            Tag, Col = ("AFTER  (Q: before)", (255, 235, 90)) if St["after"] else ("BEFORE  (E: after)", (130, 205, 255))
            Screen.blit(Small.render(Tag, True, Col), (12, 8))
            Info = "picture %d   buffer %d   encoder %.1f/s   shown %.1f/s%s%s" % (
                Idx * Every, len(Queue), St["rin"], St["rout"], "" if St["playing"] else "   (buffering)",
                "   sound on" if AudioOn else "")
            Screen.blit(Small.render(Info, True, (210, 210, 210)), (12, H - 56))
            Screen.blit(Small.render("Q: original   E: restored   Esc or X: close", True, (160, 160, 160)), (12, H - 28))
        pygame.display.flip()
        St["dirty"] = False

    Last = 0.0
    while True:
        Now = time.time()
        if not Alive(Args.parent):
            return 0
        for Ev in pygame.event.get():
            if Ev.type == pygame.QUIT:
                return 0
            if Ev.type == pygame.VIDEORESIZE:
                St["dirty"] = True
            if Ev.type == pygame.KEYDOWN:
                if Ev.key in (pygame.K_ESCAPE, pygame.K_x):
                    return 0
                if Ev.key == pygame.K_q:
                    St["after"] = False; St["dirty"] = True
                if Ev.key == pygame.K_e:
                    St["after"] = True; St["dirty"] = True
        Scan(Now)
        Recent = [T for T in Arrivals if Now - T <= 10.0]
        St["rin"] = len(Recent) / max(Now - Recent[0], 1.0) if len(Recent) >= 3 else 4.0
        St["rout"] = min(max(St["rin"], 0.5), Fps / Every)
        B = max(2, math.ceil(St["rout"] * 2.0))
        while len(Queue) > 3 * B + 2:                      # far behind: skip the oldest pictures
            try:
                os.remove(Queue.popleft()[1])
            except OSError:
                pass
        if not St["playing"] and len(Queue) >= (max(2, B // 2) if St["started"] else B):
            St["playing"], St["started"], St["next"] = True, True, Now
        if St["playing"]:
            if not Queue:
                St["playing"] = False
                St["dirty"] = True
            elif Now >= St["next"]:
                Show(Queue.popleft())
                Adj = 1.0 + 0.3 * max(-1.0, min(1.0, (len(Queue) - B) / B))
                St["next"] += 1.0 / (St["rout"] * Adj)
                if St["next"] < Now - 1.0:
                    St["next"] = Now
        if Now - Last > 0.25:
            St["dirty"] = True
        if St["dirty"]:
            Last = Now
            Draw(Now)
        Clock.tick(60)


def Main():
    P = argparse.ArgumentParser()
    P.add_argument("--spec", required=True)
    P.add_argument("--parent", type=int, default=0)
    P.add_argument("--windowed", action="store_true")
    Args = P.parse_args()
    Items = json.load(open(Args.spec))
    if Items and Items[0].get("livedir"):
        return LivePlay(Items[0], Args)
    pygame.display.init()
    pygame.font.init()
    if Args.windowed:
        Screen = pygame.display.set_mode((1280, 800), pygame.RESIZABLE)
    else:
        Screen = pygame.display.set_mode((0, 0), pygame.FULLSCREEN)
    pygame.display.set_caption("Archive&Restore")
    pygame.mouse.set_visible(False)
    Small = pygame.font.Font(None, 26)
    Big = pygame.font.Font(None, 40)
    Index = 0
    After = True
    A = B = None
    Stamp = (0, 0)
    Loaded = -1
    Cache = {}
    Dirty = True
    LastCheck = 0.0
    LastKey = time.time()
    Shown = True
    Clock = pygame.time.Clock()

    def Reload(Force=False):
        nonlocal A, B, Stamp, Loaded, Dirty
        Item = Items[Index]
        if Item.get("live"):
            # one file with the original on the left and the restored picture on the right
            Now = (Mtime(Item["live"]), 0)
            if not Force and Loaded == Index and Now == Stamp:
                return
            Img = Load(Item["live"])
            if Img is None:
                return
            Half, Hgt = Img.get_width() // 2, Img.get_height()
            A = Img.subsurface((0, 0, Half, Hgt)).copy()
            B = Img.subsurface((Half, 0, Half, Hgt)).copy()
            Stamp, Loaded = Now, Index
            Cache.clear()
            Dirty = True
            return
        Now = (Mtime(Item["a"]), Mtime(Item.get("b") or ""))
        if not Force and Loaded == Index and Now == Stamp:
            return
        NewA = Load(Item["a"])
        NewB = Load(Item["b"]) if Item.get("b") else None
        if NewA is None:
            return
        if NewB is not None and NewB.get_size() != NewA.get_size():
            NewB = pygame.transform.smoothscale(NewB, NewA.get_size())
        A, B, Stamp, Loaded = NewA, NewB, Now, Index
        Cache.clear()
        Dirty = True

    def Scaled(Which):
        W, H = Screen.get_size()
        Key = (Index, Which, W, H, Stamp)
        if Key not in Cache:
            Img = B if (Which == "after" and B is not None) else A
            Z = min(1.0, W / Img.get_width(), H / Img.get_height())     # 1:1 whenever it fits, never enlarged
            Size = (max(1, int(round(Img.get_width() * Z))), max(1, int(round(Img.get_height() * Z))))
            Cache.clear()
            Cache[Key] = Img if Size == Img.get_size() else pygame.transform.smoothscale(Img, Size)
        return Cache[Key]

    def Label(Text, Font, Pos, Fg=(255, 255, 255)):
        Surf = Font.render(Text, True, Fg, (0, 0, 0))
        Screen.blit(Surf, Pos)
        return Surf.get_width()

    def Draw():
        W, H = Screen.get_size()
        Screen.fill((0, 0, 0))
        if A is None:
            Label("Waiting for the first picture... (Esc or X closes this window)", Small, (20, 20))
            pygame.display.flip()
            return
        Which = "after" if (After and B is not None) else "before"
        Img = Scaled(Which)
        Screen.blit(Img, ((W - Img.get_width()) // 2, (H - Img.get_height()) // 2))
        Item = Items[Index]
        if not Shown:
            pygame.display.flip()
            return
        if B is not None:
            Tag = "AFTER  (Q: before)" if Which == "after" else "BEFORE  (E: after)"
            Label(" " + Tag + " ", Big, (14, 12), (255, 255, 120) if Which == "after" else (150, 220, 255))
        Hint = "A/D, W/S or arrows: previous/next version"
        if B is not None:
            Hint += "   Q: before   E: after"
        Hint += "   Esc/X: back"
        Info = f" {Item.get('caption', '')}   [{Index + 1}/{len(Items)}]   {A.get_width()}x{A.get_height()}px "
        Label(Info, Small, (14, H - 58))
        Label(" " + Hint + " ", Small, (14, H - 30), (190, 190, 190))
        pygame.display.flip()

    Reload(True)
    while True:
        if not Alive(Args.parent):
            return 0
        if time.time() - LastCheck > (0.02 if Args.windowed else 0.5):
            LastCheck = time.time()
            Reload()
        for E in pygame.event.get():
            Dirty = True
            if E.type == pygame.QUIT:
                return 0
            if E.type != pygame.KEYDOWN:
                continue
            LastKey = time.time()
            K = E.key
            if K in (pygame.K_ESCAPE, pygame.K_x):
                return 0
            if K in (pygame.K_RIGHT, pygame.K_d, pygame.K_DOWN, pygame.K_s) and Index < len(Items) - 1:
                Index += 1; After = True; Reload(True)
            elif K in (pygame.K_LEFT, pygame.K_a, pygame.K_UP, pygame.K_w) and Index > 0:
                Index -= 1; After = True; Reload(True)
            elif K == pygame.K_q:
                After = False
            elif K == pygame.K_e:
                After = True
        Want = Args.windowed or time.time() - LastKey < 3.0
        if Want != Shown:
            Shown, Dirty = Want, True
        if Dirty:
            Draw()
            Dirty = False
        Clock.tick(60 if Args.windowed else 20)


if __name__ == "__main__":
    sys.exit(Main())
ARVIEWEREOF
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
        NeedSys=("${Missing[@]}"); NeedPy=0; NeedAi=0; NeedCss=0; NeedQtgmc=0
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
    # setsid: the program gets no controlling terminal, so it cannot write to the screen around the redirection
    if HasCmd setsid; then setsid "$@" >> "$RestoreLog" 2>&1 </dev/null &
    else "$@" >> "$RestoreLog" 2>&1 </dev/null &
    fi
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
            RunStep "$Label" - 0 mpv --no-config --msg-level=all=warn --no-input-terminal --dvd-device="$Src" "$Scheme://$Ix" --stream-dump="$Raw"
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
    local Src=$1 Dst=$2 Plain=${3:-} Strength=0 Chroma=0 Spot=0 Matrix="470bg" Rain=$Rainbow Model="" Fix="" Light="" Item
    local CL=$CropLeft CR=$CropRight CT=$CropTop CB=$CropBottom OW=$OutWidth OH=$OutHeight DR=$Dar CW CH
    ApplyScaler
    case $Denoise in normal) Strength=130 ;; strong) Strength=800 ;; esac
    (( Strength > 0 && DenoiseValue > 0 )) && Strength=$DenoiseValue
    Chroma=$(( Strength * ChromaPercent / 100 ))
    [[ $Spots == on ]] && Spot=$SpotsValue
    (( SrcHeight != 576 )) && Matrix="170m"
    if [[ $Plain == plain ]]; then
        Strength=0; Chroma=0; Spot=0; Rain="off"
        # the "before" picture is the whole frame of the disc, with the black borders and the disturbed lines at the
        # bottom that the restore cuts off, so that you can see what is removed. Same scale as the cropped picture.
        CW=$(( SrcWidth - CropLeft - CropRight )); CH=$(( SrcHeight - CropTop - CropBottom ))
        if (( CW > 0 && CH > 0 )); then
            OW=$(awk -v O="$OutWidth" -v S="$SrcWidth" -v C="$CW" 'BEGIN { printf "%d", int(O * S / C / 2 + 0.5) * 2 }')
            OH=$(awk -v O="$OutHeight" -v S="$SrcHeight" -v C="$CH" 'BEGIN { printf "%d", int(O * S / C / 2 + 0.5) * 2 }')
            DR=$(awk -v D="$Dar" -v SW="$SrcWidth" -v SH="$SrcHeight" -v CW="$CW" -v CH="$CH" 'BEGIN { printf "%.5f", D * (CH / CW) * (SW / SH) }')
            CL=0; CR=0; CT=0; CB=0
        fi
    else
        # never fall back to a simpler method without saying so
        for Item in "$AiModel" "$LightModel" "$RepairModel"; do
            [[ -z $Item || -f $Item ]] || { printf 'The AI model is missing: %s\n' "$Item" >> "$RestoreLog"; return 1; }
        done
        Model=$AiModel; Fix=$RepairModel; Light=$LightModel
    fi
    cat > "$Dst" <<JOBEOF
{"src": "$Src", "tff": $Tff, "field_mode": "$FieldMode", "double_rate": $DoubleRate,
 "crop": [$CL, $CR, $CT, $CB], "spots": $Spot, "denoise": $Strength,
 "denoise_chroma": $Chroma, "rainbow": "$Rain", "dar": $DR,
 "ai_model": "$Model", "repair_model": "$Fix", "ai_provider": "$AiProvider", "ai_tile": $AiTile,
 "light_model": "$Light", "repair_passes": $RepairPasses, "repair_mix": $RepairMix,
 "upscale": $Upscale, "matrix": "$Matrix",
 "out": [$OW, $OH]}
JOBEOF
}

# OutputFps  -> frame rate of the restored video (for frame number calculations)
OutputFps() {
    local Rate=$Fps
    [[ $FieldMode == bob && $DoubleRate == true ]] && Rate=$(awk -v F="$Fps" 'BEGIN { print F * 2 }')
    echo "$Rate"
}

# The live view. While a title is encoded, the encoder also rewrites one picture file for EVERY finished frame
# (original left, restored right). The live window reloads that file all the time.

# MonitorEncode <title> <position> <count> <disc name>
# Draws the live screen while the background job (BgPid) runs: progress bar and numbers in the terminal, the
# before/after pictures in the live window.
MonitorEncode() {
    local Ix=$1 Pos=$2 Count=$3 Name=$4 Cols ProgRow=7 Started=$SECONDS Wide Line Tz Left Fps Speed ViewerPid="" Spec="$LiveDir/view_spec.json" Hint Shown
    Cols=$(TermCols)
    Tz="original size"; [[ $Upscale == true ]] && Tz="${OutWidth}x${OutHeight}"
    Hint="Ctrl+C stops the job. Details: ${RestoreLog##*/}"
    [[ $LiveOn == true ]] && Hint="A live window shows every finished picture: Q original, E restored, Esc or X closes it. Ctrl+C stops the job."
    TtyQuiet
    if [[ $LiveOn == true ]]; then
        # one file that ffmpeg rewrites for every finished picture (original left, restored right)
        printf '[{"livedir":%s,"fps":%s,"every":%s,"audio":%s}]' "$(JsonStr "$LiveDir")" "$LiveFps" "$LiveEvery" "$(JsonStr "$LiveAudioFile")" > "$Spec"
        "$PyBin" "$ViewerFile" --spec "$Spec" --windowed --parent $$ >/dev/null 2>&1 &
        ViewerPid=$!
    fi
    Header
    printf 'Restoring: %s\n' "${Name:0:Cols-12}"
    printf 'Title %s (%s of %s)   fields: %s   size: %s\n' "$Ix" "$Pos" "$Count" "$FieldMode" "$Tz"
    while kill -0 "$BgPid" 2>/dev/null; do
        ReadProgress "$LiveProg" "$LiveTotal"
        if [[ $LiveOn == true && -n $ViewerPid ]]; then
            # nobody is looking any more: the encoder keeps writing pictures, so do not let them pile up
            if [[ ! -d /proc/$ViewerPid ]] || grep -q '^State:.*Z' "/proc/$ViewerPid/status" 2>/dev/null; then
                rm -f "$LiveDir"/live_*.png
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
        Shown=$Hint
        if [[ $ProgSpeed == 0.00 ]] && (( SECONDS - Started > 45 )); then
            Shown="No finished picture after $(FmtTime $(( SECONDS - Started ))). The AI probably runs on the processor, where every picture takes minutes. Ctrl+C stops the job."
        fi
        printf '\e[%d;1H\e[K%s  %s%s' "$(( ProgRow + 3 ))" "$Dim" "${Shown:0:Cols-4}" "$Reset"
        sleep 1
    done
    [[ -n $ViewerPid ]] && kill "$ViewerPid" 2>/dev/null
    TtyBack
}

# EncodePipeline: VapourSynth -> ffmpeg. Uses the variables of EncodeEpisode (it is started from there).
EncodePipeline() {
    "$PyBin" "$Vpy" 2>>"$RestoreLog" |
        ffmpeg -nostdin -hide_banner -v error -nostats -progress "$Prog" -stats_period 1 -y "${OffsetArgs[@]}" \
            -f yuv4mpegpipe -i - -i "$Src" "${LiveGraph[@]}" \
            -map 0:v:0 "${MapArgs[@]}" "${VideoArgs[@]}" "${FilterArgs[@]}" "${ColorArgs[@]}" "${ExtraArgs[@]}" "$Part" \
            "${LiveArgs[@]}" 2>>"$RestoreLog"
}

# EncodeEpisode <title> <source> <result file> <position> <count> <disc name>
EncodeEpisode() {
    local Ix=$1 Src=$2 Final=$3 Pos=${4:-1} Count=${5:-1} Name=${6:-} Vpy="$WorkDir/T$1.vpy" Job="$WorkDir/T$1.json"
    local VideoArgs=() FilterArgs=() OffsetArgs=() ColorArgs=() MapArgs=() ExtraArgs=() LiveArgs=() LiveGraph=() LiveSel=""
    local AudioMaps=(-map '1:a?') AudioCodecs=(-c:a copy)
    local Order Tz Part Prog="$WorkDir/encode_$1.prog" Rc=0 LiveMatrix OutDur
    Part="${Final%.*}.part.${Final##*.}"
    EncodeNote=""
    WriteJob "$Src" "$Job" || return 1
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

    # Live view: one extra output of the same encoder. It rewrites ONE picture file for every finished frame:
    # the original on the left, the restored frame on the right (side by side inside ffmpeg, so both always belong
    # to the same moment). The live window cuts the file in two halves. Needs a desktop session.
    LiveOn=false; LiveW=1024; LiveGraph=(); LiveEvery=1; LiveFps=$Fps; LiveAudioFile=""
    if [[ $LiveView == on ]] && [[ -t 1 ]] && PictureWindowWanted && EnsureViewer; then LiveOn=true; fi
    if [[ $LiveOn == true ]]; then
        LiveDir="$WorkDir/live_$Ix"; rm -rf "$LiveDir"; mkdir -p "$LiveDir"
        LiveH=$(awk -v W="$LiveW" -v D="$Dar" 'BEGIN { h = int(W / D / 2 + 0.5) * 2; if (h < 2) h = 2; print h }')
        LiveMatrix=bt601; [[ $Upscale == true ]] && LiveMatrix=bt709
        # with AI every picture takes long, so every one is shown; without AI it is fast, so only every 4th one
        [[ -n $AiModel || -n $LightModel || -n $RepairModel ]] || LiveEvery=4
        LiveSel=""; (( LiveEvery > 1 )) && LiveSel=",select=not(mod(n\\,$LiveEvery))"
        if [[ $LiveAudio == on ]]; then
            LiveAudioFile="$LiveDir/audio.wav"
            ( ffmpeg -nostdin -v error -y -i "$Src" -vn -map 0:a:0 -ac 1 -ar 22050 -c:a pcm_s16le -f wav "$LiveDir/audio.tmp" 2>>"$RestoreLog" \
                && mv -f "$LiveDir/audio.tmp" "$LiveAudioFile" ) &
        fi
        LiveGraph=(-filter_complex "[0:v:0]setpts=PTS-STARTPTS,scale=$LiveW:$LiveH:flags=bicubic:in_color_matrix=$LiveMatrix,format=gbrp[la];[1:v:0]setpts=PTS-STARTPTS,crop=$(( SrcWidth - CropLeft - CropRight )):$(( SrcHeight - CropTop - CropBottom )):$CropLeft:$CropTop,scale=$LiveW:$LiveH:flags=bicubic:in_color_matrix=bt601,format=gbrp[lb];[lb][la]hstack,format=rgb24${LiveSel}[live]")
        LiveArgs=(-map "[live]" -an -sn -fps_mode passthrough -c:v png -compression_level 1 -f image2 -atomic_writing 1 "$LiveDir/live_%06d.png")
    fi
    LiveProg=$Prog; LiveTotal=$Duration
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

# RebuildAdmap <damaged IFO> <VIDEO_TS folder> <result file>  -> 0 when the VOBU table was rebuilt from the video files
RebuildAdmap() {
    local Line
    Line=$(timeout 300 "${PyBin:-python3}" "$HelperFile" admap "$1" "$2" "$3" 2>&1) || { printf '%s: rebuilding the VOBU table failed: %s\n' "${1##*/}" "${Line##*$'\n'}" >> "$RestoreLog"; return 1; }
    printf '%s: the VOBU table was rebuilt from the video files (%s)\n' "${1##*/}" "${Line#ok }" >> "$RestoreLog"
    [[ $(IfoState "$3") == ok ]]
}

# IfoState <file>  -> "ok" or the reason why an IFO/BUP file is damaged
IfoState() { "${PyBin:-python3}" "$HelperFile" ifo "$1" 2>/dev/null || echo "cannot be checked"; }

# CheckDiscFiles <disc folder>  -> sets DiscFrom (the folder to read the titles from) and DamagedFiles
# Every title set has an IFO file (its table of contents) and a BUP backup of it. If a read error during
# the archive damaged an IFO, the title set cannot be opened ("ifoRead_... failed"). When the BUP copy is
# fine, a folder of links with the BUP in place of the broken IFO is used instead.
CheckDiscFiles() {
    local Root=$1 Dir F Base Bup Item Name State Fixed=() Bad=()
    DiscFrom=$Root; DamagedFiles=()
    [[ -d $Root ]] || return 0
    Dir=$(find "$Root" -maxdepth 1 -type d -iname VIDEO_TS | head -n 1)
    [[ -n $Dir ]] || return 0
    while IFS= read -r F; do
        Name=${F##*/}
        State=$(IfoState "$F")
        [[ $State == ok ]] && continue
        Base=${Name%.*}
        Bup=$(find "$Dir" -maxdepth 1 -type f -iname "$Base.bup" | head -n 1)
        if [[ -n $Bup && $(IfoState "$Bup") == ok ]]; then
            Fixed+=("$F|$Bup")
            printf '%s %s; its backup copy is used instead\n' "$Name" "$State" >> "$RestoreLog"
        elif [[ $State == *VOBU_ADMAP* ]] && { Info "$Name: the table is damaged, rebuilding it from the video files..."; true; } && mkdir -p "$WorkDir/rebuilt" && RebuildAdmap "$F" "$Dir" "$WorkDir/rebuilt/$Name"; then
            Fixed+=("$F|$WorkDir/rebuilt/$Name|rebuilt")
            printf '%s %s and has no usable backup; a rebuilt copy is used instead\n' "$Name" "$State" >> "$RestoreLog"
        else
            Bad+=("$Name")
            printf '%s %s and has no usable backup\n' "$Name" "$State" >> "$RestoreLog"
        fi
    done < <(find "$Dir" -maxdepth 1 -type f -iname '*.ifo' | sort)
    if (( ${#Fixed[@]} )); then
        rm -rf "$WorkDir/fixed"; mkdir -p "$WorkDir/fixed/VIDEO_TS"
        while IFS= read -r F; do ln -s "$F" "$WorkDir/fixed/VIDEO_TS/${F##*/}"; done < <(find "$Dir" -maxdepth 1 -type f)
        for Item in "${Fixed[@]}"; do
            Name=${Item%%|*}; Name=${Name##*/}
            Bup=${Item#*|}; Bup=${Bup%%|*}
            rm -f "$WorkDir/fixed/VIDEO_TS/$Name"
            cp "$Bup" "$WorkDir/fixed/VIDEO_TS/$Name"
            if [[ $Item == *"|rebuilt" ]]; then      # the backup copy has to say the same
                for F in "$WorkDir/fixed/VIDEO_TS/${Name%.*}".[Bb][Uu][Pp]; do
                    [[ -e $F || -L $F ]] && { rm -f "$F"; cp "$Bup" "$F"; }
                done
            fi
        done
        DiscFrom="$WorkDir/fixed"
    fi
    DamagedFiles=("${Bad[@]}")
}

# ---------------------------------------------------------------- Fix DVD folder
# Writes a repaired copy of a DVD folder. The VOB files hold the video, but they are only raw pieces:
# which pieces belong together, in which order and how long they are is written in the IFO files. Without a
# valid IFO most tools fail, and playing a single VOB jumps and shows a wrong length (the time stamps restart
# at every cell). A player that follows the whole folder can often cope with a damaged IFO, tools like
# ffmpeg cannot.
# What it does: copies the folder, checks every IFO and BUP, replaces a damaged IFO by its BUP (and a damaged
# BUP by its IFO), and checks the result.
# TODO: when IFO and BUP are both damaged, rebuild the IFO from the VOB files: read the navigation packs
#       (DSI/PCI) of every VOB to rebuild the cell table (VTS_C_ADT), the VOBU table (VTS_VOBU_ADMAP) and the
#       program chains (VTS_PGCIT). Menus cannot be recovered that way, only the titles.
FixOneDvd() {
    local Src=$1 Out=$2 Dir F Base Name State Bup BupState NOk=0 NFix=0 NRebuilt=0 Lost=() Report Count
    Report="$Out/fix_report.txt"
    Dir=$(find "$Src" -maxdepth 1 -type d -iname VIDEO_TS | head -n 1)
    [[ -n $Dir ]] || { Fail "No VIDEO_TS folder in $Src"; Pause; return 1; }
    mkdir -p "$Out" || { Fail "The folder $Out cannot be created."; Pause; return 1; }
    # A copy from an earlier try can be read-only (the copy took the read-only rights of the disc files along):
    # make everything in the target writable first, and do not copy the read-only rights again.
    chmod -R u+rwX "$Out" 2>/dev/null
    printf 'Fix DVD folder: %s -> %s (%s)\n' "$Src" "$Out" "$(date '+%F %T')" > "$Report" 2>/dev/null || {
        Fail "Cannot write into $Out (no permission). Choose another folder or remove the old copy."; Pause; return 1; }
    WatchLabel="Copying the folder"; WatchTotal=$(SourceBytes "$Dir")
    if ! RunWatched "$Out" "$Report" cp -r --no-preserve=mode,ownership -- "$Dir" "$Out/"; then
        Fail "The copy failed (not enough space, or no permission?). The last lines of the report:"
        tail -n 4 "$Report" 2>/dev/null
        Pause; return 1
    fi
    [[ -d $Src/AUDIO_TS ]] && cp -r --no-preserve=mode,ownership -- "$Src/AUDIO_TS" "$Out/" 2>/dev/null
    chmod -R u+rwX "$Out" 2>/dev/null
    Dir=$(find "$Out" -maxdepth 1 -type d -iname VIDEO_TS | head -n 1)
    while IFS= read -r F; do
        Name=${F##*/}; Base=${Name%.*}
        State=$(IfoState "$F")
        Bup=$(find "$Dir" -maxdepth 1 -type f -iname "$Base.bup" | head -n 1)
        BupState="missing"; [[ -n $Bup ]] && BupState=$(IfoState "$Bup")
        if [[ $State == ok ]]; then
            NOk=$(( NOk + 1 ))
            if [[ -n $Bup && $BupState != ok ]]; then
                cp "$F" "$Bup"; printf '%s: the backup copy was damaged and was made again from the IFO\n' "$Name" >> "$Report"
            fi
        elif [[ $BupState == ok ]]; then
            cp "$Bup" "$F"; NFix=$(( NFix + 1 ))
            printf '%s %s: replaced by its backup copy\n' "$Name" "$State" >> "$Report"
        elif [[ $State == *VOBU_ADMAP* ]] && RebuildAdmap "$F" "$Dir" "$TempRoot/rebuilt_$Name"; then
            cp "$TempRoot/rebuilt_$Name" "$F"; [[ -n $Bup ]] && cp "$TempRoot/rebuilt_$Name" "$Bup"
            NRebuilt=$(( NRebuilt + 1 )); printf '%s %s: the VOBU table was rebuilt from the video files\n' "$Name" "$State" >> "$Report"
        else
            Lost+=("$Name"); printf '%s %s and the backup is not usable (%s)\n' "$Name" "$State" "$BupState" >> "$Report"
        fi
    done < <(find "$Dir" -maxdepth 1 -type f -iname '*.ifo' | sort)
    Header
    Good "$NOk table-of-contents file(s) were fine"
    (( NFix )) && Good "$NFix repaired from the backup copy"
    (( NRebuilt )) && Good "$NRebuilt rebuilt from the video files (the damaged table of contents of the disc)"
    for Name in "${Lost[@]}"; do Bad "$Name is damaged and cannot be repaired (no usable backup)"; done
    if HasCmd lsdvd; then
        Count=$(lsdvd "$Out" 2>/dev/null | grep -c '^Title:')
        if (( Count > 0 )); then Good "The repaired folder lists $Count title(s)"; else Bad "The repaired folder still cannot be read as a DVD"; fi
    fi
    ReportVobs "$Dir" || true
    if (( ${#Lost[@]} )); then
        printf '\n     The video files (VOB) are untouched, but without a table of contents the affected titles\n'
        printf '     cannot be played as a DVD. Making the archive again with the rescue copy can fix it.\n'
    fi
    printf '\n     Result: %s\n     Report: %s\n' "$Out" "$Report"
    (( ${#Lost[@]} == 0 ))
}

# ReportVobs <VIDEO_TS folder>  -> tells whether the video files have empty spots or are still encrypted
ReportVobs() {
    local Dir=$1 Line Name Sectors Zero Gaps Packs Scr Detail Shown="" Errs More=0 Encrypted=0 Problem=0 Files=()
    mapfile -t Files < <(find "$Dir" -maxdepth 1 -type f -iname '*.vob' | sort)
    (( ${#Files[@]} )) || return 0
    Info "Checking the video files for empty spots and for encryption (can take a while)..."
    while IFS= read -r Line; do
        IFS='|' read -r Name Sectors Zero Gaps Packs Scr Detail <<< "$Line"
        if (( Scr > 0 )); then
            Problem=1
            if [[ -n $Shown ]]; then More=$(( More + 1 )); continue; fi
            Bad "$Name: $Scr of $Packs sectors carry the encryption flag."
            if [[ -z $Shown ]]; then
                Shown=1
                Info "Detail: $Detail"
                Errs=$(timeout 90 ffmpeg -nostdin -v error -t 20 -i "$Dir/$Name" -f null - 2>&1 < /dev/null | grep -c .)
                if (( Errs > 20 )); then
                    Bad "Test: ffmpeg finds $Errs errors in the first 20 seconds. The data really is still encrypted."
                    Encrypted=1
                else
                    Good "Test: ffmpeg decodes the first 20 seconds with $Errs error(s). The flag is a false alarm, the data is readable."
                fi
            fi
        elif (( Zero > 0 )); then
            Problem=1; Warn "$Name: $Zero empty sectors in $Gaps spots ($(FmtSize $(( Zero * 2048 )))), probably unreadable places of the disc. Playing shows blocks there."
        else
            Good "$Name: complete ($(FmtSize $(( Sectors * 2048 ))), nothing empty, not encrypted)"
        fi
    done < <("$PyBin" "$HelperFile" vobscan "${Files[@]}" 2>/dev/null)
    (( More )) && Warn "$More more video file(s) show the same pattern."
    if (( Encrypted )); then
        Info "This copy still contains encrypted sectors. Opened as a DVD folder (VLC, or ffmpeg with libdvdcss) they are decrypted on the fly;"
        Info "read as single files they show blocks and stutter. If a restore shows blocks, make the copy again from the disc drive."
    fi
    return "$Problem"
}

RunFixDvd() {
    local Found Last Src Out Name Fail=0
    Header
    printf 'Repair the table of contents of an archived DVD folder.\n\n'
    printf 'A damaged table of contents (IFO files) makes titles unreadable, jumpy or wrongly timed.\n'
    printf 'A repaired copy of the whole VIDEO_TS folder is written; the original is not touched.\n\n'
    Last=$(GetConfig LastInput)
    AskText "Path to the DVD folder:" "$Last"
    InputPath=${Answer//\'/}
    InputPath=${InputPath%\"}; InputPath=${InputPath#\"}; InputPath=${InputPath/#\~/$HOME}
    [[ -n $InputPath ]] || return 1
    mapfile -t Found < <(DiscoverDiscs "$InputPath")
    (( ${#Found[@]} )) || { Fail "No DVD folder found in: $InputPath"; Pause; return 1; }
    SetConfig LastInput "$InputPath"
    for Src in "${Found[@]}"; do
        if [[ -f $Src ]]; then Warn "$Src is an ISO file. Only folders can be repaired."; continue; fi
        Name=$(SafeName "$Src")
        Header
        AskText "Where should the repaired copy of $Name go?" "${Src%/}-fixed"
        Out=${Answer/#\~/$HOME}
        [[ -n $Out ]] || continue
        RestoreLog="$TempRoot/fix.log"; : > "$RestoreLog"
        FixOneDvd "$Src" "$Out" || Fail=1
        Pause
    done
    return $Fail
}

# ProbeTitle <mkv> <title> <meta file>  (uses CropFlag of PrepareTitles)
ProbeTitle() {
    "$PyBin" "$HelperFile" probe "$1" --json "$WorkDir/titles.json" --ix "$2" --deint "$Deint" --cut-bottom "$CutBottom" \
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
                if (( ${#DamagedFiles[@]} )); then
                    printf '     Damaged files on this disc: %s\n     The archive has read errors there. Make the archive again with the rescue copy.\n' "${DamagedFiles[*]}"
                fi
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
    local Vpy="${1%.json}.vpy" M
    "$PyBin" "$HelperFile" vpy "$1" "$Vpy" 2>>"$RestoreLog"
    # The frames come without a color tag, so ffmpeg would guess BT.601 for every picture. The data is BT.709 when
    # the picture was enlarged and stays BT.601 otherwise: say which, or the colors of the pictures do not match.
    M=$("$PyBin" -c 'import json, sys; print("bt709" if json.load(open(sys.argv[1]))["upscale"] else "bt601")' "$1" 2>/dev/null || echo bt601)
    env ARCHIVE_START="$2" ARCHIVE_END="$2" "$PyBin" "$Vpy" 2>>"$RestoreLog" |
        ffmpeg -nostdin -v error -y -f yuv4mpegpipe -i - -frames:v 1 \
            -vf "scale=in_color_matrix=$M:in_range=limited,format=rgb24" "$3" 2>>"$RestoreLog"
}

# ---------------------------------------------------------------- previews and the comparison lab
# One picture is enough to judge a setting: the program picks a sharp, well lit moment of the title,
# renders it with different settings (a full VapourSynth run of a single frame) and shows every result as
# one full picture in the picture window. The pictures are temporary and deleted after viewing, unless
# "Keep the preview pictures" is on.

ScalerName() {
    case $1 in
        anime) echo "AI anime sharp" ;; anime-clean) echo "AI anime clean" ;; real) echo "AI real detailed" ;;
        real-smooth) echo "AI real smooth" ;; anime6b) echo "AI anime 6B" ;; x4plus) echo "AI general big (x4plus)" ;; general) echo "AI general small (v3)" ;; classic) echo "Classic Spline36" ;;
        *) echo "Not enlarged" ;;
    esac
}

# ScalerReady <scaler>  -> 0 when its model is on this computer
ScalerReady() { ( Scaler=$1; ApplyScaler; [[ -f $AiModel ]] ); }
RepairReady() { ( Repair=$1; ApplyScaler; [[ -f $RepairModel ]] ); }
LightReady() { ( RepairLight=on; ApplyScaler; [[ -f $LightModel ]] ); }

# ModelsMissing  -> 0 when at least one AI model of the whole catalog is not on this computer
ModelsMissing() {
    local S R
    for S in anime anime-clean anime6b real real-smooth x4plus general; do ScalerReady "$S" || return 0; done
    LightReady || return 0
    for R in strong65 strong2; do RepairReady "$R" || return 0; done
    return 1
}

# PickPreviewTime <title>  -> second of a good picture (uses Duration of the title)
PickPreviewTime() { PickPreviewTimes "$1" 1; }

# PickPreviewTimes <title> [count]  -> prints the moments (seconds), one per line; count defaults to PreviewCount
PickPreviewTimes() {
    local N=${2:-$PreviewCount} T
    while IFS= read -r T; do
        [[ $T =~ ^[0-9]+$ ]] && echo "$T"
    done < <("$PyBin" "$HelperFile" pick "$WorkDir/T$1.src.mkv" "$Duration" "$N" 2>>"$RestoreLog")
}

# RenderTile <title> <second> <png> [Name=Value | plain]...  -> one frame with the settings changed as listed
RenderTile() {
    local Ix=$1 T=$2 Png=$3; shift 3
    (
        local A Mode="" Rate N
        # shellcheck disable=SC1090
        source "$WorkDir/T$Ix.meta"
        for A in "$@"; do
            if [[ $A == plain ]]; then Mode=plain; else printf -v "${A%%=*}" '%s' "${A#*=}"; fi
        done
        Rate=$(OutputFps)
        N=$(awk -v T="$T" -v R="$Rate" 'BEGIN { printf "%d", T * R }')
        WriteJob "$WorkDir/T$Ix.src.mkv" "${Png%.png}.json" "$Mode" || exit 1
        RenderFrame "${Png%.png}.json" "$N" "$Png"
    )
}
# ViewPictures "<before png>|<after png>|<caption>"...
# Opens the picture window: one picture (version) at a time in full resolution. A/D or arrows (also W/S): previous/next
# version, Q: before, E: after, Esc or X: back. A picture without a before picture is shown alone.
# Returns 1 when there is no desktop session or the window cannot be installed.
ViewPictures() {
    local Items=("$@") I A B Cap Spec="$TempRoot/view_spec.json" Sep=""
    if ! PictureWindowWanted; then
        Header
        Warn "Pictures are shown in their own window and need a desktop session. None was found, so nothing can be shown."
        Pause; return 1
    fi
    EnsureViewer || { Header; Warn "The picture window is not available. Details: $TempRoot/pip.log"; Pause; return 1; }
    {
        printf '['
        for I in "${!Items[@]}"; do
            IFS='|' read -r A B Cap <<< "${Items[$I]}"
            [[ -n $A ]] || { A=$B; B=""; }
            printf '%s{"a":%s,"b":%s,"caption":%s}' "$Sep" "$(JsonStr "$A")" "$(JsonStr "$B")" "$(JsonStr "$Cap")"; Sep=","
        done
        printf ']'
    } > "$Spec"
    Header
    Info "The picture window is open (full screen)."
    printf '     A/D or arrows: previous/next version   Q: before   E: after   Esc or X: back\n'
    "$PyBin" "$ViewerFile" --spec "$Spec" --parent $$ >> "$RestoreLog" 2>&1 || Warn "The picture window stopped with an error. Details: $RestoreLog"
    return 0
}

# FinishPreview  -> deletes the temporary pictures, or keeps them next to the results
FinishPreview() {
    local Keep="$OutputDir/$DiscShown/Preview"
    if [[ $KeepPreviews == true ]]; then
        mkdir -p "$Keep"
        cp -r "$WorkDir/preview/." "$Keep/"
        Info "The pictures are saved in: $Keep"
        Pause
    fi
    rm -rf "$WorkDir/preview"
}

PreparePreview() {
    if [[ $PreviewClip != off ]]; then
        rm -rf "$WorkDir/preview"; mkdir -p "$WorkDir/preview/tiles" "$WorkDir/preview/clips"
        return 0
    fi
    if ! PictureWindowWanted; then
        Header
        Warn "Pictures are shown in their own window and need a desktop session. None was found here."
        Pause; return 1
    fi
    EnsureViewer || { Header; Warn "The picture window is not available."; Pause; return 1; }
    EnsureScaler || Pause
    rm -rf "$WorkDir/preview"; mkdir -p "$WorkDir/preview/tiles"
}

# PreviewTitles  -> one picture per selected title: original next to restored
# PreviewTitles  -> one picture per selected title: original (Q) and restored (E)
# RenderClipPair <title> <second> <length> <result>  -> a clip with the original on the left and the restored video on
# the right (same moment, with the sound of the original). Shows the progress; Esc or X cancels (returns 1).
RenderClipPair() {
    local Ix=$1 T=$2 Len=$3 Out=$4 Dir="$WorkDir/preview" Json Vpy Prog Rest Rate Start First Count Pid Pct Us Tick=0 Begin=$SECONDS M W H CW CH
    local KeyTimeout=0.5
    Json="$Dir/tiles/clip_$Ix.json"; Vpy="${Json%.json}.vpy"; Prog="$Dir/tiles/clip_$Ix.progress"; Rest="$Dir/tiles/clip_$Ix.mkv"
    # shellcheck disable=SC1090
    source "$WorkDir/T$Ix.meta"
    Rate=$(OutputFps)
    Start=$(awk -v T="$T" -v L="$Len" -v D="${Duration%.*}" 'BEGIN { s = T - L / 2; if (s + L > D) s = D - L; if (s < 0) s = 0; printf "%.2f", s }')
    First=$(awk -v S="$Start" -v R="$Rate" 'BEGIN { printf "%d", S * R }')
    Count=$(awk -v L="$Len" -v R="$Rate" 'BEGIN { printf "%d", L * R }')
    WriteJob "$WorkDir/T$Ix.src.mkv" "$Json" "" || return 1
    "$PyBin" "$HelperFile" vpy "$Json" "$Vpy" 2>>"$RestoreLog" || return 1
    : > "$Prog"; rm -f "$Rest"
    ( env ARCHIVE_START="$First" ARCHIVE_END="$(( First + Count - 1 ))" "$PyBin" "$Vpy" 2>>"$RestoreLog" |
        ffmpeg -nostdin -v error -y -progress "$Prog" -f yuv4mpegpipe -i - -c:v libx264 -preset veryfast -crf 14 "$Rest" 2>>"$RestoreLog" ) &
    Pid=$!; BgPid=$Pid
    TtyQuiet
    while kill -0 "$Pid" 2>/dev/null; do
        Tick=$(( Tick + 1 ))
        Us=$(grep -a '^out_time_us=' "$Prog" 2>/dev/null | tail -n 1 | cut -d= -f2)
        Pct=$(awk -v U="${Us:-0}" -v L="$Len" 'BEGIN { p = U / 1000000 / L * 100; if (p < 0) p = 0; if (p > 100) p = 100; printf "%d", p }')
        printf '\r\e[K  %s Clip at %s s, %s s long: %s percent, %s s elapsed.   Esc or X cancels.' "${Spin[Tick % ${#Spin[@]}]}" "$T" "$Len" "$Pct" "$(( SECONDS - Begin ))"
        ReadKey
        if [[ $KeyName == Back ]]; then KillTree "$Pid"; wait "$Pid" 2>/dev/null; BgPid=""; printf '\r\e[K'; TtyBack; return 1; fi
    done
    wait "$Pid" 2>/dev/null; BgPid=""
    printf '\r\e[K'; TtyBack
    [[ -s $Rest ]] || return 1
    M=$("$PyBin" -c 'import json, sys; print("bt709" if json.load(open(sys.argv[1]))["upscale"] else "bt601")' "$Json" 2>/dev/null || echo bt601)
    W=960; H=$(awk -v W="$W" -v D="$Dar" 'BEGIN { h = int(W / D / 2 + 0.5) * 2; if (h < 2) h = 2; print h }')
    CW=$(( SrcWidth - CropLeft - CropRight )); CH=$(( SrcHeight - CropTop - CropBottom ))
    ffmpeg -nostdin -v error -y -i "$Rest" -ss "$Start" -t "$Len" -i "$WorkDir/T$Ix.src.mkv" \
        -filter_complex "[0:v]setpts=PTS-STARTPTS,scale=$W:$H:flags=bicubic:in_color_matrix=$M:in_range=limited,format=gbrp[a];[1:v]setpts=PTS-STARTPTS,crop=$CW:$CH:$CropLeft:$CropTop,scale=$W:$H:flags=bicubic:in_color_matrix=bt601,format=gbrp[b];[b][a]hstack,format=yuv420p[v]" \
        -map "[v]" -map "1:a:0?" -c:v libx264 -preset veryfast -crf 18 -c:a aac -b:a 160k -shortest "$Out" 2>>"$RestoreLog" || return 1
    [[ -s $Out ]]
}

# PlayClips <clip>...  -> plays the clips (looping) in the first video player that is installed
PlayClips() {
    local Player=""
    for Player in mpv vlc ffplay; do HasCmd "$Player" && break; Player=""; done
    Header
    if [[ -z $Player ]]; then
        Warn "No video player found (mpv, vlc or ffplay). The clips are here, open them yourself:"
        printf '     %s\n' "$@"
        Pause; return 0
    fi
    Info "Playing the clips in $Player: the original is on the left, the restored video on the right."
    case $Player in
        mpv)    printf '     In mpv: > and < switch the clip, Q closes the player.\n'
                mpv --loop-playlist=inf --force-window=immediate --title="Archive&Restore preview: original left, restored right" "$@" >/dev/null 2>&1 ;;
        vlc)    printf '     Close the VLC window when you are done.\n'; vlc --loop "$@" >/dev/null 2>&1 ;;
        ffplay) printf '     In ffplay: Q closes the window.\n'; ffplay -loop 0 -window_title "Archive&Restore preview" "$1" >/dev/null 2>&1 ;;
    esac
}

PreviewTitles() {
    local Ix T Times=() M=0 Dir="$WorkDir/preview" Items=() N=0 Clips=() ClipFile
    PreparePreview || return 1
    Header
    printf 'Making the preview pictures...\n\n'
    for Ix in "${SelectedTitles[@]}"; do
        N=$(( N + 1 ))
        # shellcheck disable=SC1090
        source "$WorkDir/T$Ix.meta"
        printf '\r\e[K  Title %s (%s of %s): looking for a good picture...' "$Ix" "$N" "${#SelectedTitles[@]}"
        mapfile -t Times < <(PickPreviewTimes "$Ix")
        (( ${#Times[@]} )) || Times=($(( ${Duration%.*} / 3 )))
        for T in "${Times[@]}"; do
            M=$(( M + 1 ))
            if [[ $PreviewClip != off ]]; then
                ClipFile="$Dir/clips/Title${Ix}_${M}_at${T}s.mkv"
                printf '\r\e[K'
                if RenderClipPair "$Ix" "$T" "$PreviewClip" "$ClipFile"; then Clips+=("$ClipFile")
                else Warn "Title $Ix: the clip at $T s was cancelled or could not be made. Details: $RestoreLog"; fi
                continue
            fi
            printf '\r\e[K  Title %s (%s of %s): rendering at %s s...' "$Ix" "$N" "${#SelectedTitles[@]}" "$T"
            RenderTile "$Ix" "$T" "$Dir/tiles/Title${Ix}_${M}_original.png" plain Scaler=classic
            RenderTile "$Ix" "$T" "$Dir/tiles/Title${Ix}_${M}_restored.png"
            if [[ -s $Dir/tiles/Title${Ix}_${M}_original.png && -s $Dir/tiles/Title${Ix}_${M}_restored.png ]]; then
                Items+=("$Dir/tiles/Title${Ix}_${M}_original.png|$Dir/tiles/Title${Ix}_${M}_restored.png|Title $Ix at $(FmtTime "$T"): original (Q) and restored (E)")
            else
                Warn "Title $Ix: the picture could not be made. Details: $RestoreLog"
            fi
        done
    done
    printf '\r\e[K'
    if (( ${#Clips[@]} )); then PlayClips "${Clips[@]}"
    elif (( ${#Items[@]} )); then ViewPictures "${Items[@]}"; fi
    FinishPreview
}

# LabAxis <scalers|cleaning|fields>  -> fills LabLabels and LabVars (the changes of every tile)
# LabAxis <scalers|repair|cleaning|fields>  -> fills LabLabels and LabVars (the changes of every tile)
LabAxis() {
    local S
    LabLabels=(); LabVars=()
    case $1 in
        scalers)
            LabLabels+=("Classic Spline36 + your settings");     LabVars+=("Scaler=classic")
            for S in anime anime-clean anime6b real real-smooth x4plus general; do
                ScalerReady "$S" || continue
                LabLabels+=("$(ScalerName "$S") + your settings"); LabVars+=("Scaler=$S")
            done ;;
        repair)
            LabLabels+=("No AI repair");                          LabVars+=("Repair=off RepairLight=off")
            LightReady          && { LabLabels+=("Light repair only");        LabVars+=("Repair=off RepairLight=on"); }
            RepairReady strong65 && { LabLabels+=("Strong 85 percent");       LabVars+=("Repair=strong85 RepairLight=off");
                                      LabLabels+=("Strong 65 percent");       LabVars+=("Repair=strong65 RepairLight=off");
                                      LabLabels+=("Strong 45 percent");       LabVars+=("Repair=strong45 RepairLight=off"); }
            LightReady && RepairReady strong65 && { LabLabels+=("Light + strong 65 percent (recommended)"); LabVars+=("Repair=strong65 RepairLight=on");
                                      LabLabels+=("Light + strong 45 percent"); LabVars+=("Repair=strong45 RepairLight=on"); }
            RepairReady strong2 && { LabLabels+=("Strongest (strong twice)"); LabVars+=("Repair=strong2 RepairLight=off"); } ;;
        cleaning)
            LabLabels+=("No cleaning");                          LabVars+=("Denoise=off Spots=off Rainbow=off")
            LabLabels+=("Noise on");                             LabVars+=("Denoise=normal Spots=off Rainbow=off")
            LabLabels+=("Noise strong (real footage)");          LabVars+=("Denoise=strong Spots=off Rainbow=off")
            LabLabels+=("Noise + dropouts");                     LabVars+=("Denoise=normal Spots=on Rainbow=off")
            LabLabels+=("Noise + dropouts + rainbows");          LabVars+=("Denoise=normal Spots=on Rainbow=decross") ;;
        fields)
            LabLabels+=("Fields untouched");                     LabVars+=("FieldMode=progressive")
            LabLabels+=("Fields re-paired");                     LabVars+=("FieldMode=match")
            LabLabels+=("Deinterlaced");                         LabVars+=("FieldMode=bob") ;;
    esac
}

# LabSheet <axis> <title> <second>  -> builds one sheet; prints its path and caption (separated by |)
# LabRender <axis> <title> <second> <original png>  -> adds one picture per version to LabItems
LabRender() {
    local Axis=$1 Ix=$2 T=$3 Orig=$4 Dir="$WorkDir/preview" I V=() Png Count Name
    LabAxis "$Axis"
    case $Axis in scalers) Name="enlarging method" ;; repair) Name="AI repair" ;; cleaning) Name="cleaning" ;; *) Name="fields" ;; esac
    Count=${#LabLabels[@]}
    for I in "${!LabLabels[@]}"; do
        printf '\r\e[K  %s: picture %s of %s (%s)...' "$Name" "$(( I + 1 ))" "$Count" "${LabLabels[$I]}"
        Png="$Dir/tiles/${Axis}_${LabMoment}_$I.png"
        IFS=' ' read -ra V <<< "${LabVars[$I]}"
        RenderTile "$Ix" "$T" "$Png" "${V[@]}"
        if [[ -s $Png ]]; then LabItems+=("$Orig|$Png|Test $Name at $(FmtTime "$T"): ${LabLabels[$I]}   (everything else as in your settings)"); else Warn "Skipped: ${LabLabels[$I]}"; fi
    done
}
# CompareLab  -> try the options on one picture of the first selected title
# CompareLab  -> try the options on one picture of the first selected title
# CompareLab  -> try the options on one picture of the first selected title. Every version is one full picture:
# A/D switch between the versions, Q shows the original, E the version.
CompareLab() {
    local Ix=${SelectedTitles[0]} T Times=() Axis Axes=() Orig=""
    LabItems=(); LabMoment=0
    MenuStart=0
    MenuHelp=("CHANGES: only the enlarging method (classic, then every AI upscaler on this computer).\nKEPT as in your settings: AI repair, cleaning, fields, size." \
              "CHANGES: only the AI repair (none, light, strong 85 / 65 / 45 percent, with and without the light one, strongest).\nKEPT as in your settings: upscaler, cleaning, fields, size." \
              "CHANGES: only the cleaning (none, noise on, noise strong, noise + dropouts, noise + dropouts + rainbows).\nKEPT as in your settings: upscaler, AI repair, fields, size." \
              "CHANGES: only how the interlacing is handled (untouched, re-paired, deinterlaced).\nKEPT as in your settings: upscaler, AI repair, cleaning, size." \
              "Runs the four tests above one after the other (four times as long). It does NOT combine them: every picture still changes only one thing.")
    Menu "Comparison lab\n\nOrder of the steps in the real restore: 1 rainbows, 2 fields, 3 dropouts, 4 noise, 5 AI repair, 6 AI enlarging (the last restoring step), then one final resize to the exact size.\n\nEvery test changes ONE of these steps and keeps the others as in your settings. It uses title $Ix and picks a sharp, well lit moment. A/D switch between the pictures, Q shows the original, E the restored one. One picture takes seconds on a graphics card and minutes on the processor." \
        "Enlarging method: classic and every AI upscaler" "AI repair: none, light, strong in several strengths, strongest" "Cleaning: noise, dropouts, rainbows" "Fields: how interlacing is handled" "All four tests, one after the other" || return 0
    case $MenuChoice in 0) Axes=(scalers) ;; 1) Axes=(repair) ;; 2) Axes=(cleaning) ;; 3) Axes=(fields) ;; 4) Axes=(scalers repair cleaning fields) ;; esac
    PreparePreview || return 1
    if [[ ${Axes[0]} == scalers || ${Axes[0]} == repair ]] && ModelsMissing; then
        if AskYesNo "Not every AI model is on this computer yet, so some pictures would be missing.\n\nDownload all of them now? (about 2 GB; the programs keep only the few files they need)"; then
            "$PyBin" -c "import onnxruntime, py7zr" 2>/dev/null || InstallAi
            if "$PyBin" -c "import onnxruntime, py7zr" 2>/dev/null; then
                Header; DownloadScaler models; DownloadScaler swinir; DownloadScaler dejpeg; DownloadScaler anime6b; DownloadScaler x4plus; DownloadScaler general
            fi
        fi
    fi
    # shellcheck disable=SC1090
    source "$WorkDir/T$Ix.meta"
    Header
    printf 'Making the comparison pictures...\n\n'
    mapfile -t Times < <(PickPreviewTimes "$Ix")
    (( ${#Times[@]} )) || Times=($(( ${Duration%.*} / 3 )))
    for T in "${Times[@]}"; do
        LabMoment=$(( LabMoment + 1 ))
        Orig="$WorkDir/preview/tiles/original_$LabMoment.png"
        RenderTile "$Ix" "$T" "$Orig" plain Scaler=classic
        for Axis in "${Axes[@]}"; do LabRender "$Axis" "$Ix" "$T" "$Orig"; done
    done
    printf '\r\e[K'
    if (( ${#LabItems[@]} )); then
        ViewPictures "${LabItems[@]}"
    else
        Warn "No picture could be made. Details: $RestoreLog"; Pause
    fi
    FinishPreview
}

# SettingsAndPreview  -> change settings and look at the result without encoding
SettingsAndPreview() {
    local Pos=0
    while true; do
        MenuStart=$Pos
        MenuHelp=("One picture per title: the original next to the restored version with the current settings." \
                  "Try the options on one picture, one step at a time (enlarging, AI repair, cleaning, fields). Every test changes only one thing." \
                  "Go through the picture options one by one. Every option is explained." \
                  "Fine-tune single values: noise strength, encoder, AI device, live window, ...")
        Menu "Settings and preview\n\n$(SettingsSummary)" \
            "Preview: original next to restored" \
            "Comparison lab: try all options on one picture" \
            "Customize" \
            "Advanced settings" \
            "Back" || return 0
        Pos=$MenuChoice
        case $MenuChoice in
            0) PreviewTitles ;;
            1) CompareLab ;;
            2) CustomizeSettings && SaveSettings ;;
            3) AdvancedSettings ;;
            4) return 0 ;;
        esac
    done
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
    CheckDiscFiles "$Src"
    if ! ScanDisc "$DiscFrom"; then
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
        PrepareTitles "$DiscFrom" || { Pause; return 1; }
        MenuStart=0
        MenuHelp=("Starts the restoration of all selected titles. A progress bar and a live before/after picture are shown while it runs." \
                  "Change the settings and look at the result on a single picture before the long encode: a preview and a comparison lab for every option." \
                  "Do not process this disc.")
        Menu "Disc: $Name  (${#SelectedTitles[@]} title(s) ready)\n\n$(SettingsSummary)" \
            "Encode now" \
            "Settings and preview" \
            "Skip this disc" || return 0
        case $MenuChoice in
            0) EnsureScaler || Pause; break ;;
            1) SettingsAndPreview ;;
            2) return 0 ;;
        esac
    done

    RestoreSummary+=("$Name")
    [[ $DiscFrom != "$Src" ]] && RestoreSummary+=("  ! A damaged table of contents on the disc was replaced by its backup copy")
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
    local Items=("Use these settings" "Use the recommended settings" "Customize" "Advanced settings")
    MenuHelp=("Continue with the settings shown above." \
              "Reset everything to the recommended values and continue." \
              "Go through the picture options one by one. Every option is explained." \
              "Fine-tune single values: noise strength, encoder, AI device, live window, ...")
    Menu "How should the discs be restored?\n\n$(SettingsSummary)" "${Items[@]}" || return 1
    case $MenuChoice in
        1) SetDefaultSettings ;;
        2) CustomizeSettings || return 1 ;;
        3) AdvancedSettings ;;
    esac
    SaveSettings
    if EnsureScaler; then
        CheckAiDevice ask || return 1
    else
        Pause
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
EditSettings() {
    local Pos=0
    while true; do
        MenuStart=$Pos
        MenuHelp=("Go through the picture options one by one. Every option is explained."
                  "Fine-tune single values: noise strength, encoder, AI device, live window, ..."
                  "Back to the values the program recommends.")
        Menu "Saved settings\n\n$(SettingsSummary)" "Customize" "Advanced settings" "Reset everything to the recommended defaults" || return 0
        Pos=$MenuChoice
        case $MenuChoice in
            0) CustomizeSettings && SaveSettings ;;
            1) AdvancedSettings ;;
            2) SetDefaultSettings; SaveSettings; Info "Defaults restored."; Pause ;;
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
import sys, os, re, json, shlex, subprocess, argparse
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


def HeadSwitch(Video, W, H, Duration, Bottom):
    # VHS head switching noise: a band of lines at the very bottom whose pixels are shifted sideways, so every one of them
    # differs strongly from the line two above it (the same field). It sits at the same place in the whole tape. Looks
    # at 14 pictures spread over the title and returns the number of lines to cut (0 = nothing found).
    import numpy as np
    Rows = 64
    Top = H - Bottom - Rows
    if Top < 0 or Duration < 10:
        return 0
    Frames = []
    for K in range(14):
        T = Duration * (0.06 + 0.88 * K / 13)
        Raw = Run(["ffmpeg", "-nostdin", "-v", "error", "-ss", f"{T:.2f}", "-i", Video, "-an", "-sn", "-frames:v", "1",
                   "-vf", f"format=gray,crop={W}:{Rows}:0:{Top}", "-f", "rawvideo", "-"]).stdout
        if len(Raw) == W * Rows:
            Frames.append(np.frombuffer(Raw, np.uint8).reshape(Rows, W).astype(np.float32))
    if len(Frames) < 6:
        return 0
    Hits = np.zeros(Rows)
    for G in Frames:
        M = np.concatenate([[0.0, 0.0], np.abs(G[2:] - G[:-2]).mean(axis=1)])      # row y against row y-2
        Ref = float(np.median(M[8:40]))
        Hits += M > max(2.0 * Ref, Ref + 8)
    Bad = Hits / len(Frames) >= 0.5
    # The band is not always right at the edge (clean lines can lie between it and the last, often half black line), so
    # the topmost disturbed line among the last 16 counts. At least three disturbed lines are needed to call it a band.
    Zone = [Y for Y in range(Rows - 16, Rows) if Bad[Y]]
    if len(Zone) < 3:
        return 0
    return Rows - Zone[0] + 2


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
    if str(Args.cut_bottom).lower() == "auto":
        Extra = HeadSwitch(Args.video, W, H, Duration, B)
    else:
        Extra = max(0, int(Args.cut_bottom))
    B += (Extra + 1) // 2 * 2                                  # extra lines at the bottom (VHS head switching noise), kept even
    Out("HeadSwitchCut", (Extra + 1) // 2 * 2)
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


# ------------------------------------------------------------ IFO check
def IfoState(Path):
    # The same things libdvdread insists on: the header, the size from the header and a sane VOBU_ADMAP table
    try:
        Data = open(Path, "rb").read()
    except OSError:
        return "cannot be read"
    if len(Data) < 2048:
        return "is empty or too short"
    Kind = Data[:12]
    if Kind not in (b"DVDVIDEO-VTS", b"DVDVIDEO-VMG"):
        return "has a damaged header"
    if (int.from_bytes(Data[0x1C:0x20], "big") + 1) * 2048 != len(Data):
        return "does not match the size in its header"
    if Kind == b"DVDVIDEO-VTS":
        Sector = int.from_bytes(Data[0xE4:0xE8], "big")      # start sector of VTS_VOBU_ADMAP
        if Sector:
            Offset = Sector * 2048
            if Offset + 4 > len(Data):
                return "points outside of the file"
            LastByte = int.from_bytes(Data[Offset:Offset + 4], "big")
            Length = LastByte + 1 - 4
            if Length <= 0 or Length % 4 or Offset + LastByte + 1 > len(Data):
                return "has a damaged VOBU table (VOBU_ADMAP)"
    return "ok"


def CmdIfo(Args):
    print(IfoState(Args.file))


def CmdAdmap(Args):
    # Rebuilds VTS_VOBU_ADMAP of a title set IFO. The table is the list of start sectors of all VOBUs, counted from the
    # first sector of VTS_xx_1.VOB over all VOB files of the set. Every VOBU starts with a navigation pack (never
    # encrypted): pack header, a PCI packet at byte 38 and a DSI packet at byte 1024, both private stream 2 (0xBF).
    import numpy as np
    Data = bytearray(open(Args.ifo, "rb").read())
    M = re.match(r"vts_(\d\d)_0\.ifo$", os.path.basename(Args.ifo).lower())
    if not M or bytes(Data[:12]) != b"DVDVIDEO-VTS":
        sys.exit("not a title set IFO")
    Sector = int.from_bytes(Data[0xE4:0xE8], "big")
    if not Sector:
        sys.exit("the IFO has no pointer to a VOBU table")
    Files = sorted(N for N in os.listdir(Args.dir) if re.match(r"vts_%s_[1-9]\.vob$" % M.group(1), N.lower()))
    if not Files:
        sys.exit("no video files for this title set")
    # Walk from navigation pack to navigation pack: the DSI packet of every VOBU says where the VOBU ends (vobu_ea, a
    # big-endian number at byte 1039, counted in sectors from this pack), so the next VOBU starts right behind it.
    # Only about one sector per VOBU is read, not the whole file. If the chain breaks (damaged sector) it goes on
    # sector by sector until the next navigation pack.
    import bisect
    Paths = [os.path.join(Args.dir, N) for N in Files]
    Sizes = [os.path.getsize(P) // 2048 for P in Paths]
    Bounds = [0]
    for N in Sizes:
        Bounds.append(Bounds[-1] + N)
    Total = Bounds[-1]
    Handles = {}

    def ReadSector(G):
        I = bisect.bisect_right(Bounds, G) - 1
        if I not in Handles:
            Handles[I] = open(Paths[I], "rb")
        Handles[I].seek((G - Bounds[I]) * 2048)
        return Handles[I].read(2048)

    def IsNav(B):
        return (len(B) == 2048 and B[0:4] == b"\x00\x00\x01\xba" and B[38:42] == b"\x00\x00\x01\xbf"
                and B[1024:1028] == b"\x00\x00\x01\xbf")

    Starts, G = [], 0
    while G < Total:
        B = ReadSector(G)
        if IsNav(B):
            Starts.append(G)
            Ea = int.from_bytes(B[1039:1043], "big")
            if 0 < Ea < 0x100000 and G + Ea + 1 <= Total:
                G += Ea + 1
                continue
        G += 1
    if not Starts:
        sys.exit("no navigation packs found in the video files")
    Table = (4 * len(Starts) + 3).to_bytes(4, "big") + b"".join(int(S).to_bytes(4, "big") for S in Starts)
    Offset = Sector * 2048
    if Offset > len(Data):
        sys.exit("the pointer to the VOBU table lies outside of the file")
    Need = Offset + len(Table)
    if Need > len(Data):                       # the table needs more room than the damaged copy had
        Data.extend(bytes(((Need + 2047) // 2048) * 2048 - len(Data)))
        Data[0x1C:0x20] = (len(Data) // 2048 - 1).to_bytes(4, "big")
    Data[Offset:Offset + len(Table)] = Table
    open(Args.out, "wb").write(bytes(Data))
    print("ok %d %d" % (len(Starts), Starts[0]))


def CmdVobscan(Args):
    # Per VOB file: empty sectors (unreadable spots of a rescued disc are filled with zeros) and sectors that are
    # still CSS encrypted (the scrambling bits in the PES header, the same test libdvdcss uses).
    import numpy as np
    for Path in Args.files:
        Zero, Packs, Scr, Pos, Idx = 0, 0, 0, 0, []
        Kinds, Flags, First = {"video": 0, "audio": 0}, {}, []
        with open(Path, "rb") as F:
            while True:
                Buf = F.read(2048 * 2048)
                if len(Buf) < 2048:
                    break
                N = len(Buf) // 2048
                A = np.frombuffer(Buf[:N * 2048], np.uint8).reshape(N, 2048)
                Z = ~A.any(axis=1)
                Pack = (A[:, 0] == 0) & (A[:, 1] == 0) & (A[:, 2] == 1) & (A[:, 3] == 0xBA)
                Zero += int(Z.sum()); Packs += int(Pack.sum())
                Sid = A[:, 17]
                Pes = (A[:, 14] == 0) & (A[:, 15] == 0) & (A[:, 16] == 1) & (((Sid >= 0xE0) & (Sid <= 0xEF)) | (Sid == 0xBD) | ((Sid >= 0xC0) & (Sid <= 0xDF)))
                Flagged = Pack & Pes & ((A[:, 13] & 7) == 0) & ((A[:, 20] & 0x30) != 0)
                Scr += int(Flagged.sum())
                if Flagged.any():
                    Ix = np.flatnonzero(Flagged)
                    Kinds["video"] += int(((Sid[Ix] >= 0xE0) & (Sid[Ix] <= 0xEF)).sum()); Kinds["audio"] += int((~((Sid[Ix] >= 0xE0) & (Sid[Ix] <= 0xEF))).sum())
                    for V in np.unique(A[Ix, 20]):
                        Flags[int(V)] = Flags.get(int(V), 0) + int((A[Ix, 20] == V).sum())
                    if len(First) < 12:
                        First.extend((Ix[:12 - len(First)] + Pos).tolist())
                if len(Idx) < 200000:
                    Idx.extend((np.flatnonzero(Z) + Pos).tolist())
                Pos += N
        Gaps = sum(1 for I, V in enumerate(Idx) if I == 0 or V != Idx[I - 1] + 1)
        Detail = "video %d, audio/other %d; flag bytes %s; first sectors %s" % (
            Kinds["video"], Kinds["audio"], ",".join("0x%02X:%d" % (K, V) for K, V in sorted(Flags.items())), " ".join(map(str, First[:8])))
        print("|".join(str(X) for X in (os.path.basename(Path), Pos, Zero, Gaps, Packs, Scr, Detail if Scr else "")))


# ------------------------------------------------------------ Picking a good preview moment
def CmdPick(Args):
    # Revealing pictures: well lit (no black frame, no fade) and rich in detail. Count pictures, one from each
    # equal part of the title; every one is printed on its own line.
    Duration = float(Args.duration)
    Count = max(1, int(Args.count))
    for Part in range(Count):
        print(PickOne(Args.video, Duration, 0.08 + 0.84 * Part / Count, 0.08 + 0.84 * (Part + 1) / Count))


def PickOne(Video, Duration, Lo, Hi):
    Best, BestScore = None, -1.0
    for K in range(1, 10):
        T = Duration * (Lo + (Hi - Lo) * K / 10)
        Run = subprocess.run(["ffmpeg", "-v", "error", "-ss", f"{T:.2f}", "-i", Video, "-frames:v", "1",
                              "-vf", "scale=160:120,format=gray", "-f", "rawvideo", "-"], capture_output=True)
        Data = Run.stdout
        if len(Data) < 160 * 120:
            continue
        Mean = sum(Data) / len(Data)
        if Mean < 35 or Mean > 220:
            continue
        Grad = sum(abs(Data[I] - Data[I + 1]) for I in range(len(Data) - 1) if (I + 1) % 160) / len(Data)
        Spread = (sum((V - Mean) ** 2 for V in Data) / len(Data)) ** 0.5
        Score = Grad + 0.1 * Spread
        if Score > BestScore:
            Best, BestScore = T, Score
    return int(Best if Best is not None else Duration * (Lo + Hi) / 2)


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


def Warn(Text):
    import sys
    print("WARNING: " + Text, file=sys.stderr, flush=True)


def Guard(Plain, Fixed, Limit):
    # A repair network should never change a pixel by a large part of the whole range. Where it does (a network that
    # went wrong shows as coloured mosaic blocks) the picture from before the step is used instead; the spot is
    # grown a little so that the edge of such a block is covered too. Only for steps that keep the picture size.
    if Limit <= 0 or Plain.width != Fixed.width or Plain.height != Fixed.height:
        return Fixed
    A = [core.std.ShufflePlanes(Plain, P, vs.GRAY) for P in range(3)]
    B = [core.std.ShufflePlanes(Fixed, P, vs.GRAY) for P in range(3)]
    Diff = core.std.Expr(A + B, "x a - abs y b - abs max z c - abs max")
    Mask = core.std.Expr(Diff, "x %f > 1 0 ?" % Limit)
    for _ in range(3):
        Mask = core.std.Maximum(Mask)
    return core.std.MaskedMerge(Fixed, Plain, Mask, planes=[0, 1, 2], first_plane=True)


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
    import os, sys
    try:
        import onnxruntime as Ort
    except ImportError:
        raise RuntimeError("onnxruntime is missing (pip install onnxruntime, or onnxruntime-gpu for NVIDIA)")
    try:
        Ort.preload_dlls()      # pip brings the CUDA/cuDNN libraries, the Linux loader does not find them by itself
    except Exception:
        pass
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
    Opts = Ort.SessionOptions()
    Opts.log_severity_level = 3          # errors only: the ScatterND warnings of SwinIR filled the log with thousands of lines
    # The graphics card memory: the default arena doubles its blocks and the exhaustive convolution search wants a huge
    # workspace, which ran a 6 GB card full with two SwinIR models loaded. Ask for what is needed, nothing more.
    CudaOptions = {"arena_extend_strategy": "kSameAsRequested", "cudnn_conv_algo_search": "HEURISTIC", "cudnn_conv_use_max_workspace": "0"}
    Tuned = [(P, CudaOptions) if P == "CUDAExecutionProvider" else P for P in Order]
    try:
        Session = Ort.InferenceSession(Path, sess_options=Opts, providers=Tuned)
    except Exception as E:
        print("AI: the tuned memory settings were refused (%s), using the defaults" % str(E).splitlines()[0][:120], file=sys.stderr, flush=True)
        Session = Ort.InferenceSession(Path, sess_options=Opts, providers=Order)
    print("AI model %s runs on %s" % (os.path.basename(Path), Session.get_providers()[0]), file=sys.stderr, flush=True)
    return Session


TileCap = {}


def OnnxRun(Session, Array, Tile):
    # Runs the model. When the graphics card runs out of memory the tiles are made smaller and the frame is done again;
    # the smaller size is kept for all following frames of this model.
    import sys
    import numpy as np
    Array = np.clip(Array, 0.0, 1.0)         # never give a network values outside 0..1
    Cap = TileCap.get(id(Session))
    if Cap:
        Tile = Cap if Tile <= 0 else min(Tile, Cap)
    while True:
        try:
            return OnnxRunOnce(Session, Array, Tile)
        except Exception as E:
            Msg = str(E)
            if ("allocate" not in Msg and "memory" not in Msg.lower()) or (0 < Tile <= 64):
                raise
            Tile = 256 if Tile <= 0 else max(64, Tile // 2)
            TileCap[id(Session)] = Tile
            print("AI: out of graphics memory, working in tiles of %d from now on" % Tile, file=sys.stderr, flush=True)


def OnnxRunOnce(Session, Array, Tile):
    # Array has the shape 1 x 3 x H x W (float32, 0..1). Large frames are processed in padded tiles.
    import numpy as np
    Name = Session.get_inputs()[0].name
    H, W = Array.shape[2], Array.shape[3]
    def Run(Piece):
        # pad to a multiple of 16 (reflected), run, cut the padding off again
        PH, PW = (-Piece.shape[2]) % 16, (-Piece.shape[3]) % 16
        if PH or PW:
            Piece = np.pad(Piece, ((0, 0), (0, 0), (0, PH), (0, PW)), mode="reflect")
        Res = Session.run(None, {Name: Piece})[0]
        if PH or PW:
            Sc = Res.shape[2] // Piece.shape[2]
            Res = Res[:, :, :Res.shape[2] - PH * Sc, :Res.shape[3] - PW * Sc]
        return Res

    if Tile <= 0 or (H <= Tile and W <= Tile):
        return np.clip(Run(Array), 0, 1)
    Pad = 16
    Padded = np.pad(Array, ((0, 0), (0, 0), (Pad, Pad), (Pad, Pad)), mode="reflect")
    Out = None
    for Y in range(0, H, Tile):
        for X in range(0, W, Tile):
            Y1, X1 = min(Y + Tile, H), min(X + Tile, W)
            Piece = np.ascontiguousarray(Padded[:, :, Y:Y1 + 2 * Pad, X:X1 + 2 * Pad])
            Res = Run(Piece)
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


class OrderedLock:
    # Hands the model to the waiting frame with the LOWEST number. A plain lock picks any waiting frame, so with
    # many frames requested in parallel the first frame could wait for minutes while later ones are processed.
    def __init__(self):
        import threading
        self.Cond = threading.Condition()
        self.Waiting = []
        self.Busy = False

    def Acquire(self, N):
        import heapq
        with self.Cond:
            heapq.heappush(self.Waiting, N)
            while self.Busy or self.Waiting[0] != N:
                self.Cond.wait()
            heapq.heappop(self.Waiting)
            self.Busy = True

    def Release(self):
        with self.Cond:
            self.Busy = False
            self.Cond.notify_all()


def OnnxApply(Rgb, Session, Scale, Tile):
    import numpy as np
    Lock = OrderedLock()
    Dst = core.std.BlankClip(Rgb, width=Rgb.width * Scale, height=Rgb.height * Scale)

    def Process(n, f):      # VapourSynth passes these two arguments by keyword (n, f)
        Out = f[1].copy()
        Src = np.stack([np.asarray(f[0][P]) for P in range(3)])[None].astype(np.float32)
        Lock.Acquire(n)
        try:
            Res = OnnxRun(Session, Src, Tile)
        finally:
            Lock.Release()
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
    try:
        Fallback = Qtgmc(Clip, Tff)
    except Exception as E:
        Warn("QTGMC does not run (%s), field matching continues without it" % str(E).strip().splitlines()[-1][:160])
    Kw = dict(order=1 if Tff else 0, mode=1, PP=6)
    if Fallback is not None:
        Kw["clip2"] = Fallback
    Clip = core.tivtc.TFM(Clip, **Kw)
    Clip = SetFieldBased(Clip, 0)
elif Mode == "bob":
    Clip = SetFieldBased(Clip, 2 if Tff else 1)
    try:
        Clip = Qtgmc(Clip, Tff, bool(Cfg.get("double_rate")))
    except Exception as E:
        Warn("QTGMC does not run (%s), a simple deinterlacer is used instead" % str(E).strip().splitlines()[-1][:160])
        Clip = core.resize.Bob(Clip, tff=bool(Tff))
        if not Cfg.get("double_rate"):
            Clip = core.std.SelectEvery(Clip, 2, 0)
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

# 5. AI repair of compression damage (1x) and the upscale. Both work on one RGB conversion of the picture
#    exactly as it is on the disc (nothing is resized before them); a single resize at the end brings the
#    result to the target size, the true aspect ratio and the 709 colors.
RepairModel = Cfg.get("repair_model") or ""
LightModel = Cfg.get("light_model") or ""
AiModel = Cfg.get("ai_model") or ""
Provider = Cfg.get("ai_provider", "auto")
Tile = Cfg.get("ai_tile", 256)
Rgb = None
if RepairModel or AiModel or LightModel:
    Rgb = core.resize.Bicubic(Clip, format=vs.RGBS, matrix_in_s=Cfg["matrix"], range_in_s="limited")
    # Limited range video (VHS transfers especially) has values below black and above white. Converted to RGB they come
    # out below 0 or above 1, which the networks never saw: even -0.04 turns the light repair into coloured mosaic blocks.
    Rgb = core.std.Expr(Rgb, "x 0 max 1 min")
    if LightModel:                                  # first the light repair, the strong one works on its result
        Session = OnnxLoad(LightModel, Provider)
        Before = Rgb
        Rgb = Guard(Before, OnnxApply(Rgb, Session, OnnxScale(Session), Tile), float(Cfg.get("repair_guard", 0.4)))
    if RepairModel:
        Session = OnnxLoad(RepairModel, Provider)
        Plain = Rgb
        for Pass in range(max(1, int(Cfg.get("repair_passes", 1)))):
            Rgb = OnnxApply(Rgb, Session, OnnxScale(Session), Tile)
        Rgb = Guard(Plain, Rgb, float(Cfg.get("repair_guard", 0.4)))
        Mix = max(0, min(100, int(Cfg.get("repair_mix", 100))))
        if Mix < 100 and Rgb.width == Plain.width:      # the strength: Mix percent repaired picture, the rest the original
            Rgb = core.std.Merge(Plain, Rgb, weight=Mix / 100.0)
    if AiModel and Cfg["upscale"]:
        Session = OnnxLoad(AiModel, Provider)
        Rgb = OnnxApply(Rgb, Session, OnnxScale(Session), Tile)
if Cfg["upscale"]:
    Args = dict(width=Cfg["out"][0], height=Cfg["out"][1], matrix_s="709", range_s="limited", dither_type="error_diffusion")
    if Rgb is not None:
        Clip = core.resize.Spline36(Rgb, format=vs.YUV420P16, **Args)
    else:
        Clip = core.resize.Spline36(Clip, matrix_in_s=Cfg["matrix"], range_in_s="limited", **Args)
    Clip = core.std.SetFrameProps(Clip, _Matrix=1, _Transfer=1, _Primaries=1)
elif Rgb is not None:
    Clip = core.resize.Bicubic(Rgb, format=vs.YUV420P16, matrix_s=Cfg["matrix"], range_s="limited", dither_type="error_diffusion")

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
    P = Sub.add_parser("probe"); P.add_argument("video"); P.add_argument("--json", default=""); P.add_argument("--cut-bottom", dest="cut_bottom", default="0")
    P.add_argument("--ix", type=int, default=0); P.add_argument("--deint", default="auto")
    P.add_argument("--no-crop", action="store_true"); P.add_argument("--height", type=int, default=1080)
    P.set_defaults(func=CmdProbe)
    P = Sub.add_parser("ifo"); P.add_argument("file"); P.set_defaults(func=CmdIfo)
    P = Sub.add_parser("admap"); P.add_argument("ifo"); P.add_argument("dir"); P.add_argument("out"); P.set_defaults(func=CmdAdmap)
    P = Sub.add_parser("vobscan"); P.add_argument("files", nargs="+"); P.set_defaults(func=CmdVobscan)
    P = Sub.add_parser("pick"); P.add_argument("video"); P.add_argument("duration"); P.add_argument("count", nargs="?", default=1); P.set_defaults(func=CmdPick)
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
    ViewerFile="$TempRoot/viewer.py"
    Defer "rm -rf '$TempRoot'"
    trap Cleanup EXIT
    trap 'exit 130' INT TERM
    WriteHelper
    WriteViewer
    SetDefaultSettings
    LoadSettings
    FixOwnership
    UseVenv
    while true; do
        Items=("1. Archive   - copy a disc to your computer"
               "2. Restore   - improve archived DVDs"
               "3. Fix DVD   - repair a damaged DVD folder"
               "Settings")
        MainHelp=("Copies a DVD, Blu-ray or CD to your computer. The disc type is detected automatically. A rescue mode helps with scratched discs."
                  "Cleans up noise, dropouts, interlacing and rainbow artifacts of an archived DVD and can upscale it to HD. Shows a live before/after picture while it works."
                  "Repairs the table of contents (IFO files) of an archived DVD folder from its backup copies and writes a repaired copy. Use it when titles cannot be read, jump around or show a wrong length."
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
            3.*)         RunFixDvd ;;
            Settings)    EditSettings ;;
            "Disk fix"*) DiskFixMenu ;;
            Check*)      ShowEnvironment ;;
            Quit)        exit 0 ;;
        esac
    done
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then Main; fi

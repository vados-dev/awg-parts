DRAW_COL_DEF=39; DRAW_COL_BLACK=30; DRAW_COL_WHITE=97; DRAW_COL_RED=31; DRAW_COL_GREEN=32; DRAW_COL_YELLOW=33; DRAW_COL_BLUE=34; DRAW_COL_GRAY=37; ESC_WRITE='echo -en'; ESC_ECHO='echo -e';
drawClear() { $ESC_WRITE "\033c"; }
drawColour() {
    local colour=$DRAW_COL_DEF; local bgColour=$((DRAW_COL_DEF+10)); 
    if [[ ! -z "$1" && "$1" != "" ]]; then colour="$1"; fi
    if [[ ! -z "$2" && "$2" != "" ]]; then bgColour="$2"; fi
    $ESC_ECHO "\033c\033[H\033[J\033[${colour};${bgColour}m\033[J";
}
drawPlain() { if [[ -z "$2" || "$2" -eq 0 ]]; then $ESC_WRITE "$1"; else $ESC_ECHO "$1"; fi; }
drawSpecial() {
    if [[ -z "$2" ]]; then newLine=0; else newLine="$2"; fi
    draw_SetDrawMode; drawPlain "$1" "$newLine"; draw_SetWriteMode;
}
drawHighlight() {
    if [[ -z "$2" ]]; then newLine=0; else newLine="$2"; fi
    draw_StartHighlight; drawPlain "$1" "$newLine"; draw_EndHighlight;
}
drawPlainAt() {
    if [[ -z "$4" ]]; then newLine=0; else newLine="$4"; fi
    draw_MoveTo $1 $2; drawPlain "$3" "$newLine"
}
drawHighlightAt() {
    if [[ -z "$4" ]]; then newLine=0; else newLine="$4"; fi
    draw_StartHighlight; drawPlainAt "$1" "$2" "$3" "$newLine"; draw_EndHighlight;
}
draw_MoveTo() { $ESC_WRITE "\033[${1};${2}H"; }
draw_StartHighlight() { $ESC_WRITE "\033[7m"; }
draw_EndHighlight() { $ESC_WRITE "\033[27m"; }
draw_SetDrawMode() { $ESC_WRITE "\033%@\033(0"; }
draw_SetWriteMode() { $ESC_WRITE "\033(B"; }

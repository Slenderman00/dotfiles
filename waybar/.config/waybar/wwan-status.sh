#!/usr/bin/env bash
# Waybar custom/wwan module.
#
# Two views:
#   normal    modem operator / signal / state (what this script always did)
#   recovery  live stepwise progress of the root-side recovery script
#             /usr/local/sbin/quectel-wwan-fix.sh
#
# The recovery script runs as root (systemd-sleep hook, wwan-modem-fix.service
# at boot, or a transient quectel-wwan-recover-*.service after resume), so it
# can't hand us anything directly. Everything here is read unprivileged from
# its journal tag plus the state of those units - no changes needed on that
# side, no root.
#
# Long-running: waybar reads one JSON object per line, which lets the module
# poll once a second while a recovery is in flight and stay lazy otherwise.
# Config must therefore have no "interval" (use "restart-interval" instead).

set -u

TAG=${WWAN_FIX_TAG:-quectel-wwan-fix}   # overridable so the view can be exercised without root
BOOT_UNIT=wwan-modem-fix.service
RECOVER_GLOB='quectel-wwan-recover-*.service'

IDLE_POLL=3          # how often we check whether a recovery has started
ACTIVE_POLL=1        # refresh rate while one is running
IDLE_WINDOW=-6min    # journal window for the idle probe (must exceed STALE)
RUN_WINDOW=-20min    # journal window once a run is on screen (full history)
NORMAL_REFRESH=10    # how often the normal view re-reads the modem
RUN_GAP=180          # journal gap that separates two recovery runs
STALE=240            # no new line and no unit this long -> the run is over
LINGER_OK=20         # keep the green result up this long, then normal view
LINGER_FAIL=120      # ...and the red one this long
LINGER_SUSPEND=10    # pre-suspend: we're about to sleep anyway

DOT='●'

LAST_OUT=''
LAST_NORMAL=0
N_TEXT=''; N_CLASS=''; N_TOOLTIP=''
MM_LINE=''; MM_LINE_AT=0
FIX_UNIT=''

now() { printf '%(%s)T' -1; }
hms() { printf '%(%H:%M:%S)T' "$1"; }

jesc() {
    local s=$1
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\n'/\\n}
    printf '%s' "$s"
}

# Tooltips are rendered as pango markup.
pesc() {
    local s=$1
    s=${s//&/&amp;}
    s=${s//</&lt;}
    s=${s//>/&gt;}
    printf '%s' "$s"
}

emit() { # text class tooltip
    local out
    out=$(printf '{"text":"%s","class":"%s","tooltip":"%s"}' \
        "$(jesc "$1")" "$2" "$(jesc "$3")")
    [[ $out == "$LAST_OUT" ]] && return
    LAST_OUT=$out
    printf '%s\n' "$out"
}

# ---------------------------------------------------------------- fix state

# True while a recovery unit is actually executing. Catches the window at the
# start of a run where the script is still in wait_healthy and hasn't logged
# anything yet. Also records which unit, so the tooltip can say why it ran.
fix_running() {
    local unit load active sub rest
    FIX_UNIT=''
    while read -r unit load active sub rest; do
        case "$active/$sub" in
            active/running|activating/*|active/start)
                FIX_UNIT=$unit
                return 0 ;;
        esac
    done < <(systemctl list-units --plain --no-legend --no-pager --all \
                "$RECOVER_GLOB" "$BOOT_UNIT" 2>/dev/null)
    return 1
}

# The most recent run's log lines as "<epoch> <message>". A run is the trailing
# block of lines with no gap larger than RUN_GAP between them. $1 is how far
# back to look: the idle probe only needs enough to spot a live run, and this
# runs forever in the background, so it doesn't pay to scan 45 minutes of
# journal every few seconds just to find nothing.
fix_run_lines() {
    journalctl -t "$TAG" --since "$1" -o short-unix --no-pager -q 2>/dev/null |
    awk -v gap="$RUN_GAP" '
        { ts = $1 + 0
          sub(/^[^ ]+ [^ ]+ [^:]*: /, "")
          n++; t[n] = ts; m[n] = $0 }
        END {
            if (n == 0) exit
            start = n
            for (i = n; i > 1; i--) {
                if (t[i] - t[i-1] > gap) break
                start = i - 1
            }
            for (i = start; i <= n; i++) printf "%d %s\n", t[i], m[i]
        }'
}

# Loads the current run into RUN_TS/RUN_MSG. A unit that is running with only
# old lines behind it is a run that has just started and not logged yet - its
# predecessor's lines must not be shown as if they were its own.
load_run() { # window epoch running
    local line last
    RUN_TS=(); RUN_MSG=()
    while read -r line; do
        RUN_TS+=( "${line%% *}" )
        RUN_MSG+=( "${line#* }" )
    done < <(fix_run_lines "$1")
    if (( $3 )) && (( ${#RUN_TS[@]} )); then
        last=${RUN_TS[${#RUN_TS[@]} - 1]}
        if (( $2 - last > RUN_GAP )); then
            RUN_TS=(); RUN_MSG=()
        fi
    fi
}

# Maps one log line to what the bar should show. DONE=1 means the run ended
# there (nothing further will be logged for it).
STEP=''; CLASS=''; LABEL=''; DONE=0; LINGER=$LINGER_OK
classify() {
    local msg=$1
    LINGER=$LINGER_OK
    case "$msg" in
        "pre-suspend: unbinding"*)
            STEP=suspend; CLASS=wwan-fix-idle;  LABEL='wwan sleep';  DONE=1
            LINGER=$LINGER_SUSPEND ;;
        "pre-suspend:"*)
            STEP=suspend; CLASS=wwan-fix-idle;  LABEL='wwan sleep';  DONE=0 ;;
        "post-resume:"*)
            STEP=link;    CLASS=wwan-fix-work;  LABEL='wwan link';   DONE=0 ;;
        "modem stuck disabled"*)
            STEP=enable;  CLASS=wwan-fix-work;  LABEL='wwan enable'; DONE=0 ;;
        "modem not enabled"*)
            STEP=rescan;  CLASS=wwan-fix-work;  LABEL='wwan rescan'; DONE=0 ;;
        "remove+rescan attempt"*)
            STEP=rescan;  CLASS=wwan-fix-work;  LABEL="wwan rescan ${msg##* }"; DONE=0 ;;
        "remove+rescan succeeded"*|"modem recovered"*|"modem healthy at boot"*)
            STEP=verify;  CLASS=wwan-fix-warn;  LABEL='wwan verify'; DONE=0 ;;
        "resetting modem firmware"*)
            STEP=reset;   CLASS=wwan-fix-start; LABEL='wwan reset';  DONE=0 ;;
        "data plane verified"*)
            STEP=ok;      CLASS=wwan-fix-ok;    LABEL='wwan ok';     DONE=1 ;;
        "WWAN radio soft-blocked"*)
            STEP=blocked; CLASS=wwan-fix-idle;  LABEL='wwan off';    DONE=1
            LINGER=$LINGER_SUSPEND ;;
        *"still not enabled"*|*"still dead"*)
            STEP=fail;    CLASS=wwan-fix-fail;  LABEL='wwan failed'; DONE=1
            LINGER=$LINGER_FAIL ;;
        *)
            STEP=busy;    CLASS=wwan-fix-work;  LABEL='wwan busy';   DONE=0 ;;
    esac
}

# One-line modem summary for the recovery tooltip, refreshed at most every
# NORMAL_REFRESH seconds - mmcli can block while the PCI device is being
# removed and rescanned underneath it.
mm_summary() {
    local t=$1 kv state op
    if (( t - MM_LINE_AT < NORMAL_REFRESH )) && [[ -n $MM_LINE ]]; then
        printf '%s' "$MM_LINE"
        return
    fi
    MM_LINE_AT=$t
    kv=$(timeout 2 mmcli -m any --output-keyvalue 2>/dev/null)
    if [[ -z $kv ]]; then
        MM_LINE='no modem visible to ModemManager'
    else
        state=$(awk -F': ' '/^modem\.generic\.state /{print $2}' <<< "$kv")
        op=$(awk -F': ' '/^modem\.3gpp\.operator-name /{print $2}' <<< "$kv")
        MM_LINE="ModemManager: ${state:-?}${op:+ · $op}"
    fi
    printf '%s' "$MM_LINE"
}

# --------------------------------------------------------------- normal view

normal_view() {
    local path num info state operator signal tech reg sig icon op ip
    path=$(timeout 3 mmcli -L 2>/dev/null |
           grep -oP '/org/freedesktop/ModemManager1/Modem/\d+' | head -1)
    if [[ -z $path ]]; then
        N_TEXT='󰤟'; N_CLASS=wwan-none; N_TOOLTIP='No modem'
        return
    fi

    num=${path##*/}
    info=$(timeout 3 mmcli -m "$num" 2>/dev/null | sed $'s/\x1b\\[[0-9;]*m//g')
    if [[ -z $info ]]; then
        N_TEXT='󰤟'; N_CLASS=wwan-none; N_TOOLTIP='modem unavailable'
        return
    fi

    field() { grep -oP "(?<= ${1}: ).+" <<< "$info" | head -1 | sed 's/[[:space:]]*$//'; }

    state=$(grep -E '^\s+\|\s+state:' <<< "$info" | grep -oP '(?<=state: )\S+' | head -1)
    operator=$(field "operator name")
    signal=$(field "signal quality" | grep -oP '^\d+')
    tech=$(field "access tech")
    reg=$(field "registration")

    sig=${signal:-0}
    if   (( sig >= 75 )); then icon='󰤨'
    elif (( sig >= 50 )); then icon='󰤥'
    elif (( sig >= 25 )); then icon='󰤢'
    else                       icon='󰤟'
    fi

    op=${operator:-WWAN}
    N_TOOLTIP="${op}"$'\n'"${tech:-?} | ${sig}%"$'\n'"State: ${state:-?}"$'\n'"Reg: ${reg:-?}"

    case "${state:-unknown}" in
        connected)
            ip=$(ip -4 addr show wwan0 2>/dev/null | grep -oP '(?<=inet )\S+' | head -1)
            N_TEXT="$icon ${ip:-$op} ${sig}%"
            N_CLASS=wwan-connected
            N_TOOLTIP+=$'\n'"IP: ${ip:-unknown}" ;;
        registered)
            N_TEXT="$icon ${op}"
            N_CLASS=wwan-registered
            N_TOOLTIP+=$'\n''(Standby)' ;;
        connecting|disconnecting)
            N_TEXT="$icon ..."
            N_CLASS=wwan-busy ;;
        enabled|searching)
            N_TEXT="$icon"
            N_CLASS=wwan-searching ;;
        disabled)
            N_TEXT="$icon off"
            N_CLASS=wwan-disabled ;;
        failed)
            N_TEXT="$icon !"
            N_CLASS=wwan-failed ;;
        *)
            N_TEXT="$icon ${state:-?}"
            N_CLASS=wwan-unknown ;;
    esac
}

# ------------------------------------------------------------- recovery view

# Builds the dot + label + stepwise tooltip. $1 epoch, $2 1 if a unit is still
# running, then the run's lines on stdin via the RUN array.
recovery_view() { # epoch running
    local t=$1 running=$2
    local first_ts last_ts last_msg line ts msg mark trigger body elapsed i

    if (( ${#RUN_TS[@]} )); then
        i=$(( ${#RUN_TS[@]} - 1 ))
        first_ts=${RUN_TS[0]}
        last_ts=${RUN_TS[i]}
        last_msg=${RUN_MSG[i]}
    else
        first_ts=0; last_ts=0; last_msg=''
    fi

    if [[ -n $last_msg ]]; then
        classify "$last_msg"
    else
        # Unit is up but nothing logged yet - the script is in its initial
        # wait_healthy. This is the "starting, still red" state.
        STEP=start; CLASS=wwan-fix-start; LABEL='wwan revive'; DONE=0
        LINGER=$LINGER_OK
    fi

    # A run that is still executing is never in a finished state.
    if (( running )) && (( DONE )) && [[ $STEP != ok && $STEP != fail && $STEP != blocked ]]; then
        DONE=0
    fi

    case "$FIX_UNIT" in
        "$BOOT_UNIT") trigger='boot' ;;
        quectel-wwan-recover-*) trigger='after resume' ;;
        *) case "${RUN_MSG[0]:-}" in
               "post-resume:"*|"pre-suspend:"*) trigger='suspend/resume' ;;
               *) trigger='' ;;
           esac ;;
    esac

    # Once the run is over its duration is fixed - don't keep counting.
    if (( ! first_ts )); then
        elapsed=0
    elif (( DONE )) && ! (( running )); then
        elapsed=$(( last_ts - first_ts ))
    else
        elapsed=$(( t - first_ts ))
    fi

    body="<b>WWAN recovery${trigger:+ · $trigger}</b>"
    if (( running )); then
        body+=$'\n'"running · ${elapsed}s elapsed"
    elif (( DONE )); then
        body+=$'\n'"finished $(hms "$last_ts") · took ${elapsed}s"
    else
        body+=$'\n'"last step $(( t - last_ts ))s ago · ${elapsed}s elapsed"
    fi
    body+=$'\n'

    if (( ${#RUN_MSG[@]} == 0 )); then
        body+=$'\n'"  ▶ waiting for the modem to come back"
    fi
    for (( i = 0; i < ${#RUN_MSG[@]}; i++ )); do
        ts=${RUN_TS[$i]}; msg=${RUN_MSG[$i]}
        if (( i == ${#RUN_MSG[@]} - 1 )); then
            if   (( running )) || ! (( DONE )); then mark='▶'
            elif [[ $STEP == fail ]];               then mark='✖'
            else                                         mark='✔'
            fi
        else
            mark='·'
        fi
        body+=$'\n'"  $mark $(hms "$ts")  $(pesc "$msg")"
    done

    body+=$'\n'
    body+=$'\n'"$(pesc "$(mm_summary "$t")")"
    body+=$'\n'"<i>/usr/local/sbin/quectel-wwan-fix.sh · journalctl -t $TAG</i>"

    R_TEXT="$DOT $LABEL"
    R_CLASS=$CLASS
    R_TOOLTIP=$body
}

# ------------------------------------------------------------------ main loop

trap 'exit 0' TERM INT

while :; do
    T=$(now)
    RUNNING=0
    fix_running && RUNNING=1
    load_run "$IDLE_WINDOW" "$T" "$RUNNING"

    SHOW_RECOVERY=0
    if (( RUNNING )); then
        SHOW_RECOVERY=1
    elif (( ${#RUN_TS[@]} )); then
        LAST_IDX=$(( ${#RUN_TS[@]} - 1 ))
        AGE=$(( T - RUN_TS[LAST_IDX] ))
        classify "${RUN_MSG[$LAST_IDX]}"
        if (( DONE )); then
            (( AGE < LINGER )) && SHOW_RECOVERY=1
        else
            # Script is between log lines (some waits are ~30-50s), or it died
            # without a closing message - give up on it after STALE.
            (( AGE < STALE )) && SHOW_RECOVERY=1
        fi
    fi

    if (( SHOW_RECOVERY )); then
        # Re-read with the full window now that there is a run to show, so the
        # tooltip lists every step and not just the last few minutes of them.
        (( ${#RUN_TS[@]} )) && load_run "$RUN_WINDOW" "$T" "$RUNNING"
        recovery_view "$T" "$RUNNING"
        emit "$R_TEXT" "$R_CLASS" "$R_TOOLTIP"
        LAST_NORMAL=0
        sleep "$ACTIVE_POLL"
    else
        if (( T - LAST_NORMAL >= NORMAL_REFRESH )); then
            normal_view
            LAST_NORMAL=$T
        fi
        emit "$N_TEXT" "$N_CLASS" "$N_TOOLTIP"
        sleep "$IDLE_POLL"
    fi
done

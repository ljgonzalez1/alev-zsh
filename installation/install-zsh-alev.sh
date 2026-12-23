#!/bin/sh
#
# Alev (Ale-Evolved) Zsh theme - interactive installer for Linux
# https://github.com/ljgonzalez1/alev-zsh
#
#   curl -fsSL https://github.com/ljgonzalez1/alev-zsh/releases/latest/download/install.sh | sh
#   wget -qO- https://github.com/ljgonzalez1/alev-zsh/releases/latest/download/install.sh | sh
#
# Run it as the user who will use the theme, without sudo.
#
# What it does, in order:
#   1. Looks at what is already there: Zsh, Oh My Zsh, .zshrc and Alev itself.
#   2. Asks its questions in boxes, with Yes preselected.
#   3. Builds and tests everything in /tmp/alev-install.XXXXXX, where it also
#      keeps what it downloads.
#   4. Saves .zshrc as .zshrc.YYYY-MM-DD_HH.MM.SS.bak and puts the files in place.
#   5. Starts Zsh to check that the theme is really active. If it is not, or if
#      the installer is interrupted, everything goes back to how it was.
#
# Written for POSIX sh (dash, bash, busybox): no arrays, no [[ ]], no "local".
# Nothing runs until the last line calls main, so a download that was cut short
# cannot do half an installation.

# --- Release settings --------------------------------------------------------
# For a new release this is the only line to change. The installer downloads the
# alev.zsh-theme of that release and sets three values in it: _ALEV_DARK_THEME,
# _ALEV_ICON_MODE and _ALEV_UPTIME_ENABLED. The other files of the release are
# the same theme with other values there. If the theme ever renames those three,
# __alev_zsh_precmd or __alev_prompt_rendered_text, this script has to follow.
ALEV_VERSION='v1.4'

# Zsh 5.0 cannot parse the theme, and 5.1 and 5.2 print garbage when it loads.
MIN_ZSH='5.3'

REPO_URL='https://github.com/ljgonzalez1/alev-zsh'
THEME_URL="$REPO_URL/releases/download/$ALEV_VERSION/alev.zsh-theme"
THEME_MIRROR="https://raw.githubusercontent.com/ljgonzalez1/alev-zsh/$ALEV_VERSION/alev.zsh-theme"
OMZ_REPO='https://github.com/ohmyzsh/ohmyzsh'
OMZ_INSTALLER='https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh'

# "zsh install.sh" must behave like sh.
if [ -n "${ZSH_VERSION:-}" ]; then emulate -R sh; fi
set -uf

# --- State -------------------------------------------------------------------
nl='
'
tab=$(printf '\t')
esc=$(printf '\033')
bold='' reset='' red='' green='' yellow='' blue='' cyan=''
ui=plain                # box: ANSI boxes and arrow keys; plain: typed answers
tty_saved=''
term_cols=80
work=''                 # private directory in /tmp; everything is staged there
job=''                  # PID of the background command, so a signal can stop it
time_limit=900          # seconds that a background command may take
tick=1 ticks_per_second=1
notes=''                # warnings to repeat on the last screen
start_command='exec zsh'  # what the last screen says to run
phase=preparing         # preparing -> changing -> done; see on_exit

# ============================================================================
# Messages
# ============================================================================

has() { command -v "$1" >/dev/null 2>&1; }

say() { printf '%s\n' "${1-}" >&4; }

# tag COLOR NAME TEXT: "  [NAME] TEXT", going on under TEXT if it does not fit.
tag() {
    tag_margin="  $1[$2]$reset "
    wrap_out=tag_line
    wrap $((term_cols - 10)) "$3"
}
tag_line() {
    say "$tag_margin$1"
    tag_margin='         '
}

ok() { tag "$green" ' OK ' "$1"; }
info() { tag "$cyan" ' -- ' "$1"; }
fail() { tag "$red" 'FAIL' "$1"; }
warn() {
    tag "$yellow" 'WARN' "$1"
    notes="$notes$1$nl"
}

# die "what happened" ["what to do about it"]
die() {
    fail "$1"
    hint "${2-}"
    exit 1
}

hint() {
    [ -n "$1" ] || return 0
    tag_margin='         '
    wrap_out=tag_line
    wrap $((term_cols - 10)) "$1"
}

# Like die, but first shows the end of the log of the last background command.
die_with_log() {
    fail "$1"
    if [ -s "$work/log" ]; then
        tail -n 8 "$work/log" | LC_ALL=C tr -cd '\11\12\40-\176' |
            while IFS= read -r log_line; do say "         | $log_line"; done
    fi
    hint "${2-}"
    exit 1
}

# wrap WIDTH TEXT [NAME]: folds TEXT at its spaces and gives each line to the
# function in $wrap_out. With NAME, the text goes in a second column.
wrap() {
    wrap_line='' wrap_indent=''
    if [ $# -gt 2 ]; then
        wrap_indent='             '
        wrap_line=$(printf '%-13s' "$3")
    fi
    wrap_empty=true
    # shellcheck disable=SC2086  # split into words on purpose; set -f is on
    for wrap_word in $2; do
        if [ "$wrap_empty" = true ]; then
            wrap_line=$wrap_line$wrap_word
        elif [ $((${#wrap_line} + 1 + ${#wrap_word})) -le "$1" ]; then
            wrap_line="$wrap_line $wrap_word"
        else
            "$wrap_out" "$wrap_line"
            wrap_line=$wrap_indent$wrap_word
        fi
        wrap_empty=false
        # A word longer than the line, such as a deep path. Only a box has to cut
        # it: outside, a whole path can be copied.
        while [ "$wrap_out" = box_text ] && [ "${#wrap_line}" -gt "$1" ]; do
            wrap_head=$(printf "%.${1}s" "$wrap_line")
            box_text "$wrap_head"
            wrap_line=$wrap_indent${wrap_line#"$wrap_head"}
        done
    done
    "$wrap_out" "$wrap_line"
}

# A path as the user would write it (~/...). Only for messages.
pretty() {
    case $1 in
        "$HOME") printf '~' ;;
        "$HOME"/*) printf '~%s' "${1#"$HOME"}" ;;
        *) printf '%s' "$1" ;;
    esac
}

usage() {
    cat <<EOF
Alev $ALEV_VERSION - interactive installer for Linux

Usage: sh install.sh [--help]

Installs the Alev Zsh theme for the current user, plus Oh My Zsh and Zsh if
they are missing. If Alev is already installed, it can switch between Nerd Font
and Unicode icons, dark and light colors, and uptime on or off.

Everything is asked before anything changes. Your .zshrc is saved next to it as
.zshrc.YYYY-MM-DD_HH.MM.SS.bak before it is edited.

Exported ZSH, ZSH_CUSTOM and ZDOTDIR are respected, unless they name a folder of
another user, as happens after su.
EOF
}

# ============================================================================
# Leaving: every exit goes through on_exit
# ============================================================================

on_exit() {
    exit_status=$?
    trap - EXIT
    trap '' HUP INT QUIT TERM PIPE      # nothing may interrupt the cleanup
    stop_job
    if [ "$phase" = changing ]; then
        roll_back
    elif [ "$phase" = preparing ] && [ "$exit_status" -ne 0 ] && [ -n "$work" ]; then
        hint 'Your files were not changed.'
    fi
    clean_up
    keys_off
    exit "$exit_status"
}

on_signal() {
    trap '' HUP INT QUIT TERM
    [ "$ui" = plain ] || printf '\r%s[J' "$esc" >&4
    say ''
    info 'Interrupted.'
    stop_job        # zsh does not leave until the command it waits for ends
    exit "$1"
}

clean_up() {
    [ -n "$work" ] || return 0
    rm -rf "$work"
    if [ -e "$work" ]; then
        warn "Could not delete $work"
        return 1
    fi
    work=''
}

# PIDs of the children of $1. Read from /proc because ps may not be installed.
children_of() {
    family_parent=$1
    set +f
    for family_stat in /proc/[0-9]*/stat; do
        { IFS= read -r family_line <"$family_stat"; } 2>/dev/null || continue
        family_pid=${family_line%% *}
        # The command name, in parentheses, may contain anything.
        family_line=${family_line##*) }
        family_line=${family_line#* }
        [ "${family_line%% *}" != "$family_parent" ] || printf '%s\n' "$family_pid"
    done
    set -f
}

family_of() {
    printf '%s\n' "$1"
    for family_member in $(children_of "$1"); do family_of "$family_member"; done
}

# Stops the background command and everything it started.
stop_job() {
    [ -n "$job" ] || return 0
    job_family=$(family_of "$job")
    # shellcheck disable=SC2086  # a list of PIDs
    kill -TERM $job_family 2>/dev/null
    stop_tries=0
    while [ "$stop_tries" -lt 10 ]; do
        stop_alive=false
        for stop_pid in $job_family; do
            if [ "$stop_pid" != "$job" ] && kill -0 "$stop_pid" 2>/dev/null; then stop_alive=true; fi
        done
        [ "$stop_alive" = true ] || break
        sleep "$tick"
        stop_tries=$((stop_tries + 1))
    done
    # An interactive zsh ignores TERM.
    # shellcheck disable=SC2086
    kill -KILL $job_family 2>/dev/null
    wait "$job" 2>/dev/null
    job=''
}

# ============================================================================
# Terminal
# ============================================================================

open_terminal() {
    # With "curl ... | sh" the script itself is on stdin, so the keys are read
    # from the terminal. The subshells keep a failed exec from ending the script.
    if [ -t 0 ]; then
        exec 3<&0
    elif (exec </dev/tty) 2>/dev/null; then
        exec 3</dev/tty
    elif [ -t 2 ]; then
        exec 3<&2       # "su -c" runs commands without a /dev/tty
    elif [ -t 1 ]; then
        exec 3<&1
    else
        no_terminal
    fi
    if [ -t 1 ]; then
        exec 4>&1
    elif [ -t 2 ]; then
        exec 4>&2
    elif (exec >/dev/tty) 2>/dev/null; then
        exec 4>/dev/tty
    else
        no_terminal
    fi

    if sleep 0.01 2>/dev/null; then tick=0.1 ticks_per_second=10; fi
    term_size
    case ${TERM:-dumb} in
        dumb | unknown) ;;
        *)
            if [ "$term_cols" -ge 40 ] && has stty && has dd; then
                tty_saved=$(stty -g <&3 2>/dev/null) || tty_saved=''
                [ -z "$tty_saved" ] || ui=box
            fi
            ;;
    esac
    [ "$ui" = box ] || return 0
    bold="${esc}[1m" reset="${esc}[0m"
    [ -z "${NO_COLOR:-}" ] || return 0
    red="${esc}[31m" green="${esc}[32m" yellow="${esc}[33m" blue="${esc}[34m" cyan="${esc}[36m"
}

no_terminal() {
    die 'This installer asks questions, so it needs a terminal.' \
        'Run it from a terminal window (over ssh, use "ssh -t").'
}

term_size() {
    term_cols=80
    term_found=$(stty size <&3 2>/dev/null) || term_found=''
    case $term_found in
        [0-9]*' '[1-9]*) term_cols=${term_found#* } ;;
    esac
}

# Key by key and without echo. Ctrl-C keeps working; Ctrl-Z would leave the
# terminal half configured, so it is off meanwhile.
keys_on() {
    [ "$ui" = box ] || return 0
    stty -icanon -echo min 1 time 0 <&3 2>/dev/null
    stty susp undef <&3 2>/dev/null
    printf '%s[?25l' "$esc" >&4
}

keys_off() {
    [ "$ui" = box ] || return 0
    stty "$tty_saved" <&3 2>/dev/null
    printf '%s[?25h' "$esc" >&4
}

# Runs a command that may talk to the user, for example to ask for a password.
interactive() {
    keys_off
    "$@" <&3 >&4 2>&4
    interactive_status=$?
    keys_on
    return "$interactive_status"
}

# Drops keys pressed before a box was on screen: they were not answers to it.
drop_keys() {
    stty min 0 time 0 <&3 2>/dev/null
    dd bs=1024 count=1 <&3 >/dev/null 2>&1
    stty min 1 time 0 <&3 2>/dev/null
}

# Sets $key: enter, left, right, escape, resize, closed, none or a character.
# The first byte is read in the background because "wait" returns as soon as a
# signal arrives, while a foreground read would delay its trap.
read_key() {
    if [ -z "$job" ]; then
        dd bs=1 count=1 <&3 >"$work/key" 2>/dev/null &
        job=$!
    fi
    wait "$job" 2>/dev/null
    if [ "$resized" = true ]; then
        resized=false key=resize
        return
    fi
    job=''
    if [ ! -s "$work/key" ]; then
        key=closed
        return
    fi
    # One byte: read succeeds only when that byte is the newline.
    if IFS= read -r key <"$work/key"; then
        key=enter
        return
    fi
    case $key in
        "$esc") read_escape ;;
        "$tab") key=right ;;
        ' ' | "$(printf '\r')") key=enter ;;
        '') key=none ;;
    esac
}

# The rest of an arrow key (ESC [ C, ESC O C, ESC [ 1 ; 5 C). It arrives at once,
# so if nothing follows within 0.1 s it was the Escape key.
read_escape() {
    stty min 0 time 1 <&3 2>/dev/null
    key_rest=''
    while [ "${#key_rest}" -lt 12 ]; do
        key_byte=$(dd bs=1 count=1 <&3 2>/dev/null)
        [ -n "$key_byte" ] || break
        key_rest=$key_rest$key_byte
        case $key_rest in
            '[' | O | '['*[0-9\;]) ;;
            *) break ;;
        esac
    done
    stty min 1 time 0 <&3 2>/dev/null
    case $key_rest in
        '') key=escape ;;
        '['*[CB] | O[CB]) key=right ;;
        '['*[DAZ] | O[DA]) key=left ;;
        *) key=none ;;
    esac
}

# ============================================================================
# Boxes
# ============================================================================

# ask QUESTION [BODY]
# Draws a box with Yes, No and Cancel. Yes is always preselected. Returns 0 for
# Yes and 1 for No; Cancel leaves the installer. Each line of BODY is a
# paragraph, and "name<TAB>value" lines line up in two columns.
ask() {
    box_question=$1 box_body=${2-}
    if [ "$ui" = box ]; then ask_box; else ask_plain; fi
    case $answer in
        1) tag "$green" 'Yes ' "$1" ;;
        2) tag "$cyan" ' No ' "$1" ;;
        *)
            say ''
            info 'Cancelled.'
            exit 1
            ;;
    esac
    return $((answer - 1))
}

ask_box() {
    answer=1
    resized=false
    drop_keys
    trap 'resized=true' WINCH
    draw_box
    while :; do
        read_key
        case $key in
            enter) break ;;
            right) answer=$((answer % 3 + 1)) ;;
            left) answer=$(((answer + 1) % 3 + 1)) ;;
            escape) answer=3 ;;
            [Yy]) answer=1; break ;;
            [Nn]) answer=2; break ;;
            [Cc]) answer=3; break ;;
            closed) die 'The terminal was closed.' ;;
            resize)
                term_size
                # Lines that no longer fit have been wrapped: start over.
                if [ "$term_cols" -le $((box_width + 3)) ]; then
                    printf '%s[H%s[2J' "$esc" "$esc" >&4
                    draw_box
                fi
                continue
                ;;
            *) continue ;;
        esac
        # Only the row of options changes.
        printf '%s[4A\r%s%s[K%s\r%s[4B' "$esc" "$(options_row)" "$esc" "$box_edge" "$esc" >&4
    done
    trap - WINCH
    printf '\r%s[%sA%s[J' "$esc" "$box_rows" "$esc" >&4
}

options_row() {
    options_text=''
    options_number=0
    for option in Yes No Cancel; do
        options_number=$((options_number + 1))
        if [ "$options_number" = "$answer" ]; then
            options_text="$options_text$bold>> $option <<$reset"
        else
            options_text="$options_text   $option   "
        fi
    done
    printf '  |  %s' "$options_text"
}

draw_box() {
    term_size
    box_width=$((term_cols - 4))
    [ "$box_width" -le 68 ] || box_width=68
    # The right border is placed by column, not by counting characters, so a
    # path with accents cannot push it out of line.
    box_edge="$(printf '\r')${esc}[$((box_width + 1))C|"
    box_rule='+'
    while [ "${#box_rule}" -lt $((box_width - 1)) ]; do box_rule="$box_rule-"; done
    box_rule="  $box_rule+"
    box_frame='' box_rows=0
    box_inside=$((box_width - 6))
    wrap_out=box_text

    box_line "$box_rule"
    box_text ''
    wrap "$box_inside" "$box_question"
    box_text ''
    if [ -n "$box_body" ]; then
        while IFS= read -r body_line; do
            case $body_line in
                *"$tab"*) wrap "$box_inside" "${body_line#*"$tab"}" "${body_line%%"$tab"*}" ;;
                *) wrap "$box_inside" "$body_line" ;;
            esac
        done <<EOF
$box_body
EOF
        box_text ''
    fi
    box_line "$(options_row)$box_edge"
    box_text ''
    box_line "$box_rule"
    if [ "$term_cols" -ge 66 ]; then
        box_line '  Arrows: move    Enter: accept    Y / N / C: answer directly'
    else
        box_line '  Arrows + Enter, or Y / N / C'
    fi
    printf '%s' "$box_frame" >&4
}

box_line() {
    box_frame="$box_frame$1$nl"
    box_rows=$((box_rows + 1))
}
box_text() { box_line "  |  $1$box_edge"; }

# The same question for terminals that cannot move the cursor (TERM=dumb).
ask_plain() {
    say ''
    say "  $box_question"
    [ -z "$box_body" ] || printf '%s\n' "$box_body" | while IFS= read -r body_line; do
        say "    $body_line"
    done
    while :; do
        printf '  >> Yes <<   No   Cancel  [Y/n/c]: ' >&4
        IFS= read -r plain_reply <&3 || die 'The terminal was closed.'
        case $plain_reply in
            '' | [Yy]*) answer=1; return ;;
            [Nn]*) answer=2; return ;;
            [Cc]*) answer=3; return ;;
        esac
    done
}

# ============================================================================
# Background commands and downloads
# ============================================================================

# run LABEL COMMAND...: runs COMMAND with a spinner and its output in the log.
# It runs in the background so that a signal can stop it at once.
run() {
    run_label=$1
    shift
    : >"$work/log"
    "$@" </dev/null >>"$work/log" 2>&1 3<&- 4>&- &
    job=$!
    run_ticks=0
    while kill -0 "$job" 2>/dev/null; do
        if [ "$ui" = box ]; then
            case $((run_ticks % 4)) in
                0) run_mark='|' ;;
                1) run_mark='/' ;;
                2) run_mark='-' ;;
                *) run_mark="\\" ;;
            esac
            printf "\r  [ %s  ] %.$((term_cols - 10))s" "$run_mark" "$run_label" >&4
        fi
        if [ "$run_ticks" -ge $((time_limit * ticks_per_second)) ]; then
            stop_job
            echo "Stopped after $time_limit seconds." >>"$work/log"
            [ "$ui" = plain ] || printf '\r%s[K' "$esc" >&4
            return 124
        fi
        sleep "$tick"
        run_ticks=$((run_ticks + 1))
    done
    wait "$job"
    run_status=$?
    job=''
    [ "$ui" = plain ] || printf '\r%s[K' "$esc" >&4
    return "$run_status"
}

# fetch URL FILE: with curl or, if it is missing or fails, with wget.
# The shell writes the file: curl from a snap cannot write to /tmp itself.
fetch() {
    for fetch_tool in curl wget; do
        has "$fetch_tool" || continue
        for fetch_try in 1 2 3; do
            [ "$fetch_try" = 1 ] || sleep 2
            case $fetch_tool in
                curl) curl -fsSL --connect-timeout 15 --max-time 300 "$1" >"$2" ;;
                wget)
                    # Not every wget is GNU wget. In GNU's, -q hides the errors
                    # too, and --no-hsts keeps it from writing in HOME.
                    case $(wget --help 2>&1) in
                        *--no-hsts*) wget -nv --no-hsts -T 30 -t 1 -O - "$1" >"$2" ;;
                        *) wget -q -T 30 -O - "$1" >"$2" ;;
                    esac
                    ;;
            esac && [ -s "$2" ] && return 0
        done
    done
    echo "Could not download $1"
    return 1
}

# Are two text files equal? Without cmp, which is not always installed. The dot
# keeps the newlines at the end, which $(...) would drop.
same_file() {
    [ -r "$1" ] && [ -r "$2" ] && [ "$(cat "$1"; echo .)" = "$(cat "$2"; echo .)" ]
}

# $1 quoted for a shell.
quote() { printf '%s' "$1" | sed -e "s/'/'\\\\''/g" -e "1s/^/'/" -e "\$s/\$/'/"; }

# How a path is written in .zshrc: "$HOME/..." when possible.
rc_path() {
    # shellcheck disable=SC2016  # $HOME is written as it is
    case $1 in
        "$HOME"/*[\"\$\`\\]*) quote "$1" ;;
        "$HOME"/*) printf '"$HOME%s"' "${1#"$HOME"}" ;;
        *) quote "$1" ;;
    esac
}

# ============================================================================
# System checks
# ============================================================================

check_system() {
    [ "$(uname -s)" = Linux ] || die 'This installer is for Linux.' \
        "On other systems, follow the manual steps in $REPO_URL"
    uid=$(id -u)
    user=$(id -un 2>/dev/null) || user=$uid
    if [ -z "${HOME:-}" ]; then
        HOME=$(getent passwd "$uid" 2>/dev/null | awk -F: 'NR == 1 { print $6 }')
        export HOME
    fi
    while [ "$HOME" != / ] && [ "${HOME%/}" != "$HOME" ]; do HOME=${HOME%/}; done
    case $HOME in
        /*) ;;
        *) die 'HOME is not set to a full path.' 'Set it and run this again.' ;;
    esac
    [ -d "$HOME" ] && [ -w "$HOME" ] ||
        die "Your home directory ($HOME) does not exist or is read-only." \
            "If you came from another account, open a full session first: su - $user"

    # "curl ... | sudo sh" would leave root's files in the wrong place. A root
    # shell opened with "sudo -i" is fine: there, the parent is not sudo.
    if [ "$uid" = 0 ] && [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ] &&
        [ "$(cat "/proc/$PPID/comm" 2>/dev/null)" = sudo ]; then
        die "Run it without sudo, as $SUDO_USER." 'It asks for administrator rights only if it needs them.'
    fi
    if [ "$uid" = 0 ] && [ "$(stat -c %u "$HOME")" != 0 ]; then
        die "You are root, but $HOME belongs to $(stat -c %U "$HOME")." 'Run it as that user, without sudo.'
    fi
}

# "su" without a dash keeps the variables of the previous user, and these may name
# folders of that account.
forget_previous_user() {
    foreign_names=''
    for env_name in ZSH ZSH_CUSTOM ZSH_CACHE_DIR ZSH_COMPDUMP ZDOTDIR XDG_DATA_HOME; do
        eval "env_value=\${$env_name:-}"
        [ -n "$env_value" ] && is_foreign "$env_value" || continue
        unset "$env_name"
        case $env_name in
            ZSH | XDG_DATA_HOME) ;;     # .zshrc sets ZSH, and Zsh ignores the other
            *) foreign_names="$foreign_names $env_name" ;;
        esac
    done
    # The shell that is open still has them and would pass them on.
    [ -z "$foreign_names" ] || start_command="unset$foreign_names; exec zsh"
}

# Does $1 belong to another account? Something of root that can be read, such as
# /usr/share/oh-my-zsh, is for everybody; /root is not.
is_foreign() {
    foreign_dir=$(closest_folder "$1")
    foreign_owner=$(stat -L -c %u "$foreign_dir" 2>/dev/null)
    if [ "$foreign_owner" = "$uid" ]; then return 1; fi
    if [ "$uid" != 0 ] && [ -w "$foreign_dir" ]; then return 1; fi
    [ "$foreign_owner" != 0 ] || [ "$foreign_dir" != "$1" ]
}

# $1 or, if it does not exist yet, the closest folder above it that does.
closest_folder() {
    closest=$1
    while [ ! -e "$closest" ] && [ ! -L "$closest" ]; do
        case $closest in */*) closest=${closest%/*} ;; *) closest='' ;; esac
        [ -n "$closest" ] || closest=/
    done
    printf '%s' "$closest"
}

# Minimal containers may come without them.
check_tools() {
    missing=''
    for tool in awk cat chmod cp date df grep id ln ls mkdir mktemp mv readlink rm \
        rmdir sed sleep stat tail tr; do
        has "$tool" && continue
        case $tool in
            awk) tool=gawk ;;
            grep | sed) ;;
            *) tool=coreutils ;;
        esac
        case "$missing " in *" $tool "*) ;; *) missing="$missing $tool" ;; esac
    done
    [ -n "$missing" ] || return 0
    # shellcheck disable=SC2086  # a list of names
    plan_packages $missing
    ask 'Some basic tools are missing. Install them now?' "$packages_body" ||
        die 'The installer needs them.'
    install_packages
}

make_work_directory() {
    for work_base in /tmp "${TMPDIR:-/tmp}"; do
        [ -d "$work_base" ] && [ -w "$work_base" ] || continue
        # The name is known before the directory exists, so a signal in between
        # cannot leave it behind. mkdir fails if somebody else took the name.
        for _ in 1 2 3 4 5; do
            work=$(mktemp -u "$work_base/alev-install.XXXXXX") || break
            if mkdir -m 700 "$work" 2>/dev/null; then
                check_space "$work_base" 2
                return 0
            fi
            work=''
        done
    done
    die 'Could not create a folder in /tmp.' 'Check its permissions and run this again.'
}

# check_space FOLDER MB
check_space() {
    # The column before the percentage: the other ones may contain spaces.
    space_free=$(df -Pk "$1" 2>/dev/null |
        awk 'NR == 2 { for (i = 2; i <= NF; i++) if ($i ~ /^[0-9]+%$/) { print $(i - 1); exit } }' 2>/dev/null)
    case $space_free in '' | *[!0-9]*) return 0 ;; esac
    [ "$space_free" -ge $(($2 * 1024)) ] ||
        die "There is not enough free space in $(pretty "$1")." "The installer needs $2 MB there."
}

# ============================================================================
# System packages: only when something is missing, and only after asking
# ============================================================================

find_package_manager() {
    os_ids=''
    if [ -r /etc/os-release ]; then
        os_ids=$(sed -n -e 's/^ID=//p' -e 's/^ID_LIKE=//p' /etc/os-release | tr "\"'\n" '   ')
    fi
    package_manager=''
    # The distribution decides: Fedora also has apt, and Debian a game named pacman.
    for os_id in $os_ids; do
        case $os_id in
            debian | ubuntu) package_manager=apt-get ;;
            fedora | rhel | centos) if has dnf; then package_manager=dnf; else package_manager=yum; fi ;;
            arch) package_manager=pacman ;;
            *suse*) package_manager=zypper ;;
            alpine) package_manager=apk ;;
        esac
        [ -z "$package_manager" ] || break
    done
    if [ -n "$package_manager" ] && has "$package_manager"; then return 0; fi
    for package_manager in apt-get dnf yum pacman zypper apk xbps-install emerge eopkg; do
        if has "$package_manager"; then return 0; fi
    done
    return 1
}

find_root_method() {
    root_method=root
    [ "$uid" != 0 ] || return 0
    for root_method in sudo doas su; do
        if has "$root_method"; then return 0; fi
    done
    return 1
}

# as_root 'COMMAND LINE': shows it and runs it.
as_root() {
    info "Running as root: $1"
    case $root_method in
        root) interactive sh -c "$1" ;;
        sudo | doas) interactive "$root_method" sh -c "$1" ;;
        su)
            # su keeps the PATH of the user, which may not have the sbin folders.
            interactive su -s /bin/sh -c "PATH=/usr/sbin:/usr/bin:/sbin:/bin; export PATH; $1" root
            ;;
    esac
}

# Checks sudo before using it, and offers su to accounts that cannot use sudo.
# Not with "sudo -v": it asks for a password even if the account needs none.
get_root() {
    [ "$root_method" = sudo ] || return 0
    interactive sudo true && return 0
    has su || return 1
    ask 'sudo did not work. Use the root password instead?' \
        "The account $user may not be allowed to use sudo. Yes runs the same command with su, which asks for the password of root." ||
        return 1
    root_method=su
}

# Sets $package_manager, $root_method and $packages, or says what is missing.
plan_packages() {
    packages=$*
    find_package_manager || die "Missing: $packages. No known package manager was found." \
        'Install it and run this again.'
    find_root_method || die "Missing: $packages. Neither sudo, doas nor su is available." \
        'Ask your administrator to install it and run this again.'
    case $package_manager in
        apt-get) [ -e /etc/ssl/certs/ca-certificates.crt ] || packages="$packages ca-certificates" ;;
        # The full git of Fedora brings Perl and some 60 packages more.
        dnf) packages=$(printf '%s' "$packages" | sed 's/git/git-core/') ;;
        emerge) packages=$(printf '%s' "$packages" | sed 's/zsh/app-shells\/zsh/; s/git/dev-vcs\/git/; s/curl/net-misc\/curl/') ;;
    esac
    packages_body="Packages$tab$packages${nl}With$tab$package_manager"
    case $root_method in
        root) ;;
        su) packages_body="$packages_body and the root password (su)" ;;
        *) packages_body="$packages_body and $root_method" ;;
    esac
}

install_packages() {
    get_root || die 'Could not get administrator rights.' "Install this and run the installer again: $packages"
    run_package_manager || die "$package_manager could not install: $packages" \
        'See the messages above. You can also install it by hand and run this again.'
    hash -r 2>/dev/null
}

run_package_manager() {
    case $package_manager in
        apt-get)
            # Waits for another apt instead of failing, and keeps needrestart quiet.
            apt_install="DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 apt-get -o DPkg::Lock::Timeout=120 install -y --no-install-recommends $packages"
            # A fresh system has no package lists, and old ones point to files
            # that no longer exist.
            if [ -n "$(apt-cache show "${packages%% *}" 2>/dev/null)" ] && as_root "$apt_install"; then
                return 0
            fi
            as_root "apt-get update && $apt_install"
            ;;
        dnf) as_root "dnf install -y --setopt=install_weak_deps=False $packages" ;;
        yum) as_root "yum install -y $packages" ;;
        pacman)
            as_root "pacman -S --needed --noconfirm $packages" && return 0
            ask 'pacman could not install it. Upgrade the system?' \
                "The package list is probably out of date, and Arch only supports full upgrades. Yes runs \"pacman -Syu $packages\", which shows every change and asks before going on." ||
                return 1
            as_root "pacman -Syu --needed $packages"
            ;;
        zypper) as_root "zypper --non-interactive install $packages" ;;
        apk) as_root "apk add $packages" ;;
        xbps-install) as_root "xbps-install -Sy $packages" ;;
        eopkg) as_root "eopkg install -y $packages" ;;
        emerge) as_root "emerge --ask=n $packages" ;;
    esac
}

check_zsh() {
    if ! has zsh; then
        # Oh My Zsh is downloaded with git: add it now to ask for root only once.
        if has git || [ -f "$HOME/.oh-my-zsh/oh-my-zsh.sh" ]; then
            plan_packages zsh
        else
            plan_packages zsh git
        fi
        ask 'Zsh is not installed. Install it now?' \
            "Alev is a Zsh theme. Installing Zsh needs administrator rights.$nl$nl$packages_body" ||
            die 'Alev needs Zsh.'
        install_packages
        has zsh || die 'Zsh is still missing after installing it.'
    fi
    zsh_bin=$(command -v zsh)
    # shellcheck disable=SC2016  # expanded by zsh
    zsh_version=$("$zsh_bin" -f -c 'print -r -- $ZSH_VERSION' 2>/dev/null) || zsh_version=''
    [ -n "$zsh_version" ] || die "Zsh is installed ($zsh_bin) but does not start."
    # shellcheck disable=SC2016
    "$zsh_bin" -f -c 'autoload -Uz is-at-least && is-at-least "$1"' zsh "$MIN_ZSH" 2>/dev/null ||
        die "Zsh $zsh_version is too old: Alev needs $MIN_ZSH or newer." \
            'Update zsh with your package manager and run this again.'
    ok "Zsh $zsh_version"
}

# ============================================================================
# What is already installed
# ============================================================================

# Runs inside "zsh -i -c", after the user's own startup files, and writes what
# it finds to $ALEV_PROBE_OUT.
write_probe() {
    cat >"$work/probe.zsh" <<'EOF'
builtin unsetopt aliases
builtin unset HISTFILE
typeset -g __alevp_hook __alevp_before __alevp_other=
# What zsh does before each prompt: the precmd function and then every hook.
# The hook that takes the prompt away from Alev is the one in conflict.
for __alevp_hook in precmd "${precmd_functions[@]}"; do
  if (( ${+functions[$__alevp_hook]} )); then
    __alevp_before=$PROMPT
    "$__alevp_hook" </dev/null >/dev/null 2>&1
    if [[ "$PROMPT" == *__alev_prompt_rendered_text* ]]; then
      __alevp_other=
    elif [[ "$__alevp_before" == *__alev_prompt_rendered_text* ]]; then
      __alevp_other=$__alevp_hook
    fi
  fi
done
{
  builtin print -r -- "omz=$(( ${+functions[is_plugin]} || ${+functions[is_theme]} ))"
  builtin print -r -- "zsh=${ZSH-}"
  builtin print -r -- "custom=${ZSH_CUSTOM-}"
  builtin print -r -- "theme=${ZSH_THEME-}"
  builtin print -r -- "alev=${+functions[__alev_zsh_precmd]}"
  builtin print -r -- "dark=${_ALEV_DARK_THEME-}"
  builtin print -r -- "icons=${_ALEV_ICON_MODE-}"
  builtin print -r -- "uptime=${_ALEV_UPTIME_ENABLED-}"
  if [[ "$PROMPT" == *__alev_prompt_rendered_text* && -n "${__alev_prompt_rendered_text-}" ]]; then
    builtin print -r -- "prompt=alev"
  else
    builtin print -r -- "prompt=other"
  fi
  builtin print -r -- "hook=$__alevp_other"
  builtin print -r -- "done=1"
} >| "$ALEV_PROBE_OUT"
EOF
}

# Starts Zsh as a new terminal would. $1: another directory to read .zshrc from.
# Always called through "run", so nothing set here leaks into the installer.
start_zsh() {
    rm -f "$work/probe.out"
    cd "$HOME" || return 1
    unset ZSH ZSH_CUSTOM ZSH_THEME ZSH_CACHE_DIR ZSH_COMPDUMP
    unset _ALEV_DARK_THEME _ALEV_ICON_MODE _ALEV_UPTIME_ENABLED
    export ALEV_PROBE_OUT="$work/probe.out" ALEV_PROBE="$work/probe.zsh"
    export DISABLE_AUTO_UPDATE=true
    # Looks like it is already inside a multiplexer, so .zshrc does not open one.
    export TMUX="${TMUX:-alev-installer}" STY="${STY:-alev-installer}" ZELLIJ="${ZELLIJ:-0}"
    case ${TERM:-dumb} in dumb | unknown) export TERM=xterm-256color ;; esac
    [ -z "${1-}" ] || export ZDOTDIR="$1"
    # In its own session zsh cannot take over the terminal of the installer.
    if has setsid; then set -- setsid "$zsh_bin" -i; else set -- "$zsh_bin" +m -i; fi
    # shellcheck disable=SC2016
    exec "$@" -c 'builtin source "$ALEV_PROBE"'
}

# probe SECONDS LABEL [ZDOTDIR]: fills in the p_* variables. Fails if .zshrc did
# not get to its end.
probe() {
    time_limit=$1
    probe_label=$2
    shift 2
    run "$probe_label" start_zsh "$@"
    probe_status=$?
    time_limit=900
    p_omz='' p_zsh='' p_custom='' p_theme='' p_alev='' p_dark='' p_icons='' p_uptime=''
    p_prompt='' p_hook='' p_done=''
    [ -f "$work/probe.out" ] || return 1
    while IFS= read -r probe_line; do
        probe_value=${probe_line#*=}
        case $probe_line in
            omz=*) p_omz=$probe_value ;;
            zsh=*) p_zsh=$probe_value ;;
            custom=*) p_custom=$probe_value ;;
            theme=*) p_theme=$probe_value ;;
            alev=*) p_alev=$probe_value ;;
            dark=*) p_dark=$probe_value ;;
            icons=*) p_icons=$probe_value ;;
            uptime=*) p_uptime=$probe_value ;;
            prompt=*) p_prompt=$probe_value ;;
            hook=*) p_hook=$probe_value ;;
            done=*) p_done=$probe_value ;;
        esac
    done <"$work/probe.out"
    # 124: it was stopped. What it had time to say is not to be trusted.
    [ "$probe_status" != 124 ] || p_done=''
    [ "$p_done" = 1 ]
}

# ~/.zshenv may move .zshrc to another directory. Zsh knows; sh does not.
find_zdotdir() {
    # shellcheck disable=SC2016
    ALEV_PROBE_OUT="$work/zdotdir" "$zsh_bin" -c 'print -r -- "${ZDOTDIR-}" >| "$ALEV_PROBE_OUT"'
}

# A full path without repeated or final slashes, or nothing.
clean_path() {
    case $1 in
        /*) printf '%s' "$1" | tr -d '\r' | tr -s / | sed 's/\(.\)\/$/\1/' ;;
    esac
}

# Value of a plain "NAME=value" line of .zshrc, for when Zsh could not tell.
rc_value() {
    rc_text=$(LC_ALL=C sed -n "s/^[[:space:]]*\(export[[:space:]][[:space:]]*\)\{0,1\}$1=//p" "$rc" | tail -n 1)
    rc_text=$(printf '%s' "${rc_text%%#*}" | tr -d "\"'\r" | sed 's/[[:space:]]*$//')
    # shellcheck disable=SC2016,SC2088  # the text as written in .zshrc
    case $rc_text in
        '$HOME'/*) printf '%s%s' "$HOME" "${rc_text#'$HOME'}" ;;
        '${HOME}'/*) printf '%s%s' "$HOME" "${rc_text#'${HOME}'}" ;;
        '~'/*) printf '%s%s' "$HOME" "${rc_text#'~'}" ;;
        *'$'*) ;;
        *) printf '%s' "$rc_text" ;;
    esac
}

# Can the current user write in $1, or create it if it does not exist yet?
can_write_in() {
    write_dir=$(closest_folder "$1")
    [ -d "$write_dir" ] && [ -w "$write_dir" ]
}

# The file Oh My Zsh loads for theme $1, in its own order of preference.
theme_file() {
    for theme_path in "$custom_dir/$1.zsh-theme" "$custom_dir/themes/$1.zsh-theme" \
        "$omz_dir/themes/$1.zsh-theme"; do
        if [ -f "$theme_path" ]; then
            printf '%s' "$theme_path"
            return 0
        fi
    done
    return 1
}

check_configuration() {
    time_limit=20
    run 'Looking at your Zsh configuration' find_zdotdir
    time_limit=900
    zdot=''
    [ ! -f "$work/zdotdir" ] || IFS= read -r zdot <"$work/zdotdir"
    zdot=$(clean_path "$zdot")
    zdot=${zdot:-$HOME}
    rc=$zdot/.zshrc rc_target=$zdot/.zshrc
    rc_exists=false rc_load=none rc_valid=true
    p_done='' p_omz='' p_zsh='' p_custom='' p_theme='' p_alev=''

    if [ -L "$rc" ] && [ ! -e "$rc" ]; then
        die "$(pretty "$rc") is a broken link to $(readlink "$rc")." 'Fix it or delete it and run this again.'
    elif [ -e "$rc" ]; then
        [ -f "$rc" ] || die "$(pretty "$rc") is not a regular file."
        [ -r "$rc" ] || die "$(pretty "$rc") cannot be read." "Fix it with: sudo chown $user $(quote "$rc")"
        rc_exists=true
        rc_target=$(readlink -f "$rc")
        cp "$rc" "$work/zshrc.old" || die "Could not copy $(pretty "$rc") to /tmp."
    fi
    if [ -s "$rc" ]; then
        if rc_program windows "$rc"; then
            info "$(pretty "$rc") has Windows line endings, which Zsh cannot read: they will be fixed"
        elif ! "$zsh_bin" -f -n "$rc" >/dev/null 2>&1; then
            rc_valid=false
        fi
        probe 20 'Looking at your Zsh configuration'
        if rc_loads_omz "$rc"; then
            rc_load=here
        elif [ "$p_omz" = 1 ]; then
            rc_load=elsewhere
        fi
    fi
    # What was there before: every later probe changes the p_* variables.
    rc_completed=$p_done old_omz=$p_omz old_zsh=$p_zsh old_custom=$p_custom old_theme=$p_theme
    if [ "$rc_exists" = true ] && [ "$rc_completed" != 1 ]; then
        old_zsh=$(rc_value ZSH) old_custom=$(rc_value ZSH_CUSTOM) old_theme=$(rc_value ZSH_THEME)
    fi
    old_zsh=$(clean_path "$old_zsh") old_custom=$(clean_path "$old_custom")
    find_omz
    find_alev
}

find_omz() {
    need_omz=false omz_dir='' env_zsh=$(clean_path "${ZSH:-}")
    for omz_candidate in "$old_zsh" "$env_zsh" "$HOME/.oh-my-zsh" "$HOME/.ohmyzsh" \
        "$zdot/ohmyzsh" "$zdot/.oh-my-zsh" "${XDG_DATA_HOME:-$HOME/.local/share}/oh-my-zsh" \
        /usr/share/oh-my-zsh /usr/local/share/oh-my-zsh; do
        if [ -n "$omz_candidate" ] && [ -f "$omz_candidate/oh-my-zsh.sh" ]; then
            omz_dir=$omz_candidate
            break
        fi
    done
    if [ -z "$omz_dir" ]; then
        need_omz=true
        omz_dir=$HOME/.oh-my-zsh
        # A .zshrc from other dotfiles may already say where it should be. Some
        # people use $ZSH for a folder of their own: leave that one alone.
        for omz_candidate in "$old_zsh" "$env_zsh"; do
            [ -n "$omz_candidate" ] && can_write_in "$omz_candidate" || continue
            case $omz_candidate in
                */*oh-my-zsh | */*ohmyzsh) ;;
                *) [ ! -e "$omz_candidate" ] || continue ;;
            esac
            omz_dir=$omz_candidate
            break
        done
    fi
    custom_dir=${old_custom:-$(clean_path "${ZSH_CUSTOM:-}")}
    if [ -z "$custom_dir" ] || [ "$custom_dir" = "$old_zsh/custom" ] ||
        { [ ! -d "$custom_dir" ] && ! can_write_in "$custom_dir"; }; then
        custom_dir=$omz_dir/custom
    fi

    if [ "$need_omz" = true ]; then
        info 'Oh My Zsh is not installed yet'
    else
        ok "Oh My Zsh in $(pretty "$omz_dir")"
    fi
}

# Sets alev_state (absent, inactive or active), alev_file and its settings.
find_alev() {
    alev_state=absent alev_file='' now_theme='' now_dark=true now_icons=nf now_uptime=true
    if [ "$need_omz" = false ]; then
        case $old_theme in alev | alev-*) alev_file=$(theme_file "$old_theme") ;; esac
        for alev_name in alev alev-nf alev-nf-uptime alev-light-nf alev-light; do
            [ -z "$alev_file" ] || break
            alev_file=$(theme_file "$alev_name")
        done
    fi
    if [ -z "$alev_file" ]; then
        info 'Alev is not installed yet'
        return
    fi
    if [ "$p_alev" = 1 ]; then
        alev_state=active now_theme=$old_theme
        now_dark=$p_dark now_icons=$p_icons now_uptime=$p_uptime
        ok 'Alev is installed and active'
    else
        alev_state=inactive
        now_dark=$(theme_option "$alev_file" DARK_THEME)
        now_icons=$(theme_option "$alev_file" ICON_MODE)
        now_uptime=$(theme_option "$alev_file" UPTIME_ENABLED)
        info "Alev is installed but not active (current theme: ${old_theme:-none})"
    fi
    # The theme itself treats any other value like these.
    [ "$now_dark" = true ] || now_dark=false
    case $now_icons in nf | unicode) ;; *) now_icons=ascii ;; esac
    [ "$now_uptime" = true ] || now_uptime=false
}

# ============================================================================
# The theme file
# ============================================================================

# Reads a theme on stdin and writes it with the given DARK, ICONS and UPTIME.
# Nothing else in it changes.
set_theme_options() {
    # shellcheck disable=SC2016  # literal ${...} of the theme
    LC_ALL=C sed \
        -e 's/^\([[:space:]]*: ${_ALEV_DARK_THEME:=\)[^}]*}/\1'"$1"'}/' \
        -e 's/^\([[:space:]]*: ${_ALEV_ICON_MODE:=\)[^}]*}/\1'"$2"'}/' \
        -e 's/^\([[:space:]]*: ${_ALEV_UPTIME_ENABLED:=\)[^}]*}/\1'"$3"'}/'
}

theme_option() {
    # shellcheck disable=SC2016
    LC_ALL=C sed -n 's/^[[:space:]]*: ${_ALEV_'"$2"':=\([^}]*\)}.*/\1/p' "$1" | tail -n 1
}

# Are these two files the same theme, whatever their settings?
same_theme() {
    [ "$(set_theme_options - - - <"$1")" = "$(set_theme_options - - - <"$2")" ]
}

# Is FILE a whole Alev theme, with each of the three settings exactly once?
is_alev_theme() {
    LC_ALL=C awk '
        /^[ \t]*: [$][{]_ALEV_DARK_THEME:=/ { dark++ }
        /^[ \t]*: [$][{]_ALEV_ICON_MODE:=/ { icons++ }
        /^[ \t]*: [$][{]_ALEV_UPTIME_ENABLED:=/ { uptime++ }
        END { exit !(dark == 1 && icons == 1 && uptime == 1) }
    ' "$1" 2>/dev/null && "$zsh_bin" -f -n "$1" 2>/dev/null
}

download_theme() {
    for theme_source in "$THEME_URL" "$THEME_MIRROR"; do
        fetch "$theme_source" "$work/theme.release" || continue
        if is_alev_theme "$work/theme.release"; then return 0; fi
        echo "This is not the Alev theme: $theme_source"
    done
    if has git; then
        GIT_TERMINAL_PROMPT=0 git clone -q --depth 1 --branch "$ALEV_VERSION" "$REPO_URL.git" "$work/alev-git" &&
            cp "$work/alev-git/alev.zsh-theme" "$work/theme.release" &&
            is_alev_theme "$work/theme.release" && return 0
        echo "Could not get Alev $ALEV_VERSION with git"
    fi
    return 1
}

# Downloads the theme before asking anything about it, because the first question
# is whether to replace the file that is already installed. If there is one, not
# having a connection does not stop the installer.
get_theme() {
    theme_release='' alev_usable=false
    if [ -n "$alev_file" ] && is_alev_theme "$alev_file"; then alev_usable=true; fi
    if [ "$alev_usable" = false ] && ! has curl && ! has wget && ! has git; then
        plan_packages curl
        ask 'curl is needed to download Alev. Install it now?' "$packages_body" || die 'Alev could not be downloaded.'
        install_packages
    fi
    [ "$alev_usable" = false ] || time_limit=30
    if run "Downloading Alev $ALEV_VERSION" download_theme; then
        theme_release=$work/theme.release
        ok "Alev $ALEV_VERSION downloaded"
    elif [ "$alev_usable" = true ]; then
        warn "Alev $ALEV_VERSION could not be downloaded, so the file you already have is used"
    else
        die_with_log "Alev $ALEV_VERSION could not be downloaded." \
            "Check your connection and that this release exists: $REPO_URL/releases/tag/$ALEV_VERSION"
    fi
    time_limit=900
}

# ============================================================================
# The .zshrc file
# ============================================================================

# One awk program does everything that has to do with the lines of .zshrc, so
# that all of it agrees on what loads Oh My Zsh and what sets a variable.
write_rc_program() {
    cat >"$work/rc.awk" <<'EOF'
# A line without its indentation, or "" if it is a comment.
function code(s) {
    sub(/^[ \t]+/, "", s)
    return (s ~ /^#/) ? "" : s
}
function indentation(s) {
    match(s, /^[ \t]*/)
    return substr(s, 1, RLENGTH)
}
function unquoted(s) {
    return (s ~ /^".*"$/ || s ~ /^'.*'$/) ? substr(s, 2, length(s) - 2) : s
}
function loads_omz(s) {
    return code(s) ~ /(^|[ \t;&|({])(source|\.)[ \t]+[^#]*oh-my-zsh\.sh/
}
# Does the line set NAME, alone or together with something else?
function mentions(s, name) {
    return code(s) ~ ("(^|[^A-Za-z0-9_$])" name "=")
}
# Is the line just NAME=value, maybe with export and a comment? If so, it is
# split in head, value and rest.
function sets(s, name,    at) {
    if (code(s) !~ ("^((export|typeset|declare|local|readonly)[ \t]+(-[A-Za-z]+[ \t]+)*)?" name "=")) return 0
    at = index(s, name "=") + length(name)
    head = substr(s, 1, at)
    rest = substr(s, at + 1)
    if (!match(rest, /^("[^"]*"|'[^']*'|[^ \t\r;&|<>()"'`#$]+)/)) RLENGTH = 0
    value = substr(rest, 1, RLENGTH)
    rest = substr(rest, RLENGTH + 1)
    return rest ~ /^[ \t\r]*$/ || rest ~ /^[ \t]+#/
}
# Gives NAME a new value on the lines that already set it, up to line LAST. What
# cannot be edited in place is overridden right before Oh My Zsh loads.
function assign(name, new, always, last,    i, simple, complex) {
    for (i = 1; i <= last; i++) {
        if (sets(line[i], name)) {
            simple = i
            if (unquoted(value) != unquoted(new)) line[i] = head new rest
        } else if (mentions(line[i], name)) complex = i
    }
    if (complex > simple || (always && !simple)) extra[++extras] = name "=" new
}
{
    line[++count] = $0
    if ($0 ~ /\r$/) windows++
}
END {
    mode = ENVIRON["RC_MODE"]
    # Zsh takes the \r of Windows line endings as part of each command.
    if (mode == "windows") exit !(count && windows == count)
    if (windows == count) for (i = 1; i <= count; i++) sub(/\r$/, "", line[i])
    for (i = 1; i <= count; i++) if (loads_omz(line[i])) {
        if (!load_first) load_first = i
        load_last = i
    }
    before = load_last ? load_last : count

    if (mode == "loads") exit !load_first

    # Is ZSH_THEME set to alev, and to nothing else after that?
    if (mode == "check") {
        for (i = 1; i <= before; i++)
            if (mentions(line[i], "ZSH_THEME")) active = (sets(line[i], "ZSH_THEME") && unquoted(value) == "alev")
        exit !active
    }

    # RC_OFF: numbers of the lines to turn off.
    amount = split(ENVIRON["RC_OFF"], numbers, " ")
    for (i = 1; i <= amount; i++) off[numbers[i]] = 1

    # Which other lines load the prompt tool in RC_FIND?
    if (mode == "find") {
        for (i = 1; i <= count; i++) if (!off[i] && code(line[i]) ~ ENVIRON["RC_FIND"]) {
            text = code(line[i])
            sub(/[ \t]+$/, "", text)
            print i "\t" text
        }
        exit
    }

    # Powerlevel10k shows its prompt from a cache before .zshrc ends. Without it
    # that prompt would still flash. It is always these three lines.
    if (ENVIRON["RC_P10K"] == "off") for (i = 1; i + 2 <= count; i++)
        if (code(line[i]) ~ /^if .*p10k-instant-prompt.*then[ \t\r]*$/ &&
            code(line[i + 1]) ~ /^(source|\.) .*p10k-instant-prompt/ &&
            code(line[i + 2]) ~ /^fi[ \t\r]*$/) off[i] = off[i + 1] = off[i + 2] = 1

    # These would win over the settings in the theme file.
    assign("_ALEV_DARK_THEME", ENVIRON["RC_DARK"], 0, count)
    assign("_ALEV_ICON_MODE", ENVIRON["RC_ICONS"], 0, count)
    assign("_ALEV_UPTIME_ENABLED", ENVIRON["RC_UPTIME"], 0, count)

    # What is added goes first in the file, so that what the user wrote still
    # has the last word.
    if (mode == "add") {
        print "# >>> alev-zsh installer >>>"
        print "export ZSH=" ENVIRON["RC_ZSH"]
        if (ENVIRON["RC_CUSTOM"] != "") print "ZSH_CUSTOM=" ENVIRON["RC_CUSTOM"]
        print "ZSH_THEME=\"alev\""
        print "source \"$ZSH/oh-my-zsh.sh\""
        print "# <<< alev-zsh installer <<<"
        if (count) print ""
    } else {
        if (ENVIRON["RC_ZSH"] != "") assign("ZSH", ENVIRON["RC_ZSH"], 1, before)
        if (ENVIRON["RC_CUSTOM"] != "") assign("ZSH_CUSTOM", ENVIRON["RC_CUSTOM"], 1, before)
        if (ENVIRON["RC_THEME"] != "") assign("ZSH_THEME", ENVIRON["RC_THEME"], 1, before)
        if (!load_first && extras) {
            print "# Added by the Alev installer. Another file loads Oh My Zsh."
            for (i = 1; i <= extras; i++) print extra[i]
            print ""
        }
    }
    for (i = 1; i <= count; i++) {
        if (i == load_first && mode != "add") for (j = 1; j <= extras; j++) print indentation(line[i]) extra[j]
        if (off[i]) print indentation(line[i]) "# Turned off by the Alev installer: " code(line[i])
        else print line[i]
    }
    if (ENVIRON["RC_TAIL"] != "") print "\n" ENVIRON["RC_TAIL"]
}
EOF
}

# rc_program MODE FILE [PATTERN]
rc_program() {
    LC_ALL=C RC_MODE="$1" RC_FIND="${3-}" \
        RC_ZSH="${rc_zsh-}" RC_CUSTOM="${rc_custom-}" RC_THEME="${rc_theme-}" \
        RC_DARK="${use_dark-}" RC_ICONS="${use_icons-}" RC_UPTIME="${use_uptime-}" \
        RC_OFF="${rc_off-}" RC_TAIL="${rc_tail-}" RC_P10K="${rc_p10k-}" \
        awk -f "$work/rc.awk" "$2"
}
rc_loads_omz() { rc_program loads "$1"; }
rc_sets_alev() { rc_program check "$1"; }

# Writes $work/zshrc.new. rc_plan says what to start from:
#   edit       .zshrc loads Oh My Zsh: only change its theme
#   elsewhere  .zshrc loads it through another file: set the theme before that
#   add        .zshrc does not load it: add that at the top
#   new        no .zshrc, or the user wants a clean one: Oh My Zsh's template
make_zshrc() {
    rc_mode=edit rc_input=$work/zshrc.old rc_zsh=$(rc_path "$omz_dir") rc_custom=''
    case $rc_plan in
        edit)
            # Leave ZSH alone, unless it points elsewhere or nothing sets it.
            if [ "$old_zsh" = "$omz_dir" ]; then
                rc_zsh=''
            elif [ -z "$old_zsh" ] && { [ "$old_omz" = 1 ] || [ "$rc_completed" != 1 ]; }; then
                rc_zsh=''
            fi
            ;;
        elsewhere) rc_zsh='' ;;
        add) rc_mode=add ;;
        new)
            rc_input=$omz_ready/templates/zshrc.zsh-template
            if [ ! -f "$rc_input" ] || ! rc_loads_omz "$rc_input"; then
                rc_mode=add rc_input=/dev/null
            fi
            ;;
    esac
    rc_default=$omz_dir/custom
    case $rc_plan in edit | elsewhere) rc_default=${old_custom:-$rc_default} ;; esac
    [ "$custom_dir" = "$rc_default" ] || rc_custom=$(rc_path "$custom_dir")

    # Zsh may already have said that the active theme is alev.
    rc_theme='"alev"'
    if [ "$rc_plan" != new ] && [ "$now_theme" = alev ]; then rc_theme=''; fi

    rc_program "$rc_mode" "$rc_input" >"$work/zshrc.new" || return 1
    [ -z "$rc_theme" ] || rc_sets_alev "$work/zshrc.new" || return 1
    # A file that already had a syntax error is judged later, by starting Zsh.
    [ "$rc_plan" != new ] && [ "$rc_valid" = false ] || "$zsh_bin" -f -n "$work/zshrc.new"
}

# ============================================================================
# Questions
# ============================================================================

icons_name() { case $1 in nf) printf 'Nerd Font' ;; ascii) printf 'ASCII' ;; *) printf 'Unicode' ;; esac; }
uptime_name() { if [ "$1" = true ]; then printf 'shown'; else printf 'hidden'; fi; }
background_name() { if [ "$1" = true ]; then printf 'dark'; else printf 'light'; fi; }

settings_rows() {
    printf 'Icons\t%s\nUptime\t%s\nBackground\t%s\n' \
        "$(icons_name "$1")" "$(uptime_name "$2")" "$(background_name "$3")"
}

is_empty_dir() { [ -d "$1" ] && [ -z "$(ls -A "$1" 2>/dev/null)" ]; }

ask_omz() {
    use_git=true
    [ "$need_omz" = true ] || return 0
    if [ ! -e "$omz_dir" ] && [ ! -L "$omz_dir" ] || is_empty_dir "$omz_dir"; then
        ask 'Oh My Zsh is not installed. Install it now?' \
            "Alev is a theme for Oh My Zsh. It goes in $(pretty "$omz_dir") and does not need administrator rights." ||
            die 'Alev needs Oh My Zsh.'
    else
        ask "Oh My Zsh in $(pretty "$omz_dir") is incomplete. Replace it?" \
            'It has no oh-my-zsh.sh, so it cannot start. Yes renames that folder to end in .bak and installs a new copy.' ||
            die 'Alev needs Oh My Zsh.'
    fi
    ! has git || return 0
    if has tar && has gzip && { has curl || has wget; }; then
        if ask 'Git is not installed. Go on without it?' \
            'Oh My Zsh works without git, but it cannot update itself, and Alev cannot show the state of your repositories. No installs git, which needs administrator rights.'; then
            use_git=false
            return 0
        fi
        plan_packages git
    else
        plan_packages git
        ask 'Git is not installed. Install it now?' \
            "It is needed to download Oh My Zsh.$nl$nl$packages_body" || die 'Oh My Zsh needs git.'
    fi
    install_packages
    has git || die 'Git is still missing after installing it.'
}

# The current value of a setting, for its box. Nothing if Alev is not installed.
now_row() { [ "$alev_state" = absent ] || printf '\n\nNow\t%s' "$1"; }

ask_settings() {
    use_icons=ascii use_uptime=false use_dark=false
    if ask 'Does your terminal use a Nerd Font?' \
        "Yes draws Alev with Nerd Font icons. If you see empty squares instead of icons, run this again and answer No.$(now_row "$(icons_name "$now_icons")")"; then
        use_icons=nf
    elif ask 'Use Unicode symbols instead?' \
        "Yes draws Alev with common Unicode symbols. No uses only ASCII, which works with any font.$(now_row "$(icons_name "$now_icons")")"; then
        use_icons=unicode
    fi
    if ask 'Show the system uptime in the prompt?' \
        "Handy on servers and on any machine that stays on for days.$(now_row "$(uptime_name "$now_uptime")")"; then
        use_uptime=true
    fi
    if ask 'Is your terminal background dark?' \
        "Yes picks colors for a dark background. No picks colors for a light one.$(now_row "$(background_name "$now_dark")")"; then
        use_dark=true
    fi
}

# The theme file to start from: the one of the release or the one installed.
choose_theme_base() {
    theme_base=${theme_release:-$alev_file}
    [ -n "$alev_file" ] && [ -n "$theme_release" ] || return 0
    if [ "$alev_usable" = false ]; then
        info "Your Alev file cannot be configured, so $ALEV_VERSION will replace it"
    elif ! same_theme "$alev_file" "$theme_release" &&
        ! ask "Replace your Alev with $ALEV_VERSION?" \
            "$(pretty "$alev_file") is from another release or has changes of your own. Yes installs $ALEV_VERSION and keeps a copy of it. No keeps using it and only sets its icons, uptime and background."; then
        theme_base=$alev_file
    fi
}

choose_rc_plan() {
    if [ ! -s "$rc" ]; then
        rc_plan=new
    elif [ "$rc_load" = here ]; then
        rc_plan=edit
    elif [ "$rc_load" = elsewhere ]; then
        rc_plan=elsewhere
    elif ask "Keep what you have in $(pretty "$rc")?" \
        'It does not load Oh My Zsh yet. Yes adds that at the top and leaves the rest as it is. No starts from the clean file that comes with Oh My Zsh. Either way, your current file is saved first.'; then
        rc_plan=add
    else
        rc_plan=new
    fi
}

find_login_shell() {
    login_shell=$(getent passwd "$user" 2>/dev/null | awk -F: 'NR == 1 { print $7 }')
    [ -n "$login_shell" ] || login_shell=$(awk -F: -v name="$user" '$1 == name { print $7; exit }' /etc/passwd 2>/dev/null)
}

choose_shell() {
    change_shell=false new_shell=''
    find_login_shell
    case $login_shell in '' | */zsh) return 0 ;; esac
    # chsh only takes the paths in /etc/shells, and "command -v" may give another
    # one: it is /usr/sbin/zsh in Fedora and Arch.
    if [ ! -r /etc/shells ] || grep -qxF "$zsh_bin" /etc/shells; then
        new_shell=$zsh_bin
    else
        while IFS= read -r shell_path; do
            case $shell_path in
                /*/zsh) if [ -x "$shell_path" ]; then new_shell=$shell_path; break; fi ;;
            esac
        done </etc/shells
    fi
    shell_how='Yes runs chsh, which may ask for your password.'
    if ! has chsh; then
        # Fedora does not install chsh by default.
        if [ -x /usr/sbin/usermod ] && find_root_method; then
            [ "$root_method" = root ] || shell_how="This system has no chsh, so Yes runs usermod with $root_method."
        else
            new_shell=''
        fi
    fi
    if [ -z "$new_shell" ]; then
        info "Your default shell is still $login_shell: this system has no way to change it"
        return 0
    fi
    if ask 'Make Zsh your default shell?' \
        "Now it is $login_shell. $shell_how With No, open Zsh by typing zsh."; then
        change_shell=true
    fi
}

# What will really change. The theme and .zshrc are built now, unless .zshrc needs
# the template of an Oh My Zsh to be downloaded, and compared with the installed.
find_changes() {
    links_from=''
    if ! can_write_in "$custom_dir/themes"; then
        # Oh My Zsh is installed for the whole system.
        links_from=$custom_dir
        custom_dir=$HOME/.oh-my-zsh-custom
    fi
    theme_target=$custom_dir/themes/alev.zsh-theme
    [ ! -f "$custom_dir/alev.zsh-theme" ] || theme_target=$custom_dir/alev.zsh-theme
    [ ! -d "$theme_target" ] || die "$(pretty "$theme_target") is a folder." 'Move it and run this again.'

    theme_changes=true rc_changes=true rc_off='' rc_tail='' rc_p10k=''
    case $old_theme in *powerlevel10k*) rc_p10k=off ;; esac
    build_theme || die_with_log 'The theme could not be configured.'
    if same_file "$theme_target" "$work/theme.new"; then theme_changes=false; fi
    omz_ready=$omz_dir
    if [ "$need_omz" = false ] || [ "$rc_plan" != new ]; then
        make_zshrc >"$work/log" 2>&1 || die_with_log "$(pretty "$rc") could not be edited safely."
        if [ "$rc_exists" = true ] && same_file "$work/zshrc.new" "$work/zshrc.old"; then rc_changes=false; fi
    fi
    if [ "$rc_changes$rc_exists" = truetrue ] && [ ! -w "$rc_target" ] && [ ! -w "${rc_target%/*}" ]; then
        die "$(pretty "$rc_target") is read-only." 'If another tool manages it, set ZSH_THEME="alev" there and run this again.'
    fi
}

ask_questions() {
    planned_custom=$custom_dir
    while :; do
        custom_dir=$planned_custom
        use_dark=$now_dark use_icons=$now_icons use_uptime=$now_uptime
        choose_theme_base
        if [ "$alev_state" = absent ]; then
            ask_settings
        elif ask 'Alev is already installed. Change its settings?' \
            "$(settings_rows "$now_icons" "$now_uptime" "$now_dark")"; then
            ask_settings
        fi
        choose_rc_plan
        choose_shell
        find_changes
        if [ "$need_omz$theme_changes$rc_changes$change_shell" = falsefalsefalsefalse ]; then
            info 'Everything is already as you want it'
            return
        fi
        if confirm; then return; fi
        info 'Back to the questions'
    done
}

confirm() {
    confirm_rows=$(settings_rows "$use_icons" "$use_uptime" "$use_dark")
    if [ "$theme_changes" = true ]; then
        confirm_rows="$confirm_rows${nl}Theme$tab$(pretty "$theme_target")"
    else
        confirm_rows="$confirm_rows${nl}Theme${tab}no changes"
    fi
    if [ "$need_omz" = true ]; then
        confirm_rows="$confirm_rows${nl}Oh My Zsh${tab}new, in $(pretty "$omz_dir")"
    else
        confirm_rows="$confirm_rows${nl}Oh My Zsh${tab}the one in $(pretty "$omz_dir")"
    fi
    if [ "$rc_changes" = false ]; then
        confirm_rows="$confirm_rows${nl}.zshrc${tab}no changes"
    elif [ "$rc_exists" = true ]; then
        confirm_rows="$confirm_rows${nl}.zshrc${tab}updated, after saving a copy"
    else
        confirm_rows="$confirm_rows${nl}.zshrc${tab}new, in $(pretty "$rc")"
    fi
    [ "$change_shell" = false ] || confirm_rows="$confirm_rows${nl}Shell$tab$new_shell"
    ask 'Ready. Make these changes?' "$confirm_rows$nl${nl}No goes back to the questions."
}

# ============================================================================
# Preparing everything in /tmp
# ============================================================================

# With its official installer. It only writes in $work: .zshrc and the login
# shell are handled here.
download_omz() {
    if has curl || has wget; then
        fetch "$OMZ_INSTALLER" "$work/omz-install.sh" && sh -n "$work/omz-install.sh" || return 1
        set -- sh "$work/omz-install.sh" --unattended --keep-zshrc
    else
        set -- git clone --depth 1 "$OMZ_REPO.git" "$work/oh-my-zsh"
    fi
    mkdir -p "$work/omz-home"
    export GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND='ssh -oBatchMode=yes'
    unset ZSH_CUSTOM
    ZSH="$work/oh-my-zsh" ZDOTDIR="$work/omz-home" USER="$user" "$@" && return 0
    # A personal git setting, such as using ssh for github.com, may get in the way.
    echo 'Trying again without the personal git configuration'
    rm -rf "$work/oh-my-zsh"
    ZSH="$work/oh-my-zsh" ZDOTDIR="$work/omz-home" USER="$user" \
        HOME="$work/omz-home" XDG_CONFIG_HOME="$work/omz-home" GIT_CONFIG_NOSYSTEM=1 "$@"
}

# Without git: the archive that GitHub makes of the same branch.
unpack_omz() {
    fetch "$OMZ_REPO/archive/refs/heads/master.tar.gz" "$work/omz.tar.gz" &&
        mkdir "$work/omz-archive" &&
        tar -xzf "$work/omz.tar.gz" -C "$work/omz-archive" &&
        mv "$work/omz-archive/ohmyzsh-master" "$work/oh-my-zsh"
}

# Writes $work/theme.new: $theme_base with the chosen settings.
build_theme() {
    set_theme_options "$use_dark" "$use_icons" "$use_uptime" <"$theme_base" >"$work/theme.new" &&
        [ "$(theme_option "$work/theme.new" DARK_THEME)" = "$use_dark" ] &&
        [ "$(theme_option "$work/theme.new" ICON_MODE)" = "$use_icons" ] &&
        [ "$(theme_option "$work/theme.new" UPTIME_ENABLED)" = "$use_uptime" ] &&
        "$zsh_bin" -f -n "$work/theme.new" 2>"$work/log"
}

settings_match() {
    [ "$p_alev" = 1 ] && [ "$p_dark" = "$use_dark" ] && [ "$p_icons" = "$use_icons" ] &&
        [ "$p_uptime" = "$use_uptime" ]
}

prepare() {
    if [ "$need_omz" = true ]; then
        check_space "${work%/*}" 40
        check_space "$HOME" 25
        omz_ready=$work/oh-my-zsh
        if [ "$use_git" = true ] && run 'Downloading Oh My Zsh' download_omz && [ -f "$omz_ready/oh-my-zsh.sh" ]; then
            ok 'Oh My Zsh downloaded'
        elif rm -rf "$omz_ready" && run 'Downloading Oh My Zsh' unpack_omz && [ -f "$omz_ready/oh-my-zsh.sh" ]; then
            ok 'Oh My Zsh downloaded'
            [ "$use_git" = false ] || warn 'Oh My Zsh cannot update itself: git could not download it, so its archive was used'
        else
            die_with_log 'Oh My Zsh could not be downloaded.' 'Check your connection and run this again.'
        fi
    fi
    make_zshrc >"$work/log" 2>&1 || die_with_log 'The new .zshrc could not be written.'

    # Zsh, Oh My Zsh and the theme together, before touching the home directory.
    mkdir -p "$work/test/custom/themes" "$work/test/cache" &&
        cp "$work/theme.new" "$work/test/custom/themes/alev.zsh-theme" &&
        cat >"$work/test/.zshrc" <<EOF || die 'Could not write in /tmp.' 'Check that it has free space.'
ZSH=$(quote "$omz_ready")
ZSH_CUSTOM=$(quote "$work/test/custom")
ZSH_CACHE_DIR=$(quote "$work/test/cache")
ZSH_THEME=alev
source "\$ZSH/oh-my-zsh.sh"
EOF
    # If another prompt was drawn over it, something in /etc did it: see verify.
    probe 60 'Testing Alev in /tmp' "$work/test" && settings_match &&
        { [ "$p_prompt" = alev ] || [ -n "$p_hook" ]; } ||
        die_with_log 'Alev did not start in the test.' "Please report it at $REPO_URL/issues"
    ok 'Alev works with this Zsh and Oh My Zsh (tested in /tmp)'
}

# ============================================================================
# Changing the home directory
# ============================================================================

omz_placed=false omz_aside='' omz_temp='' put_temp='' made_dirs='' made_links=''
theme_touched=false theme_backup='' rc_backup='' rc_touched=false stamp=''

# mkdir -p that remembers what it creates.
make_dir() {
    [ ! -d "$1" ] || return 0
    case $1 in /*/*) make_dir "${1%/*}" || return 1 ;; esac
    mkdir "$1" && made_dirs="$1$nl$made_dirs"
}

# make_backup FILE [CP-OPTION]: copies it to FILE.YYYY-MM-DD_HH.MM.SS.bak and
# sets $backup.
make_backup() {
    [ -n "$stamp" ] || stamp=$(date +%Y-%m-%d_%H.%M.%S)
    backup=$1.$stamp.bak
    backup_number=1
    while [ -e "$backup" ] || [ -L "$backup" ]; do
        backup_number=$((backup_number + 1))
        backup=$1.$stamp-$backup_number.bak
    done
    cp -p ${2:+"$2"} "$1" "$backup" && { [ ! -e "$1" ] || same_file "$1" "$backup"; }
}

# put_file SOURCE TARGET: replaces TARGET in one step, with its permissions. The
# copy next to it exists only for an instant and makes that step possible.
put_file() {
    put_mode=''
    [ ! -e "$2" ] || put_mode=$(stat -L -c %a "$2")
    put_temp=$2.alev-$$
    if cat "$1" >"$put_temp" && { [ -z "$put_mode" ] || chmod "$put_mode" "$put_temp"; } &&
        mv -f "$put_temp" "$2"; then
        put_temp=''
        return 0
    fi 2>/dev/null
    rm -f "$put_temp"
    put_temp=''
    # A file that is mounted on its own, as in some containers, cannot be replaced.
    [ -f "$2" ] && [ -w "$2" ] && cat "$1" >"$2"
}

commit() {
    if [ "$rc_exists" = true ]; then
        same_file "$rc" "$work/zshrc.old"
    else
        [ ! -e "$rc" ]
    fi || die "$(pretty "$rc") changed while the installer was running." 'Run it again.'
    stamp=$(date +%Y-%m-%d_%H.%M.%S)
    phase=changing

    [ "$need_omz" = false ] || place_omz
    [ -z "$links_from" ] || link_custom || die "Could not write in $(pretty "$custom_dir")."
    [ "$theme_changes" = false ] || place_theme
    [ "$rc_changes" = false ] || place_zshrc
}

place_omz() {
    make_dir "${omz_dir%/*}" || die "Could not create $(pretty "${omz_dir%/*}")."
    if [ -e "$omz_dir" ] || [ -L "$omz_dir" ]; then
        if ! rmdir "$omz_dir" 2>/dev/null; then
            omz_aside=$omz_dir.$stamp.bak
            mv "$omz_dir" "$omz_aside" || die "Could not rename $(pretty "$omz_dir")."
            ok "The incomplete copy is now $(pretty "$omz_aside")"
        fi
    fi
    # The mark proves that the folder is ours if it has to be removed.
    : >"$work/oh-my-zsh/.alev-installer"
    omz_temp=$omz_dir.alev-$$
    run 'Installing Oh My Zsh' cp -RPp "$work/oh-my-zsh" "$omz_temp" ||
        die_with_log 'Oh My Zsh could not be copied to your home directory.'
    omz_placed=true
    mv "$omz_temp" "$omz_dir" || die "Could not create $(pretty "$omz_dir")."
    omz_temp=''
    [ -f "$omz_dir/oh-my-zsh.sh" ] || die "$(pretty "$omz_dir") is not complete."
    ok "Oh My Zsh installed in $(pretty "$omz_dir")"
}

# The custom folder of a system-wide Oh My Zsh is read-only, so Alev goes in one
# of the user, with links to whatever the other one has.
link_custom() {
    make_dir "$custom_dir/themes" && make_dir "$custom_dir/plugins" || return 1
    set +f
    for link_source in "$links_from"/*.zsh "$links_from"/plugins/* "$links_from"/themes/*; do
        case $link_source in */example* | */alev*.zsh-theme) continue ;; esac
        link_name=$custom_dir/${link_source#"$links_from"/}
        if [ -e "$link_source" ] && [ ! -e "$link_name" ] && [ ! -L "$link_name" ]; then
            made_links="$link_name$nl$made_links"
            ln -s "$link_source" "$link_name"
        fi
    done
    set -f
}

place_theme() {
    make_dir "${theme_target%/*}" || die "Could not create $(pretty "${theme_target%/*}")."
    if [ -e "$theme_target" ] || [ -L "$theme_target" ]; then
        cp -Pp "$theme_target" "$work/theme.old" || die "Could not read $(pretty "$theme_target")."
        # If only its settings change, there is nothing to save.
        if [ -L "$theme_target" ] || ! same_theme "$theme_target" "$work/theme.new"; then
            make_backup "$theme_target" -P || die "Could not save $(pretty "$theme_target")."
            theme_backup=$backup
            ok "Your theme file is saved as $(pretty "$theme_backup")"
        fi
    fi
    theme_touched=true
    put_file "$work/theme.new" "$theme_target" || die "Could not write $(pretty "$theme_target")."
    ok "Alev installed in $(pretty "$theme_target")"
}

place_zshrc() {
    make_dir "$zdot" || die "Could not create $(pretty "$zdot")."
    if [ "$rc_exists" = true ] && [ -z "$rc_backup" ]; then
        make_backup "$rc" || die "Could not save a copy of $(pretty "$rc")."
        rc_backup=$backup
        ok "Your .zshrc is saved as $(pretty "$rc_backup")"
    fi
    if [ "$rc_exists$rc_touched" = falsefalse ]; then rc_done=created; else rc_done=updated; fi
    phase=changing
    rc_touched=true
    put_file "$work/zshrc.new" "$rc_target" || die "Could not write $(pretty "$rc")."
    ok "$(pretty "$rc") $rc_done"
}

# Undoes everything commit did, whether it got to the end or not.
roll_back() {
    roll_failed=''
    [ -z "$put_temp" ] || rm -f "$put_temp"
    if [ -n "$rc_backup" ]; then
        if [ "$rc_touched" = false ] || put_file "$rc_backup" "$rc_target"; then
            rm -f "$rc_backup"
        else
            roll_failed="$roll_failed $rc_backup"
        fi
    elif [ "$rc_touched" = true ]; then
        rm -f "$rc_target"
    fi
    if [ "$theme_touched" = true ]; then
        rm -f "$theme_target"
        if [ -e "$work/theme.old" ] || [ -L "$work/theme.old" ]; then
            cp -Pp "$work/theme.old" "$theme_target" || roll_failed="$roll_failed $theme_target"
        fi
    fi
    [ -z "$theme_backup" ] || rm -f "$theme_backup"
    printf '%s' "$made_links" | while IFS= read -r roll_item; do rm -f "$roll_item"; done
    [ -z "$omz_temp" ] || rm -rf "$omz_temp"
    if [ "$omz_placed" = true ] && [ -e "$omz_dir/.alev-installer" ]; then rm -rf "$omz_dir"; fi
    if [ -n "$omz_aside" ] && [ ! -e "$omz_dir" ] && [ ! -L "$omz_dir" ]; then
        mv "$omz_aside" "$omz_dir" || roll_failed="$roll_failed $omz_aside"
    fi
    printf '%s' "$made_dirs" | while IFS= read -r roll_item; do rmdir "$roll_item" 2>/dev/null; done
    if [ -z "$roll_failed" ]; then
        ok 'Everything is back to how it was'
    else
        fail "Could not restore everything. Look at:$roll_failed"
    fi
}

# ============================================================================
# Checking the result
# ============================================================================

# Starts Zsh with the real files, as the next terminal will do.
verify() {
    verify_round=0 verified=false
    # No need to wait again for a file that already got stuck once.
    if [ "$rc_plan" = new ] || [ "$rc_completed" = 1 ]; then verify_limit=60; else verify_limit=20; fi
    while :; do
        verify_round=$((verify_round + 1))
        same_file "$theme_target" "$work/theme.new" ||
            die 'The theme file is not the one that was installed.'
        if probe "$verify_limit" 'Starting Zsh to check the result'; then
            if [ "$p_theme" = alev ] && [ "$p_alev" = 1 ]; then
                settings_match ||
                    warn 'Not every setting is the one you chose: another file sets some _ALEV_ variable'
                if [ "$p_prompt" = alev ]; then
                    if rc_sets_alev "$rc"; then ok "ZSH_THEME=\"alev\" is set in $(pretty "$rc")"; fi
                    ok 'Zsh starts with Oh My Zsh and Alev active'
                    verified=true
                    return
                fi
                if solve_conflict; then continue; fi
                return
            fi
        elif [ "$rc_plan" != new ] && [ "$rc_completed" != 1 ]; then
            # It did not finish before this installer touched it either.
            warn "Alev could not be tested: $(pretty "$rc") does not finish without a terminal"
            return
        fi
        [ "$rc_plan" != new ] || die_with_log 'Zsh starts without Alev.' "Please report it at $REPO_URL/issues"
        ask "Alev does not start with your $(pretty "$rc"). Use a clean one?" \
            'Something else in that file gets in the way. Yes replaces it with the one that comes with Oh My Zsh, and yours stays saved as .bak. No undoes the installation.' ||
            die_with_log 'Zsh starts without Alev.'
        rc_plan=new rc_off='' rc_tail='' verify_limit=60
        rewrite_zshrc
    done
}

rewrite_zshrc() {
    make_zshrc >"$work/log" 2>&1 || die_with_log 'The new .zshrc could not be written.'
    place_zshrc
}

# Another tool draws its own prompt after Alev, before every prompt. Turns off
# the line that loads it or, if it is loaded elsewhere, removes its hook.
solve_conflict() {
    conflict_find='' conflict_name=$p_hook
    case $p_hook in
        _omp_*) conflict_name='Oh My Posh' conflict_find='oh-my-posh' ;;
        _p9k_* | *powerlevel*) conflict_name='Powerlevel10k' conflict_find='powerlevel(9|10)k' ;;
        *powerline*) conflict_name='Powerline' conflict_find='powerline' ;;
        prompt_*_precmd)
            conflict_theme=${p_hook#prompt_}
            conflict_theme=${conflict_theme%_precmd}
            conflict_name="the \"$conflict_theme\" prompt"
            conflict_find="^prompt[ $tab]+$conflict_theme([ $tab;]|\$)"
            ;;
    esac
    conflict_lines=''
    if [ -n "$conflict_find" ]; then
        conflict_lines=$(rc_program find "$rc_input" "$conflict_find")
    fi
    if [ -n "$conflict_lines" ]; then
        conflict_body="It draws its own prompt over the one of Alev. Yes turns these lines of $(pretty "$rc") into comments. No leaves them, and you will keep seeing that prompt.

$(printf '%s\n' "$conflict_lines" | sed 's/^/Line /')"
    else
        conflict_body="It draws its own prompt over the one of Alev, and it is not loaded in $(pretty "$rc") itself. Yes adds a line there that turns it off. No leaves it, and you will keep seeing that prompt."
    fi
    if [ -z "$p_hook" ] || [ "$verify_round" -gt 4 ] ||
        ! ask "Turn off $conflict_name?" "$conflict_body"; then
        warn "You will not see Alev: ${conflict_name:-something else} is drawn over it"
        return 1
    fi
    [ "$conflict_name" != Powerlevel10k ] || rc_p10k=off
    if [ -n "$conflict_lines" ]; then
        rc_off="$rc_off $(printf '%s\n' "$conflict_lines" | sed "s/$tab.*//" | tr '\n' ' ')"
    else
        [ -n "$rc_tail" ] || rc_tail='# Added by the Alev installer: these replaced its prompt.
autoload -Uz add-zsh-hook'
        rc_tail="$rc_tail${nl}add-zsh-hook -d precmd $p_hook"
    fi
    rewrite_zshrc
}

change_login_shell() {
    shell_changed=''
    [ "$change_shell" = true ] || return 0
    info "Changing your default shell to $new_shell"
    trap : INT      # Ctrl-C at the password only skips this step
    if has chsh; then
        interactive chsh -s "$new_shell"
    else
        get_root && as_root "/usr/sbin/usermod -s $(quote "$new_shell") $(quote "$user")"
    fi
    find_login_shell
    # An account without a password cannot use chsh, but may have sudo.
    if [ "$login_shell" != "$new_shell" ] && [ "$uid" != 0 ] && has chsh && has sudo &&
        ask 'chsh did not work. Try it with sudo?' 'Some accounts have no password, and chsh always asks for one.'; then
        root_method=sudo
        as_root "chsh -s $(quote "$new_shell") $(quote "$user")"
        find_login_shell
    fi
    trap 'on_signal 130' INT
    if [ "$login_shell" = "$new_shell" ]; then
        shell_changed=true
        ok 'Zsh is your default shell from the next login'
    elif has chsh; then
        warn "Your default shell is still $login_shell. To change it: chsh -s $new_shell"
    else
        warn "Your default shell is still $login_shell. To change it, as root: usermod -s $new_shell $user"
    fi
}

# finish_row NAME VALUE: a path that does not fit goes on a line of its own.
finish_row() {
    if [ $((22 + ${#2})) -le "$term_cols" ]; then
        printf '         %-12s %s\n' "$1" "$2" >&4
    else
        [ -z "$1" ] || say "         $1"
        say "           $2"
    fi
}

finish() {
    clean_up
    [ "$ui" = plain ] || printf '%s[H%s[2J' "$esc" "$esc" >&4
    say ''
    if [ "$term_cols" -ge 34 ]; then
        say "  $blue    ___    __    _______    __$reset"
        say "  $blue   /   |  / /   / ____/ |  / /$reset"
        say "  $cyan  / /| | / /   / __/  | | / /$reset"
        say "  $cyan / ___ |/ /___/ /___  | |/ /$reset"
        say "  $cyan/_/  |_/_____/_____/  |___/$reset"
        say ''
    fi
    say '  Your prompt, evolved.'
    say ''
    if [ "$verified" = true ]; then ok 'Alev is installed and active'; else ok 'Alev is installed'; fi
    say ''
    settings_rows "$use_icons" "$use_uptime" "$use_dark" | while IFS=$tab read -r row_name row_value; do
        finish_row "$row_name" "$row_value"
    done
    finish_row Theme "$(pretty "$theme_target")"
    [ -z "$shell_changed" ] || finish_row Shell "$new_shell, from the next login"
    backup_label=Backup
    for backup in "$rc_backup" "$theme_backup" "$omz_aside"; do
        [ -n "$backup" ] || continue
        finish_row "$backup_label" "$(pretty "$backup")"
        backup_label=''
    done
    if [ -n "$notes" ]; then
        say ''
        printf '%s' "$notes" | while IFS= read -r note; do tag "$yellow" 'WARN' "$note"; done
    fi
    say ''
    say '  To start using it now, run:'
    say ''
    say "      $bold$start_command$reset"
    say ''
}

main() {
    case ${1-} in
        '' | --no-exec) ;;      # --no-exec: from older releases; Zsh is never started
        -h | --help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
    umask g-w,o-w
    exec 4>&2
    trap on_exit EXIT
    trap 'on_signal 129' HUP
    trap 'on_signal 130' INT
    trap 'on_signal 131' QUIT
    trap 'on_signal 143' TERM

    open_terminal
    say ''
    say "  ${bold}Alev$reset $ALEV_VERSION, a Zsh theme"
    say ''
    check_system
    make_work_directory
    keys_on
    check_tools
    forget_previous_user
    write_probe
    write_rc_program

    check_zsh
    check_configuration
    ask_omz
    get_theme
    ask_questions
    if [ "$need_omz$theme_changes$rc_changes" != falsefalsefalse ]; then
        prepare
        commit
    fi
    verify
    [ "$omz_placed" = false ] || rm -f "$omz_dir/.alev-installer"
    phase='done'
    change_login_shell
    finish
    exit 0
}

main "$@"

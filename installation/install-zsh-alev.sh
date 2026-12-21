#!/bin/sh
# Install Alev v1.2 on Linux. Run as the account that will use the theme:
#   sh install-alev.sh
#   sh install-alev.sh --no-exec
# POSIX sh: no arrays, [[ ]], process substitution, pipefail or ERR trap.
# Existing nonstandard paths can be supplied through exported ZSH,
# ZSH_CUSTOM and ZDOTDIR. Never run the whole installer through sudo.
# Packages and optional chsh changes are NOT rolled back. See --help.

set -eu
# All intentional word splitting below uses fixed tool names or /proc numbers.
set -f
original_umask=$(umask)
umask 077

THEME_VERSION='v1.2'
THEME_URL="https://github.com/ljgonzalez1/alev-zsh/releases/download/$THEME_VERSION/alev.zsh-theme"
RELEASE_API_URL="https://api.github.com/repos/ljgonzalez1/alev-zsh/releases/tags/$THEME_VERSION"
REPOSITORY_URL='https://github.com/ljgonzalez1/alev-zsh'
OMZ_INSTALL_URL='https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh'

work=''
lock_dir=''
lock_owned=false
omz_stage=''
omz_published=false
rc_stage=''
theme_stage=''
backup_dir=''
created_dirs=''
rc_changed=false
theme_changed=false
rc_existed=false
theme_existed=false
committed=false
rollback_ok=true
cleanup_failed=false
admin_method=''
no_exec=false
operation='startup'
omz_dir=''
rc_target=''
theme_target=''
owner_token=''
critical_depth=0
pending_signal=0
active_pid=''
active_start=''
cleanup_deferred=false
lock_pid_written=false

say() { printf '%s\n' "$*"; }
warn() { printf 'Warning: %s\n' "$*" >&2; }
cleanup_warn() { cleanup_failed=true; warn "$*"; }
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
has() { command -v "$1" >/dev/null 2>&1; }

# Delay termination only while registering ownership of a newly created resource.
begin_critical() { critical_depth=$((critical_depth + 1)); }
end_critical() {
    critical_depth=$((critical_depth - 1))
    if [ "$critical_depth" -eq 0 ] && [ "$pending_signal" -ne 0 ]; then
        exit "$pending_signal"
    fi
}
on_signal() {
    if [ "$pending_signal" -eq 0 ]; then pending_signal=$1; fi
    if [ "$critical_depth" -eq 0 ]; then exit "$pending_signal"; fi
}

# Linux process identities prevent signalling a PID that has been reused.
# /proc/stat's command name may contain spaces and parentheses: strip through
# its LAST closing parenthesis before splitting the numeric fields.
process_identity() {
    process_record=$(cat "/proc/$1/stat" 2>/dev/null) || return 1
    case $process_record in *') '*) ;; *) return 1 ;; esac
    process_fields=${process_record##*) }
    set -- $process_fields
    [ "$#" -ge 20 ] || return 1
    process_state=$1
    process_parent=$2
    shift 19
    process_start=$1
    case $process_start in ''|*[!0-9]*) return 1 ;; esac
}

run_tracked() {
    begin_critical
    "$@" <&3 &
    active_pid=$!
    active_start=''
    if process_identity "$active_pid" && [ "$process_parent" = "$$" ]; then active_start=$process_start; fi
    end_critical
    if wait "$active_pid"; then command_status=0; else command_status=$?; fi
    begin_critical
    active_pid=''; active_start=''
    end_critical
    return "$command_status"
}

collect_process_tree() {
    process_identity "$1" || return 0
    [ "$process_parent" = "$2" ] || return 0
    set -- "$1" "$process_start"
    process_tokens="$1:$2 $process_tokens"
    process_children=''
    if [ -r "/proc/$1/task/$1/children" ]; then
        process_children=$(cat "/proc/$1/task/$1/children" 2>/dev/null) || process_children=''
    elif has ps && process_listing=$(ps -e -o pid=,ppid= 2>/dev/null); then
        process_pair_pid=''
        for process_number in $process_listing; do
            if [ -z "$process_pair_pid" ]; then
                process_pair_pid=$process_number
            else
                if [ "$process_number" = "$1" ]; then
                    process_children="$process_children $process_pair_pid"
                fi
                process_pair_pid=''
            fi
        done
    else
        # Minimal systems may have neither the optional children file nor ps.
        set +f
        for process_file in /proc/[0-9]*/stat; do
            set -f
            process_candidate=${process_file%/stat}
            process_candidate=${process_candidate##*/}
            if process_identity "$process_candidate" && [ "$process_parent" = "$1" ]; then
                process_children="$process_children $process_candidate"
            fi
        done
        set -f
    fi
    for process_child in $process_children; do
        case $process_child in ''|*[!0-9]*) continue ;; esac
        collect_process_tree "$process_child" "$1"
    done
}

process_token_alive() {
    process_identity "${1%%:*}" || return 1
    [ "$process_start" = "${1#*:}" ] || return 1
    case $process_state in Z|X) return 1 ;; esac
}

stop_active_command() {
    [ -n "$active_pid" ] || return 0
    process_tokens=''
    if [ -z "$active_start" ] && process_identity "$active_pid" && [ "$process_parent" = "$$" ]; then
        active_start=$process_start
    fi
    if process_identity "$active_pid" && [ "$process_start" = "$active_start" ]; then
        collect_process_tree "$active_pid" "$$"
    elif [ -z "$active_start" ] && kill -0 "$active_pid" 2>/dev/null; then
        cleanup_deferred=true
        warn 'Could not identify an active child safely; keeping recovery files.'
    fi
    # Stop descendants before the waiting shell. A second pass escalates only
    # processes whose original identities are still alive, never unrelated jobs.
    for process_signal in TERM KILL; do
        processes_alive=false
        for process_token in $process_tokens; do
            if process_token_alive "$process_token"; then
                kill -"$process_signal" "${process_token%%:*}" 2>/dev/null || :
                processes_alive=true
            fi
        done
        [ "$processes_alive" = false ] || sleep 1
    done
    for process_token in $process_tokens; do
        if process_token_alive "$process_token"; then
            cleanup_deferred=true
            warn "A child process could not be stopped: ${process_token%%:*}. Recovery files will be kept."
        fi
    done
    if [ "$cleanup_deferred" = false ]; then
        wait "$active_pid" 2>/dev/null || :
    fi
    active_pid=''; active_start=''
}

record_resource() {
    [ "$lock_owned" = true ] || return 0
    [ ! -L "$lock_dir" ] && [ ! -L "$lock_dir/recovery" ] || die 'The recovery journal was replaced.'
    printf '%s: %s\n' "$1" "$2" >>"$lock_dir/recovery" || die 'Could not update the recovery journal.'
}

# mktemp -u only proposes a random name. Atomic mkdir, NOT the proposed name,
# establishes ownership; existing files, directories and symlinks are retried.
# The short mkdir ignores catchable termination while its parent records it.
new_private_dir() {
    begin_critical
    private_attempt=0
    while [ "$private_attempt" -lt 10 ]; do
        private_attempt=$((private_attempt + 1))
        private_candidate=$(mktemp -u "$2.XXXXXXXX") || die 'Could not generate a temporary directory name.'
        check_path "$private_candidate"
        case $private_candidate in "$2".????????) ;; *) die 'mktemp returned an unexpected directory name.' ;; esac
        if (trap '' HUP INT QUIT TERM PIPE ALRM USR1 USR2; mkdir -- "$private_candidate") 2>/dev/null; then
            case $1 in
                work) work=$private_candidate ;;
                omz) omz_stage=$private_candidate ;;
                rc) rc_stage=$private_candidate ;;
                theme) theme_stage=$private_candidate ;;
                backup) backup_dir=$private_candidate ;;
                *) die 'Internal error: unknown temporary directory purpose.' ;;
            esac
            record_resource "$1" "$private_candidate"
            end_critical
            return 0
        fi
        if [ ! -e "$private_candidate" ] && [ ! -L "$private_candidate" ]; then
            die "Could not create a private directory under ${2%/*}"
        fi
    done
    die 'Could not obtain a unique private directory.'
}

# Preserve the output delimiter until after validation, including paths whose
# actual name ends in a newline. Command substitution alone would hide it.
capture_absolute_path() {
    captured_path=$("$@" && printf '.') || return 1
    captured_path=${captured_path%.}
    case $captured_path in
        *'
') captured_path=${captured_path%'
'} ;;
        *) return 1 ;;
    esac
    check_path "$captured_path"
}

# ASCII artwork with standard ANSI colors; no font or banner utility required.
# Keep redirected output plain and use a compact version on narrow terminals.
print_success() {
    success_reset=''; success_blue=''; success_cyan=''
    success_green=''; success_bold=''; success_dim=''
    if [ -t 1 ] && [ "${TERM:-dumb}" != dumb ] && [ -z "${NO_COLOR:-}" ]; then
        success_reset=$(printf '\033[0m')
        success_blue=$(printf '\033[34m')
        success_cyan=$(printf '\033[36m')
        success_green=$(printf '\033[32m')
        success_bold=$(printf '\033[1m')
        success_dim=$(printf '\033[2m')
        if [ "$dark_theme" = true ]; then
            success_blue=$(printf '\033[1;34m')
            success_cyan=$(printf '\033[1;36m')
            success_green=$(printf '\033[1;32m')
        fi
    fi

    success_columns=${COLUMNS:-}
    if [ -z "$success_columns" ] && [ -t 1 ] && has tput; then
        success_columns=$(tput cols 2>/dev/null) || success_columns=''
    fi
    case $success_columns in ''|*[!0-9]*) success_columns=80 ;; esac
    if [ "${#success_columns}" -gt 4 ] || [ "$success_columns" -lt 1 ]; then
        success_columns=80
    fi

    printf '\n'
    if [ -t 1 ] && [ "${TERM:-dumb}" != dumb ] && [ "$success_columns" -ge 40 ]; then
        printf '  %s%s%s\n' "$success_blue" '    ___    __    _______    __' "$success_reset"
        printf '  %s%s%s\n' "$success_blue" '   /   |  / /   / ____/ |  / /' "$success_reset"
        printf '  %s%s%s\n' "$success_cyan" '  / /| | / /   / __/  | | / /' "$success_reset"
        printf '  %s%s%s\n' "$success_cyan" ' / ___ |/ /___/ /___  | |/ /' "$success_reset"
        printf '  %s%s%s\n\n' "$success_cyan" '/_/  |_/_____/_____/  |___/' "$success_reset"
        printf '  %s[ OK ]%s %sAlev installed successfully.%s\n' \
            "$success_green" "$success_reset" "$success_bold" "$success_reset"
        printf '         %sYour prompt, evolved.%s\n' "$success_dim" "$success_reset"
    elif [ -t 1 ] && [ "$success_columns" -lt 40 ]; then
        printf '%s[OK]%s Alev is ready.\n' "$success_green" "$success_reset"
    else
        printf '[OK] Alev installed successfully.\n'
    fi
    printf '\n'
}

# A command string is needed ONLY for su -c. Quote each argument; never eval it.
quote_arg() {
    printf "'"
    while :; do
        case $1 in
            *"'"*) printf '%s%s' "${1%%"'"*}" "'\\''"; set -- "${1#*"'"}" ;;
            *) printf "%s'" "$1"; break ;;
        esac
    done
}

check_path() {
    case $1 in
        /*) ;;
        *) die "An absolute path is required: $1" ;;
    esac
    case $1 in
        *'
'*) die 'Paths containing newlines are not supported.' ;;
    esac
}

normalize_dir() {
    normalized_dir=$1
    while [ "$normalized_dir" != / ] && [ "${normalized_dir%/}" != "$normalized_dir" ]; do
        normalized_dir=${normalized_dir%/}
    done
}

ask() {
    while :; do
        printf '%s [Y/n]: ' "$1" >&2
        IFS= read -r reply <&3 || die 'Input was closed; cancelling the operation.'
        case ${reply:-y} in
            y|Y|yes|Yes|YES) return 0 ;;
            ''|n|N|no|No|NO) return 1 ;;
            *) say 'Please answer y or n.' >&2 ;;
        esac
    done
}

# Remove only directories created by this run, and only if they are empty.
make_dir() {
    [ ! -d "$1" ] || return 0
    if [ -e "$1" ] || [ -L "$1" ]; then
        die "An existing entry is not a directory: $1"
    fi
    case ${1%/*} in '') make_dir / ;; *) make_dir "${1%/*}" ;; esac
    [ ! -d "$1" ] || return 0
    begin_critical
    (trap '' HUP INT QUIT TERM PIPE ALRM USR1 USR2; mkdir -- "$1") || die "Could not create $1"
    created_dirs="$1
$created_dirs"
    record_resource directory "$1"
    end_critical
}

restore_file() {
    # $1: destination; $2: private sibling directory; $3: original existed.
    # Do not overwrite an independent edit made after our replacement.
    if [ -f "$1" ] && [ ! -L "$1" ] && cmp -s -- "$1" "$2/expected"; then
        if [ "$3" = true ]; then
            if ! mv -fT -- "$2/original" "$1"; then
                warn "Could not restore $1"; return 1
            fi
        elif ! rm -f -- "$1"; then
            warn "Could not remove $1"; return 1
        fi
    elif [ "$3" = true ] && [ -f "$1" ] && [ ! -L "$1" ] &&
        cmp -s -- "$1" "$2/original"; then
        : # The replacement had not happened yet.
    elif [ "$3" = false ] && [ ! -e "$1" ] && [ ! -L "$1" ]; then
        :
    else
        warn "Keeping $1: it was changed independently during installation."
        return 1
    fi
    return 0
}

cleanup() {
    cleanup_failed=false
    rollback_ok=true
    if [ "$cleanup_deferred" = true ]; then
        warn "Cleanup was deferred because a child is still running. Recovery paths: $backup_dir $work $omz_stage $rc_stage $theme_stage"
        return 1
    fi
    if [ "$committed" = false ]; then
        if [ "$rc_changed" = true ]; then
            if restore_file "$rc_target" "$rc_stage" "$rc_existed"; then
                rc_changed=false
            else
                rollback_ok=false
            fi
        fi
        if [ "$theme_changed" = true ]; then
            if restore_file "$theme_target" "$theme_stage" "$theme_existed"; then
                theme_changed=false
            else
                rollback_ok=false
            fi
        fi
    fi

    # If restoration failed, leave all recovery material available.
    if [ "$rollback_ok" = true ]; then
        for private_dir in "$rc_stage" "$theme_stage"; do
            if [ -n "$private_dir" ] && [ -d "$private_dir" ]; then
                rm -rf -- "$private_dir" || cleanup_warn "Could not clean up $private_dir"
            fi
        done
    else
        warn "Keeping backups and recovery files: $backup_dir $rc_stage $theme_stage"
    fi

    if [ "$committed" = false ] && [ "$omz_published" = true ]; then
        if [ "$rollback_ok" = true ] &&
            [ -f "$omz_dir/.alev-install-owner" ] &&
            [ "$(cat "$omz_dir/.alev-install-owner")" = "$owner_token" ]; then
            rm -rf -- "$omz_dir" || cleanup_warn "Could not remove $omz_dir"
        elif [ -e "$omz_dir" ] || [ -L "$omz_dir" ]; then
            warn "Keeping $omz_dir to avoid deleting unrelated data."
        fi
    fi
    for private_dir in "$omz_stage" "$work"; do
        if [ -n "$private_dir" ] && [ -d "$private_dir" ]; then
            rm -rf -- "$private_dir" || cleanup_warn "Could not clean up $private_dir"
        fi
    done
    if [ "$committed" = false ] && [ "$rollback_ok" = true ] && [ -n "$backup_dir" ]; then
        rm -rf -- "$backup_dir" || cleanup_warn "Could not clean up $backup_dir"
    fi
    if [ "$lock_owned" = true ]; then
        if [ -L "$lock_dir" ] || [ ! -d "$lock_dir" ] || [ -L "$lock_dir/pid" ]; then
            cleanup_warn "The lock directory was replaced; keeping $lock_dir"
        elif [ "$lock_pid_written" = true ] && [ ! -e "$lock_dir/pid" ]; then
            # A previous cleanup may have removed our files before rmdir failed.
            # Retry only rmdir: any new entries belong to somebody else.
            if rmdir -- "$lock_dir" 2>/dev/null; then
                lock_owned=false
            else
                cleanup_warn "Could not remove the remaining lock directory $lock_dir"
            fi
        elif [ "$lock_pid_written" = true ] && [ "$(cat "$lock_dir/pid" 2>/dev/null)" != "$$" ]; then
            cleanup_warn "The lock owner changed; keeping $lock_dir"
        elif [ "$rollback_ok" = false ]; then
            warn "Keeping the recovery journal at $lock_dir/recovery until restoration is resolved."
        elif rm -f -- "$lock_dir/pid" "$lock_dir/recovery" && rmdir -- "$lock_dir" 2>/dev/null; then
            lock_owned=false
        else
            cleanup_warn "Could not remove the lock directory $lock_dir"
        fi
    fi
    printf '%s' "$created_dirs" | while IFS= read -r empty_dir; do
        [ -z "$empty_dir" ] || rmdir -- "$empty_dir" 2>/dev/null || :
    done
    [ "$cleanup_failed" = false ] && [ "$rollback_ok" = true ]
}

on_exit() {
    exit_status=$?
    trap - 0
    trap '' HUP INT QUIT TERM PIPE ALRM USR1 USR2
    set +e
    set +u
    if [ "$exit_status" -ne 0 ]; then
        if [ -t 1 ] && [ -n "${success_reset:-}" ]; then printf '%s' "$success_reset" || :; fi
        warn "Operation stopped during: $operation (exit status $exit_status)."
    fi
    stop_active_command
    if ! cleanup; then
        cleanup_failed=true
        if [ "$cleanup_deferred" = false ]; then
            cleanup || cleanup_failed=true
        fi
    fi
    if [ "$exit_status" -eq 0 ] && [ "$cleanup_failed" = true ]; then exit_status=1; fi
    exit "$exit_status"
}

trap on_exit 0
trap 'on_signal 129' HUP
trap 'on_signal 130' INT
trap 'on_signal 131' QUIT
trap 'on_signal 141' PIPE
trap 'on_signal 142' ALRM
trap 'on_signal 143' TERM
trap 'on_signal 138' USR1
trap 'on_signal 140' USR2

while [ "$#" -gt 0 ]; do
    case $1 in
        --no-exec) no_exec=true ;;
        -h|--help)
            cat <<'HELP'
Usage: sh install-alev.sh [--no-exec]

Interactive Alev v1.2 installer for Linux. Run it as the target user,
without sudo. Administrative privileges are requested only when needed.
--no-exec configures the theme without starting a new zsh session.
Uses jq to validate the requested release and its asset SHA-256 from GitHub.

Respects ZSH, ZSH_CUSTOM and ZDOTDIR when exported before running it.
Otherwise, uses ~/.oh-my-zsh, its custom directory and ~/.zshrc.
If .zshrc defines custom paths without exporting them, export them first.
Rejects ambiguous Oh My Zsh loading code instead of changing arbitrary code.

Before the configuration is committed, an error or caught termination restores
replaced files and removes any new Oh My Zsh installation created by this
run. Backups are kept after a successful installation or when restoration
requires manual intervention.

Does not uninstall packages or roll back package manager transactions.
The optional login shell change happens after saving the configuration.
SIGKILL, power loss and system failures cannot be intercepted. If cleanup
cannot finish, recovery files are preserved and the affected paths are shown.
Do not delete a stale lock before reviewing its recovery journal and any
unfinished file changes. Normal termination removes this temporary journal.
HELP
            exit 0 ;;
        *) die "Unknown option: $1" ;;
    esac
    shift
done

operation='initial checks'
for utility in id uname mkdir mktemp rm rmdir cp mv cat sleep env; do
    has "$utility" || die "A basic system utility is missing: $utility"
done
[ "$(uname -s)" = Linux ] || die 'This installer automates Linux setup; this operating system is not supported by the installer.'
[ -r "/proc/$$/stat" ] ||
    die 'A mounted Linux /proc filesystem is required for safe child-process cleanup.'
account_uid=$(id -u)
account_name=$(id -un)
if [ "$account_uid" = 0 ] && [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER}" != root ]; then
    die 'Run the script without sudo so the files belong to your account.'
fi
case $account_name in -*) die 'Unsupported account name.' ;; esac
[ -n "${HOME:-}" ] || die 'HOME is not set.'
check_path "$HOME"
physical_home() { (CDPATH='' cd -P -- "$HOME" && pwd -P); }
capture_absolute_path physical_home || die 'Could not access HOME.'
user_home=$captured_path
[ -d "$user_home" ] && [ -w "$user_home" ] || die 'Your home directory is not writable.'

# Read from a terminal, including when the script itself came through a pipe.
if [ -t 0 ]; then
    exec 3<&0
elif ( : </dev/tty ) 2>/dev/null; then
    exec 3</dev/tty
else
    die 'An interactive terminal is required for prompts and authentication.'
fi

zdot_dir=${ZDOTDIR:-$user_home}
omz_dir=${ZSH:-$user_home/.oh-my-zsh}
normalize_dir "$zdot_dir"; zdot_dir=$normalized_dir
normalize_dir "$omz_dir"; omz_dir=$normalized_dir
# Accommodate the alternate directory named in older instructions.
if [ -z "${ZSH:-}" ] && [ ! -e "$omz_dir" ] &&
    [ -f "$user_home/.ohmyzsh/oh-my-zsh.sh" ]; then
    omz_dir=$user_home/.ohmyzsh
fi
custom_dir=${ZSH_CUSTOM:-$omz_dir/custom}
normalize_dir "$custom_dir"; custom_dir=$normalized_dir
for path_value in "$zdot_dir" "$omz_dir" "$custom_dir"; do check_path "$path_value"; done
[ -d "$zdot_dir" ] || die "ZDOTDIR does not exist: $zdot_dir. Create it before running the installer."
rc_path=$zdot_dir/.zshrc
theme_path=$custom_dir/themes/alev.zsh-theme

# A previous managed block may record custom paths that a parent bash session
# did not export. Do not silently replace them with the default directories.
if [ -f "$rc_path" ]; then
    previous_block=false
    while IFS= read -r previous_line || [ -n "$previous_line" ]; do
        case $previous_line in
            '# >>> alev-zsh installer >>>') previous_block=true; continue ;;
            '# <<< alev-zsh installer <<<') previous_block=false; continue ;;
        esac
        [ "$previous_block" = true ] || continue
        previous_assignment=${previous_line#export }
        case $previous_assignment in
            ZSH=*)
                if [ -z "${ZSH:-}" ] && [ "$previous_assignment" != "ZSH=$(quote_arg "$omz_dir")" ]; then
                    die 'A previous Alev installation uses a custom ZSH path. Export that path before running this installer again.'
                fi ;;
            ZSH_CUSTOM=*)
                if [ -z "${ZSH_CUSTOM:-}" ] && [ "$previous_assignment" != "ZSH_CUSTOM=$(quote_arg "$custom_dir")" ]; then
                    die 'A previous Alev installation uses a custom ZSH_CUSTOM path. Export that path before running this installer again.'
                fi ;;
        esac
    done <"$rc_path"
fi

if has zsh; then say "Zsh found: $(command -v zsh)"; else say 'Zsh is not installed; you will be offered the option to install it.'; fi
install_omz=false
if [ -f "$omz_dir/oh-my-zsh.sh" ]; then
    say "Oh My Zsh found: $omz_dir"
elif [ -e "$omz_dir" ] || [ -L "$omz_dir" ]; then
    die "$omz_dir already exists but does not contain a recognizable Oh My Zsh installation. It will not be overwritten."
else
    ask "Oh My Zsh was not found at $omz_dir. Install it?" || exit 0
    install_omz=true
fi

if ask 'Do you have Nerd Fonts, or will you install them and select one in your terminal?'; then
    icon_mode=nf
else
    icon_mode=unicode
fi
if ask 'Would you like to display system uptime?'; then uptime_enabled=true; else uptime_enabled=false; fi
while :; do
    printf 'Terminal background: 1) white/light  2) black/dark [2]: ' >&2
    IFS= read -r reply <&3 || die 'Input was closed.'
    case $reply in
        1|white|light) dark_theme=false; break ;;
        ''|2|black|dark) dark_theme=true; break ;;
        *) say 'Select 1 or 2.' >&2 ;;
    esac
done
say "Repository: $REPOSITORY_URL"
say "Download:   $THEME_URL"
say "Settings: icons=$icon_mode; uptime=$uptime_enabled; dark background=$dark_theme"
ask "Download Alev $THEME_VERSION and configure the theme for this account?" || exit 0

select_admin() {
    [ -z "$admin_method" ] || return 0
    if [ "$account_uid" = 0 ]; then admin_method=direct; return 0; fi
    if has sudo; then
        say 'Attempting authentication with sudo; it may request your password.'
        if run_tracked sudo -v; then admin_method=sudo; return 0; fi
        warn 'sudo could not authenticate this account.'
    fi
    if has doas; then
        if ask 'Try obtaining administrative privileges with doas?'; then
            if run_tracked doas true; then admin_method=doas; return 0; fi
            warn 'doas could not obtain administrative privileges.'
        fi
    fi
    if has su; then
        if ask 'Use su with the root password? (This is not your user account password)'; then
            admin_method=su
            return 0
        fi
    fi
    warn 'No authorized method is available to run administrative commands.'
    return 1
}

run_admin() {
    case $admin_method in
        direct) run_tracked "$@" ;;
        sudo) run_tracked sudo -- "$@" ;;
        doas) run_tracked doas -- "$@" ;;
        su)
            admin_command='PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin; export PATH; exec'
            for admin_arg do admin_command="$admin_command $(quote_arg "$admin_arg")"; done
            run_tracked su -s /bin/sh -c "$admin_command" root
            ;;
        *) return 1 ;;
    esac
}

detect_package_manager() {
    # Do not attempt traditional host package mutations on transactional systems.
    distro_id=''
    if [ -r /etc/os-release ]; then
        while IFS='=' read -r os_key os_value; do
            case $os_key in ID) distro_id=$os_value ;; esac
        done </etc/os-release
    fi
    case $distro_id in
        *silverblue*|*kinoite*|*microos*|*aeon*|*kalpa*|*vanilla*|*nixos*)
            die 'Dependencies are missing on a declarative or transactional system. Install them using its native method, then run the script again.' ;;
    esac
    if [ -e /run/ostree-booted ] || [ -e /etc/NIXOS ]; then
        die 'Host dependencies are missing. Use the declarative or transactional system manager, then run the script again.'
    fi
    for candidate in apt-get pacman dnf yum zypper emerge apk xbps-install eopkg; do
        if has "$candidate"; then
            package_manager=$candidate
            package_manager_bin=$(command -v "$candidate")
            return 0
        fi
    done
    die 'Automatic dependency installation does not support this package manager. Install the listed tools, then run the script again.'
}

operation='dependency checks and installation'
missing=''
for utility in zsh git curl sed awk grep cmp readlink sha256sum jq; do
    if ! has "$utility"; then missing="$missing $utility"; fi
done
if [ -n "$missing" ]; then
    say "The following tools are missing:$missing"
    ask 'Install the missing dependencies using the system package manager?' || exit 0
    detect_package_manager
    packages=''
    for utility in $missing; do
        case $utility in
            awk) package=gawk ;;
            cmp) package=diffutils ;;
            readlink|sha256sum) package=coreutils ;;
            *) package=$utility ;;
        esac
        if [ "$package_manager" = emerge ]; then
            case $package in
                zsh) package=app-shells/zsh ;;
                git) package=dev-vcs/git ;;
                curl) package=net-misc/curl ;;
                jq) package=app-misc/jq ;;
                *) package=sys-apps/$package ;;
            esac
        fi
        case " $packages " in *" $package "*) ;; *) packages="$packages $package" ;; esac
    done
    # Install CA roots with network tools, without bypassing HTTPS verification.
    case $package_manager in
        emerge) packages="$packages app-misc/ca-certificates" ;;
        eopkg) packages="$packages ca-certs" ;;
        *) packages="$packages ca-certificates" ;;
    esac
    say "Package manager: $package_manager. Packages:$packages"
    if [ "$package_manager" = pacman ]; then
        say 'Using pacman -S --needed with the existing database; neither -Sy nor a full system upgrade will be run.'
    fi
    select_admin || die 'Ask your administrator to install the dependencies, then run the script again.'
    # Only fixed package names generated above are split into separate arguments.
    set -- $packages
    case $package_manager in
        apt-get)
            run_admin "$package_manager_bin" update || die 'apt-get update failed.'
            run_admin "$package_manager_bin" install -y "$@" || die 'apt-get install failed.' ;;
        pacman)
            run_admin "$package_manager_bin" -S --needed -- "$@" ||
                die 'pacman failed. If the package database is outdated, update the system with pacman -Syu, then try again.' ;;
        dnf|yum|zypper|eopkg)
            run_admin "$package_manager_bin" install "$@" || die "$package_manager install failed." ;;
        emerge)
            run_admin "$package_manager_bin" --ask "$@" || die 'emerge failed.' ;;
        apk)
            run_admin "$package_manager_bin" add "$@" || die 'apk add failed.' ;;
        xbps-install)
            run_admin "$package_manager_bin" "$@" || die 'xbps-install failed.' ;;
    esac
    hash -r 2>/dev/null || :
    for utility in zsh git curl sed awk grep cmp readlink sha256sum jq; do
        has "$utility" || die "$utility is still missing from PATH after installation."
    done
fi

zsh_bin=$(command -v zsh)
case $zsh_bin in /*) ;; *) die 'zsh did not resolve to an absolute path.' ;; esac
if ! "$zsh_bin" -d -f -c 'autoload -Uz is-at-least; is-at-least 5.0.8'; then
    die 'A working installation of zsh 5.0.8 or later, including its standard functions, is required.'
fi

# Never execute .zshrc to discover paths. Require explicit overrides if needed.
if [ -f "$rc_path" ]; then
    if [ -z "${ZSH_CUSTOM:-}" ] && awk '
        /^# >>> alev-zsh installer >>>$/ { inside = 1; next }
        /^# <<< alev-zsh installer <<<$/ { inside = 0; next }
        !inside && /^[[:space:]]*(export[[:space:]]+)?ZSH_CUSTOM=/ { found = 1 }
        END { exit !found }
    ' "$rc_path"; then
        die 'Your .zshrc defines ZSH_CUSTOM. Export its absolute path before running the script to preserve your custom plugins and themes.'
    fi
    if [ -z "${ZSH:-}" ] && ! ALEV_OMZ_DIR="$omz_dir" ALEV_USER_HOME="$user_home" awk '
        /^# >>> alev-zsh installer >>>$/ { inside = 1; next }
        /^# <<< alev-zsh installer <<<$/ { inside = 0; next }
        !inside && /^[[:space:]]*(export[[:space:]]+)?ZSH=/ {
            rhs = $0
            sub(/^[[:space:]]*(export[[:space:]]+)?ZSH=/, "", rhs)
            sub(/[[:space:]]*$/, "", rhs)
            # Only known simple forms are interpreted. No shell code is run.
            dir = ENVIRON["ALEV_OMZ_DIR"]
            home = ENVIRON["ALEV_USER_HOME"]
            if (rhs == "\"" dir "\"" || rhs == dir || rhs == "\047" dir "\047") next
            for (j = 1; j <= 2; j++) {
                suffix = (j == 1 ? "/.oh-my-zsh" : "/.ohmyzsh")
                if (dir == home suffix && (rhs == "\"$HOME" suffix "\"" ||
                    rhs == "\"${HOME}" suffix "\"" || rhs == "$HOME" suffix ||
                    rhs == "${HOME}" suffix || rhs == "~" suffix)) next
            }
            unknown = 1
        }
        END { exit unknown }
    ' "$rc_path"; then
        die 'Your .zshrc defines a nonstandard ZSH path. Export ZSH with its absolute path before running the script.'
    fi
fi

operation='temporary workspace and lock creation'
lock_dir=$user_home/.alev-install.lock
begin_critical
if (trap '' HUP INT QUIT TERM PIPE ALRM USR1 USR2; mkdir -- "$lock_dir") 2>/dev/null; then
    lock_owned=true
    printf '%s\n' "$$" >"$lock_dir/pid" || die 'Could not write the lock file.'
    lock_pid_written=true
    printf 'Installer PID: %s\nReview these paths before removing a stale lock.\n' "$$" >"$lock_dir/recovery" || die 'Could not create the recovery journal.'
    record_resource configuration "$rc_path"
    record_resource theme "$theme_path"
    record_resource oh-my-zsh "$omz_dir"
else
    die "$lock_dir already exists. Check for another running installer. For a stale lock, review $lock_dir/recovery and existing backups before removing it manually."
fi
end_critical
temp_base=${TMPDIR:-/tmp}
check_path "$temp_base"
[ -d "$temp_base" ] && [ -w "$temp_base" ] || die 'TMPDIR does not allow creating temporary files.'
new_private_dir work "$temp_base/alev-install"
owner_token=${work##*/}

download() {
    # Separate output file, HTTPS only, checked HTTP errors and finite timeouts.
    run_tracked curl --fail --location --show-error --silent \
        --proto '=https' --proto-redir '=https' \
        --connect-timeout 20 --max-time 300 --retry 2 \
        --output "$2" "$1" || die "Could not download $1. Check your network, proxy and CA certificates."
    [ -s "$2" ] || die "The download is empty: $1"
}

operation='Alev download and verification'
# The release may not have been published when this installer was prepared.
# Require GitHub's published digest for this exact tag, asset and download URL;
# never reuse another version's checksum or skip integrity verification.
download "$RELEASE_API_URL" "$work/release.json"
theme_digest=$(jq -er --arg version "$THEME_VERSION" --arg url "$THEME_URL" '
    if (.tag_name == $version and .draft == false) then
        [.assets[] | select(.name == "alev.zsh-theme" and .state == "uploaded"
            and .browser_download_url == $url)] as $assets
        | if ($assets | length) == 1 then $assets[0].digest
          else error("Exactly one matching theme asset is required") end
    else error("The requested release is not published") end
    | select(type == "string" and test("^sha256:[0-9a-f]{64}$"))
' "$work/release.json") || die "Could not verify the published SHA-256 for Alev $THEME_VERSION."
THEME_SHA256=${theme_digest#sha256:}
download "$THEME_URL" "$work/alev.original"
digest_line=$(sha256sum <"$work/alev.original") || die 'Could not calculate SHA-256.'
actual_digest=${digest_line%% *}
[ "$actual_digest" = "$THEME_SHA256" ] || die "The SHA-256 does not match the published Alev $THEME_VERSION asset. It will not be installed."
awk '
    /^[[:space:]]*: \$\{_ALEV_DARK_THEME:=[^}]*\}/ { dark++ }
    /^[[:space:]]*: \$\{_ALEV_ICON_MODE:=[^}]*\}/ { icons++ }
    /^[[:space:]]*: \$\{_ALEV_UPTIME_ENABLED:=[^}]*\}/ { uptime++ }
    END { exit !(dark == 1 && icons == 1 && uptime == 1) }
' "$work/alev.original" || die 'Could not find exactly one instance of each of the three expected theme settings.'
sed \
    -e 's/^[[:space:]]*: ${_ALEV_DARK_THEME:=[^}]*}/: ${_ALEV_DARK_THEME:='"$dark_theme"'}/' \
    -e 's/^[[:space:]]*: ${_ALEV_ICON_MODE:=[^}]*}/: ${_ALEV_ICON_MODE:='"$icon_mode"'}/' \
    -e 's/^[[:space:]]*: ${_ALEV_UPTIME_ENABLED:=[^}]*}/: ${_ALEV_UPTIME_ENABLED:='"$uptime_enabled"'}/' \
    "$work/alev.original" >"$work/alev.configured" || die 'Configuring the theme with sed failed.'
"$zsh_bin" -d -f -n -- "$work/alev.configured" || die 'The theme did not pass the zsh syntax check.'

if [ "$install_omz" = true ]; then
    operation='staged Oh My Zsh installation'
    download "$OMZ_INSTALL_URL" "$work/omz-install.sh"
    sh -n "$work/omz-install.sh" || die 'The Oh My Zsh installer has invalid sh syntax.'
    make_dir "${omz_dir%/*}"
    new_private_dir omz "${omz_dir%/*}/.alev-omz"
    mkdir -- "$work/dotfiles" || die 'Could not create the temporary configuration directory.'
    : >"$work/dotfiles/.zshrc"
    # Official installer; all of its writes stay in staging. No chsh or exec yet.
    run_tracked env USER="$account_name" ZSH="$omz_stage/oh-my-zsh" ZDOTDIR="$work/dotfiles" \
        CHSH=no RUNZSH=no KEEP_ZSHRC=yes \
        REPO=ohmyzsh/ohmyzsh REMOTE=https://github.com/ohmyzsh/ohmyzsh.git BRANCH=master \
        sh "$work/omz-install.sh" --unattended --keep-zshrc ||
        die 'The official Oh My Zsh installer failed.'
    [ -f "$omz_stage/oh-my-zsh/oh-my-zsh.sh" ] || die 'The Oh My Zsh installation is incomplete.'
    printf '%s\n' "$owner_token" >"$omz_stage/oh-my-zsh/.alev-install-owner"
    if [ -e "$omz_dir" ] || [ -L "$omz_dir" ]; then
        die 'The Oh My Zsh path appeared during installation; it will not be overwritten.'
    fi
    omz_published=true
    mv -Tn -- "$omz_stage/oh-my-zsh" "$omz_dir" || die 'Could not move Oh My Zsh into place.'
    [ ! -d "$omz_stage/oh-my-zsh" ] || die 'The Oh My Zsh path appeared while moving the installation into place.'
fi

operation='configuration file preparation'
make_dir "$custom_dir/themes"

resolve_file() {
    if [ -L "$1" ] && [ ! -e "$1" ]; then die "Dangling symbolic link: $1"; fi
    if [ -e "$1" ] && [ ! -f "$1" ]; then die "Not a regular file: $1"; fi
    capture_absolute_path readlink -f -- "$1" || die "Could not resolve $1"
    resolved_file=$captured_path
    [ -w "${resolved_file%/*}" ] || die "Cannot write to ${resolved_file%/*}"
    if [ -f "$resolved_file" ] && [ ! -w "$resolved_file" ]; then
        die "The file is not writable: $resolved_file"
    fi
}

resolve_file "$rc_path"
rc_target=$resolved_file
resolve_file "$theme_path"
theme_target=$resolved_file
[ "$rc_target" != "$theme_target" ] || die 'The configuration and theme point to the same file.'
new_private_dir rc "${rc_target%/*}/.alev-rc"
new_private_dir theme "${theme_target%/*}/.alev-theme"

if [ -f "$rc_target" ]; then
    rc_existed=true
    cp -p -- "$rc_target" "$rc_stage/original" || die 'Could not create the temporary .zshrc backup.'
    cp -p -- "$rc_target" "$rc_stage/new" || die 'Could not stage .zshrc.'
    rc_input=$rc_stage/original
else
    rc_input=$omz_dir/templates/zshrc.zsh-template
    [ -f "$rc_input" ] || die 'The official .zshrc template was not found.'
    : >"$rc_stage/new"
fi
if [ -f "$theme_target" ]; then
    theme_existed=true
    cp -p -- "$theme_target" "$theme_stage/original" || die 'Could not create the temporary theme backup.'
    cp -p -- "$theme_target" "$theme_stage/new" || die 'Could not stage the theme.'
else
    : >"$theme_stage/new"
fi
cat "$work/alev.configured" >"$theme_stage/new" || die 'Could not stage the configured theme.'

write_config_block() {
    printf '%s\n' '# >>> alev-zsh installer >>>' || return 1
    printf 'export ZSH=%s\n' "$(quote_arg "$omz_dir")" || return 1
    printf 'export ZSH_CUSTOM=%s\n' "$(quote_arg "$custom_dir")" || return 1
    printf '%s\n' 'ZSH_THEME="alev"' || return 1
    printf '_ALEV_DARK_THEME=%s\n_ALEV_ICON_MODE=%s\n_ALEV_UPTIME_ENABLED=%s\n' \
        "$dark_theme" "$icon_mode" "$uptime_enabled" || return 1
    printf '%s\n' 'source "$ZSH/oh-my-zsh.sh"' '# <<< alev-zsh installer <<<' || return 1
}
write_config_block >"$work/config-block" || die 'Could not prepare the configuration block.'

# Place settings at the load point, so existing defaults cannot override them.
# Refuse unknown source expressions and malformed/multiple managed blocks.
# ENVIRON passes paths without awk -v interpreting backslash escapes.
cat >"$work/rewrite.awk" <<'AWK'
function error(message) { print "Error: " message > "/dev/stderr"; bad = 1 }
function block(    j) { for (j = 1; j <= bcount; j++) print b[j] }
BEGIN {
    blockfile = ENVIRON["ALEV_BLOCK_FILE"]
    while ((getline line < blockfile) > 0) b[++bcount] = line
    close(blockfile)
    if (bcount == 0) error("Could not read the configuration block.")
}
{
    lines[NR] = $0
    if ($0 == "# >>> alev-zsh installer >>>") {
        if (inside || starts++) error("Duplicate or nested Alev blocks.")
        inside = 1; first = NR; next
    }
    if ($0 == "# <<< alev-zsh installer <<<") {
        if (!inside || ends++) error("Unexpected Alev closing marker.")
        inside = 0; last = NR; next
    }
    if (inside || $0 ~ /^[ \t]*#/) next
    if ($0 ~ /^[ \t]*(source|\.)[ \t]+("\$ZSH\/oh-my-zsh\.sh"|"\$\{ZSH\}\/oh-my-zsh\.sh"|\$ZSH\/oh-my-zsh\.sh|\$\{ZSH\}\/oh-my-zsh\.sh)[ \t]*(#.*)?$/) {
        source_line = NR; sources++; next
    }
    if ($0 ~ /oh-my-zsh\.sh/) error("Unrecognized Oh My Zsh loading code; keep the file and configure that loading code manually.")
    if ($0 ~ /^[ \t]*(return|exit)([ \t;]|$)/) early_exit = 1
}
END {
    if (inside || starts != ends) error("The Alev block is incomplete.")
    if (sources > 1 || (starts && sources)) error("Oh My Zsh is loaded more than once.")
    if (!starts && !sources && early_exit) error("Loading code will not be added after return/exit.")
    if (bad) exit 1
    for (i = 1; i <= NR; i++) {
        if (starts && i == first) { block(); i = last; continue }
        if (!starts && i == source_line) { block(); continue }
        print lines[i]
    }
    if (!starts && !sources) { print ""; block() }
}
AWK
ALEV_BLOCK_FILE="$work/config-block" awk -f "$work/rewrite.awk" "$rc_input" >"$work/zshrc.new" ||
    die 'An ambiguous Oh My Zsh configuration will not be modified.'
cat "$work/zshrc.new" >"$rc_stage/new" || die 'Could not stage the new configuration.'
"$zsh_bin" -d -f -n -- "$rc_stage/new" || die 'The resulting configuration has invalid zsh syntax.'
cp -- "$rc_stage/new" "$rc_stage/expected" || die 'Could not prepare the restoration check.'
cp -- "$theme_stage/new" "$theme_stage/expected" || die 'Could not prepare the restoration check.'

verify_unchanged() {
    # Recheck both the symlink resolution and file bytes before replacing.
    capture_absolute_path readlink -f -- "$1" || die "Could not resolve $1"
    [ "$captured_path" = "$2" ] || die "The path changed during installation: $1"
    if [ "$4" = true ]; then
        [ -f "$2" ] && [ ! -L "$2" ] && cmp -s -- "$2" "$3/original" ||
            die "The file changed during installation: $1"
    elif [ -e "$2" ] || [ -L "$2" ]; then
        die "The file appeared during installation: $1"
    fi
}

operation='configuration backup and installation'
verify_unchanged "$rc_path" "$rc_target" "$rc_stage" "$rc_existed"
verify_unchanged "$theme_path" "$theme_target" "$theme_stage" "$theme_existed"
new_private_dir backup "$user_home/.alev-backup"
if [ "$rc_existed" = true ]; then
    cp -p -- "$rc_stage/original" "$backup_dir/zshrc" || die 'Could not back up .zshrc.'
fi
if [ "$theme_existed" = true ]; then
    cp -p -- "$theme_stage/original" "$backup_dir/alev.zsh-theme" || die 'Could not back up the theme.'
fi
write_recovery_information() {
    printf 'Account: %s (UID %s)\n' "$account_name" "$account_uid" || return 1
    printf 'Configuration: %s\nResolved target: %s\nPreviously existed: %s\n' "$rc_path" "$rc_target" "$rc_existed" || return 1
    printf 'Theme: %s\nResolved target: %s\nPreviously existed: %s\n' "$theme_path" "$theme_target" "$theme_existed" || return 1
    printf 'Oh My Zsh: %s\nInstalled by this run: %s\n' "$omz_dir" "$install_omz" || return 1
    printf 'Temporary workspace: %s\nConfiguration staging: %s\nTheme staging: %s\nOh My Zsh staging: %s\n' \
        "$work" "$rc_stage" "$theme_stage" "$omz_stage" || return 1
    printf '\nThe zshrc and alev.zsh-theme files, if present here, are the originals.\n' || return 1
    printf 'Restore their contents to the resolved targets listed above, preserving symbolic links.\n' || return 1
    printf 'If a file did not previously exist, you can remove it to undo its creation.\n' || return 1
}
write_recovery_information >"$backup_dir/RECOVERY.txt" || die 'Could not write the recovery information.'

# Arm rollback BEFORE each atomic rename, including signals between commands.
verify_unchanged "$theme_path" "$theme_target" "$theme_stage" "$theme_existed"
theme_changed=true
mv -fT -- "$theme_stage/new" "$theme_target" || die 'Could not move the theme into place.'
verify_unchanged "$rc_path" "$rc_target" "$rc_stage" "$rc_existed"
rc_changed=true
mv -fT -- "$rc_stage/new" "$rc_target" || die 'Could not move .zshrc into place.'
committed=true
if [ "$omz_published" = true ]; then
    rm -f -- "$omz_dir/.alev-install-owner" || warn 'Could not remove the Oh My Zsh installation marker.'
fi
say "Alev configured at $theme_path"
say "Configuration: $rc_path"
say "Original files backed up at: $backup_dir"

lookup_login_shell() {
    login_shell=''
    if has getent; then
        account_record=$(getent passwd "$account_uid" 2>/dev/null) || account_record=''
        if [ -n "$account_record" ]; then
            login_shell=$(printf '%s\n' "$account_record" | awk -F: 'NR == 1 { print $7 }')
        fi
    fi
    if [ -z "$login_shell" ] && [ -r /etc/passwd ]; then
        login_shell=$(awk -F: -v uid="$account_uid" '$3 == uid { print $7; exit }' /etc/passwd)
    fi
}

operation='optional login shell change'
lookup_login_shell
case $login_shell in
    */zsh) say "Zsh is already the registered login shell: $login_shell" ;;
    *)
        if [ -z "$login_shell" ]; then
            warn 'Could not determine the registered login shell for this account; it will not be changed automatically.'
        elif ask "The registered login shell is $login_shell. Change it to zsh for $account_name?"; then
            if ! has chsh; then
                warn 'chsh is unavailable. The theme is ready; ask your administrator to change the login shell if desired.'
            else
                chsh_shell=''
                for shells_file in /etc/shells /usr/share/defaults/etc/shells; do
                    [ -r "$shells_file" ] || continue
                    if grep -Fxq -- "$zsh_bin" "$shells_file"; then
                        chsh_shell=$zsh_bin
                        break
                    fi
                    while IFS= read -r registered_shell; do
                        case $registered_shell in
                            /*/zsh)
                                if [ -x "$registered_shell" ]; then chsh_shell=$registered_shell; fi ;;
                        esac
                    done <"$shells_file"
                    [ -z "$chsh_shell" ] || break
                done
                if [ -z "$chsh_shell" ]; then
                    warn 'No executable zsh was found in /etc/shells. That file will not be changed automatically.'
                else
                    chsh_done=false
                    if run_tracked chsh -s "$chsh_shell" "$account_name"; then
                        chsh_done=true
                    elif [ "$account_uid" != 0 ] && ask 'chsh could not change the login shell. Try with administrative privileges?'; then
                        if select_admin && run_admin "$(command -v chsh)" -s "$chsh_shell" "$account_name"; then
                            chsh_done=true
                        fi
                    fi
                    if [ "$chsh_done" = true ]; then
                        lookup_login_shell
                        if [ "$login_shell" = "$chsh_shell" ]; then
                            say 'The login shell was changed to zsh. The change will also apply to future logins.'
                        else
                            warn 'chsh completed successfully, but the account database does not yet confirm the change.'
                        fi
                    else
                        warn 'Could not change the registered login shell. The theme configuration remains installed.'
                    fi
                fi
            fi
        fi
        ;;
esac

operation='final cleanup'
cleanup || die 'The configuration was saved, but cleanup failed. Review the warnings above.'
# Make cleanup idempotent in case exec fails; retain the EXIT trap until then.
work=''; omz_stage=''; rc_stage=''; theme_stage=''; created_dirs=''
print_success
if [ "$no_exec" = true ]; then
    say 'Start zsh to use Alev.'
    exit 0
fi
say 'Starting an interactive zsh session.'
operation='starting zsh'
umask "$original_umask"
exec "$zsh_bin" -i -l <&3 3<&-

# term-mesh shell integration for bash

_termmesh_send() {
    # All callers but one are fire-and-forget telemetry (report_pwd,
    # report_git_branch, etc.) where the app response (including "Tab not
    # found") is irrelevant to the shell, so this never reports a failure.
    _termmesh_send_checked "$1" || true
}

# Send one command; fails when it could not be handed to the app's socket.
# The app's reply is not read: success means delivered, not accepted.
_termmesh_send_checked() {
    local payload="$1"
    # A shell the daemon runs carries the daemon's 32-hex surface id, not the
    # app's pane UUID, and the app's report commands take only the latter.
    # Count it as delivered, so a caller that retries does not.
    [[ "${TERMMESH_PANEL_ID:-$CMUX_PANEL_ID}" =~ ^[0-9a-f]{32}$ ]] && return 0
    if command -v ncat >/dev/null 2>&1; then
        printf '%s\n' "$payload" | ncat -U "${TERMMESH_SOCKET_PATH:-$CMUX_SOCKET_PATH}" --send-only 2>/dev/null
    elif command -v socat >/dev/null 2>&1; then
        printf '%s\n' "$payload" | socat - "UNIX-CONNECT:${TERMMESH_SOCKET_PATH:-$CMUX_SOCKET_PATH}" >/dev/null 2>&1
    elif command -v nc >/dev/null 2>&1; then
        # Some nc builds don't support unix sockets, but keep as a last-ditch fallback.
        #
        # Important: macOS/BSD nc will often wait for the peer to close the socket
        # after it has finished writing. term-mesh keeps the connection open, so
        # a plain `nc -U` can hang indefinitely and leak background processes.
        #
        # Prefer flags that guarantee we exit after sending, and fall back to a
        # short timeout so we never block sidebar updates.
        if printf '%s\n' "$payload" | nc -N -U "${TERMMESH_SOCKET_PATH:-$CMUX_SOCKET_PATH}" >/dev/null 2>&1; then
            :
        else
            printf '%s\n' "$payload" | nc -w 1 -U "${TERMMESH_SOCKET_PATH:-$CMUX_SOCKET_PATH}" >/dev/null 2>&1
        fi
    else
        return 1
    fi
}

# Throttle heavy work to avoid prompt latency.
_TERMMESH_PWD_LAST_PWD="${_TERMMESH_PWD_LAST_PWD:-}"
_TERMMESH_GIT_LAST_PWD="${_TERMMESH_GIT_LAST_PWD:-}"
_TERMMESH_GIT_LAST_RUN="${_TERMMESH_GIT_LAST_RUN:-0}"
_TERMMESH_GIT_JOB_PID="${_TERMMESH_GIT_JOB_PID:-}"

_TERMMESH_PORTS_LAST_RUN="${_TERMMESH_PORTS_LAST_RUN:-0}"
_TERMMESH_TTY_NAME="${_TERMMESH_TTY_NAME:-}"
_TERMMESH_TTY_REPORTED="${_TERMMESH_TTY_REPORTED:-0}"

_termmesh_report_tty_once() {
    # Send the TTY name to the app once per session so the batched port scanner
    # knows which TTY belongs to this panel.
    (( _TERMMESH_TTY_REPORTED )) && return 0
    [[ -S "${TERMMESH_SOCKET_PATH:-$CMUX_SOCKET_PATH}" ]] || return 0
    [[ -n "${TERMMESH_TAB_ID:-$CMUX_TAB_ID}" ]] || return 0
    [[ -n "${TERMMESH_PANEL_ID:-$CMUX_PANEL_ID}" ]] || return 0
    [[ -n "$_TERMMESH_TTY_NAME" ]] || return 0
    _TERMMESH_TTY_REPORTED=1
    {
        _termmesh_send "report_tty $_TERMMESH_TTY_NAME --tab=${TERMMESH_TAB_ID:-$CMUX_TAB_ID} --panel=${TERMMESH_PANEL_ID:-$CMUX_PANEL_ID}"
    } >/dev/null 2>&1 &
}

_termmesh_ports_kick() {
    # Lightweight: just tell the app to run a batched scan for this panel.
    # The app coalesces kicks across all panels and runs a single ps+lsof.
    [[ -S "${TERMMESH_SOCKET_PATH:-$CMUX_SOCKET_PATH}" ]] || return 0
    [[ -n "${TERMMESH_TAB_ID:-$CMUX_TAB_ID}" ]] || return 0
    [[ -n "${TERMMESH_PANEL_ID:-$CMUX_PANEL_ID}" ]] || return 0
    _TERMMESH_PORTS_LAST_RUN=$SECONDS
    {
        _termmesh_send "ports_kick --tab=${TERMMESH_TAB_ID:-$CMUX_TAB_ID} --panel=${TERMMESH_PANEL_ID:-$CMUX_PANEL_ID}"
    } >/dev/null 2>&1 &
}

# A process and every process below it, deepest first. Collected before any
# of them is killed: a child whose parent died moves to launchd and can no
# longer be found from the parent.
_termmesh_process_tree() {
    local child
    for child in $(command pgrep -P "$1" 2>/dev/null); do
        _termmesh_process_tree "$child"
    done
    printf '%s\n' "$1"
}

# `ssh -G` with a two-second limit. A `Match exec` or a name lookup in the
# user's ssh config can hang, and the session report must not wait on it.
# At the limit ssh is killed with the commands its `Match exec` started.
# The output goes through a file, so nothing waits on a pipe one of those
# commands holds. No step may fail under `set -e` before the file is removed.
_termmesh_ssh_config() {
    local out pid watchdog rc
    out=$(command mktemp "${TMPDIR:-/tmp}/term-mesh-ssh-config.XXXXXX") || return 0
    command ssh -G "$@" >"$out" 2>/dev/null &
    pid=$!
    { sleep 2; kill $(_termmesh_process_tree "$pid") 2>/dev/null; } >/dev/null 2>&1 &
    watchdog=$!
    rc=0
    wait "$pid" 2>/dev/null || rc=$?
    kill "$watchdog" 2>/dev/null || true
    (( rc == 0 )) && command cat "$out"
    command rm -f "$out"
    return 0
}

# Tell the app which ssh this pane is running, so a login to a registered
# host can offer a relay pane instead (`report_ssh_session`); no arguments
# reports that it finished. Each argument is quoted for the app's tokenizer.
# Sent in the background like the agent report, with the same pid and
# counter so the app can order a start and an end that cross.
_TERMMESH_SSH_SESSION_SEQ="${_TERMMESH_SSH_SESSION_SEQ:-0}"
_termmesh_report_ssh_session() {
    local app_sock="${TERMMESH_SOCKET_PATH:-$CMUX_SOCKET_PATH}"
    local panel="${TERMMESH_PANEL_ID:-$CMUX_PANEL_ID}"
    local tab="${TERMMESH_TAB_ID:-$CMUX_TAB_ID}"
    [[ -S "$app_sock" && -n "$tab" && -n "$panel" ]] || return 0
    _TERMMESH_SSH_SESSION_SEQ=$(( _TERMMESH_SSH_SESSION_SEQ + 1 ))
    local head="report_ssh_session --shell=$$ --seq=${_TERMMESH_SSH_SESSION_SEQ} --tab=${tab} --panel=${panel}"
    local args="" arg
    for arg in "$@"; do
        arg=${arg//\\/\\\\}
        arg=${arg//\"/\\\"}
        arg=${arg//$'\n'/\\n}
        arg=${arg//$'\r'/\\r}
        arg=${arg//$'\t'/\\t}
        args+=" \"${arg}\""
    done
    {
        # What ssh-config makes of the destination, so an alias still finds
        # the host saved under another name. No connection is made.
        local resolved="" key value
        if (( $# )); then
            local host="" user="" port=""
            while read -r key value; do
                case "$key" in
                    hostname) host="$value" ;;
                    user) user="$value" ;;
                    port) port="$value" ;;
                esac
            done < <(_termmesh_ssh_config "$@")
            if [[ -n "$host" && -n "$user" && "$port" =~ ^[0-9]+$ ]]; then
                resolved=" --host=\"${host//\"/}\" --user=\"${user//\"/}\" --port=${port}"
            fi
        fi
        _termmesh_send "${head}${resolved} --${args}"
    } >/dev/null 2>&1 &
}

# Tell the app which ssh-agent this shell uses. A file pasted into an ssh
# login typed in this pane is copied over a second ssh the app starts, and
# macOS hides /usr/bin/ssh's environment from the app, so this report is how
# that copy reaches an agent started or exported in this shell. An empty
# value clears the app's copy.
#
# The report runs in the background, so only it knows whether it got
# through. A delivered report writes the value to a per-pane file; the shell
# sends again whenever that file disagrees with SSH_AUTH_SOCK, is missing, or
# is older than the app's socket (an app restarted since), so a failed report
# is retried at the next prompt. The file is per pane, not per shell: a
# nested shell that reported its own agent leaves a value the outer shell
# sees as different, and the outer shell reports its own again on return.
# Each report carries this shell's pid and a counter, so the app can drop
# one that arrives after a newer report from the same shell.
_TERMMESH_SSH_AUTH_SEQ="${_TERMMESH_SSH_AUTH_SEQ:-0}"
_termmesh_report_ssh_auth_sock() {
    local app_sock="${TERMMESH_SOCKET_PATH:-$CMUX_SOCKET_PATH}"
    local panel="${TERMMESH_PANEL_ID:-$CMUX_PANEL_ID}"
    [[ -S "$app_sock" ]] || return 0
    [[ -n "${TERMMESH_TAB_ID:-$CMUX_TAB_ID}" ]] || return 0
    [[ -n "$panel" ]] || return 0
    local sock="${SSH_AUTH_SOCK-}"
    local ack="${XDG_CACHE_HOME:-$HOME/.cache}/term-mesh/ssh-auth-sock/${panel//\//_}"
    local confirmed=""
    if [[ -r "$ack" && ! "$app_sock" -nt "$ack" ]] && IFS= read -r confirmed < "$ack"; then
        [[ "$confirmed" == "v:$sock" ]] && return 0
    fi
    _TERMMESH_SSH_AUTH_SEQ=$(( _TERMMESH_SSH_AUTH_SEQ + 1 ))
    local seq=$_TERMMESH_SSH_AUTH_SEQ
    {
        local qsock="${sock//\"/\\\"}"
        if _termmesh_send_checked "report_ssh_auth_sock \"${qsock}\" --shell=$$ --seq=${seq} --tab=${TERMMESH_TAB_ID:-$CMUX_TAB_ID} --panel=${panel}"; then
            mkdir -p "${ack%/*}" && printf 'v:%s\n' "$sock" >| "$ack"
        fi
    } >/dev/null 2>&1 &
}

_termmesh_prompt_command() {
    # Pop any leftover kitty keyboard protocol flags. TUI apps (Claude Code CLI,
    # nvim, etc.) push flags via CSI > u on startup and should pop via CSI < u
    # on exit; if they crash or are killed mid-run, the flags stay on the stack
    # and the next Ctrl+C is encoded as \e[99;5u — visible as "9;5u" text when
    # the shell doesn't speak kitty keyboard protocol. No-op when empty.
    printf '\e[<u'

    [[ -S "${TERMMESH_SOCKET_PATH:-$CMUX_SOCKET_PATH}" ]] || return 0
    [[ -n "${TERMMESH_TAB_ID:-$CMUX_TAB_ID}" ]] || return 0
    [[ -n "${TERMMESH_PANEL_ID:-$CMUX_PANEL_ID}" ]] || return 0

    local now=$SECONDS
    local pwd="$PWD"

    # Resolve TTY name once.
    if [[ -z "$_TERMMESH_TTY_NAME" ]]; then
        local t
        t="$(tty 2>/dev/null || true)"
        t="${t##*/}"
        [[ "$t" != "not a tty" ]] && _TERMMESH_TTY_NAME="$t"
    fi

    _termmesh_report_tty_once
    _termmesh_report_ssh_auth_sock

    # CWD: keep the app in sync with the actual shell directory.
    if [[ "$pwd" != "$_TERMMESH_PWD_LAST_PWD" ]]; then
        _TERMMESH_PWD_LAST_PWD="$pwd"
        {
            local qpwd="${pwd//\"/\\\"}"
            _termmesh_send "report_pwd \"${qpwd}\" --tab=${TERMMESH_TAB_ID:-$CMUX_TAB_ID} --panel=${TERMMESH_PANEL_ID:-$CMUX_PANEL_ID}"
        } >/dev/null 2>&1 &
    fi

    # Git branch/dirty can change without a directory change (e.g. `git checkout`),
    # so update on every prompt (still async + de-duped by the running-job check).
    # When pwd changes (cd into a different repo), kill the old probe and start fresh
    # so the sidebar picks up the new branch immediately.
    if [[ -n "$_TERMMESH_GIT_JOB_PID" ]] && kill -0 "$_TERMMESH_GIT_JOB_PID" 2>/dev/null; then
        if [[ "$pwd" != "$_TERMMESH_GIT_LAST_PWD" ]]; then
            kill "$_TERMMESH_GIT_JOB_PID" >/dev/null 2>&1 || true
            _TERMMESH_GIT_JOB_PID=""
        fi
    fi

    if [[ -z "$_TERMMESH_GIT_JOB_PID" ]] || ! kill -0 "$_TERMMESH_GIT_JOB_PID" 2>/dev/null; then
        _TERMMESH_GIT_LAST_PWD="$pwd"
        _TERMMESH_GIT_LAST_RUN=$now
        {
            local branch dirty_opt=""
            branch=$(git branch --show-current 2>/dev/null)
            if [[ -n "$branch" ]]; then
                local first
                first=$(git status --porcelain -uno 2>/dev/null | head -1)
                [[ -n "$first" ]] && dirty_opt="--status=dirty"
                _termmesh_send "report_git_branch $branch $dirty_opt --tab=${TERMMESH_TAB_ID:-$CMUX_TAB_ID} --panel=${TERMMESH_PANEL_ID:-$CMUX_PANEL_ID}"
            else
                _termmesh_send "clear_git_branch --tab=${TERMMESH_TAB_ID:-$CMUX_TAB_ID} --panel=${TERMMESH_PANEL_ID:-$CMUX_PANEL_ID}"
            fi
        } >/dev/null 2>&1 &
        _TERMMESH_GIT_JOB_PID=$!
    fi

    # Ports: lightweight kick to the app's batched scanner every ~10s.
    if (( now - _TERMMESH_PORTS_LAST_RUN >= 10 )); then
        _termmesh_ports_kick
    fi
}

_termmesh_install_prompt_command() {
    [[ -n "${_TERMMESH_PROMPT_INSTALLED:-}" ]] && return 0
    _TERMMESH_PROMPT_INSTALLED=1

    local decl
    decl="$(declare -p PROMPT_COMMAND 2>/dev/null || true)"
    if [[ "$decl" == "declare -a"* ]]; then
        local existing=0
        local item
        for item in "${PROMPT_COMMAND[@]}"; do
            [[ "$item" == "_termmesh_prompt_command" ]] && existing=1 && break
        done
        if (( existing == 0 )); then
            PROMPT_COMMAND=("_termmesh_prompt_command" "${PROMPT_COMMAND[@]}")
        fi
    else
        case ";$PROMPT_COMMAND;" in
            *";_termmesh_prompt_command;"*) ;;
            *)
                if [[ -n "$PROMPT_COMMAND" ]]; then
                    PROMPT_COMMAND="_termmesh_prompt_command;$PROMPT_COMMAND"
                else
                    PROMPT_COMMAND="_termmesh_prompt_command"
                fi
                ;;
        esac
    fi
}

# Ensure Resources/bin is at the front of PATH. Shell init (.bashrc/.bash_profile)
# may prepend other dirs that push our CLI and wrappers behind same-named system binaries.
#
# TERMMESH_APP_BIN is the app's own answer. GHOSTTY_BIN_DIR is exported only
# when ghostty finds a `ghostty` executable, which this bundle does not ship.
_termmesh_fix_path() {
    local bin_dir="${TERMMESH_APP_BIN:-}"
    if [[ -z "$bin_dir" && -n "${GHOSTTY_BIN_DIR:-}" ]]; then
        bin_dir="${GHOSTTY_BIN_DIR%/MacOS}/Resources/bin"
    fi
    if [[ -n "$bin_dir" && -d "$bin_dir" ]]; then
        local new_path=":${PATH}:"
        new_path="${new_path//:${bin_dir}:/:}"
        new_path="${new_path#:}"
        new_path="${new_path%:}"
        PATH="${bin_dir}:${new_path}"
    fi
}
_termmesh_fix_path
unset -f _termmesh_fix_path

_termmesh_install_prompt_command

# Install xterm-ghostty terminfo on a remote host, once per host.
#
# Same rationale as the zsh copy — see term-mesh-zsh-integration.zsh for the
# full reasoning. In short, ghostty's own ssh wrapper cannot cache inside
# term-mesh (no `ghostty` executable in the bundle) and re-runs the remote
# command because it passes "$@" to the install connection.
#
# Note that bash panes only get this if something sources this file; unlike
# zsh, term-mesh does not inject it automatically.

# Keep only the connection part of an ssh command line (options plus
# destination) in _termmesh_ssh_conn, dropping the remote command. Options
# that take a value must be consumed with their value, or `ssh -p 22 host cmd`
# would read "22" as the destination.
_termmesh_ssh_split() {
    _termmesh_ssh_conn=()
    while (( $# )); do
        case "$1" in
            -[bcDEeFIiJLlmOopQRSWw])
                _termmesh_ssh_conn+=("$1")
                shift
                (( $# )) && { _termmesh_ssh_conn+=("$1"); shift; }
                ;;
            -[bcDEeFIiJLlmOopQRSWw]*)
                _termmesh_ssh_conn+=("$1")
                shift
                ;;
            -*)
                _termmesh_ssh_conn+=("$1")
                shift
                ;;
            *)
                _termmesh_ssh_conn+=("$1")
                return 0
                ;;
        esac
    done
}

ssh() {
    # First, so the pane can offer a relay pane while the terminfo step below
    # still waits on the host. The end is reported after the login returns.
    _termmesh_report_ssh_session "$@"

    local ssh_term="xterm-256color"
    local -a ssh_opts=()

    if [[ "${GHOSTTY_SHELL_FEATURES:-}" == *ssh-env* ]]; then
        ssh_opts+=(-o "SendEnv COLORTERM TERM_PROGRAM TERM_PROGRAM_VERSION")
    fi

    if [[ "${GHOSTTY_SHELL_FEATURES:-}" == *ssh-terminfo* ]]; then
        local ssh_user ssh_hostname ssh_port ssh_key ssh_value
        while IFS=' ' read -r ssh_key ssh_value; do
            case "$ssh_key" in
                user) ssh_user="$ssh_value" ;;
                hostname) ssh_hostname="$ssh_value" ;;
                port) ssh_port="$ssh_value" ;;
            esac
        done < <(command ssh -G "$@" 2>/dev/null)

        if [[ -n "$ssh_hostname" ]]; then
            local ssh_cache_dir="${XDG_CACHE_HOME:-$HOME/.cache}/term-mesh/ssh-terminfo"
            local ssh_cache_key="${ssh_user:-unknown}@${ssh_hostname}:${ssh_port:-22}"
            local ssh_cache_file="$ssh_cache_dir/${ssh_cache_key//\//_}"

            if [[ -f "$ssh_cache_file" ]]; then
                ssh_term="xterm-ghostty"
            elif command -v infocmp >/dev/null 2>&1; then
                local ssh_terminfo
                ssh_terminfo=$(infocmp -0 -x xterm-ghostty 2>/dev/null)
                if [[ -n "$ssh_terminfo" ]]; then
                    printf 'Installing xterm-ghostty terminfo on %s...\n' "$ssh_hostname" >&2
                    _termmesh_ssh_split "$@"
                    if printf '%s' "$ssh_terminfo" | command ssh \
                        "${ssh_opts[@]}" "${_termmesh_ssh_conn[@]}" '
                        infocmp xterm-ghostty >/dev/null 2>&1 && exit 0
                        command -v tic >/dev/null 2>&1 || exit 1
                        mkdir -p ~/.terminfo 2>/dev/null && tic -x - 2>/dev/null && exit 0
                        exit 1
                    ' 2>/dev/null; then
                        ssh_term="xterm-ghostty"
                        mkdir -p "$ssh_cache_dir" 2>/dev/null &&
                            : > "$ssh_cache_file" 2>/dev/null
                    else
                        printf 'term-mesh: no xterm-ghostty terminfo on %s, using %s\n' \
                            "$ssh_hostname" "$ssh_term" >&2
                    fi
                fi
            fi
        fi
    fi

    # The agent may have been set on this same command line
    # (`eval "$(ssh-agent)"; ssh host`), after the last prompt reported it.
    _termmesh_report_ssh_auth_sock
    # `|| ssh_status=$?` keeps a failed ssh from ending this function under
    # `set -e` before the end report goes out.
    local ssh_status=0
    TERM="$ssh_term" COLORTERM=truecolor command ssh "${ssh_opts[@]}" "$@" || ssh_status=$?
    _termmesh_report_ssh_session
    return $ssh_status
}

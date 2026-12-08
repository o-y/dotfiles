##
## qcp - RSync wrapper
##
qcp() {
    local usage() {
        echo "qcp - Quick Network Copy"
        echo "Usage:"
        echo "  qcp push <remote> <local-path>  [remote-path]"
        echo "  qcp pull <remote> <remote-path> [local-path]"
        echo ""
        echo "Defaults:"
        echo "  [remote-path] on push defaults to '~'"
        echo "  [local-path]  on pull defaults to '.'"
    }

    if [[ $# -lt 3 ]]; then
        usage
        return 1
    fi

    local action=$1
    local remote=$2
    local src=$3
    local dest=$4

    # -a: archive mode (preserves permissions, times, symlinks, recursive)
    # -v: verbose
    # -h: human-readable numbers
    # -P: keep partially transferred files + show progress
    local rsync_opts=("-avhP")

    case "$action" in
        push)
            dest=${dest:-"~"}
            echo "[qcp] pushing local '$src' to remote '$remote:$dest'..."
            rsync "${rsync_opts[@]}" "$src" "$remote:$dest"
            ;;
        pull)
            dest=${dest:-"."}
            echo "[qcp] pulling remote '$remote:$src' to local '$dest'..."
            rsync "${rsync_opts[@]}" "$remote:$src" "$dest"
            ;;
        *)
            echo "[qcp] error: unknown action '$action', expected 'push' or 'pull'"
            usage
            return 1
            ;;
    esac
}

##
## qcp - Completions
##
_qcp() {
    # arg 1: Action
    if (( CURRENT == 2 )); then
        _values 'action' \
            'push[Copy LOCAL path -> REMOTE]' \
            'pull[Copy REMOTE path -> LOCAL]'
        return
    fi

    # arg 2: SSH Remote
    if (( CURRENT == 3 )); then
        local -a ssh_hosts
        if [[ -r ~/.ssh/config ]]; then
            # parse ~/.ssh/config for Host directives, ignoring wildcard hosts
            ssh_hosts=($(awk '/^Host[ \t]+/ {for(i=2;i<=NF;i++) if($i !~ /[*?]/) print $i}' ~/.ssh/config))
        fi
        _describe 'remote host' ssh_hosts

        # the host has been typed out in full, so start fetching its home
        # directory now - it's likely ready by the time a path is needed.
        (( ${ssh_hosts[(Ie)${words[3]}]} )) && _qcp_remote_fetch "${words[3]}" ""
        return
    fi

    local action="${words[2]}"
    local target_host="${words[3]}"

    # arg 3: Source Path
    if (( CURRENT == 4 )); then
        if [[ "$action" == "push" ]]; then
            # the remote path is asked for next, see the note above.
            _qcp_remote_fetch "$target_host" ""

            _message -e "LOCAL source path to push ->"
            _files
        elif [[ "$action" == "pull" ]]; then
            _qcp_remote_files "$target_host" "REMOTE source path to pull <-"
        fi
        return
    fi

    # arg 4: Destination Path (Optional)
    if (( CURRENT == 5 )); then
        if [[ "$action" == "push" ]]; then
            _qcp_remote_files "$target_host" "REMOTE destination path (defaults to ~) <-"
        elif [[ "$action" == "pull" ]]; then
            _message -e "LOCAL destination path (defaults to .) ->"
            _files
        fi
        return
    fi
}
compdef _qcp qcp

##
## qcp - Remote SSH File Fetcher
##
## Listing a remote directory over ssh is slow (often more than a second),
## however zsh-autocomplete gives up on completions which take longer than
## that, and it also runs them in a throwaway subshell, so nothing can be
## remembered between keystrokes. This is why the remote paths ended up empty.
##
## Therefore the listing is fetched by a detached background process which
## writes to a cache file. The completion waits a little while for the file to
## turn up, and if it doesn't in time, it'll be there for the next keystroke.
##

# time in seconds before a cached remote listing is fetched again
typeset -g QCP_REMOTE_CACHE_TTL=30

# time in seconds to wait for a remote listing before giving up
typeset -g QCP_REMOTE_WAIT=3

# sets REPLY to the cache file for a directory on a remote, or returns 1
_qcp_remote_cache_file() {
    local key="$1:$2"
    key=${key//\%/%25}
    key=${key//\//%2F}

    # file names are limited to 255 bytes, leave room for the lock/tmp suffix
    (( ${#key} <= 200 )) || return 1

    REPLY="${XDG_CACHE_HOME:-$HOME/.cache}/qcp/$key"
}

# returns 0 if the first line of a file is a timestamp newer than 'ttl' seconds
_qcp_remote_is_fresh() {
    local file="$1" ttl="$2" stamp
    [[ -r "$file" ]] || return 1
    IFS= read -r stamp < "$file" 2>/dev/null
    [[ "$stamp" == <-> ]] && (( EPOCHSECONDS - stamp < ttl ))
}

# starts fetching a directory listing from the remote in the background,
# unless it's already cached or being fetched.
#   $1 - host
#   $2 - directory, either empty (home) or ending in a slash
_qcp_remote_fetch() {
    emulate -L zsh
    setopt extended_glob no_monitor no_bg_nice
    zmodload zsh/datetime zsh/zselect

    local host="$1" dir="$2" REPLY

    # a leading dash would be parsed by ssh as an option
    [[ -n "$host" && "$host" != -* ]] || return 1

    _qcp_remote_cache_file "$host" "$dir" || return 1
    local cache="$REPLY"

    _qcp_remote_is_fresh "$cache" "$QCP_REMOTE_CACHE_TTL" && return 0
    _qcp_remote_is_fresh "$cache.lock" 10 && return 0

    mkdir -p "${cache:h}" 2>/dev/null || return 1
    print -r -- "$EPOCHSECONDS" > "$cache.lock"

    # the tilde has to be expanded by the remote shell, so it (and the slash
    # which follows it) can't be quoted along with the rest of the path.
    local cmd="ls -1ApL 2>/dev/null"
    if [[ -n "$dir" ]]; then
        local tilde="" rest="$dir"
        if [[ "$dir" == (#b)(\~[A-Za-z0-9._-]#/)(*) ]]; then
            tilde="$match[1]"
            rest="$match[2]"
        fi
        cmd="cd -- ${tilde}${rest:+${(qq)rest}} 2>/dev/null && $cmd"
    fi

    # - detached into its own session, so it survives the completion being
    #   aborted by zsh-autocomplete (which kills everything in the subshell
    #   it runs completions in). there's no setsid on macOS, hence perl.
    # - BatchMode prevents hanging on auth prompts, ConnectTimeout fails fast.
    # - a failed listing is cached as well (as empty), otherwise we'd ssh
    #   on every single keystroke for a directory which doesn't exist.
    local -a detach
    if (( $+commands[perl] )); then
        detach=(perl -MPOSIX -e 'POSIX::setsid(); open(F, ">", shift) and close(F); exec @ARGV' "$cache.detached")
        rm -f "$cache.detached"
    fi

    local script='
        listing=$(ssh -n -o BatchMode=yes -o ConnectTimeout=3 -- "$1" "$2" 2>/dev/null)
        printf "%s\n%s\n" "$(date +%s)" "$listing" > "$3.tmp.$$" && mv -f "$3.tmp.$$" "$3"
        rm -f "$3.lock"
    '

    setopt local_traps
    trap '' HUP INT QUIT TERM
    (
        exec $detach /bin/sh -c "$script" qcp "$host" "$cmd" "$cache"
    ) < /dev/null &> /dev/null &!

    # hold on until it's actually detached (a few milliseconds), otherwise
    # it could be killed before it gets around to it.
    if (( $#detach )); then
        local -i ticks=40
        while (( ticks-- > 0 )) && [[ ! -e "$cache.detached" ]]; do
            zselect -t 1
        done
        rm -f "$cache.detached"
    fi

    return 0
}

_qcp_remote_files() {
    emulate -L zsh
    setopt extended_glob
    zmodload zsh/datetime zsh/zselect

    local target_host="$1"
    local msg="$2"

    if [[ -z "$target_host" ]]; then
        _message -e remote-files "$msg"
        return 1
    fi

    # split what's been typed into the directory to list and the name to
    # match, e.g. 'foo/bar/ba' -> 'foo/bar/' and 'ba'. an empty directory
    # means the home directory, which is what rsync resolves it to as well.
    local word="$PREFIX"
    [[ -z "$QIPREFIX" ]] && word="${(Q)word}"
    local name="${word##*/}"
    local dir="${word[1,$#word-$#name]}"

    local REPLY
    if ! _qcp_remote_cache_file "$target_host" "$dir" || ! _qcp_remote_fetch "$target_host" "$dir"; then
        _message -e remote-files "$msg"
        return 1
    fi
    local cache="$REPLY"

    # wait for the background fetch
    local -i ticks=$(( QCP_REMOTE_WAIT * 20 ))
    while (( ticks-- > 0 )) && ! _qcp_remote_is_fresh "$cache" "$QCP_REMOTE_CACHE_TTL"; do
        zselect -t 5
    done

    if ! _qcp_remote_is_fresh "$cache" "$QCP_REMOTE_CACHE_TTL"; then
        _message -e remote-files "$msg (still fetching from $target_host...)"
        return 1
    fi

    # drop the timestamp, and hidden files unless they're being asked for
    local -a entries=("${(@f)$(<$cache)}")
    entries=("${(@)entries[2,-1]}")
    entries=("${(@)entries:#}")
    [[ "$name" == .* ]] || entries=("${(@)entries:#.*}")

    if (( ! $#entries )); then
        _message -e remote-files "$msg"
        return 1
    fi

    local -a dirs=("${(@M)entries:#*/}") files=("${(@)entries:#*/}")
    local -a dir_names=("${(@)dirs%/}")

    # only the name is completed, the directory which has been typed is kept
    compset -P '*/'

    # -S/ -q appends a slash to directories which is removed again if it's
    # not needed, allowing seamless traversal (e.g. dir1/<tab>dir2/<tab>)
    local -a expl
    local -i ret=1
    _description remote-files expl "$msg"
    (( $#dir_names )) && compadd "$expl[@]" -S/ -q -d dirs -a dir_names && ret=0
    (( $#files )) && compadd "$expl[@]" -a files && ret=0
    return ret
}

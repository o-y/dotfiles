# ==========================================
# qfile.zsh - File Iteration & Conversion
# ==========================================

# --- CONFIGURATION ---

# the extensions which are handed over to ffmpeg, anything else is treated
# as an image and handed over to imagemagick.
typeset -ga _QFILE_VIDEO_EXTS=(mp4 mkv mov avi webm flv wmv ts m4v)
typeset -ga _QFILE_AUDIO_EXTS=(mp3 wav m4a aac flac ogg opus)
typeset -ga _QFILE_IMAGE_EXTS=(png jpg jpeg webp gif avif heic tiff bmp)

# the placeholders which 'qfile each' substitutes, this is the single source
# of truth for the substitution, the help text and the completions.
#   name      - used as {name}
#   short     - optional short form
#   modifiers - zsh modifiers applied to the relative path of the file
typeset -ga _QFILE_PLACEHOLDERS=(
    # name      short    modifiers  description
    path        '{}'     ''         'Relative path'
    noext       '{.}'    ':r'       'Path w/o ext'
    name        '{/}'    ':t'       'Basename'
    stem        '{/.}'   ':t:r'     'Base w/o ext'
    dir         ''       ':h'       'Directory'
    ext         ''       ':e'       'Extension'
    abs         '{a}'    ':a'       'Absolute path'
    absnoext    '{a.}'   ':a:r'     'Abs w/o ext'
)

typeset -gA _QFILE_COLOUR=(
    reset $'\e[0m'  dim $'\e[2m'    red $'\e[31m'
    green $'\e[32m' cyan $'\e[36m'  magenta $'\e[35m'
)

##
## qfile - Shared Helpers
##

# usage: __qfile_error <command> <message>
__qfile_error() {
    print -u2 -r -- "[qfile${1:+ $1}] error: $2"
}

# sets REPLY to 'video', 'audio' or 'image' based on the extension of a file
__qfile_kind() {
    local ext="${1:e:l}"
    if (( ${_QFILE_VIDEO_EXTS[(Ie)$ext]} )); then REPLY="video"
    elif (( ${_QFILE_AUDIO_EXTS[(Ie)$ext]} )); then REPLY="audio"
    else REPLY="image"; fi
}

# fills the 'values' map of the caller with every placeholder (both the
# named and the short form) and what it resolves to for the given file.
__qfile_placeholder_values() {
    local file="$1" name short modifiers description value
    values=()
    for name short modifiers description in "${_QFILE_PLACEHOLDERS[@]}"; do
        eval "value=\${file${modifiers}}"
        values+=( "{${name}}" "$value" )
        [[ -n "$short" ]] && values+=( "$short" "$value" )
    done
}

# sets 'reply' to the files which match the patterns, each of which is either
# a path or a comma-separated list of globs.
# usage: __qfile_match_files <recursive: 0|1> <patterns...>
__qfile_match_files() {
    emulate -L zsh
    setopt extended_glob

    local -i recursive=$1
    shift

    local arg pattern
    local -aU files
    for arg in "$@"; do
        # an actual path (e.g. from a glob which the shell has expanded)
        if [[ -e "$arg" ]]; then
            [[ -f "$arg" ]] && files+=("$arg")
            continue
        fi

        for pattern in "${(@s:,:)arg}"; do
            pattern="${${pattern##[[:space:]]#}%%[[:space:]]#}"
            [[ -n "$pattern" ]] || continue
            (( recursive )) && [[ "$pattern" != */* ]] && pattern="**/$pattern"

            # regular files only, including hidden ones
            files+=( ${~pattern}(.DN) )
        done
    done
    reply=("${files[@]}")
}

# splits the arguments into the patterns and whatever comes after them,
# setting 'patterns' and 'rest' of the caller.
__qfile_split_patterns() {
    [[ "$1" == "--" ]] && shift
    patterns=($1)
    (( $# )) && shift

    # an unquoted glob (e.g. * rather than '*') is expanded by the shell
    # before qfile gets to see it. in which case everything up to the '--'
    # is a path, rather than the first word being the only pattern.
    local -i separator=${argv[(i)--]} expanded=0
    local word
    if (( separator > 1 && separator <= $# )); then
        expanded=1
        for word in $patterns "${(@)argv[1,separator-1]}"; do
            [[ -e "$word" ]] || { expanded=0; break }
        done
    fi
    if (( expanded )); then
        patterns+=("${(@)argv[1,separator-1]}")
        shift $(( separator - 1 ))
    fi

    [[ "$1" == "--" ]] && shift
    rest=("$@")
}

##
## qfile - Main Wrapper
##
__qfile_usage() {
    print -r -- "qfile - File Iteration & Conversion Utility
Usage: qfile <command> [options] [...]

Commands:
  each      Batch command execution
  rename    Batch rename using placeholders
  convert   Media converter wrapper
  compress  In-place or target-based media compression
  resize    In-place or target-based media resizing

Run 'qfile <command> --help' for more details."
}

qfile() {
    emulate -L zsh

    local cmd="$1"
    (( $# )) && shift

    case "$cmd" in
        each|rename|convert|compress|resize)
            __qfile_$cmd "$@"
            ;;
        -h|--help|help)
            __qfile_usage
            ;;
        "")
            __qfile_usage
            return 1
            ;;
        *)
            __qfile_error "" "unknown command '$cmd'"
            __qfile_usage
            return 1
            ;;
    esac
}

##
## qfile each - Batch Command Execution
##
__qfile_usage_each() {
    print -r -- "qfile each - Batch Command Execution
Usage: qfile each [options] <globs> [--] <command...>

Options:
  -t, --tasks=<n>  Max parallel tasks (defaults to 1 for safety).
                   Set to 0 or 'auto' to automatically use all CPU cores.
  -R, --recursive  Search directories recursively (removes max-depth 1).
  -d, --dry-run    Print simulated executions without running them.

Placeholders:"

    # generated from the table, with ./dir/foo.png as the example
    local -A values
    __qfile_placeholder_values "./dir/foo.png"
    values+=( '{abs}' "/path/to/dir/foo.png" '{absnoext}' "/path/to/dir/foo" )

    local name short modifiers description key
    for name short modifiers description in "${_QFILE_PLACEHOLDERS[@]}"; do
        key="{${name}}"
        print -r -- "  ${(r:11:)key} ${(r:6:)short} ${(r:14:)description} (e.g. ${values[$key]})"
    done

    print -r -- "
If the command has no placeholder, the path is appended to it.
Press <tab> after typing '{' to pick a placeholder."
}

# prints a single simulated execution, highlighting what's been substituted
# usage: __qfile_each_print <file> <length of command> <command...> <substituted command...>
__qfile_each_print() {
    local file="$1"
    local -i count=$2
    shift 2
    local -a raw_cmd=("${(@)argv[1,count]}")
    local -a exec_cmd=("${(@)argv[count+1,-1]}")
    local -A c=("${(@kv)_QFILE_COLOUR}")

    local display="${c[green]}${(q)exec_cmd[1]}${c[reset]}" colour
    local -i i
    for (( i = 2; i <= $#exec_cmd; i++ )); do
        colour="${c[dim]}"
        [[ "${exec_cmd[i]}" != "${raw_cmd[i]}" ]] && colour="${c[cyan]}"
        display+=" ${colour}${(q)exec_cmd[i]}${c[reset]}"
    done

    print -r -- " ${c[magenta]}Target:${c[reset]} $file"
    print -r -- " ${c[magenta]}Run:${c[reset]}    $display"
    print
}

__qfile_each() {
    emulate -L zsh
    setopt local_traps no_monitor extended_glob

    # --- parse arguments ---
    local -a opt_help opt_dry opt_recursive opt_tasks
    zparseopts -D -F -- \
        h=opt_help -help=opt_help \
        d=opt_dry -dry-run=opt_dry \
        R=opt_recursive -recursive=opt_recursive \
        t:=opt_tasks -tasks:=opt_tasks || { __qfile_usage_each; return 1 }

    if (( $#opt_help )); then
        __qfile_usage_each
        return 0
    fi

    local -a patterns rest
    __qfile_split_patterns "$@"
    local -a raw_cmd=("${rest[@]}")

    if (( ! $#patterns || ! $#raw_cmd )); then
        __qfile_usage_each
        return 1
    fi

    # without the '--', the rest of what the glob expanded to ends up as
    # the command, which is never what was intended.
    if [[ -e "${patterns[1]}" && -e "${raw_cmd[1]}" ]] && ! whence -- "${raw_cmd[1]}" >/dev/null; then
        __qfile_error each "'${raw_cmd[1]}' is a file, not a command - was the pattern expanded by the shell?"
        print -u2 -r -- "[qfile each] hint: quote the pattern (e.g. '*.png') or put '--' before the command."
        return 1
    fi

    # --tasks=4 is parsed as '=4'
    local max_tasks="${${opt_tasks[-1]#=}:-1}"
    if [[ "$max_tasks" == (auto|0) ]]; then
        max_tasks="$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null)"
        [[ "$max_tasks" == <1-> ]] || max_tasks=4
    elif [[ "$max_tasks" != <-> ]]; then
        __qfile_error each "-t/--tasks requires a numeric argument or 'auto'."
        return 1
    fi

    # --- find the files ---
    local -a reply
    __qfile_match_files $#opt_recursive "${patterns[@]}"
    local -a files=("${reply[@]}")

    if (( ! $#files )); then
        print -r -- "[qfile each] No files matched pattern(s): '${patterns[1]}'${patterns[2]:+ (and $(( $#patterns - 1 )) more)}"
        return 0
    fi

    local -A c=("${(@kv)_QFILE_COLOUR}")
    local -i dry_run=$#opt_dry

    if (( dry_run )); then
        local mode="Sequential Execution"
        (( max_tasks > 1 )) && mode="${max_tasks} Parallel Tasks"
        print -r -- "${c[magenta]}=== qfile each Dry Run (${#files} files, $mode) ===${c[reset]}"
        print
    elif (( max_tasks > 1 )); then
        print -r -- "${c[dim]}[qfile each] Processing ${#files} files concurrently across ${max_tasks} tasks...${c[reset]}"
        print

        # lets a nested 'qfile convert' know not to print progress, as it'd
        # be interleaved with the output of the other tasks.
        local -x QFILE_EACH_PARALLEL=1
    fi

    # --- run the command for each file ---
    zmodload zsh/zselect
    local -a pids=() exec_cmd
    local -A values
    local file pid

    # anything in braces, e.g. {name}
    local placeholder='[{][^{}]#[}]'

    trap '
        if (( $#pids )); then
            print -u2 -r -- "${c[magenta]}[qfile each] Interrupted! Terminating...${c[reset]}"
            builtin kill -TERM $pids 2>/dev/null
            wait $pids 2>/dev/null
        fi
        return 130
    ' INT TERM

    for file in "${files[@]}"; do
        [[ "$file" == /* ]] || file="./$file"
        __qfile_placeholder_values "$file"

        # substitute every placeholder in a single pass, so a file name which
        # happens to contain a placeholder isn't substituted again. anything
        # in braces which isn't a placeholder is left alone.
        exec_cmd=("${(@)raw_cmd//(#m)${~placeholder}/${values[$MATCH]-$MATCH}}")
        [[ "${(pj:\0:)exec_cmd}" == "${(pj:\0:)raw_cmd}" ]] && exec_cmd+=("$file")

        if (( dry_run )); then
            __qfile_each_print "$file" $#raw_cmd "${raw_cmd[@]}" "${exec_cmd[@]}"
        elif (( max_tasks == 1 )); then
            "${exec_cmd[@]}"
        else
            "${exec_cmd[@]}" &
            pids+=($!)

            # wait for a task to finish before starting the next one
            while (( $#pids >= max_tasks )); do
                zselect -t 5
                for pid in $pids; do
                    builtin kill -0 $pid 2>/dev/null || pids=(${pids:#$pid})
                done
            done
        fi
    done

    (( $#pids )) && wait $pids 2>/dev/null
    return 0
}

##
## qfile - Media Backend (ffmpeg / imagemagick)
##

# sets REPLY to the command which converts between the two files
__qfile_backend_for() {
    local file kind="image"
    for file in "$1" "$2"; do
        __qfile_kind "$file"
        [[ "$REPLY" != "image" ]] && kind="ffmpeg"
    done

    if [[ "$kind" == "ffmpeg" ]]; then
        REPLY="ffmpeg"
    elif (( $+commands[magick] )); then
        REPLY="magick"
    else
        REPLY="convert"
    fi

    if (( ! $+commands[$REPLY] )); then
        __qfile_error "" "'${${REPLY/convert/magick/convert}}' required."
        return 1
    fi
}

# runs the conversion without printing anything of its own, an incomplete
# output file is removed on failure.
# usage: __qfile_backend_run <backend> <input> <output> [backend_args...]
__qfile_backend_run() {
    local backend="$1" file_in="$2" file_out="$3"
    shift 3

    if [[ "$backend" == "ffmpeg" ]]; then
        local -a flags=(-hide_banner -loglevel error)
        [[ -z "$QFILE_EACH_PARALLEL" ]] && flags+=(-stats)
        ffmpeg "${flags[@]}" -i "$file_in" "$@" "$file_out" </dev/null
    else
        "$backend" "$file_in" "$@" "$file_out"
    fi
    local -i exit_code=$?

    (( exit_code )) && [[ -f "$file_out" ]] && rm -f "$file_out"
    return $exit_code
}

##
## qfile convert - Thin Media Converter Wrapper
##
__qfile_usage_convert() {
    print -r -- "qfile convert - Media Converter
Usage: qfile convert [-rm] <input_file> <output_file> [backend_args...]

Options:
  -rm, --rm   Delete the input file upon successful conversion.

Note: 'backend_args' are passed to ffmpeg (video/audio) or imagemagick."
}

__qfile_convert() {
    emulate -L zsh

    if [[ "$1" == (-h|--help) ]]; then
        __qfile_usage_convert
        return 0
    fi

    # -rm is accepted anywhere
    local -a args=("${(@)argv:#(-rm|--rm)}")
    local -i rm_input=$(( $# != $#args ))
    set -- "${args[@]}"

    if (( $# < 2 )); then
        __qfile_usage_convert
        return 1
    fi

    local file_in="$1" file_out="$2"
    shift 2

    if [[ ! -f "$file_in" ]]; then
        __qfile_error convert "input file '$file_in' does not exist."; return 1
    elif [[ "$file_in" == "$file_out" ]]; then
        __qfile_error convert "input and output filenames must be different."; return 1
    elif [[ -e "$file_out" ]]; then
        __qfile_error convert "output file '$file_out' already exists."; return 1
    fi

    local REPLY
    __qfile_backend_for "$file_in" "$file_out" || return 1
    local backend="$REPLY"

    local -A c=("${(@kv)_QFILE_COLOUR}")
    print -r -- "${c[cyan]}=> ${backend}:${c[reset]} ${file_in:t} ${c[dim]}->${c[reset]} ${file_out:t}"

    if ! __qfile_backend_run "$backend" "$file_in" "$file_out" "$@"; then
        print -u2 -r -- "   ${c[red]}error: Conversion failed.${c[reset]}"
        return 1
    fi

    if (( ! rm_input )); then
        print -r -- "   ${c[green]}✓${c[reset]} ${c[dim]}Success${c[reset]}"
    elif rm -f "$file_in"; then
        print -r -- "   ${c[green]}✓${c[reset]} ${c[dim]}Success (Deleted original: ${file_in:t})${c[reset]}"
    else
        print -u2 -r -- "   ${c[red]}Warning: Failed to delete original.${c[reset]}"
    fi
}

##
## qfile - Single File Transform (shared by compress and resize)
##

# takes one file and produces one file, either next to the original with a
# suffix (foo_<suffix>.png) or in place of it.
# usage: __qfile_transform <command> <replace: 0|1> <file> <suffix> <summary> <backend_args...>
__qfile_transform() {
    local cmd="$1" file="$3" suffix="$4" summary="$5"
    local -i replace=$2
    shift 5

    if [[ ! -f "$file" ]]; then
        __qfile_error "$cmd" "file '$file' not found."
        return 1
    fi

    # when replacing, write to a temporary file first, as the backend can't
    # read from and write to the same file.
    local file_out="${file:r}_${suffix}.${file:e}"
    (( replace )) && file_out="${file:h}/.qfile_tmp_${file:t}"

    if (( replace )); then
        rm -f "$file_out"
    elif [[ -e "$file_out" ]]; then
        __qfile_error "$cmd" "output file '$file_out' already exists."
        return 1
    fi

    local REPLY
    __qfile_backend_for "$file" "$file_out" || return 1
    local backend="$REPLY"

    local -A c=("${(@kv)_QFILE_COLOUR}")
    if (( replace )); then
        print -r -- "${c[cyan]}=> ${cmd}:${c[reset]} ${file:t} ${c[dim]}(${summary}, In-Place)${c[reset]}"
    else
        print -r -- "${c[cyan]}=> ${cmd}:${c[reset]} ${file:t} ${c[dim]}->${c[reset]} ${file_out:t} ${c[dim]}(${summary})${c[reset]}"
    fi

    if ! __qfile_backend_run "$backend" "$file" "$file_out" "$@"; then
        print -u2 -r -- "   ${c[red]}error: ${cmd} failed.${c[reset]}"
        return 1
    fi

    if (( replace )); then
        mv -f "$file_out" "$file" || return 1
        print -r -- "   ${c[green]}✓${c[reset]} ${c[dim]}Success (Overwrote original)${c[reset]}"
    else
        print -r -- "   ${c[green]}✓${c[reset]} ${c[dim]}Success${c[reset]}"
    fi
}

##
## qfile compress - In-place or target-based media compression
##
__qfile_usage_compress() {
    print -r -- "qfile compress - Image/Media Compression
Usage: qfile compress [-r|--replace] <file> <quality>

Options:
  -r, --replace   Overwrite the original file instead of creating a new one.

Note: 'quality' maps to '-quality' for images and '-crf' for video."
}

__qfile_compress() {
    emulate -L zsh

    if [[ "$1" == (-h|--help) ]]; then
        __qfile_usage_compress
        return 0
    fi

    # -r is accepted anywhere
    local -a args=("${(@)argv:#(-r|--replace)}")
    local -i replace=$(( $# != $#args ))
    set -- "${args[@]}"

    if (( $# != 2 )); then
        __qfile_usage_compress
        return 1
    fi

    local file="$1" quality="$2" REPLY
    __qfile_kind "$file"
    local quality_flag="-quality"
    [[ "$REPLY" == "video" ]] && quality_flag="-crf"

    __qfile_transform compress $replace "$file" "$quality" "Quality: $quality" "$quality_flag" "$quality"
}

##
## qfile resize - In-place or target-based media resizing
##
__qfile_usage_resize() {
    print -r -- "qfile resize - Image/Video Resizing
Usage: qfile resize [-r|--replace] <file> <size>

Options:
  -r, --replace   Overwrite the original file instead of creating a new one.

Sizes (the aspect ratio is always kept):
  50%         Scale by a percentage
  720p        Scale to a height    (same as x720)
  1280x       Scale to a width
  x720        Scale to a height
  1280x720    Scale to fit within a width and height"
}

# sets 'reply' to the backend args which resize a file of the given kind
# usage: __qfile_resize_args <kind: image|video> <size>
__qfile_resize_args() {
    emulate -L zsh
    setopt extended_glob

    local kind="$1" size="$2" width="" height="" percent=""
    case "$size" in
        <1->%)      percent="${size%\%}" ;;
        <1->p)      height="${size%p}" ;;
        <1->x)      width="${size%x}" ;;
        x<1->)      height="${size#x}" ;;
        <1->x<1->)  width="${size%x*}" height="${size#*x}" ;;
        *)          return 1 ;;
    esac

    if [[ "$kind" == "image" ]]; then
        if [[ -n "$percent" ]]; then
            reply=(-resize "${percent}%")
        else
            reply=(-resize "${width}x${height}")
        fi
        return 0
    fi

    # most video codecs need the width and height to be divisible by two
    local filter
    if [[ -n "$percent" ]]; then
        filter="scale=trunc(iw*${percent}/200)*2:trunc(ih*${percent}/200)*2"
    elif [[ -n "$width" && -n "$height" ]]; then
        filter="scale=${width}:${height}:force_original_aspect_ratio=decrease:force_divisible_by=2"
    else
        filter="scale=${width:--2}:${height:--2}"
    fi
    reply=(-vf "$filter")
}

__qfile_resize() {
    emulate -L zsh

    if [[ "$1" == (-h|--help) ]]; then
        __qfile_usage_resize
        return 0
    fi

    # -r is accepted anywhere
    local -a args=("${(@)argv:#(-r|--replace)}")
    local -i replace=$(( $# != $#args ))
    set -- "${args[@]}"

    if (( $# != 2 )); then
        __qfile_usage_resize
        return 1
    fi

    local file="$1" size="$2" REPLY
    __qfile_kind "$file"
    if [[ "$REPLY" == "audio" ]]; then
        __qfile_error resize "'$file' is an audio file."
        return 1
    fi

    local -a reply
    if ! __qfile_resize_args "$REPLY" "$size"; then
        __qfile_error resize "unknown size '$size', expected e.g. 50%, 720p, 1280x, x720 or 1280x720."
        return 1
    fi

    # a percent sign makes for an awkward file name
    __qfile_transform resize $replace "$file" "${size//\%/pct}" "Size: $size" "${reply[@]}"
}

##
## qfile rename - Batch Rename
##
__qfile_usage_rename() {
    print -r -- "qfile rename - Batch Rename
Usage: qfile rename [options] <globs> [--] <template>

Options:
  -R, --recursive  Search directories recursively.
  -d, --dry-run    Print what would be renamed without renaming anything.

The template takes the placeholders of 'qfile each' (see 'qfile each --help'),
as well as:
  {n}         Counter, padded to the number of files (e.g. 01, 02, ...)

A template without a directory renames each file where it is. Nothing is
renamed if a target already exists, or if two files would be given the
same name.

Examples:
  qfile rename '*.png' 'shot-{n}.{ext}'
  qfile rename -d '*.JPG' '{stem}.jpg'"
}

__qfile_rename() {
    emulate -L zsh
    setopt extended_glob

    local -a opt_help opt_dry opt_recursive
    zparseopts -D -F -- \
        h=opt_help -help=opt_help \
        d=opt_dry -dry-run=opt_dry \
        R=opt_recursive -recursive=opt_recursive || { __qfile_usage_rename; return 1 }

    if (( $#opt_help )); then
        __qfile_usage_rename
        return 0
    fi

    local -a patterns rest
    __qfile_split_patterns "$@"

    if (( ! $#patterns || $#rest != 1 )); then
        __qfile_usage_rename
        return 1
    fi
    local template="${rest[1]}"

    local -a reply
    __qfile_match_files $#opt_recursive "${patterns[@]}"
    local -a files=("${reply[@]}")

    if (( ! $#files )); then
        print -r -- "[qfile rename] No files matched pattern(s): '${patterns[1]}'${patterns[2]:+ (and $(( $#patterns - 1 )) more)}"
        return 0
    fi

    # --- work out every rename before touching anything ---
    local placeholder='[{][^{}]#[}]'
    local -a sources targets
    local -A values claimed
    local -i n=0 width=${#${#files}}
    local file target

    for file in "${files[@]}"; do
        [[ "$file" == /* ]] || file="./$file"
        __qfile_placeholder_values "$file"
        values+=( '{n}' "${(l:width::0:)$(( ++n ))}" )

        target="${template//(#m)${~placeholder}/${values[$MATCH]-$MATCH}}"
        [[ "$template" == */* ]] || target="${file:h}/$target"

        # already has the right name
        [[ "${target:a}" == "${file:a}" ]] && continue

        if [[ -n "${claimed[${target:a}]}" ]]; then
            __qfile_error rename "'${claimed[${target:a}]}' and '$file' would both be renamed to '$target'."
            return 1
        fi

        # -ef allows for a change of case on a case-insensitive filesystem,
        # where the target 'exists' as it's the very same file.
        if [[ -e "$target" && ! "$target" -ef "$file" ]]; then
            __qfile_error rename "'$target' already exists (renaming '$file')."
            return 1
        fi

        claimed[${target:a}]="$file"
        sources+=("$file")
        targets+=("$target")
    done

    if (( ! $#sources )); then
        print -r -- "[qfile rename] Nothing to rename."
        return 0
    fi

    # --- rename ---
    local -A c=("${(@kv)_QFILE_COLOUR}")
    local -i i dry_run=$#opt_dry

    (( dry_run )) && print -r -- "${c[magenta]}=== qfile rename Dry Run (${#sources} files) ===${c[reset]}"

    for (( i = 1; i <= $#sources; i++ )); do
        print -r -- " ${sources[i]} ${c[dim]}->${c[reset]} ${c[cyan]}${targets[i]}${c[reset]}"
        (( dry_run )) && continue

        if ! { mkdir -p -- "${targets[i]:h}" && mv -- "${sources[i]}" "${targets[i]}" }; then
            __qfile_error rename "failed to rename '${sources[i]}', stopping."
            return 1
        fi
    done

    (( dry_run )) || print -r -- "${c[green]}✓${c[reset]} ${c[dim]}Renamed ${#sources} file(s)${c[reset]}"
}

##
## qfile - Zsh Completions
##

# the colours of the columns in the completion lists (SGR codes)
typeset -g _QFILE_COLOUR_NAME='36' _QFILE_COLOUR_VALUE='32' _QFILE_COLOUR_DIM='38;5;244'

# colours the fixed-width columns of a completion list
# usage: _qfile_list_colours <group> [<width> <colour>]... <colour of the rest>
_qfile_list_colours() {
    zmodload -i zsh/complist

    local group="$1" pattern="(#b)" colours=""
    shift
    while (( $# > 1 )); do
        pattern+="(?(#c$1))"
        colours+="=$2"
        shift 2
    done

    # _comp_colors is what the completion system builds ZLS_COLORS from
    _comp_colors+=( "(${group})=${pattern}(*)=0${colours}=$1" )
}

# completes files with the given extensions (and directories to traverse)
_qfile_media_files() {
    _files -g "*.(#i)(${(j:|:)@})(-.)"
}

# completes from a list of 'value:description' pairs, keeping their order
# usage: _qfile_values <description> <value:description>...
_qfile_values() {
    local description="$1"; shift
    local -a values=("$@")
    _describe -V -t values "$description" values
}

# sets 'reply' to the pattern and the recursive flag (0|1) which have been
# typed for 'qfile each' or 'qfile rename', given the words after it.
_qfile_each_parse() {
    local -i i recursive=0
    local pattern=""
    for (( i = 1; i <= $#; i++ )); do
        case "${argv[i]}" in
            -R|--recursive) recursive=1 ;;
            -t|--tasks)     (( i++ )) ;;
            -*)             ;;
            *)              pattern="${(Q)argv[i]}"; break ;;
        esac
    done
    reply=("$pattern" $recursive)
}

# qfile each: suggests a glob for every extension in the current directory,
# e.g. '*.png'. patterns are comma-separated, so only the last one is completed.
_qfile_each_patterns() {
    compset -P '*,'

    # mirror the depth which is searched by qfile itself
    local -a reply
    _qfile_each_parse "${(@)_qfile_words[2,-1]}"
    __qfile_match_files $reply[2] '*.*'

    # most common first. hidden files without an actual extension aren't
    # counted (e.g. '.zshrc' would otherwise be the extension 'zshrc').
    local -A counts
    local file
    for file in "${reply[@]}"; do
        [[ "${file:t}" == .[^.]# ]] || (( counts[${file:e}]++ ))
    done

    local -a globs
    local ext
    for ext in "${(@k)counts}"; do
        globs+=( "${(l:6::0:)counts[$ext]} *.${ext}" )
    done
    globs=("${(@)${(@On)globs}#* }")

    if (( ! $#globs )); then
        _message -e patterns 'pattern (comma-separated), e.g. *.png,*.jpg'
        return 1
    fi

    local -a display
    local glob
    for glob in "${globs[@]}"; do
        display+=( "${(r:14:)glob} ${counts[${glob#\*.}]} file(s)" )
    done

    # -qS, appends a comma which is removed again if it's not needed
    local -a expl
    _description -V patterns expl 'pattern (comma-separated)'
    _qfile_list_colours patterns 15 "$_QFILE_COLOUR_NAME" "$_QFILE_COLOUR_DIM"
    compadd "$expl[@]" -qS, -ld display -a globs
}

# qfile each: completes the placeholders, previewing what each one resolves
# to for the first file which matches the pattern.
# usage: _qfile_each_placeholders [counter]
#   counter - also offer {n}, which only 'qfile rename' has
_qfile_each_placeholders() {
    local -a reply
    _qfile_each_parse "${(@)_qfile_words[2,-1]}"
    [[ -n "$reply[1]" ]] && __qfile_match_files $reply[2] "$reply[1]" || reply=()

    # prefer a file which isn't hidden, as it makes for a clearer preview
    local -a visible=("${(@)reply:#(|*/).[^/]#}")
    local sample="${visible[1]:-${reply[1]:-foo.png}}"
    [[ "$sample" == /* ]] || sample="./$sample"
    local -A values
    __qfile_placeholder_values "$sample"

    # zsh takes an opening brace as the start of a brace expansion and hides
    # it from the completion (it's put back afterwards), so if a placeholder
    # is already being typed, only the part after the brace is completed.
    local open="{" word="${words[CURRENT]}"
    if [[ "$word" == *\{[^{}]# ]]; then
        local typed="${word##*\{}"
        IPREFIX+="${PREFIX%${(b)typed}}"
        PREFIX="$typed"
        open=""
    fi

    # the preview is shortened to fit on a single line
    local -a matches display
    local name short modifiers description key preview
    for name short modifiers description in "${_QFILE_PLACEHOLDERS[@]}"; do
        key="{${name}}"
        preview="${(D)values[$key]}"
        (( $#preview > COLUMNS - 36 )) && preview="…${preview[-(COLUMNS - 37),-1]}"
        matches+=( "${open}${name}}" )
        display+=( "${(r:11:)key} ${(r:5:)short} ${(r:13:)description} ${preview}" )
    done

    if [[ "$1" == "counter" ]]; then
        matches+=( "${open}n}" )
        display+=( "${(r:11:):-{n\}} ${(r:5:):-} ${(r:13:):-Counter} 01, 02, ..." )
    fi

    # zsh-autocomplete orders the groups itself and puts directories first,
    # which buries the placeholders. 'expansions' is the group which it puts
    # before anything else, so the placeholders are added to that one.
    local -a expl
    _description -V placeholders expl "placeholder (for ${sample})"
    expl=("${(@)expl/#%placeholders/expansions}")

    # colour the columns: name, short form, description and preview
    _qfile_list_colours expansions 12 "$_QFILE_COLOUR_NAME" 6 "$_QFILE_COLOUR_DIM" 14 0 "$_QFILE_COLOUR_VALUE"
    compadd "$expl[@]" -Q -S '' -ld display -a matches
}

# qfile each: the command to run, along with the placeholders
_qfile_each_command() {
    local -i ret=1

    # a placeholder is being typed, so there's nothing else to offer
    if [[ "${words[CURRENT]}" == *\{[^{}]# ]]; then
        _qfile_each_placeholders
        return
    fi

    # the first word is the command itself, placeholders only come after
    (( CURRENT > 1 )) && _qfile_each_placeholders && ret=0

    # the files come from the pattern, so there's no point in suggesting any
    # files or directories for the command, they'd only bury everything else.
    {
        _path_files() { return 1 }
        _normal && ret=0
    } always {
        unfunction _path_files
        autoload -Uz _path_files
    }
    return ret
}

# qfile rename: the template is made up of placeholders
_qfile_rename_template() {
    _qfile_each_placeholders counter
}

# qfile resize: the size to scale to
_qfile_resize_size() {
    _qfile_values 'size (the aspect ratio is kept)' \
        '50%:half the size' \
        '720p:720 high' \
        '1080p:1080 high' \
        '1280x:1280 wide' \
        '1920x1080:fit within 1920 by 1080'
}

# qfile convert: suggests the input file with a different extension, as the
# output must not exist already.
_qfile_convert_output() {
    local input="${(Q)1}" REPLY
    local -i ret=1

    if [[ -n "$input" ]]; then
        __qfile_kind "$input"

        local -a exts
        case "$REPLY" in
            video) exts=(mp4 webm mkv mov gif mp3 m4a opus) ;;
            audio) exts=(mp3 m4a opus flac wav ogg) ;;
            image) exts=(webp jpg png avif gif) ;;
        esac

        local -a outputs
        local ext
        for ext in "${exts[@]}"; do
            [[ "$ext" == "${input:e:l}" || -e "${input:r}.$ext" ]] && continue
            outputs+=( "${input:r}.$ext" )
        done

        local -a expl
        _description -V outputs expl 'output file'
        (( $#outputs )) && compadd "$expl[@]" -f -a outputs && ret=0
    fi

    _files && ret=0
    return ret
}

# qfile convert: the arguments which are passed through to ffmpeg/magick
_qfile_convert_backend() {
    local REPLY
    __qfile_backend_for "${(Q)1}" "${(Q)2}" 2>/dev/null
    local backend="$REPLY" flag="${words[CURRENT-1]}"

    if [[ "$backend" == "ffmpeg" ]]; then
        case "$flag" in
            -crf)    _qfile_values "value for $flag" '18:visually lossless' '23:default' '28:smaller file' '32:low quality' ;;
            -preset) _qfile_values "value for $flag" ultrafast superfast veryfast faster fast medium slow slower veryslow ;;
            -c:v)    _qfile_values "value for $flag" 'libx264:H.264' 'libx265:H.265/HEVC' 'libvpx-vp9:VP9' 'libaom-av1:AV1' 'copy:keep as is' ;;
            -c:a)    _qfile_values "value for $flag" 'aac:AAC' 'libopus:Opus' 'libmp3lame:MP3' 'flac:FLAC' 'copy:keep as is' ;;
            -b:v)    _qfile_values "value for $flag" 500k 1M 2M 4M 8M ;;
            -b:a)    _qfile_values "value for $flag" 96k 128k 192k 256k 320k ;;
            -r)      _qfile_values "value for $flag" 24 30 60 ;;
            -vf)     _qfile_values "value for $flag" 'scale=1280\:-2:720p' 'scale=1920\:-2:1080p' 'fps=30:30 frames per second' ;;
            -ss|-t)  _message -e values 'time (e.g. 90 or 00:01:30)' ;;
            *)       _qfile_values 'ffmpeg argument' \
                         '-crf:quality, lower is better (18-32)' \
                         '-preset:encoding speed vs file size' \
                         '-c\:v:video codec' \
                         '-c\:a:audio codec' \
                         '-b\:v:video bitrate' \
                         '-b\:a:audio bitrate' \
                         '-vf:video filter (e.g. scale)' \
                         '-r:frame rate' \
                         '-ss:start time' \
                         '-t:duration' \
                         '-an:drop the audio' \
                         '-vn:drop the video' ;;
        esac
    else
        case "$flag" in
            -quality) _qfile_values "value for $flag" '95:near lossless' '85:good default' '75:smaller file' '60:low quality' ;;
            -resize)  _qfile_values "value for $flag" '50%:half the size' '1920x:1920 wide' '1280x:1280 wide' '640x:640 wide' ;;
            -rotate)  _qfile_values "value for $flag" 90 180 270 ;;
            *)        _qfile_values 'magick argument' \
                          '-quality:compression quality (1-100)' \
                          '-resize:resize (e.g. 50% or 1280x)' \
                          '-strip:remove metadata' \
                          '-rotate:rotate by degrees' \
                          '-auto-orient:apply the EXIF orientation' \
                          '-flatten:flatten transparency' ;;
        esac
    fi
}

# qfile compress: the quality maps to -crf for video and -quality for images
_qfile_compress_quality() {
    local REPLY
    __qfile_kind "${(Q)1}"

    if [[ "$REPLY" == "video" ]]; then
        _qfile_values 'quality (crf, lower is better)' '18:visually lossless' '23:default' '28:smaller file' '32:low quality'
    else
        _qfile_values 'quality (1-100, higher is better)' '95:near lossless' '85:good default' '75:smaller file' '60:low quality'
    fi
}

_qfile() {
    local context state state_descr line
    typeset -A opt_args

    _arguments -C \
        '(- *)'{-h,--help}'[Show usage]' \
        '1: :->cmds' \
        '*:: :->args'

    case $state in
        cmds)
            local -a commands=(
                'each:Batch command execution'
                'rename:Batch rename using placeholders'
                'convert:Thin media converter wrapper'
                'compress:In-place or target-based media compression'
                'resize:In-place or target-based media resizing'
            )
            _describe -t commands "qfile command" commands
            ;;
        args)
            case $line[1] in
                each)
                    # the nested completions need the whole line to work out
                    # the pattern, however 'words' is narrowed down for them.
                    local -a _qfile_words=("${words[@]}")

                    _arguments -S \
                        '(- *)'{-h,--help}'[Show usage and the placeholders]' \
                        '(-d --dry-run)'{-d,--dry-run}'[Print simulated executions without running them]' \
                        '(-R --recursive)'{-R,--recursive}'[Search directories recursively]' \
                        '(-t --tasks)'{-t+,--tasks=}'[Max concurrent tasks (default: 1, use 0/auto for max)]:tasks:(1 2 4 8 auto)' \
                        '1:patterns (comma-separated):_qfile_each_patterns' \
                        '*:::command:_qfile_each_command'
                    ;;
                rename)
                    local -a _qfile_words=("${words[@]}")

                    _arguments -S \
                        '(- *)'{-h,--help}'[Show usage]' \
                        '(-d --dry-run)'{-d,--dry-run}'[Print what would be renamed without renaming anything]' \
                        '(-R --recursive)'{-R,--recursive}'[Search directories recursively]' \
                        '1:patterns (comma-separated):_qfile_each_patterns' \
                        '2:template:_qfile_rename_template'
                    ;;
                resize)
                    _arguments -C \
                        '(- *)'{-h,--help}'[Show usage]' \
                        '(-r --replace)'{-r,--replace}'[Overwrite the original file instead of creating a new one]' \
                        '1:file:->file' \
                        '2:size:->size'

                    case $state in
                        file) _qfile_media_files $_QFILE_IMAGE_EXTS $_QFILE_VIDEO_EXTS ;;
                        size) _qfile_resize_size ;;
                    esac
                    ;;
                convert)
                    # -A stops the backend args (e.g. -crf) from being
                    # treated as options to qfile
                    _arguments -C -A '-*' \
                        '(- *)'{-h,--help}'[Show usage]' \
                        '(-rm --rm)'{-rm,--rm}'[Delete input file upon successful conversion]' \
                        '1:input file:->input' \
                        '2:output file:->output' \
                        '*:backend args:->backend'

                    case $state in
                        input)   _qfile_media_files $_QFILE_IMAGE_EXTS $_QFILE_VIDEO_EXTS $_QFILE_AUDIO_EXTS ;;
                        output)  _qfile_convert_output "$line[1]" ;;
                        backend) _qfile_convert_backend "$line[1]" "$line[2]" ;;
                    esac
                    ;;
                compress)
                    _arguments -C \
                        '(- *)'{-h,--help}'[Show usage]' \
                        '(-r --replace)'{-r,--replace}'[Overwrite the original file instead of creating a new one]' \
                        '1:file:->file' \
                        '2:quality:->quality'

                    case $state in
                        file)    _qfile_media_files $_QFILE_IMAGE_EXTS $_QFILE_VIDEO_EXTS ;;
                        quality) _qfile_compress_quality "$line[1]" ;;
                    esac
                    ;;
            esac
            ;;
    esac
}
compdef _qfile qfile

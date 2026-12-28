# bash completion for zprov.
# Load it with: source <(zprov completion bash)

_zprov_names() {
    # Names from the configuration: profiles, ids, vars or platforms. The -f
    # and -p options already typed select the file and profiles.
    local prog=$1 kind=$2
    "$prog" "${_zprov_cfg[@]}" __complete "$kind" 2>/dev/null
}

_zprov() {
    local cur prev words cword
    if declare -F _init_completion >/dev/null 2>&1; then
        _init_completion -n = || return
    else
        cur=${COMP_WORDS[COMP_CWORD]}
        prev=${COMP_WORDS[COMP_CWORD - 1]}
        words=("${COMP_WORDS[@]}")
        cword=$COMP_CWORD
    fi

    # Find the command, and the -f/-p options that select the configuration.
    local cmd="" npos=0 i w value
    _zprov_cfg=()
    for ((i = 1; i < cword; i++)); do
        w=${words[i]}
        case $w in
            -f | --file | -p | --profile)
                # Not the value being completed.
                ((i + 1 < cword)) || break
                value=${words[i + 1]}
                [[ $value == "~/"* ]] && value=$HOME/${value#"~/"}
                _zprov_cfg+=("$w" "$value")
                ((i++))
                ;;
            --file=* | --profile=*)
                value=${w#*=}
                [[ $value == "~/"* ]] && value=$HOME/${value#"~/"}
                _zprov_cfg+=("${w%%=*}=$value")
                ;;
            --var | --color | --only | --skip | --from | --platform | --secrets | --sudo)
                ((i++))
                ;;
            -*) ;;
            *) if [[ -z $cmd ]]; then cmd=$w; else ((npos++)); fi ;;
        esac
    done

    # `--option=value`: complete the value.
    if [[ $cur == --*=* ]]; then
        prev=${cur%%=*}
        cur=${cur#*=}
    fi

    local prog=${words[0]}
    case $prev in
        -f | --file)
            compopt -o filenames 2>/dev/null
            COMPREPLY=($(compgen -f -- "$cur"))
            return
            ;;
        -p | --profile)
            COMPREPLY=($(compgen -W "$(_zprov_names "$prog" profiles)" -- "$cur"))
            return
            ;;
        --only | --skip | --from)
            COMPREPLY=($(compgen -W "$(_zprov_names "$prog" ids)" -- "$cur"))
            return
            ;;
        --var)
            compopt -o nospace 2>/dev/null
            COMPREPLY=($(compgen -S = -W "$(_zprov_names "$prog" vars)" -- "$cur"))
            return
            ;;
        --platform)
            COMPREPLY=($(compgen -W "$(_zprov_names "$prog" platforms)" -- "$cur"))
            return
            ;;
        --color)
            COMPREPLY=($(compgen -W "auto always never" -- "$cur"))
            return
            ;;
        --secrets)
            COMPREPLY=($(compgen -W "resolve skip" -- "$cur"))
            return
            ;;
        --sudo)
            COMPREPLY=($(compgen -W "auto never" -- "$cur"))
            return
            ;;
    esac

    local global="-f --file -p --profile --var --color -h --help"
    local opts=""
    case $cmd in
        apply) opts="-n --dry-run -y --yes -i --interactive --only --skip --from --keep-going --no-diff --platform --secrets --sudo" ;;
        plan) opts="--only --skip --from --keep-going --no-diff --platform --secrets --sudo" ;;
        list) opts="--platform" ;;
        render) opts="--platform --secrets" ;;
        secrets) opts="--reveal" ;;
        facts) opts="--json" ;;
    esac

    if [[ $cur == -* ]]; then
        COMPREPLY=($(compgen -W "$global $opts" -- "$cur"))
        return
    fi

    case $cmd in
        "")
            COMPREPLY=($(compgen -W "apply plan validate list facts render secrets completion version help" -- "$cur"))
            ;;
        render)
            ((npos == 0)) && COMPREPLY=($(compgen -W "$(_zprov_names "$prog" ids)" -- "$cur"))
            ;;
        completion)
            ((npos == 0)) && COMPREPLY=($(compgen -W "bash zsh fish" -- "$cur"))
            ;;
    esac
}

complete -F _zprov zprov

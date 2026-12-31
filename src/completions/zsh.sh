#compdef imx

_imx() {
    local kind output
    local -a candidates
    case $CURRENT in
        2) kind=commands ;;
        3)
            case $words[2] in
                attach|read|cat|kill|rename)
                    case $PREFIX in
                        -*) kind=options-$words[2] ;;
                        *) kind=sessions ;;
                    esac
                    ;;
                ws)
                    case $PREFIX in
                        -*) kind=options-ws ;;
                        *) kind=ws ;;
                    esac
                    ;;
                help) kind=help ;;
                list|ls|select|detach|reload|update|uninstall) kind=options-$words[2] ;;
                *) return 1 ;;
            esac
            ;;
        4)
            case $words[2]:$words[3] in
                attach:--|read:--|cat:--|kill:--|rename:--) kind=sessions ;;
                ws:--|ws:rename|ws:rm|ws:takeover) kind=workspaces ;;
                *) return 1 ;;
            esac
            ;;
        5)
            case $words[2]:$words[3]:$words[4] in
                ws:rename:--|ws:rm:--|ws:takeover:--) kind=workspaces ;;
                *) return 1 ;;
            esac
            ;;
        *) return 1 ;;
    esac
    output=$(command imx __complete "$kind" "$PREFIX") || return
    [[ -n $output ]] || return 1
    candidates=("${(@f)output}")
    if [[ ( $kind == sessions || $kind == ws || $kind == workspaces ) && $words[CURRENT-1] != -- ]]; then
        candidates=("${(@)candidates:#-*}")
    fi
    if [[ ( $kind == sessions || $kind == ws || $kind == workspaces ) && -z $PREFIX && $#candidates -gt 1 ]]; then
        compstate[list]=list
        compstate[insert]=''
    fi
    compadd -a candidates
}

_imx "$@"

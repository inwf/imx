function __imx_candidates
    set -l words (commandline -opc)
    set -l kind
    set -l current (commandline -ct)
    switch (count $words)
        case 1
            set kind commands
        case 2
            switch $words[2]
                case attach read cat kill rename
                    if string match -q -- '-*' "$current"
                        set kind options-$words[2]
                    else
                        set kind sessions
                    end
                case ws
                    if string match -q -- '-*' "$current"
                        set kind options-ws
                    else
                        set kind ws
                    end
                case help
                    set kind help
                case list ls select detach reload update uninstall
                    set kind options-$words[2]
                case '*'
                    return
            end
        case 3
            switch "$words[2]:$words[3]"
                case attach:-- read:-- cat:-- kill:-- rename:--
                    set kind sessions
                case ws:-- ws:rename ws:rm ws:takeover
                    set kind workspaces
                case '*'
                    return
            end
        case 4
            switch "$words[2]:$words[3]:$words[4]"
                case ws:rename:-- ws:rm:-- ws:takeover:--
                    set kind workspaces
                case '*'
                    return
            end
        case '*'
            return
    end
    if contains -- "$kind" sessions ws workspaces; and test "$words[-1]" != --
        command imx __complete "$kind" "$current" | string match -v -- '-*'
    else
        command imx __complete "$kind" "$current"
    end
end

complete -c imx -f -a '(__imx_candidates)'

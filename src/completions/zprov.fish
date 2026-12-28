# fish completion for zprov.
# Load it with `zprov completion fish | source` in ~/.config/fish/config.fish,
# or save it as ~/.config/fish/completions/zprov.fish.

# The words before the cursor; fish 4 expands them with -x, fish 3 has -o.
function __zprov_tokens
    commandline -xpc 2>/dev/null; or commandline -opc
end

# Names from the configuration: profiles, ids, vars or platforms. The -f and
# -p options already typed select the file and profiles.
function __zprov_names --argument-names kind
    set -l tokens (__zprov_tokens)
    set -l cfg
    set -l i 2
    while test $i -le (count $tokens)
        set -l w $tokens[$i]
        switch $w
            case -f --file -p --profile
                set -l next (math $i + 1)
                # Not the value being completed.
                test $next -le (count $tokens); or break
                set -a cfg $w (string replace -r '^~/' "$HOME/" -- $tokens[$next])
                set i $next
            case '--file=*' '--profile=*'
                set -l name (string replace -r '=.*' '' -- $w)
                set -l value (string replace -r '^[^=]*=' '' -- $w)
                set -a cfg $name=(string replace -r '^~/' "$HOME/" -- $value)
        end
        set i (math $i + 1)
    end
    $tokens[1] $cfg __complete $kind 2>/dev/null
end

# The command and its arguments typed so far, without options and their
# values.
function __zprov_positionals
    set -l tokens (__zprov_tokens)
    set -e tokens[1]
    set -l skip 0
    for w in $tokens
        if test $skip -eq 1
            set skip 0
        else if contains -- $w -f --file -p --profile --var --color --only --skip --from --platform --secrets --sudo
            set skip 1
        else if not string match -q -- '-*' $w
            echo $w
        end
    end
end

function __zprov_needs_command
    test (count (__zprov_positionals)) -eq 0
end

# Whether the command is one of $argv.
function __zprov_using
    set -l pos (__zprov_positionals)
    test (count $pos) -ge 1; and contains -- $pos[1] $argv
end

# Whether $cmd is typed and waits for its first argument.
function __zprov_needs_arg --argument-names cmd
    set -l pos (__zprov_positionals)
    test (count $pos) -eq 1; and test $pos[1] = $cmd
end

complete -c zprov -e
complete -c zprov -f

# Global options.
complete -c zprov -s f -l file -r -F -d 'Configuration file'
complete -c zprov -s p -l profile -x -a '(__zprov_names profiles)' -d 'Profile to apply'
complete -c zprov -l var -x -a '(__zprov_names vars | string replace -r "\$" "=")' -d 'Override a variable'
complete -c zprov -l color -x -a 'auto always never' -d 'When to use colors'
complete -c zprov -s h -l help -d 'Print help'

# Commands.
complete -c zprov -n __zprov_needs_command -a apply -d 'Converge the machine to the configuration'
complete -c zprov -n __zprov_needs_command -a plan -d 'Show what apply would change'
complete -c zprov -n __zprov_needs_command -a validate -d 'Check the configuration'
complete -c zprov -n __zprov_needs_command -a list -d 'List profiles and their actions'
complete -c zprov -n __zprov_needs_command -a facts -d 'Print detected platform facts'
complete -c zprov -n __zprov_needs_command -a render -d "Render a file action's template"
complete -c zprov -n __zprov_needs_command -a secrets -d 'Check secret resolution'
complete -c zprov -n __zprov_needs_command -a completion -d 'Print a completion script'
complete -c zprov -n __zprov_needs_command -a version -d 'Print the version'
complete -c zprov -n __zprov_needs_command -a help -d 'Print help'

# Command options.
complete -c zprov -n '__zprov_using apply' -s n -l dry-run -d 'Only check, change nothing'
complete -c zprov -n '__zprov_using apply' -s y -l yes -d 'Apply without confirmation'
complete -c zprov -n '__zprov_using apply' -s i -l interactive -d 'Confirm each step'
complete -c zprov -n '__zprov_using apply plan' -l only -x -a '(__zprov_names ids)' -d 'Run only these actions'
complete -c zprov -n '__zprov_using apply plan' -l skip -x -a '(__zprov_names ids)' -d 'Skip these actions'
complete -c zprov -n '__zprov_using apply plan' -l from -x -a '(__zprov_names ids)' -d 'Start at this action'
complete -c zprov -n '__zprov_using apply plan' -l keep-going -d 'Continue after a failure'
complete -c zprov -n '__zprov_using apply plan' -l no-diff -d 'Hide file diffs'
complete -c zprov -n '__zprov_using apply plan' -l sudo -x -a 'auto never' -d 'When to use sudo'
complete -c zprov -n '__zprov_using apply plan list render' -l platform -x -a '(__zprov_names platforms)' -d 'Pretend to be another platform'
complete -c zprov -n '__zprov_using apply plan render' -l secrets -x -a 'resolve skip' -d 'How to get secrets'
complete -c zprov -n '__zprov_using secrets' -l reveal -d 'Show secret values'
complete -c zprov -n '__zprov_using facts' -l json -d 'Print the facts as JSON'

# Command arguments.
complete -c zprov -n '__zprov_needs_arg render' -a '(__zprov_names ids)' -d 'Action id'
complete -c zprov -n '__zprov_needs_arg completion' -a 'bash zsh fish' -d 'Shell'

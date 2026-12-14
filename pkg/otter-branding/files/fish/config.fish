# /etc/fish/config.fish - the system-wide fish configuration for an Otter
# client. A person's own ~/.config/fish/config.fish is read after this file and
# wins wherever the two disagree.
#
# fish needs nothing here to be usable: autosuggestions and tab completion are
# built in and on by default. What this file adds is the prompt.

# oh-my-posh, the 1_shell theme (otter-oh-my-posh installs that exact path).
# Interactive sessions only: a script or a `fish -c` that reads this file must
# not pay for a prompt.
if status is-interactive; and type -q oh-my-posh
    oh-my-posh init fish --config /usr/share/oh-my-posh/themes/1_shell.omp.json | source
end

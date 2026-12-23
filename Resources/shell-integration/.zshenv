# vim:ft=zsh
#
# term-mesh ZDOTDIR bootstrap for zsh.
#
# The app starts zsh with ZDOTDIR set to this directory, inside the app bundle,
# so that .zprofile and .zshrc load from here too. It has to stay that way
# between the files: GhosttyKit's macOS exec chain (login → bash → exec -l zsh)
# can replace the process, which drops functions but keeps the environment.
#
# The user's own files must see the user's ZDOTDIR instead, or whatever they
# write under ${ZDOTDIR:-$HOME} (command history, completion dumps) lands in the
# bundle, breaks its code signature and is deleted by the next update.
# TERMMESH_ZSH_ZDOTDIR carries that value from file to file; unset means $HOME.

builtin typeset _termmesh_zdotdir="${ZDOTDIR}"

# An app started from a shell of another term-mesh or Ghostty inherits that
# app's integration directory. It is not the user's, and sourcing it recurses.
if [[ -e "${TERMMESH_ZSH_ZDOTDIR:-}/term-mesh-zsh-integration.zsh" || -e "${TERMMESH_ZSH_ZDOTDIR:-}/ghostty-integration" ]]; then
    builtin unset TERMMESH_ZSH_ZDOTDIR
fi

if [[ -n "${TERMMESH_ZSH_ZDOTDIR:-}" ]]; then
    builtin export ZDOTDIR="${TERMMESH_ZSH_ZDOTDIR}"
else
    builtin unset ZDOTDIR
fi
{
    builtin typeset _termmesh_file="${ZDOTDIR:-$HOME}/.zshenv"
    [[ ! -r "$_termmesh_file" ]] || builtin source -- "$_termmesh_file"
} always {
    builtin unset _termmesh_file
    # The file may have moved ZDOTDIR; zsh reads the next files from there.
    if [[ -n "${ZDOTDIR:-}" ]]; then
        builtin export TERMMESH_ZSH_ZDOTDIR="${ZDOTDIR}"
    else
        builtin unset TERMMESH_ZSH_ZDOTDIR
    fi
    builtin export ZDOTDIR="${_termmesh_zdotdir}"
    builtin unset _termmesh_zdotdir
}

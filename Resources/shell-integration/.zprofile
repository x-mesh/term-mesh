# vim:ft=zsh
#
# ZDOTDIR wrapper: source the user's .zprofile with the user's ZDOTDIR, then point
# ZDOTDIR back here. See .zshenv.

builtin typeset _termmesh_zdotdir="${ZDOTDIR}"

if [[ -n "${TERMMESH_ZSH_ZDOTDIR:-}" ]]; then
    builtin export ZDOTDIR="${TERMMESH_ZSH_ZDOTDIR}"
else
    builtin unset ZDOTDIR
fi
{
    builtin typeset _termmesh_file="${ZDOTDIR:-$HOME}/.zprofile"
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

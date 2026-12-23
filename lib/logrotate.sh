# shellcheck shell=bash
# lib/logrotate.sh: pbo's logrotate configuration (the package's file, a janitor's form).
#
# Both install layouts ship one logrotate file (etc/logrotate.d/pbo): it
# rotates as root and creates the new logs root:root 0600, right for a host,
# where pbo runs as root. A janitor runs as JANITOR_USER and owns its log
# directory: a log root created after a rotation is one the janitor can no
# longer append to (its log and audit lines are lost without a word, every
# week), and root rotating in a directory another user controls can be
# steered by a symlink planted there. So on a janitor every block rotates as
# JANITOR_USER (su) and creates the new files for that user.
#
# install.sh --janitor writes it after it installs the file. The package
# ships the host form as a template (/usr/share/pbo/logrotate), not as a
# conffile: a maintainer script must not change a conffile (Debian Policy
# 10.7.3), and dpkg would count the janitor form as an admin's change and stop
# a later upgrade at its conffile prompt (with no terminal, the configure
# fails). So the file in /etc is pbo's own: `pbo _post-install` (the
# postinst) writes the template there when there is no file yet
# (_logrotate_install_default; an existing file, the admin's or one an older
# package left, stays as it is), and `pbo doctor --fix` as root (its root pass
# before it drops to JANITOR_USER, lib/perms.sh; the postinst runs it too)
# rewrites it into the janitor form on a janitor.
#
# Self-contained (coreutils and sed): install.sh sources it from the source tree.

# _logrotate_user_ok <user>: a name that can go into the file as it is
# (POSIX user names; no space, quote or sed metacharacter).
_logrotate_user_ok() { [[ "$1" =~ ^[A-Za-z_][A-Za-z0-9_.-]*$ && "$1" != root ]]; }

# _logrotate_for_user <user> < config > config: the config with every block
# rotated as <user> (`su <user> <user>` first in the block) and every
# `create MODE [OWNER [GROUP]]` naming <user> as owner and group. Idempotent:
# a second pass changes nothing, an `su` line already there is replaced, so a
# changed JANITOR_USER is followed. The rest (the admin's own rotate counts,
# say) stays as it is.
_logrotate_for_user() {
    local u="$1"
    sed -E -e '/^[[:space:]]*su([[:space:]]|$)/d' \
        -e "s/^([[:space:]]*create[[:space:]]+[0-7]{3,4})([[:space:]]+[^[:space:]]+){0,2}[[:space:]]*\$/\\1 $u $u/" \
        -e "/\\{[[:space:]]*\$/a\\    su $u $u"
}

# _logrotate_janitor_fix <file> <user> [--check] → prints "changed",
# "unchanged" or "missing" (no file: nothing to rotate); returns 1 when it
# could not write the file. --check: the same answer ("changed": it would
# change), nothing written. The new file replaces the old one atomically,
# 0644 like the shipped one.
_logrotate_janitor_fix() {
    local f="$1" u="$2" check="${3:-}" tmp
    [[ -f "$f" ]] || { printf missing; return 0; }
    _logrotate_user_ok "$u" || return 1
    if _logrotate_for_user "$u" < "$f" | cmp -s - "$f"; then printf unchanged; return 0; fi
    [[ "$check" == --check ]] && { printf changed; return 0; }
    tmp="$(mktemp "${f%/*}/.pbo-logrotate.XXXXXX")" || return 1
    if _logrotate_for_user "$u" < "$f" > "$tmp" && chmod 0644 "$tmp" && mv -f -- "$tmp" "$f"; then
        printf changed; return 0
    fi
    rm -f -- "$tmp"; return 1
}

# _logrotate_install_default <template> <file> [--check] → prints "created"
# (with --check: it would be), "kept" (a file is there already: the admin's,
# pbo's janitor form, or the conffile an older package left; it is never
# replaced, so an admin's edit survives every upgrade) or "no-template";
# returns 1 when it could not write the file or there is no template. The
# file is linked into place (ln fails when one appeared meanwhile), 0644 like
# the shipped template. The directory is made when logrotate is not
# installed yet, as the package's own /etc/logrotate.d entry used to be.
_logrotate_install_default() {
    local t="$1" f="$2" check="${3:-}" tmp
    if [[ -e "$f" || -L "$f" ]]; then printf kept; return 0; fi
    [[ -f "$t" ]] || { printf no-template; return 1; }
    [[ "$check" == --check ]] && { printf created; return 0; }
    install -d -m 0755 -- "${f%/*}" || return 1
    tmp="$(mktemp "${f%/*}/.pbo-logrotate.XXXXXX")" || return 1
    if cat -- "$t" > "$tmp" && chmod 0644 "$tmp" && ln -- "$tmp" "$f"; then
        rm -f -- "$tmp"; printf created; return 0
    fi
    rm -f -- "$tmp"
    [[ -e "$f" ]] && { printf kept; return 0; }
    return 1
}

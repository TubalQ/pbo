# shellcheck shell=bash
# lib/key.sh: `pbo key export`, the disaster-recovery export: what a new host
# needs to open this host's repos once this one is gone, as far as pbo's
# config and the files it names hold it (credentials that only a default
# location of another program holds are named in a note, not exported).
#
#   pbo key export --to FILE|- [--force] [--no-ssh-key | --ssh-key FILE]
#
# The export is text: comment lines (#), KEY=value lines, and delimited blocks.
#  - KEY=value: the value is the rest of the line after the first '=', as it
#    is (no quoting: copy a value, never source the file). RESTIC_OFFSITE_REPO
#    and RESTIC_CACHE_REPO (each when in use), RESTIC_SFTP_COMMAND,
#    RESTIC_REST_USERNAME and RESTIC_REST_PASSWORD (the rest-server login),
#    RESTIC_CACERT (its path: the certificate stays on the server), and
#    RESTIC_PASSWORD, the DR key. That is the format the menu's export had
#    before 0.7: the setup wizard's DR key step, also pbo 0.6's, takes the
#    first RESTIC_PASSWORD= line of a file, so that line comes before every
#    block.
#  - blocks, for an SFTP target: the SSH private key the login uses (unless
#    --no-ssh-key), the server's known_hosts entries (no secret: they stay
#    with --no-ssh-key) and the ssh config file the command names (-F). What
#    ssh uses is asked from ssh itself: `ssh -G` with the command's options up
#    to its destination, or with restic's own `[-l user] [-p port] host` when
#    there is no command (it prints the settings and connects nowhere): the
#    host, port and HostKeyAlias, the IdentityFile and UserKnownHostsFile
#    lines, a ~ in them being the passwd home of the user pbo runs as, as ssh
#    resolves it (never HOME, which sudo -E keeps). Without ssh, or when -G
#    fails, the command's own -p, -i and UserKnownHostsFile. The key:
#    --ssh-key FILE (that file only), else what the command (-i) or ssh's
#    config names, else ssh's default keys that exist, without this Proxmox
#    node's own id_rsa (pve-cluster makes it and authorizes it for root on
#    every node of the cluster: its public half is in pmxcfs' authorized_keys).
#    One default key left is exported as one that may be the login; several
#    stop the export (78, nothing written): pbo does not guess which one logs
#    in, the command (-i, as `pbo init` writes it) or --ssh-key names it. A
#    command that does not run ssh, or one with quotes or a backslash (restic
#    splits it as a shell does, pbo's reader by blanks, so a quoted password
#    would come out as a host or a port), is not read: a note says so. Where
#    ssh's own config makes the connection (a Host alias, its port, key or
#    known_hosts file) a note says the new host needs that Host block.
#  - blocks, for any backend: RESTIC_ENV_FILE's lines (the credentials of s3,
#    b2, ... that restic reads from its environment), comments left out, and
#    the files it names for credentials (GOOGLE_APPLICATION_CREDENTIALS,
#    RCLONE_CONFIG, AWS_SHARED_CREDENTIALS_FILE, AWS_CONFIG_FILE). rclone's
#    default config, ~/.aws/credentials and Google's default credentials are
#    not exported: a note names them when a repo may need them.
#    The block format:
#        # BEGIN pbo-<kind> <path> (<what to do with it>)
#        <the lines>
#        # END pbo-<kind> <path>
#    <kind> is ssh-key, known-hosts, ssh-config, restic-env or credentials;
#    <path> is where the file belongs on the new host (the config and the
#    command name it there). No line inside a block starts with "# ".
#
# --to FILE: written atomically with mode 0600 through the one atomic writer
# (_atomic_write, lib/common.sh: a temp file next to it, flushed, renamed over
# it), never through
# a symlink (the file, or the directory --to names), an existing file only
# with --force, and only in a directory whose real path, and every directory
# above it, belongs to root (or the user pbo runs as) and is not writable by
# group or others (a sticky one above it, such as /tmp, is): another user on
# that path could swap the directory or the file between the check and the
# write. --to -: stdout (the menu's "show"); refused with --json, whose stdout
# is the one JSON object.
# Every check runs before anything is written; a failed write leaves no file
# (no partial export, no temp file). On stderr: what the export holds and the
# reminder to store it off this host and delete it here. --json: one object
# with the path and that list. The secrets go into the export only: never
# into the arguments of a program pbo starts (the files are read by the
# shell itself), a log or audit line (the target and the list of contents),
# the JSON object or a message.
#
# A janitor has no export (lib/appendonly.sh _role_check refuses `key`): its
# repo is the server's own directory and its DR key the hosts' key, so what a
# recovery needs (the repo as the hosts reach it, their login, the SSH key)
# is in the export of a Proxmox host.

readonly KX_USAGE='key export --to FILE|- [--force] [--no-ssh-key | --ssh-key FILE]'
# the files of a RESTIC_ENV_FILE variable that hold a backend's credentials
readonly KX_CRED_VARS='GOOGLE_APPLICATION_CREDENTIALS RCLONE_CONFIG AWS_SHARED_CREDENTIALS_FILE AWS_CONFIG_FILE'

# _key_read FILE → _KR: FILE's content, read by the shell (no program sees
# it); 1 when FILE is no readable regular file. A NUL byte ends it.
_key_read() {
    _KR=''
    [[ -f "$1" && -r "$1" ]] || return 1
    { IFS= read -r -d '' _KR < "$1"; } 2>/dev/null || true
    return 0
}

# _key_item ID DETAIL: one entry of what the export holds (KX_ITEMS). DETAIL
# names a file or a masked repo, never a secret.
_key_item() { KX_ITEMS+=("$1"$'\x1f'"$2"); }

# _key_block KIND PATH WHAT TEXT: a delimited block (KX_BLOCKS)
_key_block() {
    local t="$4"
    [[ "$t" == *$'\n' ]] || t+=$'\n'
    KX_BLOCKS+="# BEGIN pbo-$1 $2 ($3)"$'\n'"$t# END pbo-$1 $2"$'\n'
}

# _key_nocomment TEXT → TEXT without its comment lines (# first, blanks
# before it allowed): no line of a block may look like its delimiters
_key_nocomment() {
    local l out=''
    while IFS= read -r l || [[ -n "$l" ]]; do
        [[ "$l" =~ ^[[:space:]]*# ]] && continue
        out+="$l"$'\n'
    done <<<"$1"
    printf '%s' "$out"
}

# _key_ssh_home → the home directory ssh expands ~ to: the passwd entry of the
# user pbo runs as, as ssh reads it; HOME only where there is no entry. A
# preserved HOME (sudo -E, env_keep) must not point the export at another
# user's .ssh, which restic's ssh never reads.
_key_ssh_home() {
    local e
    e="$(getent passwd "$EUID" 2>/dev/null)" || e=''
    e="${e%%$'\n'*}"
    if [[ -n "$e" ]]; then
        e="${e#*:*:*:*:*:}"; e="${e%%:*}"
        [[ -z "$e" ]] || { printf '%s' "$e"; return 0; }
    fi
    printf '%s' "${HOME:-}"
}

# _key_expand PATH HOME → PATH as ssh expands it in IdentityFile and
# UserKnownHostsFile: a leading ~/ and %d as HOME (the passwd home), %u as the
# user, %% as %; 1 for anything else (~user, another token: pbo does not
# guess it) or a ~ without a home
_key_expand() {
    local p="$1" h="${2%/}" out='' c
    # shellcheck disable=SC2088  # a literal ~/ from the config, expanded here
    if [[ "$p" == "~" || "$p" == "~/"* ]]; then
        [[ -n "$h" ]] || return 1
        p="$h${p#\~}"
    fi
    [[ "$p" != "~"* ]] || return 1
    while [[ "$p" == *%* ]]; do
        out+="${p%%\%*}"; p="${p#*%}"; c="${p:0:1}"; p="${p:1}"
        case "$c" in
            d) [[ -n "$h" ]] || return 1; out+="$h" ;;
            u) out+="$(id -un 2>/dev/null)" ;;
            %) out+=% ;;
            *) return 1 ;;
        esac
    done
    printf '%s' "$out$p"
}

# _key_target ARG FORCE → KX_PATH: the file --to names, its directory resolved
# once (realpath: every later mktemp, write and rename uses a path without a
# symlink), after the checks (73 and nothing written when one fails). The
# directory itself and every one above it must belong to root or the user pbo
# runs as and must not be writable by group or others; a sticky directory
# above it (/tmp) may be, as no other user can rename what root owns there.
_key_target() {
    local t="$1" force="$2" d rd p st own mode
    [[ "$t" == /* ]] || t="${PWD%/}/$t"
    case "${t##*/}" in ''|.|..) die "$EX_USAGE" "key export --to $1: name a file" ;; esac
    d="${t%/*}"; [[ -n "$d" ]] || d=/
    [[ -d "$d" ]] || die "$EX_CANTCREAT" "key export: the directory $d does not exist (pbo makes none for a secret); nothing was written"
    [[ "$d" == / || ! -L "$d" ]] || die "$EX_CANTCREAT" "key export: $d is a symlink: the export is never written through one (name the directory it points to); nothing was written"
    rd="$(realpath -e -- "$d" 2>/dev/null)" && [[ "$rd" == /* ]] || die "$EX_CANTCREAT" "key export: cannot resolve the directory $d; nothing was written"
    t="${rd%/}/${t##*/}"
    [[ ! -L "$t" ]] || die "$EX_CANTCREAT" "key export: $t is a symlink: the export is never written through one (remove it, or name another file); nothing was written"
    if [[ -e "$t" ]]; then
        [[ -f "$t" ]] || die "$EX_CANTCREAT" "key export: $t exists and is not a regular file; nothing was written"
        (( force )) || die "$EX_CANTCREAT" "key export: $t exists: --force replaces it; nothing was written"
    fi
    p="$rd"
    while true; do
        st="$(stat -c '%u %a' -- "$p" 2>/dev/null)" || die "$EX_CANTCREAT" "key export: cannot stat $p; nothing was written"
        own="${st% *}" mode="${st#* }"
        if [[ "$p" == "$rd" ]]; then
            (( ! (8#$mode & 8#022) )) || die "$EX_CANTCREAT" "key export: $p is writable by group or others (mode $mode): another user could replace the export there; choose a directory only root writes to; nothing was written"
            [[ "$own" == 0 || "$own" == "$EUID" ]] || die "$EX_CANTCREAT" "key export: $p belongs to uid $own: choose a directory of root's; nothing was written"
        else
            if (( (8#$mode & 8#022) && ! (8#$mode & 8#1000) )); then
                die "$EX_CANTCREAT" "key export: $p, above $rd, is writable by group or others (mode $mode) and not sticky: another user could swap the directory below it; choose a directory on a path only root writes to; nothing was written"
            fi
            [[ "$own" == 0 || "$own" == "$EUID" ]] || die "$EX_CANTCREAT" "key export: $p, above $rd, belongs to uid $own, who could swap the directory below it; choose a directory on a path of root's; nothing was written"
        fi
        [[ "$p" != / ]] || break
        p="${p%/*}"; [[ -n "$p" ]] || p=/
    done
    KX_PATH="$t"
}

# _key_ssh_g ARG... → _KG: what `ssh -G ARG...` prints (hostname, port, user,
# hostkeyalias, userknownhostsfile; the identityfile lines one per line); 1
# when ssh is missing or -G fails. -G prints the settings ssh would use and
# connects nowhere; its arguments are the command's own words, which restic
# gives ssh on every run anyway (a Match exec of the user's ssh config runs,
# as it does then).
_key_ssh_g() {
    local out l k v
    declare -gA _KG=()
    command -v ssh >/dev/null 2>&1 || return 1
    out="$(ssh -G "$@" </dev/null 2>/dev/null)" || return 1
    while IFS= read -r l; do
        k="${l%% *}"; v=''; [[ "$l" != *" "* ]] || v="${l#* }"
        case "$k" in
            identityfile) _KG[identityfile]+="$v"$'\n' ;;
            hostname|port|user|hostkeyalias|userknownhostsfile) _KG[$k]="$v" ;;
        esac
    done <<<"$out"
    [[ -n "${_KG[hostname]:-}" && -n "${_KG[port]:-}" ]]
}

# _key_pve_node_key KEY: KEY (id_rsa in the ssh home) is this Proxmox node's
# own key: pve-cluster makes it and puts its public half into pmxcfs'
# priv/authorized_keys, which root's authorized_keys links to on every node
# (root login on all of them). The public half there says so; without a file
# to compare (no .pub, the file unreadable), a node with pmxcfs counts as one.
_key_pve_node_key() {
    local cfs="${PBO_PVE_CFS_DIR:-/etc/pve}" ak kt pub rest l=''
    ak="${cfs%/}/priv/authorized_keys"
    if [[ -f "$ak" && -r "$ak" && -f "$1.pub" && -r "$1.pub" ]]; then
        IFS= read -r l < "$1.pub" || [[ -n "$l" ]] || return 1
        read -r kt pub rest <<<"$l"
        [[ -n "$kt" ]] || return 1
        [[ -n "$pub" ]] || return 1
        while IFS= read -r l || [[ -n "$l" ]]; do [[ "$l" != *" $pub"* ]] || return 0; done < "$ak"
        return 1
    fi
    [[ -d "$cfs" ]]
}

# _key_kh_lines HOSTKEY FILE → the entries of FILE for HOSTKEY (ssh-keygen -F,
# which finds hashed ones too), comment lines left out
_key_kh_lines() {
    local l
    while IFS= read -r l; do
        [[ -n "$l" && "$l" != '#'* ]] && printf '%s\n' "$l"
    done < <(ssh-keygen -F "$1" -f "$2" 2>/dev/null)
    return 0
}

# _key_put_keys NOSSHKEY HOW FILE...: the key blocks (HOW: named, the key the
# command, ssh's config or --ssh-key names; default, one of ssh's default
# keys, which may be the login), or with --no-ssh-key the note that names them
_key_put_keys() {
    local nokey="$1" how="$2" f what item
    shift 2
    if (( nokey )); then
        KX_NOTES+=("no SSH private key in it (--no-ssh-key): keep ${*:-the SSH key} safe yourself, a new host logs in to the SFTP server with it")
        return 0
    fi
    for f; do
        _key_read "$f" || die "$EX_CONFIG" "key export: the SSH key $f that the SFTP target is reached with is missing or unreadable; nothing was written ('--no-ssh-key' exports without it)"
        [[ -n "$_KR" ]] || die "$EX_CONFIG" "key export: the SSH key $f is empty; nothing was written ('--no-ssh-key' exports without it)"
        what="save it there, mode 0600: the SFTP login" item="the SSH private key $f"
        if [[ "$how" == default ]]; then
            what="save it there, mode 0600: one of ssh's default keys, it may be the SFTP login"
            item+=" (one of ssh's default keys: it may be the SFTP login)"
        fi
        _key_block ssh-key "$f" "$what" "$_KR"
        _KR=''
        _key_item ssh-key "$item"
    done
}

# _key_sftp NOSSHKEY KEYFILE: the SSH side of an sftp offsite repo: the key
# blocks, the known_hosts blocks and the -F file, with their entries and
# notes. KEYFILE: --ssh-key's file (the only key then). Reads only.
_key_sftp() {
    local nokey="$1" ksel="$2" cmd="${RESTIC_SFTP_COMMAND:-}" sh prog='' src='' w i n dest='' refok=0 cfgkeys=0
    local host port sport hk alias f e found got=0 nf=0 kf='' kfin=0 knote='' kc=named nowhy=''
    local -a t=() g=() named=() req=() cand=() pick=() nodek=() khs=() gl=() rl=() rkh=() cfg=() missing=()
    sh="$(_key_ssh_home)"; sh="${sh%/}"
    if [[ -n "$cmd" ]]; then
        read -r -a t <<<"$cmd"
        prog="${t[0]:-}"
        if [[ "${prog##*/}" != ssh ]]; then src="RESTIC_SFTP_COMMAND runs ${prog##*/}, not ssh"
        elif [[ "$cmd" == *[\"\'\\]* ]]; then src="RESTIC_SFTP_COMMAND has quoted words, which pbo does not split as restic does"; fi
    fi
    if [[ -n "$src" ]]; then
        KX_NOTES+=("$src: the SSH key and the server's host keys it uses are not looked for; copy them yourself$( [[ -z "$ksel" ]] || printf ' (the key --ssh-key names is in it)')")
        [[ -z "$ksel" ]] || _key_put_keys "$nokey" named "$ksel"
        return 0
    fi
    _setup_sftp_parse "$RESTIC_OFFSITE_REPO" "$cmd"
    sport="${_SP_PORT:-22}"
    # what the command names itself: its -i is the login (missing: 78)
    if [[ -n "$_SP_KEY" ]]; then
        f="$(_key_expand "$_SP_KEY" "$sh")" || f="$_SP_KEY"
        named+=("$f"); req+=(1)
    fi
    # ssh -G: the command's words up to its destination and the options after
    # it (OpenSSH reads both), not -s, the remote command or -E (a log file -G
    # would open); without a command restic's own: [-l user] [-p port] host
    if [[ -n "$cmd" ]]; then
        n="${#t[@]}"; i=1
        while (( i < n )); do
            w="${t[i]}"
            if [[ "$w" != -* ]]; then
                [[ -z "$dest" ]] || break
                dest="$w"; g+=("$w"); i=$((i+1)); continue
            fi
            case "$w" in
                -s|-G|-V|-E?*) ;;
                -E) i=$((i+2)); continue ;;
                -[BbcDeFIiJLlmOopQRSWw]) g+=("$w" "${t[i+1]-}"); i=$((i+2)); continue ;;
                *) g+=("$w") ;;
            esac
            i=$((i+1))
        done
    elif [[ -n "$_SP_HOST" ]]; then
        [[ -z "$_SP_USER" ]] || g+=(-l "$_SP_USER")
        [[ -z "$_SP_PORT" ]] || g+=(-p "$_SP_PORT")
        g+=("$_SP_HOST")
    fi
    host="$_SP_HOST" port="$sport" alias=''
    if [[ -n "$_SP_HOST" ]] && (( ${#g[@]} )) && _key_ssh_g "${g[@]}"; then
        host="${_KG[hostname]}" port="${_KG[port]}" alias="${_KG[hostkeyalias]:-}"
        [[ "$alias" != none ]] || alias=''
        [[ "$host" != \[*\] ]] || { host="${host#[}"; host="${host%]}"; }
        mapfile -t gl < <(printf '%s' "${_KG[identityfile]:-}")
        read -r -a khs <<<"${_KG[userknownhostsfile]:-}"
        # ssh's built-in defaults (no config file read): a configured
        # IdentityFile or UserKnownHostsFile is one that differs from them
        if _key_ssh_g -F /dev/null pbo-defaults.invalid; then
            refok=1
            mapfile -t rl < <(printf '%s' "${_KG[identityfile]:-}")
            read -r -a rkh <<<"${_KG[userknownhostsfile]:-}"
        fi
        if (( refok )) && [[ "$(printf '%s\n' "${gl[@]+"${gl[@]}"}")" != "$(printf '%s\n' "${rl[@]+"${rl[@]}"}")" ]]; then
            # the command's -i, ssh's config or both name the key(s): ssh
            # tries those and none of its defaults
            cfgkeys=1
            for e in "${gl[@]+"${gl[@]}"}"; do
                f="$(_key_expand "$e" "$sh")" || { KX_NOTES+=("ssh's IdentityFile $e has a part pbo does not expand: not looked for; copy that key yourself"); continue; }
                [[ " ${named[*]-} " == *" $f "* ]] && continue
                named+=("$f"); req+=(0)
                [[ -n "$_SP_KEY" ]] || cfg+=("IdentityFile $f")
            done
        fi
        [[ "${host,,}" == "${_SP_HOST,,}" ]] || cfg+=("HostName $host")
        [[ "$port" == "$sport" ]] || cfg+=("Port $port")
        [[ -z "$alias" ]] || cfg+=("HostKeyAlias $alias")
        if (( refok )) && [[ -z "$_SP_KH" && "${khs[*]-}" != "${rkh[*]-}" ]]; then cfg+=("UserKnownHostsFile ${khs[*]-}"); fi
    else
        # no ssh, or -G failed: what the command says, else ssh's defaults
        if [[ -n "$_SP_KH" ]]; then
            f="$(_key_expand "$_SP_KH" "$sh")" || f="$_SP_KH"
            khs=("$f")
        elif [[ -n "$sh" ]]; then
            khs=("$sh/.ssh/known_hosts" "$sh/.ssh/known_hosts2")
        fi
    fi

    # the key: --ssh-key's, else the one(s) named, else ssh's default keys
    if [[ -n "$ksel" ]]; then
        pick=("$ksel")
        if [[ " ${named[*]-} " != *" $ksel "* ]]; then
            if (( ${#named[@]} )); then
                KX_NOTES+=("--ssh-key $ksel: RESTIC_SFTP_COMMAND or ssh's config names ${named[*]} as the login, not this key")
            elif [[ "$ksel" != "$sh/.ssh/id_"* ]]; then
                KX_NOTES+=("--ssh-key $ksel: RESTIC_SFTP_COMMAND names no key (-i) and this is none of ssh's default keys: on the new host name it with -i in RESTIC_SFTP_COMMAND, or ssh does not use it")
            fi
        fi
    elif (( ${#named[@]} )); then
        for i in "${!named[@]}"; do
            f="${named[i]}"
            if [[ -f "$f" || "${req[i]}" == 1 ]]; then pick+=("$f"); else missing+=("$f"); fi
        done
        (( ${#missing[@]} == 0 )) || KX_NOTES+=("ssh's config names the key(s) ${missing[*]}, which do not exist here: not in it")
        nowhy="no SSH private key in it: ssh's config names none that exists here"
    elif (( cfgkeys )); then
        nowhy="no SSH private key in it: none of the keys ssh's config names could be looked for (above)"
    else
        # ssh's default keys: this OpenSSH's list (-G), else the usual one
        kc=default
        # shellcheck disable=SC2088  # ssh's own spelling, expanded by _key_expand
        (( refok )) || rl=('~/.ssh/id_rsa' '~/.ssh/id_ecdsa' '~/.ssh/id_ecdsa_sk' '~/.ssh/id_ed25519' '~/.ssh/id_ed25519_sk')
        for e in "${rl[@]+"${rl[@]}"}"; do
            f="$(_key_expand "$e" "$sh")" || continue
            [[ -f "$f" ]] || continue
            if [[ "${f##*/}" == id_rsa ]] && _key_pve_node_key "$f"; then nodek+=("$f"); else cand+=("$f"); fi
        done
        for f in "${nodek[@]+"${nodek[@]}"}"; do
            KX_NOTES+=("$f is this Proxmox node's cluster key (root login on the nodes of the cluster): not in it; if the SFTP server logs in with it, name it with -i in RESTIC_SFTP_COMMAND, or 'pbo key export --ssh-key $f' (or --no-ssh-key, and copy it yourself)")
        done
        if (( ${#cand[@]} > 1 )); then
            (( nokey )) || die "$EX_CONFIG" "key export: RESTIC_SFTP_COMMAND names no key (-i) and ssh's default keys ${cand[*]} exist here: pbo does not guess which one logs in to the SFTP server. Name it with -i in RESTIC_SFTP_COMMAND ('pbo init' writes it), or export that one with --ssh-key FILE (or --no-ssh-key); nothing was written"
            knote="ssh's default keys ${cand[*]} (the command names none: put -i <key> in RESTIC_SFTP_COMMAND)"
        fi
        pick=("${cand[@]+"${cand[@]}"}")
        nowhy="no SSH private key in it: RESTIC_SFTP_COMMAND names none (-i), nor does ssh's config, and none of ssh's default keys exists in ${sh:-(no home directory)}/.ssh$( (( ${#nodek[@]} == 0 )) || printf ' but the cluster key')"
    fi
    if [[ -n "$knote" ]]; then _key_put_keys 1 "$kc" "$knote"
    elif (( ${#pick[@]} || nokey )); then _key_put_keys "$nokey" "$kc" "${pick[@]+"${pick[@]}"}"
    else KX_NOTES+=("$nowhy"); fi

    # the ssh config file the command names (-F): the new host needs it there
    for i in "${!g[@]}"; do
        case "${g[i]}" in -F) kf="${g[i+1]-}" ;; -F?*) kf="${g[i]#-F}" ;; esac
    done
    if [[ -n "$kf" ]]; then
        f="$(_key_expand "$kf" "$sh")" || f="$kf"
        if _key_read "$f"; then
            _key_block ssh-config "$f" "save it there: the ssh config RESTIC_SFTP_COMMAND names (-F), comments left out" "$(_key_nocomment "$_KR")"
            _KR='' kfin=1
            _key_item ssh-config "the ssh config $f that RESTIC_SFTP_COMMAND names (-F)"
        else
            KX_NOTES+=("RESTIC_SFTP_COMMAND names the ssh config $f (-F), which is missing or unreadable: not in it")
        fi
    fi
    # settings that come from ssh's config, not from the command or the repo:
    # a new host has none of them
    if (( ${#cfg[@]} )); then
        if (( kfin )); then
            KX_NOTES+=("ssh's config gives the SFTP host ${_SP_HOST}: $(_integ_join ', ' "${cfg[@]}") (from the -F file, which is in it)")
        else
            KX_NOTES+=("ssh's config (${sh:-~}/.ssh/config or /etc/ssh/ssh_config) gives the SFTP host ${_SP_HOST}: $(_integ_join ', ' "${cfg[@]}"); a new host needs the same Host block, or these settings as options of RESTIC_SFTP_COMMAND")
        fi
    fi

    # the server's host keys: what ssh looks up for it (HostKeyAlias, else the
    # host, [host]:port off port 22). Only a plain host name or address and a
    # port number: anything else is no value pbo puts in an argument or a note.
    [[ -n "$host" ]] || return 0
    if ! [[ "$host" =~ ^[A-Za-z0-9._:-]+$ && "$port" =~ ^[0-9]{1,5}$ && "${alias:-x}" =~ ^[A-Za-z0-9._:-]+$ ]] \
       || (( 10#$port < 1 || 10#$port > 65535 )); then
        KX_NOTES+=("the SFTP server's host name or port is not one pbo can read: its known_hosts entries are not looked for; copy them yourself")
        return 0
    fi
    hk="$host"; [[ "$port" == 22 ]] || hk="[$host]:$port"
    [[ -z "$alias" ]] || hk="$alias"
    if (( ${#khs[@]} == 0 )); then
        KX_NOTES+=("no known_hosts entry for $hk: the command pins no file and there is no home directory (a new host pins the server's key again: ssh-keyscan)")
        return 0
    fi
    if ! command -v ssh-keygen >/dev/null 2>&1; then
        KX_NOTES+=("the known_hosts entries for $hk are not in it: ssh-keygen is not installed")
        return 0
    fi
    for f in "${khs[@]}"; do
        [[ -f "$f" ]] || continue
        nf=$((nf+1))
        found="$(_key_kh_lines "$hk" "$f")"
        [[ -n "$found" ]] || continue
        n=0; while IFS= read -r e; do n=$((n+1)); done <<<"$found"
        _key_block known-hosts "$f" "add these lines to it: the server's host keys for $hk" "$found"
        _key_item known-hosts "$n known_hosts entr$( (( n == 1 )) && echo y || echo ies) for $hk (from $f)"
        got=1
    done
    (( ! got )) || return 0
    if (( nf == 0 )); then
        KX_NOTES+=("no known_hosts entry for $hk: ${khs[*]} $( (( ${#khs[@]} == 1 )) && echo "does" || echo "do") not exist (a new host pins the server's key again: ssh-keyscan)")
    else
        KX_NOTES+=("no known_hosts entry for $hk in ${khs[*]} (a new host pins the server's key again: ssh-keyscan)")
    fi
    return 0
}

# _key_creds: the files RESTIC_ENV_FILE names for a backend's credentials
# (KX_CRED, VAR<TAB>path lines, set by _key_build) as blocks, and notes for the
# credentials only a default location holds
_key_creds() {
    local v p sh repos='' have=" $KX_ENV_NAMES "
    while IFS=$'\t' read -r v p; do
        [[ -n "$v" ]] || continue
        if [[ "$p" != /* ]]; then
            KX_NOTES+=("$v in RESTIC_ENV_FILE names $p, no absolute path: not in it; a new host needs that file too")
        elif _key_read "$p" && [[ -n "$_KR" ]]; then
            _key_block credentials "$p" "save it there, mode 0600: $v in RESTIC_ENV_FILE names it" "$(_key_nocomment "$_KR")"
            _KR=''
            _key_item credentials "the credentials file $p ($v in RESTIC_ENV_FILE)"
        else
            _KR=''
            KX_NOTES+=("$v in RESTIC_ENV_FILE names $p, which is missing, empty or unreadable: not in it; a new host needs that file too")
        fi
    done <<<"$KX_CRED"
    [[ "${OFFSITE_ENABLED:-true}" != true ]] || repos+=" ${RESTIC_OFFSITE_REPO:-}"
    [[ "${LOCAL_REPO:-true}" != true ]] || repos+=" ${RESTIC_CACHE_REPO:-}"
    # shellcheck disable=SC2088  # a literal ~ in a note: no home directory to name
    sh="$(_key_ssh_home)"; sh="${sh%/}"; [[ -n "$sh" ]] || sh='~'
    if [[ "$repos" == *" rclone:"* && "$have" != *" RCLONE_CONFIG "* ]]; then
        KX_NOTES+=("an rclone: repo: rclone's own config ($sh/.config/rclone/rclone.conf, unless RCLONE_CONFIG says otherwise) holds the remote's login and is not in it; copy it to the new host yourself")
    fi
    if [[ "$repos" == *" s3:"* && ( "$have" != *" AWS_ACCESS_KEY_ID "* || "$have" == *" AWS_PROFILE "* ) \
          && "$have" != *" AWS_SHARED_CREDENTIALS_FILE "* ]]; then
        KX_NOTES+=("an s3: repo and RESTIC_ENV_FILE $( [[ "$have" == *" AWS_PROFILE "* ]] && printf 'names AWS_PROFILE' || printf 'sets no AWS_ACCESS_KEY_ID'): the login may be in $sh/.aws/credentials, which is not in it; copy it to the new host yourself")
    fi
    if [[ "$repos" == *" gs:"* && "$have" != *" GOOGLE_APPLICATION_CREDENTIALS "* && "$have" != *" GOOGLE_ACCESS_TOKEN "* ]]; then
        KX_NOTES+=("a gs: repo and RESTIC_ENV_FILE sets neither GOOGLE_APPLICATION_CREDENTIALS nor GOOGLE_ACCESS_TOKEN: Google's default credentials of this host are not in it; copy them to the new host yourself")
    fi
    return 0
}

# _key_build NOSSHKEY KEYFILE → KX_TEXT (the export), KX_ITEMS, KX_NOTES.
# Every file is read and checked here, before anything is written.
_key_build() {
    local nokey="$1" ksel="${2:-}" pw rp='' names='' l v
    local -a lines=()
    KX_ITEMS=() KX_NOTES=() KX_BLOCKS='' KX_TEXT='' KX_CRED='' KX_ENV_NAMES=''
    # the DR key
    [[ -n "${RESTIC_PASSWORD_FILE:-}" ]] || die "$EX_CONFIG" "key export: RESTIC_PASSWORD_FILE is not set: there is no DR key to export"
    _key_read "$RESTIC_PASSWORD_FILE" || die "$EX_CONFIG" "key export: the DR key $RESTIC_PASSWORD_FILE is missing or unreadable: nothing to export ('pbo init' makes one)"
    pw="$_KR"; _KR=''
    while [[ "$pw" == *$'\n' ]]; do pw="${pw%$'\n'}"; done
    [[ -n "$pw" ]] || die "$EX_CONFIG" "key export: the DR key $RESTIC_PASSWORD_FILE is empty"
    [[ "$pw" != *$'\n'* ]] || die "$EX_CONFIG" "key export: the DR key $RESTIC_PASSWORD_FILE has more than one line: the export holds the key on one line (RESTIC_PASSWORD=); nothing was written"
    # the repos
    if [[ "${OFFSITE_ENABLED:-true}" == true && -n "${RESTIC_OFFSITE_REPO:-}" ]]; then
        lines+=("RESTIC_OFFSITE_REPO=$RESTIC_OFFSITE_REPO")
        _key_item offsite-repo "the offsite repo $(_mask_url "$RESTIC_OFFSITE_REPO")"
    fi
    if [[ "${LOCAL_REPO:-true}" == true && -n "${RESTIC_CACHE_REPO:-}" ]]; then
        lines+=("RESTIC_CACHE_REPO=$RESTIC_CACHE_REPO")
        _key_item cache-repo "the cache repo $(_mask_url "$RESTIC_CACHE_REPO")"
    fi
    (( ${#lines[@]} )) || KX_NOTES+=("no repo is configured: the export holds the DR key alone")
    if [[ -n "${RESTIC_SFTP_COMMAND:-}" ]]; then
        lines+=("RESTIC_SFTP_COMMAND=$RESTIC_SFTP_COMMAND")
        _key_item sftp-command "RESTIC_SFTP_COMMAND, the ssh command restic runs for the SFTP target"
    fi
    # the rest-server login (the password from its file, as restic gets it)
    if [[ -n "${RESTIC_REST_USERNAME:-}" ]]; then
        lines+=("RESTIC_REST_USERNAME=$RESTIC_REST_USERNAME")
        if [[ -n "${RESTIC_REST_PASSWORD_FILE:-}" ]]; then
            _key_read "$RESTIC_REST_PASSWORD_FILE" \
                || die "$EX_CONFIG" "key export: the rest-server password file $RESTIC_REST_PASSWORD_FILE is missing or unreadable; nothing was written"
            rp="${_KR//$'\n'/}"; _KR=''
            lines+=("RESTIC_REST_PASSWORD=$rp")
            rp=''
            _key_item rest-login "the rest-server login: user $RESTIC_REST_USERNAME and its password (from $RESTIC_REST_PASSWORD_FILE)"
        else
            _key_item rest-login "the rest-server user $RESTIC_REST_USERNAME (no RESTIC_REST_PASSWORD_FILE is set)"
        fi
    fi
    if [[ -n "${RESTIC_CACERT:-}" ]]; then
        lines+=("RESTIC_CACERT=$RESTIC_CACERT")
        _key_item cacert "RESTIC_CACERT $RESTIC_CACERT (the path only: copy the certificate from the server)"
    fi
    lines+=("RESTIC_PASSWORD=$pw")
    pw=''
    _key_item dr-key "RESTIC_PASSWORD, the DR key (from $RESTIC_PASSWORD_FILE)"
    # the SFTP login: the key and the server's host keys
    if [[ "${OFFSITE_ENABLED:-true}" == true && "${RESTIC_OFFSITE_REPO:-}" == sftp:* ]]; then
        _key_sftp "$nokey" "$ksel"
    elif [[ -n "$ksel" ]]; then
        KX_NOTES+=("--ssh-key $ksel is not in it: the offsite repo is no SFTP target")
    fi
    # RESTIC_ENV_FILE: the backend's credentials (pbo's reader took it at start)
    if [[ -n "${RESTIC_ENV_FILE:-}" && -e "$RESTIC_ENV_FILE" ]]; then
        _key_read "$RESTIC_ENV_FILE" || die "$EX_CONFIG" "key export: RESTIC_ENV_FILE $RESTIC_ENV_FILE is unreadable; nothing was written"
        local env=''
        while IFS= read -r l; do
            [[ "$l" =~ ^[[:space:]]*(#|$) ]] && continue
            env+="$l"$'\n'
        done <<<"$_KR"
        _KR=''
        if [[ -n "$env" ]]; then
            _key_block restic-env "$RESTIC_ENV_FILE" "save it there, mode 0600: RESTIC_ENV_FILE, restic's environment" "$env"
            env=''
            _restic_env_read >/dev/null 2>&1 || true
            names="${RENV_KEYS[*]-}"
            # the variables that name a file of credentials: paths, no secret
            for v in $KX_CRED_VARS; do
                [[ -z "${_RENV_VAL[$v]:-}" ]] || KX_CRED+="$v"$'\t'"${_RENV_VAL[$v]}"$'\n'
            done
            _RENV_VAL=()
            KX_ENV_NAMES="$names"
            _key_item restic-env "RESTIC_ENV_FILE $RESTIC_ENV_FILE: ${names:-its variables}"
        fi
    fi
    _key_creds
    KX_TEXT="# pbo DR export of node $(_local_node) (pbo ${VERSION:-}, $(date --iso-8601=seconds)). SECRET: whoever holds it can read every backup.
# Store it off this host (a password manager, offline media), then delete it here.
# KEY=value lines: the value is the rest of the line as it is (copy it; do not source this file).
# A new host: install pbo, give 'pbo init' this file at the DR key step, and put each
# block below where its BEGIN line says. Without pbo: RUNBOOK.md, \"Recovery without the tool\".
$(printf '%s\n' "${lines[@]}")
${KX_BLOCKS}"
    lines=()
}

# _key_report WROTE: what the export holds and the reminder, on stderr; the
# JSON object with --json (the path and that list, never a secret).
_key_report() {
    local wrote="$1" r it='' nt='' where
    if [[ "${DRY_RUN:-0}" == 1 ]]; then
        where="dry run, nothing shown or written: it would $( [[ "$KX_PATH" == - ]] && echo "print it to stdout" || echo "write $KX_PATH (mode 0600)")"
    elif [[ "$KX_PATH" == - ]]; then where="printed to stdout (nothing was written on this host)"
    else where="wrote $KX_PATH (mode 0600)"; fi
    {
        printf 'pbo key export: %s. It holds:\n' "$where"
        for r in "${KX_ITEMS[@]}"; do printf '  - %s\n' "${r#*$'\x1f'}"; done
        for r in "${KX_NOTES[@]+"${KX_NOTES[@]}"}"; do printf '  note: %s\n' "$r"; done
        if [[ "$KX_PATH" == - ]]; then
            printf 'Store it off this host (a password manager, offline media).\n'
        else
            printf 'Store it off this host (a password manager, offline media) and delete it here: shred -u %s\n' "$KX_PATH"
        fi
    } >&2
    [[ "${JSON_OUTPUT:-0}" == 1 ]] || return 0
    for r in "${KX_ITEMS[@]}"; do it+="$r"$'\x1e'; done
    for r in "${KX_NOTES[@]+"${KX_NOTES[@]}"}"; do nt+="$r"$'\x1e'; done
    json_emit "$(jq -cn --arg p "$KX_PATH" --argjson w "$wrote" --arg it "$it" --arg nt "$nt" --argjson k "$KX_SSHKEY" '
        def recs: split("\u001e") | map(select(length > 0));
        {status:"ok", ok:true, path:$p, written:$w, mode:"0600", ssh_key:$k,
         contents:[$it | recs[] | split("\u001f") | {item:.[0], detail:.[1]}], notes:($nt | recs)}')"
}

# pbo key export --to FILE|- [--force] [--no-ssh-key | --ssh-key FILE]
_key_export_cmd() {
    local to='' force=0 nokey=0 ksel='' ids='' r
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --to) [[ $# -ge 2 && -n "$2" ]] || die "$EX_USAGE" "key export --to FILE|- (a file, or - for stdout)"; to="$2"; shift 2 ;;
            --to=*) to="${1#--to=}"; shift ;;
            --force) force=1; shift ;;
            --no-ssh-key) nokey=1; shift ;;
            --ssh-key) [[ $# -ge 2 && -n "$2" ]] || die "$EX_USAGE" "key export --ssh-key FILE (the SSH private key to export)"; ksel="$2"; shift 2 ;;
            --ssh-key=*) ksel="${1#--ssh-key=}"; [[ -n "$ksel" ]] || die "$EX_USAGE" "key export --ssh-key FILE (the SSH private key to export)"; shift ;;
            *) die "$EX_USAGE" "$KX_USAGE (got '$1')" ;;
        esac
    done
    [[ -n "$to" ]] || die "$EX_USAGE" "$KX_USAGE: where to put it (- for stdout)"
    (( ! nokey )) || [[ -z "$ksel" ]] || die "$EX_USAGE" "key export: --no-ssh-key and --ssh-key exclude each other"
    [[ -z "$ksel" || "$ksel" == /* ]] || ksel="${PWD%/}/$ksel"
    if [[ "$to" == - ]]; then
        [[ "${JSON_OUTPUT:-0}" != 1 ]] || die "$EX_USAGE" "key export --to - with --json: stdout carries the one JSON object; write the export to a file (--to FILE)"
        KX_PATH=-
    else
        _key_target "$to" "$force"
    fi
    _key_build "$nokey" "$ksel"
    KX_SSHKEY=false
    for r in "${KX_ITEMS[@]}"; do ids+="${ids:+,}${r%%$'\x1f'*}"; [[ "${r%%$'\x1f'*}" != ssh-key ]] || KX_SSHKEY=true; done
    if [[ "${DRY_RUN:-0}" == 1 ]]; then
        # a dry run shows no secret, not even on stdout
        KX_TEXT=''
        _key_report false
        return 0
    fi
    if [[ "$KX_PATH" == - ]]; then
        printf '%s' "$KX_TEXT"
    elif ! _atomic_write --no-symlink "$KX_PATH" 600 < <(printf '%s' "$KX_TEXT"); then
        KX_TEXT=''
        die "$EX_CANTCREAT" "key export: $KX_PATH could not be written ($_AW_ERR); no export and no temp file were left there"
    fi
    KX_TEXT=''
    # the audit line names the target and what went in, never a value; its
    # copy on the terminal goes to stderr (stdout may be the export)
    audit_log "key export to=$( [[ "$KX_PATH" == - ]] && echo stdout || echo "$KX_PATH") contents=$ids" >&2
    _key_export_stamp
    _key_report true
}

# _key_export_stamp_file → STATE_DIR/key-export.json
_key_export_stamp_file() { printf '%s/key-export.json' "${STATE_DIR%/}"; }

# _key_export_stamp: after an export, record when and where it went and the
# DR key file's mtime then (no part of any secret: a hash of a short
# password could be guessed). doctor warns when there is no record, or when
# the DR key file changed after it (rotate-key installs a new one): the copy
# off the host would then open nothing (lib/restic.sh _doctor_key_export).
# A record that cannot be written is a warning: the export itself is done.
_key_export_stamp() {
    local f mt
    f="$(_key_export_stamp_file)"
    mt="$(stat -c %Y -- "${RESTIC_PASSWORD_FILE:-}" 2>/dev/null || true)"
    local j
    if j="$(jq -cn --arg t "$(date --iso-8601=seconds)" --argjson e "$(date +%s)" \
            --arg to "$( [[ "$KX_PATH" == - ]] && echo stdout || echo "$KX_PATH")" --arg kf "${RESTIC_PASSWORD_FILE:-}" --arg mt "$mt" \
            '{time:$t, epoch:$e, to:$to, key_file:$kf, key_mtime:$mt}' 2>/dev/null)" && _atomic_write "$f" 0600 < <(printf '%s\n' "$j"); then
        return 0
    fi
    log_warn "key export: could not record the export in $f: doctor keeps warning that the DR key was never exported" >&2
    return 0
}

# rdo_key export ...: the `pbo key` dispatcher.
rdo_key() {
    local sub="${1:-}"; shift || true
    case "$sub" in
        export) _key_export_cmd "$@" ;;
        *) die "$EX_USAGE" "$KX_USAGE" ;;
    esac
}

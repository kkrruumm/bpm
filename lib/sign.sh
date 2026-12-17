# bpm repo signatures
# so this is a bit overkill, but:
#
# a signed repo will have three things at least,
#   .bpm/manifest           # the b3sum of every file in the repo
#   .bpm/manifest.mldsa     # ML-DSA-87 signature via mldsa-cli
#   .bpm/manifest.p521      # ECDSA P521 via libressl/openssl
#
# the manifest here is:
#   bpm-manifest 1
#   date <unix time it was created>
#   <blake3> <f|x> <path> 
#
# .git and those three files are ignored and no symlinks/special files allowed,
# a repo needs to match its manifest exactly or it gets rejected
#
# trusted pubkeys go in $BPM_KEYDIR as <name>.mldsa.pub AND <name>.p521.pub,
# both of these signatures must exist and must check out or the repo will be
# rejected
#
# a repo gets verified when its pulled and rolled back if it fails, and again
# before anything reads templates out of it, if you mark repos 'untrusted'
# in repos.conf bpm won't be such a hardass about this
#
# the creation date here is important, by default, if there's no new signature/manifest
# for 14 days, bpm considers the keys untrustworthy (on basix this should never happen since its a roller)
key_kdf='-aes-256-cbc -pbkdf2 -iter 1000000 -md sha512'

trust_tools() {
    have openssl || die "openssl not found, it's needed for repository signatures"
    have mldsa-cli || die "mldsa-cli not found, it's needed for repository signatures"
    hash_have || die "no blake3 implementation found (install b3sum or rhash)"
}

# repo_untrusted <dir> - repos.conf says not to check <dir>
#   <name> <url|path> <branch|-> untrusted
repo_untrusted() {
    [ -r "$BPM_REPOCONF" ] || return 1
    awk -v dir="$BPM_REPODIR" -v want="$1" '
        /^[ \t]*(#|$)/ { next }
        (($2 ~ /^\//) ? $2 : dir "/" $1) == want && $4 == "untrusted" { found = 1 }
        END { exit !found }' "$BPM_REPOCONF"
}

# manifest_date <dir> - when the current manifest was created, returns nothing if there isnt one
manifest_date() { sed -n '2s/^date \([0-9][0-9]*\)$/\1/p' "${1}/.bpm/manifest" 2>/dev/null || :; }

# manifest_body <dir> - every file in <dir> as manifest lines
manifest_body() (
    cd "$1" || exit 1
    run_dir
    newline='
'
    odd=$(find . -path ./.git -prune -o \( -name "*$tab*" -o -name "*$newline*" \) -print | head -n1)
    [ -z "$odd" ] || die "${1}: a path contains a tab or a newline: $odd"
    odd=$(find . -path ./.git -prune -o ! -type d ! -type f -print | head -n1)
    [ -z "$odd" ] || die "${1}: symlinks and special files can't be signed: $odd"

    find . -path ./.git -prune -o -type f -print |
        grep -vxF -e ./.bpm/manifest -e ./.bpm/manifest.mldsa -e ./.bpm/manifest.p521 |
        LC_ALL=C sort > "${BPM_RUN}/m.files"
    find . -path ./.git -prune -o -type f -perm -u+x -print > "$BPM_RUN/m.exec"
    [ -s "${BPM_RUN}/m.files" ] || exit 0

    blake3_list < "${BPM_RUN}/m.files" > "${BPM_RUN}/m.sums"
    [ "$(wc -l < "${BPM_RUN}/m.sums")" = "$(wc -l < "${BPM_RUN}/m.files")" ] ||
        die "${1}: hashing the repository failed"

    awk 'FILENAME == ARGV[1] { x[$0]; next }
         FILENAME == ARGV[2] { sum[FNR] = $0; next }
         { print sum[FNR], (($0 in x) ? "x" : "f"), substr($0, 3) }' \
        "${BPM_RUN}/m.exec" "${BPM_RUN}/m.sums" "${BPM_RUN}/m.files"
)

# sig_check <key> <manifest> <p521 sig> <mldsa sig> - both parts of <key> signed it
sig_check() {
    [ -f "${1}.p521.pub" ] && [ -f "${1}.mldsa.pub" ] && [ -f "$3" ] && [ -f "$4" ] &&
    openssl dgst -sha512 -verify "$1.p521.pub" -signature "$3" "$2" > /dev/null 2>&1 &&
    mldsa-cli verify "${1}.mldsa.pub" "$2" "$4" 2> /dev/null
}

# repo_verify <dir> [oldest accepted date] - dies unless <dir> is signed by
# trusted keys, recently enough, and matches the manifest exactly
repo_verify() {
    v_dir=$1 v_man=$1/.bpm/manifest
    [ -f "$v_man" ] || die "$v_dir is not signed (no .bpm/manifest)
    if that's expected, mark it untrusted in $BPM_REPOCONF"
    trust_tools

    # nothing in the manifest is trusted unless *both* sigs are solid
    verified_key=
    for v_key in "$BPM_KEYDIR"/*.p521.pub; do
        v_key=${v_key%.p521.pub}
        sig_check "$v_key" "$v_man" "${v_man}.p521" "${v_man}.mldsa" && { verified_key=${v_key##*/}; break; }
    done
    [ -n "$verified_key" ] || die "${v_dir}: the manifest isn't signed by any key in $BPM_KEYDIR"

    { read -r v_magic v_ver; read -r v_word verified_date; } < "$v_man" || :
    [ "${v_magic:-} ${v_ver:-} ${v_word:-}" = "bpm-manifest 1 date" ] || die "${v_dir}: unknown manifest format"
    case $verified_date in ''|*[!0-9]*) die "${v_dir}: manifest has a bad date" ;; esac

    [ "$verified_date" -ge "${2:-0}" ] || die "$v_dir: the new manifest is older than the one it would replace, refusing it"

    v_age=$(( $(date +%s) - verified_date ))
    [ "$BPM_REPO_MAXAGE" = 0 ] || [ "$v_age" -le $((BPM_REPO_MAXAGE * 86400)) ] ||
        die "${v_dir}: last signed $((v_age / 86400)) days ago, past BPM_REPO_MAXAGE (${BPM_REPO_MAXAGE}), no longer trusted
    wait for a new signature, or raise BPM_REPO_MAXAGE in ${BPM_CONF}"

    run_dir
    manifest_body "$v_dir" > "${BPM_RUN}/v.have" || die "${v_dir}: could not hash the repository"
    tail -n +3 "$v_man" > "${BPM_RUN}/v.want"
    cmp -s "${BPM_RUN}/v.want" "${BPM_RUN}/v.have" || {
        awk 'function path(l) { sub(/^[^ ]* [^ ]* /, "", l); return l }
             FILENAME == ARGV[1] { want[path($0)] = $0; next }
             { p = path($0)
               if (!(p in want)) print "unexpected " p
               else if (want[p] != $0) print "changed " p
               delete want[p] }
             END { for (p in want) print "missing " p }' "${BPM_RUN}/v.want" "${BPM_RUN}/v.have" |
            LC_ALL=C sort > "${BPM_RUN}/v.diff"
        head -n 20 "${BPM_RUN}/v.diff" | while IFS= read -r v_line; do sub "$v_line"; done
        die "${v_dir}: $(wc -l < "$BPM_RUN/v.diff") file(s) don't match the signed manifest"
    }

    unset v_dir v_man v_key v_magic v_ver v_word v_age v_line
}

repos_verify() {
    for repo in $BPM_REPOS; do
        [ -d "$repo" ] || continue
        repo_untrusted "$repo" || repo_verify "$repo"
    done
    unset repo
}

# passwords
# annoying as hell btw
#
# key_pass <prompt> - read off the terminal into key_pw
key_pass() {
    # this uses specifically true instead of : because a failed redirect on a special builtin
    # will exit the shell
    true 2> /dev/null < /dev/tty || die "a key password has to be typed on a terminal"
    key_tty=$(stty -g < /dev/tty)
    trap 'stty "$key_tty" < /dev/tty; interrupted 130' INT
    trap 'stty "$key_tty" < /dev/tty; interrupted 143' TERM
    trap 'stty "$key_tty" < /dev/tty; interrupted 129' HUP
    # disable echo before the prompt so nothing typed early gets echoed
    stty -echo < /dev/tty
    printf '%s: ' "$1" > /dev/tty
    IFS= read -r key_pw < /dev/tty || key_pw=
    stty "$key_tty" < /dev/tty
    printf '\n' > /dev/tty
    trap 'interrupted 130' INT
    trap 'interrupted 143' TERM
    trap 'interrupted 129' HUP
    unset key_tty
}

# the password is snet over a pipe from the printf builtin so it doesn't show in
# arg lists or the env and secrets only exist unencrypted in a pipe
#
# key_open <file> decrypted secret on stdout
# key_seal <file> secret on stdin encrypted into <file>
# shellcheck disable=SC2086
key_open() { printf '%s\n' "$key_pw" | openssl enc -d $key_kdf -pass stdin -in "$1"; }

# fd3 is the password and then stdin is put back to the secret
# shellcheck disable=SC2086
key_seal() {
    exec 4<&0
    printf '%s\n' "$key_pw" | openssl enc -e $key_kdf -pass fd:3 -out "$1" 3<&0 0<&4
}

# bpm sign keygen <prefix>
# bpm sign manifest [dir]
# bpm sign <key> [dir]
# bpm sign check [dir...]
#
# anything that isnt one of the other subcommands is probably a key so
# a key that is named like one needs a path (./check)
cmd_sign() {
    case ${1:-} in
        '') die "usage: bpm sign keygen|manifest|check|<key> (look at 'bpm help')" ;;
        keygen) shift; sign_keygen "$@" ;;
        manifest) shift; sign_manifest "$@" ;;
        check) shift; sign_check "$@" ;;
        *) sign_with "$@" ;;
    esac
}

# do you guys remember when keygens always had really kickass dubstep
sign_keygen() {
    [ $# -eq 1 ] || die "usage: bpm sign keygen <prefix>"
    trust_tools
    for k_file in "${1}.mldsa.key" "${1}.mldsa.pub" "${1}.p521.key" "${1}.p521.pub"; do
        [ ! -e "$k_file" ] || die "${k_file} already exists, refusing to overwrite it"
    done

    key_pass "password for the new keys"
    k_pw=$key_pw
    [ "${#k_pw}" -ge 8 ] || die "the password has to be at least 8 characters"
    key_pass "same password again"
    [ "$key_pw" = "$k_pw" ] || die "the passwords don't match"
    unset k_pw

    msg "generating $1"
    k_umask=$(umask)
    umask 077

    # each secret gets reopened to generate the pub which also kinda proves it was
    # sealed correctly
    { openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:secp521r1 \
          -pkeyopt ec_param_enc:named_curve < /dev/null 2> /dev/null | key_seal "${1}.p521.key" &&
      key_open "${1}.p521.key" 2> /dev/null | openssl pkey -pubout -out "${1}.p521.pub" 2> /dev/null &&
      mldsa-cli keygen < /dev/null | key_seal "${1}.mldsa.key" &&
      key_open "${1}.mldsa.key" 2> /dev/null | mldsa-cli pubkey > "${1}.mldsa.pub"
    } || {
        rm -f "${1}.mldsa.key" "${1}.mldsa.pub" "${1}.p521.key" "${1}.p521.pub"
        die "key generation failed"
    }
    umask "$k_umask"
    unset key_pw k_umask k_file
    chmod 644 "${1}.mldsa.pub" "${1}.p521.pub"

    sub "secret: ${1}.mldsa.key ${1}.p521.key"
    sub "public: ${1}.mldsa.pub ${1}.p521.pub (trusted once copied into ${BPM_KEYDIR})"
}

sign_manifest() {
    m_dir=${1:-.}
    [ -d "$m_dir" ] || die "no such directory: $m_dir"
    hash_have || die "no blake3 implementation found (install b3sum or rhash)"

    # a manifest of anything git doesn't have will never verify on a clone
    [ -e "$m_dir/.git" ] && have git && {
        m_dirty=$(git -C "$m_dir" status --porcelain --ignored --untracked-files=all -- \
            . ':(exclude).bpm/manifest*' 2> /dev/null | head -n 5)
        [ -z "$m_dirty" ] || die "$m_dir has changes git doesn't, commit or remove them first:
$m_dirty"
    }

    { printf 'bpm-manifest 1\ndate %s\n' "$(date +%s)"; manifest_body "$m_dir"; } > "${BPM_RUN}/manifest" ||
        die "could not write a manifest for $m_dir"
    mkdir -p "${m_dir}/.bpm"
    rm -f "${m_dir}/.bpm/manifest.mldsa" "${m_dir}/.bpm/manifest.p521"
    mv -f "${BPM_RUN}/manifest" "${m_dir}/.bpm/manifest"
    msg "wrote ${m_dir}/.bpm/manifest, $(($(wc -l < "${m_dir}/.bpm/manifest") - 2)) file(s)"
    sub "sign it with: bpm sign <key> $m_dir"
    unset m_dir m_dirty
}

sign_with() {
    [ $# -ge 1 ] && [ $# -le 2 ] || die "usage: bpm sign <key> [dir]"
    s_key=$1 s_man=${2:-.}/.bpm/manifest
    [ -f "$s_man" ] || die "no manifest at $s_man, make one with: bpm sign manifest ${2:-.}"
    for s_file in "${s_key}.mldsa.key" "${s_key}.mldsa.pub" "${s_key}.p521.key" "${s_key}.p521.pub"; do
        [ -f "$s_file" ] || die "$s_file not found"
    done
    trust_tools

    key_pass "password for $s_key"
    key_open "${s_key}.p521.key" 2> /dev/null |
        openssl dgst -sha512 -sign /dev/stdin -out "${BPM_RUN}/sig.p521" "$s_man" 2> /dev/null || :
    key_open "${s_key}.mldsa.key" 2> /dev/null | mldsa-cli sign "$s_man" > "${BPM_RUN}/sig.mldsa" 2> /dev/null || :
    unset key_pw

    # a wrong password can decrypt into a perfectly good key, just not this one
    sig_check "$s_key" "$s_man" "${BPM_RUN}/sig.p521" "${BPM_RUN}/sig.mldsa" ||
        die "signing failed, wrong password?"

    mv -f "${BPM_RUN}/sig.p521" "${s_man}.p521"
    mv -f "${BPM_RUN}/sig.mldsa" "${s_man}.mldsa"
    chmod 644 "${s_man}.p521" "${s_man}.mldsa"
    msg "signed $s_man with ${s_key##*/}"
    unset s_key s_man s_file
}

# check [dir...] - with no arguments, every repository that isn't marked untrusted
sign_check() {
    [ $# -gt 0 ] || {
        for repo in $BPM_REPOS; do
            [ -d "$repo" ] || continue
            if repo_untrusted "$repo"; then
                sub "${repo}: untrusted, not checked"
            else
                set -- "$@" "$repo"
            fi
        done
        unset repo
        [ $# -gt 0 ] || { msg "no signed repositories to check"; return 0; }
    }

    for repo; do
        repo_verify "$repo"
        msg "${repo}: ok, signed by $verified_key $(( ($(date +%s) - verified_date) / 86400 )) day(s) ago"
    done
    unset repo
}

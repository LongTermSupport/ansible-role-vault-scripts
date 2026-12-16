#!/usr/bin/env bash
# test-encryptVaultId.bash — every writer must encrypt with the vault id it names, even when the
# caller's environment hands Ansible a second identity.
#
# With two identities visible, `ansible-vault encrypt_string --vault-id <env>@<file>` refuses to
# choose and exits non-zero ("The vault-ids <env>,default are available to encrypt"). That is the
# normal state of a writer run from a playbook under a wrapper exporting ANSIBLE_VAULT_PASSWORD_FILE,
# so each writer here runs with a COMPETING identity supplied by one of the three routes Ansible
# reads (the env var, the identity list, and vault_password_file in ansible.cfg). Every value it
# writes must then carry the intended id in its header, decrypt with the intended password ALONE,
# and NOT decrypt with the competing password — the last is what proves the right id was used.
#
# Hermetic: a throwaway project root under mktemp, pointed at through VAULT_SCRIPTS_PROJECT_DIR.
# Every password is generated inside it; the project's own passwords are reached only through
# the library's reader script, the way a user reaches them.
set -euo pipefail
scriptDir="$(dirname "$(realpath "${BASH_SOURCE[0]}")")"
readonly scriptDir
readonly roleScripts="${scriptDir}/../shellscripts"

for tool in ansible-vault yq openssl ssh-keygen; do
    if ! command -v "$tool" > /dev/null; then
        printf 'FAIL: %s is not installed — this suite cannot run\n' "$tool" >&2
        exit 1
    fi
done

# The suite sets the competing identity itself, per case; one inherited from the caller would
# make the "decrypts with the intended password ALONE" assertions meaningless.
unset ANSIBLE_VAULT_PASSWORD_FILE ANSIBLE_VAULT_IDENTITY_LIST ANSIBLE_CONFIG

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/environment/dev/group_vars/all" "$work/environment/prod/group_vars/all"
printf '[defaults]\n' > "$work/ansible.cfg"
export VAULT_SCRIPTS_PROJECT_DIR="$work"
export noHeader=1

"$roleScripts/generateVaultSecret.bash" dev > /dev/null
"$roleScripts/generateVaultSecret.bash" prod > /dev/null

readonly competing="$work/competing.pass"
openssl rand -hex 32 > "$competing"
chmod 600 "$competing"
readonly competingCfg="$work/competing.ansible.cfg"
printf '[defaults]\nvault_password_file = %s\n' "$competing" > "$competingCfg"

readonly logDir="$work/logs"
mkdir -p "$logDir"

passed=0
failed=0
pass() { passed=$((passed + 1)); printf '  PASS: %s\n' "$1"; }
fail() { failed=$((failed + 1)); printf '  FAIL: %s\n' "$1"; }
check() {
    local label="$1" want="$2" got="$3"
    if [[ "$got" == "$want" ]]; then
        pass "$label"
    else
        fail "$label → $(printf '%q' "$got") (wanted $(printf '%q' "$want"))"
    fi
}

# runWriter <label> <competing-route> <stdin-file> <script> [args...]
# Runs one writer with a competing identity supplied by the named route; records pass/fail on
# its exit code and shows its log on failure.
runWriter() {
    local label="$1" route="$2" stdinFile="$3"
    shift 3
    local log
    log="$logDir/${label}.${route}.log"
    local -a envArgs
    case "$route" in
        password-file) envArgs=("ANSIBLE_VAULT_PASSWORD_FILE=$competing") ;;
        identity-list) envArgs=("ANSIBLE_VAULT_IDENTITY_LIST=competing@$competing") ;;
        ansible-cfg) envArgs=("ANSIBLE_CONFIG=$competingCfg") ;;
        *) printf 'unknown route %s\n' "$route" >&2; exit 1 ;;
    esac
    if env "${envArgs[@]}" "$@" < "$stdinFile" > "$log" 2>&1; then
        pass "$label succeeds with a competing identity ($route)"
    else
        fail "$label exits non-zero with a competing identity ($route); log follows"
        cat "$log"
    fi
}

# decryptsWith <ciphertext> <vault-id label> <password file> — exit status only.
decryptsWith() {
    printf '%s\n' "$1" | ansible-vault decrypt --vault-id "$2@$3" --output=- - \
        > "$logDir/decrypt.out" 2> "$logDir/decrypt.err"
}

# firstLine <text> — the text up to its first newline.
firstLine() {
    awk 'NR == 1' <<< "$1"
}

# assertVaultedWith <label> <file> <envLabel> [intendedPasswordFile]
# Every top-level value in <file> is vaulted, carries the <envLabel> id in its header and is NOT
# decryptable with the competing password. With no password file given, the values must decrypt
# through dumpSecretsInFiles.bash for <envLabel> — the project's own password, via the library's
# reader; with one given, each value must decrypt with that file alone.
assertVaultedWith() {
    local label="$1" file="$2" envLabel="$3" intended="${4:-}"
    local -a keys
    local key value count=0 badHeader=0 badIntended=0 badCompeting=0 dumped wantHeader
    wantHeader="ANSIBLE_VAULT;1.2;AES256;$envLabel"
    if [[ ! -s "$file" ]]; then
        fail "$label: $file was not written"
        return 0
    fi
    readarray -t keys < <(yq eval 'keys | .[]' "$file")
    for key in "${keys[@]}"; do
        value="$(yq eval ".[\"$key\"]" "$file")"
        if [[ "$value" != *ANSIBLE_VAULT* ]]; then
            continue
        fi
        count=$((count + 1))
        if [[ "$(firstLine "$value")" != *"$wantHeader" ]]; then
            badHeader=$((badHeader + 1))
        fi
        if decryptsWith "$value" "$envLabel" "$competing"; then
            badCompeting=$((badCompeting + 1))
        fi
        if [[ -n "$intended" ]] && ! decryptsWith "$value" "$envLabel" "$intended"; then
            badIntended=$((badIntended + 1))
        fi
    done
    check "$label: every top-level value is vaulted" "${#keys[@]}" "$count"
    check "$label: values whose header does not name the '$envLabel' id" "0" "$badHeader"
    check "$label: values the competing password CAN decrypt" "0" "$badCompeting"
    if [[ -n "$intended" ]]; then
        check "$label: values the intended password cannot decrypt" "0" "$badIntended"
        return 0
    fi
    if "$roleScripts/dumpSecretsInFiles.bash" "$envLabel" "$file" > "$logDir/dump.log" 2>&1; then
        dumped="$(awk '/^Param: / { n++ } END { print n + 0 }' "$logDir/dump.log")"
        check "$label: values the '$envLabel' project password decrypts" "$count" "$dumped"
    else
        fail "$label: dumpSecretsInFiles.bash could not decrypt with the '$envLabel' password"
    fi
}

readonly noStdin="$work/empty.stdin"
: > "$noStdin"
readonly secretStdin="$work/secret.stdin"
printf 'piped-secret\n' > "$secretStdin"
readonly dataFile="$work/data.txt"
printf 'some file data\n' > "$dataFile"
readonly vars="$work/environment/dev/group_vars/all"

echo "=== single-value writers, ANSIBLE_VAULT_PASSWORD_FILE competing ==="
out="$vars/vault_single.yml"
runWriter createVaultedString password-file "$noStdin" \
    "$roleScripts/createVaultedString.bash" vault_s1 'value-one' "$out" dev
runWriter createVaultedStringFromStdin password-file "$secretStdin" \
    "$roleScripts/createVaultedStringFromStdin.bash" vault_s2 "$out" dev
runWriter createVaultedPassword password-file "$noStdin" \
    "$roleScripts/createVaultedPassword.bash" vault_s3 "$out" dev
runWriter createVaultedPreSharedKey password-file "$noStdin" \
    "$roleScripts/createVaultedPreSharedKey.bash" vault_s4 "$out" dev
runWriter createVaultedDataFromFile password-file "$noStdin" \
    "$roleScripts/createVaultedDataFromFile.bash" vault_s5 "$dataFile" "$out" dev
runWriter createVaultedWireguardKeyPair password-file "$noStdin" \
    "$roleScripts/createVaultedWireguardKeyPair.bash" vault_s6 "$out" dev
runWriter createVaultedSigningKey password-file "$noStdin" \
    "$roleScripts/createVaultedSigningKey.bash" vault_s7 "$out" dev
assertVaultedWith "single-value writers" "$out" dev
check "single-value writers: values written" "7" "$(yq eval 'keys | length' "$out")"

echo "=== the other two routes to a competing identity ==="
out="$vars/vault_routes.yml"
runWriter createVaultedStringFromStdin identity-list "$secretStdin" \
    "$roleScripts/createVaultedStringFromStdin.bash" vault_r1 "$out" dev
runWriter createVaultedStringFromStdin ansible-cfg "$secretStdin" \
    "$roleScripts/createVaultedStringFromStdin.bash" vault_r2 "$out" dev
assertVaultedWith "identity list and ansible.cfg" "$out" dev
check "identity list and ansible.cfg: values written" "2" "$(yq eval 'keys | length' "$out")"

echo "=== multi-value writers ==="
out="$vars/vault_sshkey.yml"
runWriter createVaultedSshKeyPair password-file "$noStdin" \
    "$roleScripts/createVaultedSshKeyPair.bash" vault_k1 user@example.com "$out" dev
assertVaultedWith createVaultedSshKeyPair "$out" dev

out="$vars/vault_deploykey.yml"
runWriter createVaultedSshDeployKeyPair password-file "$noStdin" \
    "$roleScripts/createVaultedSshDeployKeyPair.bash" vault_k2 user@example.com "$out" dev
assertVaultedWith createVaultedSshDeployKeyPair "$out" dev

out="$vars/vault_mtls.yml"
runWriter createVaultedMutualTlsCerts password-file "$noStdin" \
    "$roleScripts/createVaultedMutualTlsCerts.bash" vault_k3 server.example.com "$out" dev
assertVaultedWith createVaultedMutualTlsCerts "$out" dev

out="$vars/vault_sslclient.yml"
runWriter createVaultedSslClientCertificateAndAuth password-file "$noStdin" \
    "$roleScripts/createVaultedSslClientCertificateAndAuth.bash" vault_k4 \
    '/C=GB/O=Example/CN=example.com' "$out" dev
assertVaultedWith createVaultedSslClientCertificateAndAuth "$out" dev

echo "=== re-encrypting writers ==="
src="$vars/vault_tocopy.yml"
"$roleScripts/createVaultedString.bash" vault_c1 'copied-one' "$src" dev > /dev/null
"$roleScripts/createVaultedString.bash" vault_c2 'copied-two' "$src" dev > /dev/null
runWriter copyVaultFileToEnvironment password-file "$noStdin" \
    "$roleScripts/copyVaultFileToEnvironment.bash" dev prod "$src"
assertVaultedWith copyVaultFileToEnvironment \
    "$work/environment/prod/group_vars/all/vault_tocopy.yml" prod

# rekeyVaultFile takes its key files as arguments, so it is driven with two throwaway keys.
readonly oldKey="$work/old.key" newKey="$work/new.key"
openssl rand -hex 32 > "$oldKey"
openssl rand -hex 32 > "$newKey"
chmod 600 "$oldKey" "$newKey"
rekeySrc="$vars/vault_torekey.yml"
printf -- '---\n' > "$rekeySrc"
printf 'rekeyed-one' | ansible-vault encrypt_string --vault-id "dev@$oldKey" \
    --stdin-name vault_rk1 >> "$rekeySrc" 2> "$logDir/rekey-src.err"
runWriter rekeyVaultFile password-file "$noStdin" \
    "$roleScripts/rekeyVaultFile.bash" dev "$oldKey" prod "$newKey" "$rekeySrc"
assertVaultedWith rekeyVaultFile "$vars/new_vault_torekey.yml" prod "$newKey"

printf 'passed: %s  failed: %s\n' "$passed" "$failed"
[[ "$failed" -eq 0 ]]

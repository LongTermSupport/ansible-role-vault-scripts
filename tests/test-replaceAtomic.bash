#!/usr/bin/env bash
# test-replaceAtomic.bash — rotating a secret in place (--replace, or createVaultedString.bash's
# --overwrite) must never lose the old value to a failed encrypt.
#
# The new ciphertext has to exist before the old block is touched, and the swap is one atomic
# rename, so a failure at ANY point leaves the vault file byte-for-byte unchanged. The failure is
# injected at the encrypt step itself: an `ansible-vault` shim on PATH that fails the Nth
# `encrypt_string` call and hands every other call to the real binary. Failing earlier (a missing
# password file, say) would stop the script before it reached the code under test, and would pass
# whatever order that code did things in. The keypair writer encrypts three values, so it is
# failed at each of the three in turn: a rotation that half-happened is worse than none.
#
# Hermetic: a throwaway project root under mktemp, pointed at through VAULT_SCRIPTS_PROJECT_DIR.
set -euo pipefail
scriptDir="$(dirname "$(realpath "${BASH_SOURCE[0]}")")"
readonly scriptDir
readonly roleScripts="${scriptDir}/../shellscripts"

for tool in ansible-vault yq openssl ssh-keygen sha256sum; do
    if ! command -v "$tool" > /dev/null; then
        printf 'FAIL: %s is not installed — this suite cannot run\n' "$tool" >&2
        exit 1
    fi
done
unset ANSIBLE_VAULT_PASSWORD_FILE ANSIBLE_VAULT_IDENTITY_LIST ANSIBLE_CONFIG

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
readonly vars="$work/environment/dev/group_vars/all"
mkdir -p "$vars"
printf '[defaults]\n' > "$work/ansible.cfg"
export VAULT_SCRIPTS_PROJECT_DIR="$work"
export noHeader=1
"$roleScripts/generateVaultSecret.bash" dev > /dev/null

readonly logDir="$work/logs"
mkdir -p "$logDir"

# The shim. FAIL_ENCRYPT_ON=N fails the Nth encrypt_string call of one script run; the count
# lives in a file because each call is a separate process.
REAL_ANSIBLE_VAULT="$(command -v ansible-vault)"
export REAL_ANSIBLE_VAULT
readonly shimDir="$work/shim"
mkdir -p "$shimDir"
cat > "$shimDir/ansible-vault" <<'SHIM'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "encrypt_string" ]]; then
    count=$(( $(cat "$SHIM_COUNTER") + 1 ))
    printf '%s\n' "$count" > "$SHIM_COUNTER"
    if [[ "$count" == "$FAIL_ENCRYPT_ON" ]]; then
        printf 'shim: failing encrypt_string call %s on purpose\n' "$count" >&2
        exit 1
    fi
fi
exec "$REAL_ANSIBLE_VAULT" "$@"
SHIM
chmod +x "$shimDir/ansible-vault"
export SHIM_COUNTER="$work/shim.count"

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

countMatching() {
    awk -v re="$1" '$0 ~ re { n++ } END { print n + 0 }' "$2"
}

entriesIn() {
    find "$1" -mindepth 1 -maxdepth 1 -printf '%f\n' | LC_ALL=C sort
}

# decryptedValue <file> <varname> — the plaintext of one vaulted var, via the library's reader.
decryptedValue() {
    "$roleScripts/dumpSecretsInFiles.bash" dev "$1" > "$logDir/dump.log" 2>&1
    awk -v want="Param: $2" '
        $0 == want { grab = 1; next }
        grab && $0 == "Decrypted:" { take = 1; next }
        take { print; exit }
    ' "$logDir/dump.log"
}

# seedVaultFile <file> — a vault file holding a plain key either side of three vaulted ones,
# mode 0640 so a rewrite that drops the mode is caught.
seedVaultFile() {
    local file="$1"
    printf -- '---\nplain_before: "kept"\n' > "$file"
    "$roleScripts/createVaultedString.bash" vault_target 'old-target' "$file" dev \
        > "$logDir/seed.log" 2>&1
    "$roleScripts/createVaultedString.bash" vault_keep 'old-keep' "$file" dev \
        > "$logDir/seed.log" 2>&1
    printf 'plain_after: "kept"\n' >> "$file"
    chmod 0640 "$file"
}

# runFailing <label> <failOn> <file> <stdin> <script> [args...]
# Runs a rotation whose Nth encrypt fails; it must exit non-zero, leave <file> byte-identical
# and leave no temp file behind in its directory.
runFailing() {
    local label="$1" failOn="$2" file="$3" stdinFile="$4"
    shift 4
    local before after entriesBefore entriesAfter
    before="$(sha256sum < "$file")"
    entriesBefore="$(entriesIn "$(dirname "$file")")"
    printf '0\n' > "$SHIM_COUNTER"
    if PATH="$shimDir:$PATH" FAIL_ENCRYPT_ON="$failOn" "$@" < "$stdinFile" \
        > "$logDir/failing.log" 2>&1; then
        fail "$label: exits 0 although encrypt_string call $failOn failed"
    else
        pass "$label: exits non-zero when encrypt_string call $failOn fails"
    fi
    if [[ "$(awk 'NR == 1' "$SHIM_COUNTER")" -lt "$failOn" ]]; then
        fail "$label: the script stopped before reaching encrypt_string call $failOn — the failure was not injected"
    fi
    after="$(sha256sum < "$file")"
    entriesAfter="$(entriesIn "$(dirname "$file")")"
    check "$label: vault file is byte-identical" "$before" "$after"
    check "$label: no temp file left beside it" "$entriesBefore" "$entriesAfter"
}

readonly noStdin="$work/empty.stdin"
: > "$noStdin"
readonly newStdin="$work/new.stdin"
printf 'new-target\n' > "$newStdin"

echo "=== a failed encrypt leaves the file unchanged ==="
# Each case gets a freshly seeded file, so one case's damage cannot mask the next one's.
f="$vars/vault_fail_stdin.yml"
seedVaultFile "$f"
runFailing "createVaultedStringFromStdin --replace" 1 "$f" "$newStdin" \
    "$roleScripts/createVaultedStringFromStdin.bash" --replace vault_target "$f" dev
f="$vars/vault_fail_string.yml"
seedVaultFile "$f"
runFailing "createVaultedString --overwrite" 1 "$f" "$noStdin" \
    "$roleScripts/createVaultedString.bash" --overwrite vault_target 'new-target' "$f" dev
f="$vars/vault_fail_wg.yml"
seedVaultFile "$f"
runFailing "createVaultedWireguardKeyPair --replace" 1 "$f" "$noStdin" \
    "$roleScripts/createVaultedWireguardKeyPair.bash" --replace vault_target "$f" dev

for n in 1 2 3; do
    k="$vars/vault_keypair_fail_${n}.yml"
    seedVaultFile "$k"
    "$roleScripts/createVaultedSshKeyPair.bash" vault_kp user@example.com "$k" dev \
        > "$logDir/keypair-seed.log" 2>&1
    runFailing "createVaultedSshKeyPair --replace" "$n" "$k" "$noStdin" \
        "$roleScripts/createVaultedSshKeyPair.bash" --replace vault_kp user@example.com "$k" dev
done

for n in 1 2; do
    k="$vars/vault_deploykey_fail_${n}.yml"
    seedVaultFile "$k"
    "$roleScripts/createVaultedSshDeployKeyPair.bash" vault_dk user@example.com "$k" dev \
        > "$logDir/deploykey-seed.log" 2>&1
    runFailing "createVaultedSshDeployKeyPair --replace" "$n" "$k" "$noStdin" \
        "$roleScripts/createVaultedSshDeployKeyPair.bash" --replace vault_dk user@example.com "$k" dev
done

echo "=== a normal rotation still replaces ==="
f="$vars/vault_ok.yml"
seedVaultFile "$f"
if "$roleScripts/createVaultedStringFromStdin.bash" --replace vault_target "$f" dev \
    < "$newStdin" > "$logDir/ok.log" 2>&1; then
    pass "createVaultedStringFromStdin --replace exits 0"
else
    fail "createVaultedStringFromStdin --replace exits non-zero; log follows"
    cat "$logDir/ok.log"
fi
check "…the variable is defined exactly once" "1" "$(countMatching '^vault_target:' "$f")"
check "…and decrypts to the new value" "new-target" "$(decryptedValue "$f" vault_target)"
check "…the other vaulted value is untouched" "old-keep" "$(decryptedValue "$f" vault_keep)"
check "…the plain keys either side survive" 'kept kept' \
    "$(yq eval '.plain_before + " " + .plain_after' "$f")"
check "…the document start survives" "---" "$(awk 'NR == 1' "$f")"
check "…and the file mode is kept" "640" "$(stat -c '%a' "$f")"

if "$roleScripts/createVaultedString.bash" --overwrite vault_keep 'newer-keep' "$f" dev \
    > "$logDir/ok.log" 2>&1; then
    pass "createVaultedString --overwrite exits 0"
else
    fail "createVaultedString --overwrite exits non-zero; log follows"
    cat "$logDir/ok.log"
fi
check "…the variable is defined exactly once" "1" "$(countMatching '^vault_keep:' "$f")"
check "…and decrypts to the new value" "newer-keep" "$(decryptedValue "$f" vault_keep)"
check "…the previously rotated value is untouched" "new-target" "$(decryptedValue "$f" vault_target)"
check "…every key is still there, rotated ones last" "plain_before plain_after vault_target vault_keep" \
    "$(yq eval 'keys | join(" ")' "$f")"

if "$roleScripts/createVaultedWireguardKeyPair.bash" --replace vault_target "$f" dev \
    > "$logDir/ok.log" 2>&1; then
    pass "createVaultedWireguardKeyPair --replace exits 0"
else
    fail "createVaultedWireguardKeyPair --replace exits non-zero; log follows"
    cat "$logDir/ok.log"
fi
check "…the variable is defined exactly once" "1" "$(countMatching '^vault_target:' "$f")"
wgValue="$(decryptedValue "$f" vault_target)"
check "…and now holds a 44-character key" "44" "${#wgValue}"

if "$roleScripts/createVaultedStringFromStdin.bash" --replace vault_fresh "$f" dev \
    < "$newStdin" > "$logDir/ok.log" 2>&1; then
    pass "--replace of a variable not yet in the file exits 0"
else
    fail "--replace of a variable not yet in the file exits non-zero; log follows"
    cat "$logDir/ok.log"
fi
check "…and adds it once" "1" "$(countMatching '^vault_fresh:' "$f")"

k="$vars/vault_keypair_ok.yml"
"$roleScripts/createVaultedSshKeyPair.bash" vault_kp user@example.com "$k" dev \
    > "$logDir/keypair-seed.log" 2>&1
oldPub="$(decryptedValue "$k" vault_kp_pub)"
if "$roleScripts/createVaultedSshKeyPair.bash" --replace vault_kp user@example.com "$k" dev \
    > "$logDir/ok.log" 2>&1; then
    pass "createVaultedSshKeyPair --replace exits 0"
else
    fail "createVaultedSshKeyPair --replace exits non-zero; log follows"
    cat "$logDir/ok.log"
fi
for v in vault_kp vault_kp_pub vault_kp_passphrase; do
    check "…$v is defined exactly once" "1" "$(countMatching "^${v}:" "$k")"
done
newPub="$(decryptedValue "$k" vault_kp_pub)"
if [[ -n "$newPub" && "$newPub" != "$oldPub" ]]; then
    pass "…and the public key changed"
else
    fail "…and the public key changed"
fi

k="$vars/vault_deploykey_ok.yml"
seedVaultFile "$k"
"$roleScripts/createVaultedSshDeployKeyPair.bash" vault_dk user@example.com "$k" dev \
    > "$logDir/deploykey-seed.log" 2>&1
oldPub="$(decryptedValue "$k" vault_dk_pub)"
if "$roleScripts/createVaultedSshDeployKeyPair.bash" --replace vault_dk user@example.com "$k" dev \
    > "$logDir/ok.log" 2>&1; then
    pass "createVaultedSshDeployKeyPair --replace exits 0"
else
    fail "createVaultedSshDeployKeyPair --replace exits non-zero; log follows"
    cat "$logDir/ok.log"
fi
for v in vault_dk vault_dk_pub; do
    check "…$v is defined exactly once" "1" "$(countMatching "^${v}:" "$k")"
done
newPub="$(decryptedValue "$k" vault_dk_pub)"
if [[ -n "$newPub" && "$newPub" != "$oldPub" ]]; then
    pass "…and the public key changed"
else
    fail "…and the public key changed"
fi
check "…the seeded values survive" "old-keep" "$(decryptedValue "$k" vault_keep)"

if "$roleScripts/createVaultedStringFromStdin.bash" vault_target "$f" dev \
    < "$newStdin" > "$logDir/refuse.log" 2>&1; then
    fail "without --replace an existing variable is still refused"
else
    pass "without --replace an existing variable is still refused"
fi

printf 'passed: %s  failed: %s\n' "$passed" "$failed"
[[ "$failed" -eq 0 ]]

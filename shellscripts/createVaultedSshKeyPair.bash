#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
scriptDir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
readonly scriptDir
cd "$scriptDir"
# Set up bash
source ./_top.inc.bash

function usage(){
  echo "
USAGE:

This script will generate a random password and then an SSH key pair protected by that password, then optionally add it to the file you specify. 
It can either leave the generated key files in place or delete them.

Usage: ./$(basename "$0") [--replace] [varname_prefix] [email] (optional: outputToFile) (optional: specifiedEnv - defaults to $defaultEnv) (optional: keepKeys)

--replace ROTATES an existing keypair: once all three new values are encrypted, the current
definitions of varname_prefix, its _pub and its _passphrase (each one's key line and whole
indented !vault ciphertext block) are swapped for the new ones in a single atomic rewrite, so
the file ends up with exactly one definition of each, and a failure at any step leaves it
unchanged. ALL THREE are replaced together — a keypair whose private half was rotated
while its _pub or _passphrase stayed behind is worse than either state, because the file then
describes a key that does not exist and every consumer disagrees about which one is live.
Without --replace an existing varname is a hard error, and that stays the default so
overwriting a live secret by accident remains difficult.

Please note:
- The varname_prefix must start with 'vault_'
- If outputToFile contains an environment path (e.g., environment/prod/...), that environment will be 
  used automatically and the specifiedEnv parameter can be omitted
- If you specify both an environment in the path and the specifiedEnv parameter, they must match
- keepKeys can be 'yes' or 'no' (default is 'no')

Examples:
./$(basename "$0") vault_github user@example.com
./$(basename "$0") vault_github user@example.com environment/dev/group_vars/containers/vault_github_deploy_keys.yml
# Environment 'prod' is automatically detected from the path:
./$(basename "$0") vault_github user@example.com environment/prod/group_vars/containers/vault_github_deploy_keys.yml 
# Keep the keys after generation:
./$(basename "$0") vault_github user@example.com environment/dev/group_vars/containers/vault_github_deploy_keys.yml dev yes

# Rotate an existing keypair in place (all three variables replaced together):
./$(basename "$0") --replace vault_github user@example.com environment/dev/group_vars/containers/vault_github_deploy_keys.yml

This will generate a private and public key with variables:
vault_github
vault_github_pub
vault_github_passphrase
    "
}

# --replace makes ROTATION possible, mirroring createVaultedWireguardKeyPair.bash. Opt-in on
# purpose: overwriting a live secret by accident must stay difficult.
allowReplace=0
if [[ "${1:-}" == "--replace" ]]; then
    allowReplace=1
    shift
fi
readonly allowReplace

# Usage
if (( $# < 2 ))
then
    usage
    exit 1
fi

# Set variables
readonly varname_prefix="$1"
readonly email="$2"
outputToFile="$(getProjectFilePathCreateIfNotExists "${3:-}")"
readonly userSpecifiedEnv="${4:-$defaultEnv}"
readonly keepKeys="${5:-no}"

# Set environment variable for _vault.inc.bash to use
readonly specifiedEnv="$userSpecifiedEnv"

# Source vault top
source ./_vault.inc.bash


# Assertions
assertValidEnv "$specifiedEnv"
assertPrefixedWithVault "$varname_prefix"
assertIsEmailAddress "$email"
# ALL THREE variables this script writes, and all of them BEFORE anything is generated.
# Validating only the private half would let a rotation leave a stale `_pub` or `_passphrase`
# behind it: the file would then hold two definitions of one name (last-wins, silently) or
# describe a public half that no longer matches the private one, and every consumer would
# disagree about which key is live.
validateOutputToFile "$outputToFile" "$varname_prefix" "$allowReplace"
validateOutputToFile "$outputToFile" "${varname_prefix}_pub" "$allowReplace"
validateOutputToFile "$outputToFile" "${varname_prefix}_passphrase" "$allowReplace"
case "$keepKeys" in
  yes)
    echo 'keys will be kept after creation' ;;
  no)
    echo 'keys will be destroyed after creation' ;;
  *)
    echo "Invalid keepKeys option: $keepKeys"
    exit 1 ;;
esac

# SSH Key Password
password="$(./generatePassword.bash)"
readonly password

# Generate keys
workDir=/tmp/_keys
rm -rf "$workDir"
mkdir "$workDir"
ssh-keygen -t ed25519 -C "$email" -N "$password" -f "$workDir/${varname_prefix}"

# Encrypt all three, then write them in ONE step: the vault file is untouched until every
# value exists, so a failure part-way through never leaves a mismatched keypair behind.
encryptedPassphrase="$(printf '%s' "$password" \
  | encryptStringForVault "$finalSpecifiedEnv" "$vaultSecretsPath" "${varname_prefix}_passphrase")"
encryptedPrivKey="$(encryptStringForVault "$finalSpecifiedEnv" "$vaultSecretsPath" \
  "${varname_prefix}" < "$workDir/${varname_prefix}")"
encryptedPubKey="$(encryptStringForVault "$finalSpecifiedEnv" "$vaultSecretsPath" \
  "${varname_prefix}_pub" < "$workDir/${varname_prefix}.pub")"

writeEncryptedBlocks "$outputToFile" "$allowReplace" \
  "${varname_prefix}_passphrase" "$encryptedPassphrase" \
  "${varname_prefix}" "$encryptedPrivKey" \
  "${varname_prefix}_pub" "$encryptedPubKey"

# Clean up
if [[ "yes" == "$keepKeys" ]]; then
  printf "\n  Keeping generated keys, they are in:\n%s\n\n" "$workDir"
  ls -alh "$workDir/${varname_prefix}" "$workDir/${varname_prefix}.pub"
  printf "\n\n\n"
  exit 0
fi
rm -rf "$workDir"

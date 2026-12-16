

# environmentArray and defaultEnv are defined by the _top.inc.bash / _vault.inc.bash files
# that source this one, so they are not assigned here. They are referenced with `:-` defaults
# rather than silenced with a directive: an unset environmentArray then fails the comparison
# and reports a clear error, instead of expanding to nothing and matching every env.
function assertValidEnv(){
  local _env="$1"
  if [[ "${environmentArray[*]:-}" == *"${_env}"* ]]; then
    return 0
  fi
  error "Error, specified env $_env is not found in ${environmentArray[*]:-<unset>}"
  exitFromFunction
}

function assertPrefixedWithVault(){
  local _varname="$1"
  if [[ "$_varname" != vault_* ]];
  then
    error "Error, $_varname is not prefixed with 'vault_'"
    error "You must prefix all encrypted string variables with 'vault_'"
    exit 1
  fi
  echo "$_varname"
}

function assertIsEmailAddress(){
  local _email="$1"
  if [[ "$_email" != *@* ]];
  then
    error "Error, $_email does not look like an email address"
    usage
    exit 1
  fi
  echo "$_email"
}

# encryptStringForVault <vaultId> <passwordFile> <varname>
#
# Encrypt the plaintext read on stdin and print it as a `varname: !vault |` block.
#
# --encrypt-vault-id must stay. When the environment of the caller also gives Ansible an
# identity (an exported password file, an identity list, or a password file set in
# ansible.cfg), ansible-vault sees two ids and refuses to choose one. That is the normal state
# of a writer run from a playbook under a wrapper that exports the password file.
function encryptStringForVault(){
  local _vaultId="$1"
  local _passwordFile="$2"
  local _varname="$3"
  ansible-vault encrypt_string \
    --vault-id="${_vaultId}@${_passwordFile}" \
    --encrypt-vault-id="$_vaultId" \
    --stdin-name "$_varname"
}

# writeEncrypted <encrypted> <varname> <outputToFile> [allowReplace]
#
# One variable; see writeEncryptedBlocks.
function writeEncrypted(){
  writeEncryptedBlocks "$3" "${4:-0}" "$2" "$1"
}

# writeEncryptedBlocks <outputToFile> <allowReplace> <varname> <encrypted> [<varname> <encrypted> ...]
#
# Add already-encrypted blocks to a vault file, or print them when outputToFile is empty.
#
# Callers encrypt FIRST and call this last: it is the only step that touches the vault file,
# and it changes it in one atomic rename. The new content is built in a temp file beside the
# target, checked, and only then moved over it, so a failure at any point (including a failed
# encrypt before this is reached) leaves the file byte-for-byte unchanged. With allowReplace=1
# the existing definitions of the given names are dropped from the copy; the old value is
# never removed from the real file before its replacement exists.
function writeEncryptedBlocks(){
  local _outputToFile="$1"
  local _allowReplace="$2"
  shift 2
  if (( $# == 0 || $# % 2 != 0 )); then
    error "writeEncryptedBlocks needs <varname> <encrypted> pairs, got $# arguments"
    exitFromFunction
  fi
  if [[ "" == "$_outputToFile" ]]; then
    while (( $# > 0 )); do
      printf '%s\n' "$2"
      shift 2
    done
    return 0
  fi

  # The real path, so a symlinked vault file keeps its link and the temp file is created on
  # the same filesystem as the target, where the rename is atomic.
  local _target _tmp
  _target="$(realpath "$_outputToFile")"
  _tmp="$(mktemp "${_target}.XXXXXX")"
  if ! buildVaultFileWithBlocks "$_target" "$_tmp" "$_allowReplace" "$@"; then
    rm -f "$_tmp"
    error "Failed to write $_outputToFile; it has been left unchanged"
    exitFromFunction
  fi
  if ! mv -f "$_tmp" "$_target"; then
    rm -f "$_tmp"
    error "Failed to move the new content into $_outputToFile; it has been left unchanged"
    exitFromFunction
  fi
  while (( $# > 0 )); do
    echo "$1 created and added to $_outputToFile"
    shift 2
  done
}

# buildVaultFileWithBlocks <target> <tmp> <allowReplace> <varname> <encrypted> [...]
#
# Write into <tmp> the content <target> should have, and verify it. Every step returns
# non-zero on failure rather than relying on errexit, because this runs as an `if` condition,
# where errexit is off.
function buildVaultFileWithBlocks(){
  local _target="$1"
  local _tmp="$2"
  local _allowReplace="$3"
  shift 3
  local -a _names=()
  local _i
  for (( _i = 1; _i <= $#; _i += 2 )); do
    _names+=("${!_i}")
  done
  local _namesList
  _namesList="$(printf '%s\n' "${_names[@]}")" || return 1

  # `! -s`, not `! -f`: getProjectFilePathCreateIfNotExists has already touched a new file, so
  # it exists but is empty. The `---` document start is required by yamllint and ansible-lint.
  if [[ ! -s "$_target" ]]; then
    printf -- "---
##########################################################################
# Vault File Created with %s at %s
##########################################################################
" "$(basename "$0")" "$(date)" > "$_tmp" || return 1
  elif [[ "1" == "$_allowReplace" ]]; then
    filterOutVaultedVars "$_namesList" < "$_target" > "$_tmp" || return 1
  else
    cat "$_target" > "$_tmp" || return 1
  fi
  ensureFileEndsInNewline "$_tmp" || return 1
  while (( $# > 0 )); do
    printf '%s\n' "$2" >> "$_tmp" || return 1
    shift 2
  done

  # Each name is defined exactly once: a second definition is silently last-wins in YAML.
  local _name _count
  for _name in "${_names[@]}"; do
    _count="$(awk -v key="${_name}:" 'index($0, key) == 1 { n++ } END { print n + 0 }' "$_tmp")" \
      || return 1
    if [[ "1" != "$_count" ]]; then
      error "$_name would be defined $_count times in $_target"
      return 1
    fi
  done

  # Every other top-level key the file had is still there, in the same order.
  local _keysBefore="" _keysAfter
  if [[ -e "$_target" ]]; then
    _keysBefore="$(topLevelKeysExcept "$_namesList" < "$_target")" || return 1
  fi
  _keysAfter="$(topLevelKeysExcept "$_namesList" < "$_tmp")" || return 1
  if [[ "$_keysBefore" != "$_keysAfter" ]]; then
    error "Rewriting $_target would change keys other than: ${_names[*]}"
    return 1
  fi

  # Keep the mode of an existing file; give a new one the mode a plain `>` would have, rather
  # than the 0600 of mktemp.
  if [[ -e "$_target" ]]; then
    chmod --reference="$_target" "$_tmp" || return 1
  else
    chmod "$(printf '%04o' "$(( 0666 & ~0$(umask) ))")" "$_tmp" || return 1
  fi
}

# filterOutVaultedVars <newline-separated names> - stdin to stdout, without those variables.
#
# A vaulted var is a YAML block scalar: the `varname:` line followed by indented continuation
# lines. Removing one means dropping the key line and every following line that is indented
# or blank, stopping at the next top-level line.
function filterOutVaultedVars(){
  awk -v names="$1" '
    BEGIN {
      n = split(names, list, "\n")
      for (i = 1; i <= n; i++) { if (list[i] != "") { drop[list[i]] = 1 } }
      skipping = 0
    }
    # A top-level key (non-indented, not a comment) starts or ends a skip.
    /^[^[:space:]#]/ {
      key = $0
      sub(/:.*/, "", key)
      skipping = (key in drop)
      if (skipping) { next }
    }
    skipping {
      # Indented or blank lines belong to the block being removed.
      if ($0 ~ /^[[:space:]]/ || $0 ~ /^$/) { next }
      skipping = 0
    }
    { print }
  '
}

# topLevelKeysExcept <newline-separated names> - the top-level keys on stdin, one per line,
# in file order, leaving out the given names.
function topLevelKeysExcept(){
  awk -v names="$1" '
    BEGIN {
      n = split(names, list, "\n")
      for (i = 1; i <= n; i++) { if (list[i] != "") { skip[list[i]] = 1 } }
    }
    /^[^[:space:]#-][^:]*:/ {
      key = $0
      sub(/:.*/, "", key)
      if (!(key in skip)) { print key }
    }
  '
}

# Append a trailing newline only if the file lacks one, so the next `>>` append starts on its
# own line rather than being glued onto the last one — which for a vault file would corrupt
# the preceding entry.
#
# Pure bash rather than the previous `sed -i -e '$a\'`: that spelling tripped SC1003, and this
# project bans in-place sed outright. Command substitution strips trailing newlines, so if the
# final byte IS a newline the capture is empty and nothing is appended; if it is any other
# character the capture is non-empty and one newline is added.
function ensureFileEndsInNewline(){
  local _filePath="$1"
  if [[ -s "$_filePath" ]] && [[ -n "$(tail -c 1 "$_filePath")" ]]; then
    printf '\n' >> "$_filePath"
  fi
}

function ansibleVersion(){
  (ansible --version | grep --color=never -Po '(?<=^ansible )([0-9.]+)' ) || (ansible --version | grep --color=never -Po '(?<=^ansible \[core )([0-9.]+)' )
}

function ansibleVersionAtLeast () {
    local atLeastVersion="$1"
    local extraErrorMessage="${2:-}"
    local ansibleVersion
    ansibleVersion="$(ansibleVersion)"
    if [[ "$atLeastVersion" == "$ansibleVersion" ]]
    then
        return 0
    fi
    # Convert version string to an array
    local IFS=.
    local atLeastVersionArray
    read -ra atLeastVersionArray <<< "$atLeastVersion"
    local ansibleVersionArray
    read -ra ansibleVersionArray <<< "$ansibleVersion"
    # fill empty fields in atLeastVersionArray with zeros
    local i
    for ((i=${#atLeastVersionArray[@]}; i<${#ansibleVersionArray[@]}; i++))
    do
        atLeastVersionArray[i]=0
    done
    for ((i=0; i<${#atLeastVersionArray[@]}; i++))
    do
        if [[ -z ${ansibleVersionArray[i]} ]]
        then
            # fill empty fields in ansibleVersionArray with zeros
            ansibleVersionArray[i]=0
        fi
        # the 10# forces bash to regard teh number as base-10 and not octal
        if ((10#${atLeastVersionArray[i]} > 10#${ansibleVersionArray[i]}))
        then
            error "Ansible version $ansibleVersion is lower than minimum version $atLeastVersion $extraErrorMessage"
            exitFromFunction
        fi
        if ((10#${atLeastVersionArray[i]} < 10#${ansibleVersionArray[i]}))
        then
            return 0
        fi
    done
    return 0
}


# validateOutputToFile <file> <varname> [allowReplace]
#
# Checks only; it never changes the file. By DEFAULT an existing varname is a hard error, so
# overwriting a live secret by accident stays difficult. allowReplace=1 is the opt-in that
# makes ROTATION possible: the existing definition is then accepted here, and the caller
# passes the same flag to writeEncrypted / writeEncryptedBlocks, which swaps in the new block
# only once it has been encrypted.
function validateOutputToFile(){
  local _outputToFile="$1"
  local _varname="$2"
  local _allowReplace="${3:-0}"
  local _outputToFileDirname
  if [[ "" != "$_outputToFile" ]]; then
    if [[ "$_outputToFile" != /* ]]; then
      echo "Error, outputToFile must be an absolute path, you have passed in: '$_outputToFile'. Try using \$(pwd)/path/to/file"
      exitFromFunction
    fi
    if [[ -f $_outputToFile ]]; then
      if [[ "" != "$(grep "^$_varname:" "$_outputToFile")" ]]; then
        if [[ "1" == "$_allowReplace" ]]; then
          echo "$_varname exists in $_outputToFile and will be replaced once the new value is encrypted"
        else
          echo " Error, $_varname already defined in file $_outputToFile"
          echo " (pass --replace to the calling script to rotate it in place)"
          exitFromFunction
        fi
      fi
    fi
    _outputToFileDirname="$(dirname "$_outputToFile")"
    echo "Ensuring $_outputToFileDirname directory exists"
    mkdir -p "$_outputToFileDirname"
  fi
}

function assertFilesExist(){
  for file in "$@";
  do
    if [[ "" == "$file" ]]; then
      echo "Empty file path"
      exitFromFunction
    fi
    if [[ ! -f $file ]]; then
      echo "No file found at $file"
      exitFromFunction
    fi
  done
}

function assertFilesDoNotExist(){
  for file in "$@";
  do
    if [[ "" == "$file" ]]; then
      echo "Empty file path"
      exitFromFunction
    fi
    if [[ -f $file ]]; then
      echo "Existing file found at $file"
      exitFromFunction
    fi
  done
}

function assertYqInstalled(){
    if ! command -v yq &>/dev/null; then
      echo '

      ERROR - this script requires yq v4+ to be installed

      Install with:

      sudo bash -c "wget https://github.com/mikefarah/yq/releases/latest/download/yq_linux_amd64 -O /usr/bin/yq && chmod +x /usr/bin/yq"

      '
      exit 1
    fi

    # Fail fast on anything but mikefarah yq v4+: every yq call in these scripts is v4 syntax.
    # mikefarah v3 prints "yq version 3.4.1", v4 prints "... version v4.53.6"; the python
    # (kislyuk) yq prints "yq 3.2.3" and never matches the "version" form at all.
    local yqVersionOutput yqMajor
    yqVersionOutput="$(yq --version 2>&1)"
    if [[ "$yqVersionOutput" =~ version\ v?([0-9]+)\. ]]; then
      yqMajor="${BASH_REMATCH[1]}"
    else
      echo "
      ERROR - this script requires mikefarah yq v4+, but 'yq --version' printed something unrecognised:

      $yqVersionOutput

      Install with:

      sudo bash -c \"wget https://github.com/mikefarah/yq/releases/latest/download/yq_linux_amd64 -O /usr/bin/yq && chmod +x /usr/bin/yq\"

      "
      exit 1
    fi
    if (( yqMajor < 4 )); then
      echo "
      ERROR - this script requires yq v4+, but you have v$yqMajor ('$yqVersionOutput')

      Upgrade with:

      sudo bash -c \"wget https://github.com/mikefarah/yq/releases/latest/download/yq_linux_amd64 -O /usr/bin/yq && chmod +x /usr/bin/yq\"

      "
      exit 1
    fi
}

function assertFileInEnv(){
  local filePath="$1"
  local env="$2"
  if [[ "$filePath" =~ environment/$env ]];
  then
    return
  fi
  echo "Filepath $filePath does not seem to be in environment/$env"
  exitFromFunction
}

function detectEnvironmentFromPath() {
  local filePath="$1"
  local inputEnv="$2"
  local detectedEnv=""
  
  # If no file path, just return the specified environment
  if [[ -z "$filePath" ]]; then
    echo "$inputEnv"
    return 0
  fi
  
  # Look for environment pattern in path and validate it exists
  if [[ "$filePath" == *"/environment/"* ]]; then
    # Extract potential environment from the path
    local pathEnv
    pathEnv=$(echo "$filePath" | grep -oP '(?<=/environment/)[^/]+')
    
    # Check if the found environment is in our valid environments list
    local validEnv=false
    for env in "${environmentArray[@]}"; do
      if [[ "$pathEnv" == "$env" ]]; then
        detectedEnv="$env"
        validEnv=true
        break
      fi
    done
    
    # If we found something in the path that looks like an environment but isn't valid
    if [[ "$validEnv" == "false" ]]; then
      error "Invalid environment '$pathEnv' detected in file path. Valid environments are: ${environmentArray[*]}"
      exitFromFunction
    fi
  fi
  
  # If no environment detected, return input environment
  if [[ -z "$detectedEnv" ]]; then
    echo "$inputEnv"
    return 0
  fi
  
  # If environment detected and no environment specified, use detected
  if [[ "$inputEnv" == "${defaultEnv:-}" ]]; then
    # Print message to stderr so it doesn't get captured as output
    echo "Detected environment '$detectedEnv' from file path. Using this environment instead of default." >&2
    echo "$detectedEnv"
    return 0
  fi
  
  # If environment detected and different from specified, error
  if [[ "$detectedEnv" != "$inputEnv" ]]; then
    error "Environment conflict: '$detectedEnv' detected in file path but '$inputEnv' specified as parameter."
    error "Either remove the environment parameter or ensure it matches the environment in the file path."
    exitFromFunction
  fi
  
  # Environment matches specified
  echo "$inputEnv"
  return 0
}
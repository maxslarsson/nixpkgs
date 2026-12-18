# shellcheck shell=bash

# Guard against double inclusion.
if (("${noBrokenSymlinksHookInstalled:-0}" > 0)); then
  nixInfoLog "skipping because the hook has been propagated more than once"
  return 0
fi
declare -ig noBrokenSymlinksHookInstalled=1

# symlinks are often created in postFixup
# don't use fixupOutputHooks, it is before postFixup
postFixupHooks+=(noBrokenSymlinksInAllOutputs)

# Stores the lexically canonicalized form of the absolute path $2 in the variable named $1.
# The result is the same as `realpath --no-symlinks --canonicalize-missing "$2"`, but no process is forked, which matters
# on platforms where forking is slow (like Darwin) for outputs with many relative symlinks.
_noBrokenSymlinksCanonicalize() {
  local rest="${2:?}"
  local component
  local -a components=()

  while [[ -n $rest ]]; do
    component="${rest%%/*}"
    if [[ $rest == */* ]]; then
      rest="${rest#*/}"
    else
      rest=""
    fi
    case "$component" in
    "" | .) ;;
    ..) ((${#components[@]} == 0)) || unset 'components[-1]' ;;
    *) components+=("$component") ;;
    esac
  done

  local IFS=/
  printf -v "${1:?}" '%s' "/${components[*]}"
}

# A symlink is "dangling" if it points to a non-existent target.
# A symlink is "reflexive" if it points to itself.
# A symlink is "unreadable" if the readlink command fails, e.g. because of permission errors.
# A symlink is considered "broken" if it is either dangling, reflexive or unreadable.
noBrokenSymlinks() {
  local -r output="${1:?}"
  local path
  local symlinkTarget
  local -i numDanglingSymlinks=0
  local -i numReflexiveSymlinks=0
  local -i numUnreadableSymlinks=0

  # NOTE(@connorbaker): This hook doesn't check for cycles in symlinks.

  if [[ ! -e $output ]]; then
    nixWarnLog "skipping non-existent output $output"
    return 0
  fi
  nixInfoLog "running on $output"

  # NOTE: path is absolute because we're running `find` against an absolute path (`output`).
  # NOTE: `find` prints each symlink's target (`%l`) after its path, so we don't fork `readlink` for every symlink.
  # For symlinks without the owner read bit, it prints an empty target instead of trying (and failing, with an error
  # message of its own) to read them. An empty target is passed to `readlink`, which decides if the symlink is unreadable.
  while IFS= read -r -d $'\0' path && IFS= read -r -d $'\0' symlinkTarget; do
    if [[ -z $symlinkTarget ]] && ! symlinkTarget="$(readlink "$path")"; then
      nixErrorLog "the symlink $path is unreadable"
      numUnreadableSymlinks+=1
      continue
    fi

    # Canonicalize symlinkTarget to an absolute path.
    if [[ $symlinkTarget == /* ]]; then
      nixInfoLog "symlink $path points to absolute target $symlinkTarget"
    else
      nixInfoLog "symlink $path points to relative target $symlinkTarget"
      # Use --no-symlinks to avoid dereferencing again and --canonicalize-missing to avoid existence
      # checks at this step (which can lead to infinite recursion).
      if [[ $path == /* ]]; then
        _noBrokenSymlinksCanonicalize symlinkTarget "${path%/*}/$symlinkTarget"
      else
        symlinkTarget="$(realpath --no-symlinks --canonicalize-missing "$(dirname "$path")/$symlinkTarget")"
      fi
    fi

    # use $TMPDIR like audit-tmpdir.sh
    if [[ $symlinkTarget = "$TMPDIR"/* ]]; then
      nixErrorLog "the symlink $path points to $TMPDIR directory: $symlinkTarget"
      numDanglingSymlinks+=1
      continue
    fi
    if [[ $symlinkTarget != "$NIX_STORE"/* ]]; then
      nixInfoLog "symlink $path points outside the Nix store; ignoring"
      continue
    fi

    if [[ $path == "$symlinkTarget" ]]; then
      nixErrorLog "the symlink $path is reflexive"
      numReflexiveSymlinks+=1
    elif [[ ! -e $symlinkTarget ]]; then
      nixErrorLog "the symlink $path points to a missing target: $symlinkTarget"
      numDanglingSymlinks+=1
    else
      nixDebugLog "the symlink $path is irreflexive and points to a target which exists"
    fi
  done < <(find "$output" -type l \( -perm -u=r -printf '%p\0%l\0' -o -printf '%p\0\0' \))

  if ((numDanglingSymlinks > 0 || numReflexiveSymlinks > 0 || numUnreadableSymlinks > 0)); then
    nixErrorLog "found $numDanglingSymlinks dangling symlinks, $numReflexiveSymlinks reflexive symlinks and $numUnreadableSymlinks unreadable symlinks"
    exit 1
  fi
  return 0
}

noBrokenSymlinksInAllOutputs() {
  if [[ -z ${dontCheckForBrokenSymlinks-} ]]; then
    for output in $(getAllOutputNames); do
      noBrokenSymlinks "${!output}"
    done
  fi
}

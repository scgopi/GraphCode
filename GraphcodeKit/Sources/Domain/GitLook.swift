import Foundation

/// Git that only looks at a project, and starts no program from it.
///
/// `status` and `diff` can: a repository's own settings and hooks may name programs for them, and
/// so may those of a repository inside it. A shell script, because the same look is taken on this
/// Mac, on a host over SSH and by the daemon.
public enum GitLook {
  /// `gitlook <folder> <arguments…>` is `git -C <folder> <arguments…>`. Filters the project names
  /// are left out, so a file that has one counts as changed. Those of the person's own settings
  /// and Git LFS stay. When it cannot be sure it fails, and never looks without this.
  /// Git LFS starts the extensions that a project names, and any filter may start Git LFS: with one
  /// that is not the person's own, every filter is left out.
  ///
  /// `gitlook <folder> --programs` prints the filters that are left out.
  public static let functions = #"""
    gitlook_isown() {
      value=$(git -C "$1" config --get "$2") || return 1
      [ "$value" = "$(git -C "$1" config --global --includes --get "$2")" ] && return
      [ "$value" = "$(git -C "$1" config --system --includes --get "$2")" ]
    }
    gitlook_find() {
      [ "$2" -lt 9 ] || return 1
      keys=$(git -C "$1" config --name-only --get-regexp '^lfs\.extension\.')
      [ $? -le 1 ] || return 1
      extended=
      for key in $keys; do gitlook_isown "$1" "$key" || extended=1; done
      keys=$(git -C "$1" config --name-only --get-regexp '^filter\..*\.(clean|process)$')
      [ $? -le 1 ] || return 1
      for key in $keys; do
        case "$key" in *=*) return 1 ;; esac
        value=$(git -C "$1" config --get "$key") || return 1
        [ -n "$value" ] || continue
        [ -n "$extended" ] || case "$key=$value" in
          "filter.lfs.clean=git-lfs clean -- %f"|"filter.lfs.process=git-lfs filter-process"|"filter.lfs.process=git-lfs filter-process --skip") continue ;;
        esac
        [ -z "$extended" ] && gitlook_isown "$1" "$key" && continue
        key=${key#filter.}
        printf '%s\n' "${key%.*}"
      done
      entries=$(git -C "$1" -c core.fsmonitor=false -c core.quotepath=off \
        ls-files -s --full-name :/) || return 1
      root=$(git -C "$1" rev-parse --show-toplevel) || return 1
      for inner in $(printf '%s\n' "$entries" | sed -n 's/^160000 [0-9a-f]* [0-9]	//p'); do
        case "$inner" in '"'*) return 1 ;; esac
        if [ -e "$root/$inner/.git" ]; then ( gitlook_find "$root/$inner" $(($2 + 1)) ) || return 1; fi
      done
    }
    gitlook() (
      [ -z "${ZSH_VERSION:-}" ] || emulate sh
      IFS='
    '; set -f
      folder=$1; shift
      names=$(gitlook_find "$folder" 0) || {
        echo "The Git settings of this project could not be read safely." >&2; exit 1
      }
      if [ "$1" = --programs ]; then printf '%s\n' "$names"; exit; fi
      for name in $names; do
        set -- -c "filter.$name.clean=" -c "filter.$name.process=" -c "filter.$name.required=false" "$@"
      done
      GIT_ALLOW_PROTOCOL=none GIT_NO_LAZY_FETCH=1 exec git -C "$folder" \
        -c core.fsmonitor=false -c core.hooksPath=/dev/null -c log.showSignature=false -c diff.submodule=short "$@"
    )
    """#

  /// For git that reads no files of the project, such as `rev-parse` and `cherry`: no filter can
  /// start there, so its settings need no reading first. Nor may it fetch what a clone left out,
  /// which starts the project's own ssh command.
  public static let environment = ["GIT_ALLOW_PROTOCOL": "none", "GIT_NO_LAZY_FETCH": "1"]

  public static func plain(_ arguments: [String], in folder: String) -> [String] {
    [
      "-C", folder, "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null",
      "-c", "log.showSignature=false",
    ] + arguments
  }

  public static func plainCommand(_ arguments: [String], in folder: String) -> String {
    let variables = environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
    return (["env"] + variables + ["git"] + plain(arguments, in: folder))
      .map(RemoteProjectLocation.shellQuoted).joined(separator: " ")
  }

  /// For `/bin/sh`.
  public static func arguments(_ arguments: [String], in folder: String) -> [String] {
    ["-c", functions + "\ngitlook \"$@\"", "gitlook", folder] + arguments
  }

  /// For whatever shell a host has.
  public static func command(_ arguments: [String], in folder: String) -> String {
    (["/bin/sh"] + Self.arguments(arguments, in: folder)).map(RemoteProjectLocation.shellQuoted)
      .joined(separator: " ")
  }
}

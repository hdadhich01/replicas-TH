#!/usr/bin/env bash
# frontmatter.sh — read/write a narrow subset of YAML frontmatter.
#
# We do NOT parse real YAML. We support exactly the keys this framework
# writes: id, timestamp, last_verified, confidence, ttl_days, status,
# tags, author, supersedes, scope, title. Everything on its own line,
# scalar except `tags: [a, b, c]`.
#
# This is a deliberate scope choice: an agent can always hand-edit the
# markdown, and a tiny grammar is easier to verify than a real parser.

# shellcheck shell=bash

# mem_fm_get <file> <key>
#   Print the frontmatter value for <key>, or empty if absent.
#   Strips surrounding "double" or 'single' quotes so callers get the
#   semantic string value, not the YAML-encoded one.
mem_fm_get() {
  local file="$1" key="$2"
  awk -v k="$key" '
    NR==1 && $0!="---" { exit }
    NR==1 { inside=1; next }
    inside && $0=="---" { exit }
    inside {
      idx = index($0, ":")
      if (idx==0) next
      fkey = substr($0, 1, idx-1)
      fval = substr($0, idx+1)
      gsub(/^[ \t]+|[ \t]+$/, "", fkey)
      gsub(/^[ \t]+|[ \t]+$/, "", fval)
      if (fkey == k) {
        # strip matched surrounding quotes
        if ((substr(fval,1,1)=="\"" && substr(fval,length(fval),1)=="\"") \
         || (substr(fval,1,1)=="'\''" && substr(fval,length(fval),1)=="'\''")) {
          fval = substr(fval, 2, length(fval)-2)
        }
        print fval; exit
      }
    }
  ' "$file"
}

# mem_fm_set <file> <key> <value>
#   In-place set/replace a frontmatter key. Creates frontmatter if absent.
#   Safe on empty or bodyless files. Writes via tmp+mv for atomicity.
mem_fm_set() {
  local file="$1" key="$2" value="$3"
  local tmp="${file}.tmp.$$"

  if [ ! -s "$file" ] || [ "$(head -n1 "$file" 2>/dev/null)" != "---" ]; then
    # No frontmatter: prepend a fresh block
    {
      printf -- '---\n'
      printf '%s: %s\n' "$key" "$value"
      printf -- '---\n'
      [ -s "$file" ] && cat "$file"
    } > "$tmp"
    mv "$tmp" "$file"
    return
  fi

  awk -v k="$key" -v v="$value" '
    BEGIN { inside=0; done=0; started=0 }
    NR==1 && $0=="---" { print; inside=1; started=1; next }
    started && inside && $0=="---" {
      if (!done) { print k ": " v; done=1 }
      print; inside=0; next
    }
    started && inside {
      idx = index($0, ":")
      if (idx>0) {
        fkey = substr($0, 1, idx-1)
        gsub(/^[ \t]+|[ \t]+$/, "", fkey)
        if (fkey == k) {
          if (!done) { print k ": " v; done=1 }
          next
        }
      }
      print; next
    }
    { print }
  ' "$file" > "$tmp"
  mv "$tmp" "$file"
}

# mem_fm_body <file>
#   Emit everything after the frontmatter (or the whole file if none).
mem_fm_body() {
  local file="$1"
  awk '
    NR==1 && $0!="---" { print; rest=1; next }
    rest { print; next }
    NR==1 && $0=="---" { inside=1; next }
    inside && $0=="---" { inside=0; rest=1; next }
    inside { next }
    { print }
  ' "$file"
}

# mem_fm_emit — emit a frontmatter block from key=value args on stdout.
#   Usage: mem_fm_emit id="$id" timestamp="$ts" ...
mem_fm_emit() {
  printf -- '---\n'
  local kv k v
  for kv in "$@"; do
    k="${kv%%=*}"
    v="${kv#*=}"
    printf '%s: %s\n' "$k" "$v"
  done
  printf -- '---\n'
}

# mem_fm_has_tag <file> <tag>
#   Exit 0 if the frontmatter tags: [...] list contains <tag>.
mem_fm_has_tag() {
  local file="$1" tag="$2" tags
  tags="$(mem_fm_get "$file" tags)"
  [ -n "$tags" ] || return 1
  # Strip brackets and split
  tags="${tags#[}"; tags="${tags%]}"
  local IFS=','
  # shellcheck disable=SC2086
  set -- $tags
  for t in "$@"; do
    t="${t## }"; t="${t%% }"
    [ "$t" = "$tag" ] && return 0
  done
  return 1
}

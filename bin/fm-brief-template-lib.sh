# shellcheck shell=bash
# Brief template library for bin/fm-brief.sh --template.
#
# Templates are data, not code: each family lives in its own directory under
# templates/briefs/<family>/ with a manifest.json and plain-text template files.
# A family describes one project's release or recurring briefs, so adding a
# family needs no change in bin/. The manifest owns:
#   project          project clone name under $FM_HOME/projects (also the default
#                    repo when the caller omits <repo-name>)
#   size_profile     path, relative to that project clone, of the JSON profile
#   profile_fields   object mapping placeholder key -> dot path in the profile
#                    JSON; every mapped scalar is required at scaffold time and
#                    becomes {{profile.<key>}}
#   templates        object mapping template name -> {title, body,
#                    requires_budget, required_headings}; body names a file in
#                    the same family directory.
# Template files expand these placeholders:
#   {{profile.<key>}}   required scalar from the project clone's size profile
#   {{task_id}}         the scaffolded task id
#   {{repo}}            the resolved project name or checkout path
#   {{include:<file>}}  a whole line naming a file in the same family directory;
#                       includes nest up to 8 levels.
# A template with requires_budget true refuses to scaffold without at least one
# --budget. Every required_headings entry must appear as an exact line in the
# expanded body. Unknown or duplicate template names, missing or invalid
# profiles, missing profile fields, unresolved {{...}} placeholders, and
# missing required headings are refused before bin/fm-brief.sh creates a brief.
# Single-brace tokens such as {TASK} are not template placeholders; firstmate
# still fills {TASK} after scaffolding, just as on any other brief.

fm_brief_template_fail() {
  printf 'error: %s\n' "$*" >&2
}

# Literal all-occurrences replacement without glob, regex, or replacement-string
# interpretation, so profile values may contain any shell-safe text.
fm_brief_template_replace() {  # <text> <needle> <replacement>
  local text=$1 needle=$2 replacement=$3 out=
  while :; do
    case "$text" in
      *"$needle"*)
        out="$out${text%%"$needle"*}$replacement"
        text=${text#*"$needle"}
        ;;
      *)
        printf '%s%s' "$out" "$text"
        return 0
        ;;
    esac
  done
}

# Render one template file to stdout, expanding standalone include lines and
# substituting the placeholder tables built by fm_brief_template_prepare.
fm_brief_template_render_file() {  # <family-dir> <file> <depth>
  local dir=$1 file=$2 depth=$3 full line include rendered i
  if [ "$depth" -gt 8 ]; then
    fm_brief_template_fail "template include nesting exceeded 8 levels at $file"
    return 1
  fi
  case "$file" in
    ''|*/*|*'..'*|*[!A-Za-z0-9._-]*)
      fm_brief_template_fail "invalid template file name: $file"
      return 1
      ;;
  esac
  full="$dir/$file"
  if [ ! -f "$full" ] || [ -L "$full" ]; then
    fm_brief_template_fail "template file not found: $full"
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      '{{include:'*'}}')
        include=${line#'{{include:'}
        include=${include%'}}'}
        fm_brief_template_render_file "$dir" "$include" $((depth + 1)) || return 1
        ;;
      *)
        rendered=$line
        i=0
        while [ "$i" -lt "${#FM_BRIEF_TEMPLATE_NEEDLES[@]}" ]; do
          case "$rendered" in
            *"${FM_BRIEF_TEMPLATE_NEEDLES[$i]}"*)
              rendered=$(fm_brief_template_replace "$rendered" \
                "${FM_BRIEF_TEMPLATE_NEEDLES[$i]}" "${FM_BRIEF_TEMPLATE_REPLACEMENTS[$i]}") || return 1
              ;;
          esac
          i=$((i + 1))
        done
        printf '%s\n' "$rendered"
        ;;
    esac
  done < "$full"
}

# Resolve and render a named template into the FM_BRIEF_TEMPLATE_* globals.
# On failure, prints an error and returns 1 without touching the brief.
fm_brief_template_prepare() {  # <name> <task-id> <repo> <fm-home> <code-root> <has-budget>
  local name=$1 task_id=$2 repo=$3 home=$4 root=$5 has_budget=$6
  local template_root="$root/templates/briefs"
  local manifest found_manifest count=0 family_dir body project profile_rel
  local requires_budget heading rendered_body unresolved
  local repo_name clone profile key path value fields_found=0

  for manifest in "$template_root"/*/manifest.json; do
    [ -f "$manifest" ] || continue
    if jq -e --arg name "$name" \
      '(.templates | type == "object") and (.templates | has($name))' "$manifest" >/dev/null 2>&1; then
      count=$((count + 1))
      found_manifest=$manifest
    fi
  done
  if [ "$count" -eq 0 ]; then
    fm_brief_template_fail "unknown brief template '$name' (searched $template_root/*/manifest.json)"
    return 1
  fi
  if [ "$count" -gt 1 ]; then
    fm_brief_template_fail "brief template '$name' is defined by more than one manifest under $template_root"
    return 1
  fi
  manifest=$found_manifest
  family_dir=${manifest%/manifest.json}

  if ! jq -e --arg name "$name" '
    (.templates[$name] | type == "object")
    and (.templates[$name].body | type == "string")
    and ((.templates[$name].requires_budget // false) | type == "boolean")
    and ((.templates[$name].required_headings // []) | type == "array")
    and (.project | type == "string" and length > 0)
    and (.size_profile | type == "string" and length > 0)
    and (.profile_fields | type == "object" and length > 0)
  ' "$manifest" >/dev/null 2>&1; then
    fm_brief_template_fail "template manifest $manifest is malformed for template '$name'"
    return 1
  fi

  body=$(jq -r --arg name "$name" '.templates[$name].body' "$manifest") || {
    fm_brief_template_fail "could not read template body from $manifest"
    return 1
  }
  project=$(jq -r '.project' "$manifest") || return 1
  profile_rel=$(jq -r '.size_profile' "$manifest") || return 1
  requires_budget=$(jq -r --arg name "$name" '.templates[$name].requires_budget // false' "$manifest") || return 1

  if [ "$requires_budget" = true ] && [ "$has_budget" -ne 1 ]; then
    fm_brief_template_fail "template '$name' requires at least one --budget; refusing to scaffold a deploy brief without budgets"
    return 1
  fi

  case "$profile_rel" in
    /*|*'..'*)
      fm_brief_template_fail "template manifest $manifest has an invalid size_profile path: $profile_rel"
      return 1
      ;;
  esac

  repo_name=$repo
  [ -n "$repo_name" ] || repo_name=$project
  clone=
  if [ -d "$repo_name" ]; then
    clone=$(CDPATH='' cd -- "$repo_name" && pwd -P) || {
      fm_brief_template_fail "cannot resolve project checkout: $repo_name"
      return 1
    }
  elif [ -d "$home/projects/$repo_name" ]; then
    clone=$(CDPATH='' cd -- "$home/projects/$repo_name" && pwd -P) || {
      fm_brief_template_fail "cannot resolve project checkout: $home/projects/$repo_name"
      return 1
    }
  elif [ -d "$home/$repo_name" ]; then
    clone=$(CDPATH='' cd -- "$home/$repo_name" && pwd -P) || {
      fm_brief_template_fail "cannot resolve project checkout: $home/$repo_name"
      return 1
    }
  else
    fm_brief_template_fail "cannot find project clone for template '$name': pass '$project' or its checkout path (looked for '$repo_name' and '$home/projects/$repo_name')"
    return 1
  fi

  profile="$clone/$profile_rel"
  if [ ! -f "$profile" ] || [ -L "$profile" ]; then
    fm_brief_template_fail "size profile not found for template '$name': $profile"
    return 1
  fi
  if ! jq -e 'type == "object"' "$profile" >/dev/null 2>&1; then
    fm_brief_template_fail "size profile is not a JSON object: $profile"
    return 1
  fi

  FM_BRIEF_TEMPLATE_NEEDLES=()
  FM_BRIEF_TEMPLATE_REPLACEMENTS=()
  FM_BRIEF_TEMPLATE_NEEDLES+=("{{task_id}}")
  FM_BRIEF_TEMPLATE_REPLACEMENTS+=("$task_id")
  FM_BRIEF_TEMPLATE_NEEDLES+=("{{repo}}")
  FM_BRIEF_TEMPLATE_REPLACEMENTS+=("$repo_name")

  while IFS=$'\t' read -r key path; do
    [ -n "$key$path" ] || continue
    case "$key" in
      ''|*[!A-Za-z0-9._-]*)
        fm_brief_template_fail "template manifest $manifest has an invalid profile_fields key: $key"
        return 1
        ;;
    esac
    if [ -z "$path" ]; then
      fm_brief_template_fail "template manifest $manifest has an empty profile_fields path for '$key'"
      return 1
    fi
    if ! value=$(jq -r --arg p "$path" '
      getpath($p | split(".")) as $v
      | if $v == null then error("missing profile field")
        elif (($v | type) == "object") or (($v | type) == "array") then error("non-scalar profile field")
        else $v end
    ' "$profile" 2>/dev/null); then
      fm_brief_template_fail "size profile $profile is missing scalar field '$key' at path '$path'"
      return 1
    fi
    if [ -z "$value" ]; then
      fm_brief_template_fail "size profile $profile field '$key' at path '$path' is empty"
      return 1
    fi
    FM_BRIEF_TEMPLATE_NEEDLES+=("{{profile.$key}}")
    FM_BRIEF_TEMPLATE_REPLACEMENTS+=("$value")
    fields_found=$((fields_found + 1))
  done <<< "$(jq -r '.profile_fields | to_entries[] | "\(.key)\t\(.value)"' "$manifest" 2>/dev/null)"
  if [ "$fields_found" -eq 0 ]; then
    fm_brief_template_fail "template manifest $manifest has no readable profile_fields"
    return 1
  fi

  if ! rendered_body=$(fm_brief_template_render_file "$family_dir" "$body" 0); then
    return 1
  fi
  unresolved=$(printf '%s\n' "$rendered_body" | grep -nF '{{' | head -n 1 || true)
  if [ -n "$unresolved" ]; then
    fm_brief_template_fail "template '$name' has an unresolved placeholder: $unresolved"
    return 1
  fi

  while IFS= read -r heading; do
    [ -n "$heading" ] || continue
    if ! printf '%s\n' "$rendered_body" | grep -Fx -- "$heading" >/dev/null 2>&1; then
      fm_brief_template_fail "template '$name' is missing required heading: $heading"
      return 1
    fi
  done <<< "$(jq -r --arg name "$name" '.templates[$name].required_headings // [] | .[]' "$manifest" 2>/dev/null)"

  FM_BRIEF_TEMPLATE_PROJECT=$project
  FM_BRIEF_TEMPLATE_REPO=$repo_name
  FM_BRIEF_TEMPLATE_BODY=$rendered_body
  export FM_BRIEF_TEMPLATE_PROJECT FM_BRIEF_TEMPLATE_REPO FM_BRIEF_TEMPLATE_BODY
  return 0
}

#!/usr/bin/env bash
set -euo pipefail

CONTEXT="${1:?Missing context name}"
TARGET_PATH="${2:?Missing target WAR or webapp path}"
ZIP_PASS="${3:-}"
ZIP_DIR="/tmp/cleanaddress_zips"
CONF_STAGE_DIR="/build_cleanaddress_conf"
MARKER="# CLEAN_Address STARTS HERE"

mkdir -p "$CONF_STAGE_DIR"

extract_zip() {
  local archive="$1"
  local dest="$2"
  local pass="${3:-}"
  mkdir -p "$dest"

  if command -v 7zz >/dev/null 2>&1; then
    7zz x ${pass:+"-p${pass}"} -y "$archive" "-o${dest}" >/dev/null
  elif command -v 7z >/dev/null 2>&1; then
    7z x ${pass:+"-p${pass}"} -y "$archive" "-o${dest}" >/dev/null
  elif command -v 7za >/dev/null 2>&1; then
    7za x ${pass:+"-p${pass}"} -y "$archive" "-o${dest}" >/dev/null
  elif [[ -n "$pass" ]] && unzip -P "$pass" -o -q "$archive" -d "$dest" 2>/dev/null; then
    :
  elif [[ -z "$pass" ]] && unzip -o -q "$archive" -d "$dest" 2>/dev/null; then
    :
  else
    rm -rf "${dest:?}"/*
    bsdtar ${pass:+--passphrase "$pass"} -xf "$archive" -C "$dest"
  fi
}

# Convert a numeric dot-separated version (e.g. "9.27.2.1" or "9.37") into an
# 8-segment, 16-digit zero-padded canonical key so semantic comparisons hold:
#   9.37     == 9.37.0   == 9.37.0.0
#   9.27.2.1 <  9.27.2.2 <  9.27.3
#   9.9      <  9.10     <  9.37
version_to_key() {
  local v="$1"
  awk -v ver="$v" 'BEGIN {
    n = split(ver, parts, ".")
    max_seg = 8
    out = ""
    for (i = 1; i <= max_seg; i++) {
      seg = (i <= n && parts[i] ~ /^[0-9]+$/) ? parts[i] : "0"
      padded = substr("0000000000000000" seg, length(seg) + 1)
      out = (i == 1) ? padded : out "." padded
    }
    print out
  }'
}

key_lt() {
  local LC_ALL=C
  [[ "$1" < "$2" ]]
}

extract_leading_version() {
  local s="$1"
  echo "$s" | sed -nE 's/^([0-9]+(\.[0-9]+)*).*/\1/p'
}

# Stage and validate clnaddrd.ini if present in volumes/cleanaddress/
stage_clnaddrd_ini() {
  local classes_dir="${1:-}"
  local ini_src=""
  ini_src="$(find "$ZIP_DIR" -maxdepth 1 -type f -iname 'clnaddrd.ini' | head -n 1)"

  if [[ -z "$ini_src" || ! -f "$ini_src" ]]; then
    echo "[cleanaddress] No clnaddrd.ini found in volumes/cleanaddress/; skipping ini copy."
    return 0
  fi

  echo "[cleanaddress] Found clnaddrd.ini; staging to /usr/local/tomcat/conf/clnaddrd.ini and WEB-INF/classes/..."
  tr -d '\r' < "$ini_src" > "${CONF_STAGE_DIR}/clnaddrd.ini"
  chmod 0644 "${CONF_STAGE_DIR}/clnaddrd.ini"

  if [[ -n "$classes_dir" && -d "$classes_dir" ]]; then
    cp -p "${CONF_STAGE_DIR}/clnaddrd.ini" "${classes_dir}/clnaddrd.ini"
  fi

  # Validate recommended Banner 9 suggestion list parameters
  check_ini_param() {
    local key="$1"
    local expected="$2"
    local val
    val=$(awk -F'=' -v k="$key" '
      /^[[:space:]]*#/ { next }
      {
        lhs = $1
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", lhs)
        if (tolower(lhs) == tolower(k)) {
          rhs = $2
          sub(/#.*/, "", rhs)
          gsub(/^[[:space:]]+|[[:space:]]+$/, "", rhs)
          val = rhs
        }
      }
      END { print val }
    ' "${CONF_STAGE_DIR}/clnaddrd.ini")

    if [[ "$expected" == "nonzero" ]]; then
      if [[ -z "$val" || "$val" == "0" ]]; then
        echo "[cleanaddress] WARNING: clnaddrd.ini '${key}' is '${val:-unset}' (Banner 9 guides recommend ErrorSuggestCount = 10)." >&2
      fi
    elif [[ "$val" != "$expected" ]]; then
      echo "[cleanaddress] WARNING: clnaddrd.ini '${key}' is '${val:-unset}' (Banner 9 guides recommend ${key} = ${expected})." >&2
    fi
  }

  check_ini_param "ErrorSuggestCount" "nonzero"
  check_ini_param "VerboseSuggestList" "1"
  check_ini_param "IncludeSuggestHeader" "1"
}

# ==============================================================================
# 1. Banner Admin Common (BannerAdmin.ws plugins)
# ==============================================================================
if [[ "$CONTEXT" == "admincommon" ]]; then
  WEBAPP_DIR="$TARGET_PATH"
  LIB_DIR="${WEBAPP_DIR}/WEB-INF/lib"
  CLASSES_DIR="${WEBAPP_DIR}/WEB-INF/classes"
  CONFIG_PROPS="${CLASSES_DIR}/config.properties"

  if [[ ! -d "$LIB_DIR" || ! -f "$CONFIG_PROPS" ]]; then
    echo "[cleanaddress] ERROR: Expected unpacked BannerAdmin.ws at $WEBAPP_DIR" >&2
    exit 1
  fi

  stage_clnaddrd_ini "$CLASSES_DIR"

  # Pick the highest-version clnbannerpages* archive available
  ZIP_FILE=""
  BEST_ADMIN_KEY=""
  BEST_ADMIN_SCORE=-1
  while IFS= read -r -d '' cand; do
    base="$(basename "$cand")"
    base_lc="$(printf '%s' "$base" | tr '[:upper:]' '[:lower:]')"
    no_ext="${base_lc%.zip}"
    rem="${no_ext#clnbannerpages}"
    rem="${rem#_}"
    rem="${rem#-}"
    cver="$(extract_leading_version "$rem")"
    [[ -z "$cver" ]] && cver="0"
    ckey="$(version_to_key "$cver")"
    cscore=0
    [[ "$rem" == "$cver" ]] && cscore=10
    if [[ -z "$BEST_ADMIN_KEY" ]] || key_lt "$BEST_ADMIN_KEY" "$ckey" || { [[ "$ckey" == "$BEST_ADMIN_KEY" ]] && (( cscore > BEST_ADMIN_SCORE )); }; then
      BEST_ADMIN_KEY="$ckey"
      BEST_ADMIN_SCORE=$cscore
      ZIP_FILE="$cand"
    fi
  done < <(find "$ZIP_DIR" -maxdepth 1 -type f -iname 'clnbannerpages*' -print0 | LC_ALL=C sort -z)

  if [[ -z "$ZIP_FILE" ]]; then
    echo "[cleanaddress] ERROR: No clnbannerpages*.zip found in volumes/cleanaddress/ for admincommon." >&2
    exit 1
  fi

  echo "[cleanaddress] Using Admin plugins archive: $(basename "$ZIP_FILE")"

  WORK_DIR="$(mktemp -d /tmp/cleanaddress_admin.XXXXXX)"
  trap 'rm -rf "$WORK_DIR"' EXIT

  extract_zip "$ZIP_FILE" "$WORK_DIR/outer" "$ZIP_PASS"

  # Remove any stale Runner EDQ plugin jars from WEB-INF/lib
  rm -f "${LIB_DIR}/com.runnertech.ext."*.jar "${LIB_DIR}/clnaddr.ext."*.jar

  # Always include core 'clnaddr' plus configured modules from Makefile.local
  RAW_MODULES="clnaddr ${CLEANADDRESS_ADMIN_MODULES:-finaid finance general payroll student}"
  declare -A SEEN_MODS=()
  COPIED_COUNT=0

  for mod in ${RAW_MODULES//,/ }; do
    mod_lc="$(printf '%s' "$mod" | tr '[:upper:]' '[:lower:]')"
    [[ -z "$mod_lc" || -n "${SEEN_MODS[$mod_lc]:-}" ]] && continue
    SEEN_MODS[$mod_lc]=1

    case "$mod_lc" in
      clnaddr) ZIP_PATTERN="release-Admin-CLNADDR-*.zip" ;;
      alumni)  ZIP_PATTERN="release-Admin-CLNAlumniExt-*.zip" ;;
      finaid)  ZIP_PATTERN="release-Admin-CLNFinAidExt-*.zip" ;;
      finance) ZIP_PATTERN="release-Admin-CLNFinanceExt-*.zip" ;;
      general) ZIP_PATTERN="release-Admin-CLNGeneralExt-*.zip" ;;
      name)    ZIP_PATTERN="release-Admin-CLNNameExt-*.zip" ;;
      payroll) ZIP_PATTERN="release-Admin-CLNPayrollExt-*.zip" ;;
      student) ZIP_PATTERN="release-Admin-CLNStudentExt-*.zip" ;;
      *)
        echo "[cleanaddress] ERROR: Unknown module '${mod_lc}' in CLEANADDRESS_ADMIN_MODULES." >&2
        exit 1
        ;;
    esac

    MOD_ZIP="$(find "$WORK_DIR/outer" -type f -iname "$ZIP_PATTERN" | head -n 1)"
    if [[ -z "$MOD_ZIP" ]]; then
      echo "[cleanaddress] ERROR: Module archive matching '${ZIP_PATTERN}' not found inside $(basename "$ZIP_FILE")" >&2
      exit 1
    fi

    MOD_DEST="${WORK_DIR}/mod_${mod_lc}"
    extract_zip "$MOD_ZIP" "$MOD_DEST" ""

    while IFS= read -r -d '' jar_path; do
      cp "$jar_path" "$LIB_DIR/"
      chmod 0644 "${LIB_DIR}/$(basename "$jar_path")"
      echo "[cleanaddress] Installed $(basename "$jar_path") -> $LIB_DIR/"
      COPIED_COUNT=$((COPIED_COUNT + 1))
    done < <(find "$MOD_DEST" -type f -iname '*.jar' -print0)
  done

  if [[ "$COPIED_COUNT" -eq 0 ]]; then
    echo "[cleanaddress] ERROR: No plugin .jar files were installed for admincommon." >&2
    exit 1
  fi

  # Register com.runnertech.ext in config.properties
  sed -i 's/\r$//' "$CONFIG_PROPS"
  if grep -qE '^[[:space:]]*plugins[[:space:]]*=' "$CONFIG_PROPS"; then
    if ! grep -E '^[[:space:]]*plugins[[:space:]]*=' "$CONFIG_PROPS" | grep -qF 'com.runnertech.ext'; then
      if grep -qE '^[[:space:]]*plugins[[:space:]]*=[[:space:]]*$' "$CONFIG_PROPS"; then
        sed -i -E 's|^([[:space:]]*plugins[[:space:]]*=).*|\1com.runnertech.ext|' "$CONFIG_PROPS"
      else
        sed -i -E 's|^([[:space:]]*plugins[[:space:]]*=.*[^[:space:]])[[:space:]]*$|\1,com.runnertech.ext|' "$CONFIG_PROPS"
      fi
    fi
  else
    TMP_PROPS="$(mktemp)"
    {
      echo "##############################"
      echo "# Plugins Definition"
      echo "##############################"
      echo "plugins=com.runnertech.ext"
      echo ""
      cat "$CONFIG_PROPS"
    } > "$TMP_PROPS"
    cat "$TMP_PROPS" > "$CONFIG_PROPS"
    rm -f "$TMP_PROPS"
  fi
  chmod 0644 "$CONFIG_PROPS"

  echo "[cleanaddress] Successfully integrated CLEAN_Address Admin plugins ($COPIED_COUNT jars) into $WEBAPP_DIR."
  exit 0
fi

# ==============================================================================
# 2. Banner 9 Self-Service (general_ss, sss)
# ==============================================================================
WAR_FILE="$TARGET_PATH"
if [[ ! -f "$WAR_FILE" ]]; then
  echo "[cleanaddress] ERROR: WAR file not found at $WAR_FILE" >&2
  exit 1
fi

stage_clnaddrd_ini ""

if { unzip -p "$WAR_FILE" assets/manifest.properties 2>/dev/null || true; } | grep -qF "$MARKER"; then
  echo "[cleanaddress] $WAR_FILE already contains CLEAN_Address integration; skipping."
  exit 0
fi

extract_war_version() {
  local war="$1"
  local ver=""
  local path

  for path in "WEB-INF/classes/META-INF/grails.build.info" "META-INF/grails.build.info"; do
    ver=$({ unzip -p "$war" "$path" 2>/dev/null || true; } \
      | tr -d '\r' \
      | awk -F'=' '/^[[:space:]]*info\.app\.version[[:space:]]*=/ {gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit}')
    if [[ -n "$ver" && "$ver" != "unspecified" ]]; then
      echo "$ver"
      return 0
    fi
  done

  for path in "WEB-INF/application.properties" "WEB-INF/classes/application.properties"; do
    ver=$({ unzip -p "$war" "$path" 2>/dev/null || true; } \
      | tr -d '\r' \
      | awk -F'=' '/^[[:space:]]*app\.version[[:space:]]*=/ {gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit}')
    if [[ -n "$ver" && "$ver" != "unspecified" ]]; then
      echo "$ver"
      return 0
    fi
  done

  ver=$({ unzip -p "$war" "META-INF/MANIFEST.MF" 2>/dev/null || true; } \
    | tr -d '\r' \
    | awk -F':' '/^(Grails-App-Version|Banner-App-Version|Implementation-Version|Specification-Version):/ {gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit}')
  if [[ -n "$ver" && "$ver" != "unspecified" ]]; then
    echo "$ver"
    return 0
  fi

  return 1
}

RAW_VERSION="$(extract_war_version "$WAR_FILE" || true)"
WAR_CLEAN_VER="$(extract_leading_version "$RAW_VERSION")"
if [[ -z "$RAW_VERSION" || -z "$WAR_CLEAN_VER" ]]; then
  echo "[cleanaddress] ERROR: Unable to detect numeric Banner version inside $WAR_FILE (found: '${RAW_VERSION:-none}')" >&2
  exit 1
fi

WAR_MAJOR="${WAR_CLEAN_VER%%.*}"
WAR_KEY="$(version_to_key "$WAR_CLEAN_VER")"
echo "[cleanaddress] Detected $CONTEXT WAR version: $RAW_VERSION"

case "$CONTEXT" in
  general_ss)
    PREFIXES=("clnaddrssb_" "clnbannerssb_" "clnaddr_general_ssb_")
    ;;
  sss)
    PREFIXES=("clnaddr_student_ssb_" "clnaddrstudentssb_")
    ;;
  *)
    echo "[cleanaddress] Context '$CONTEXT' is not configured for CLEAN_Address; skipping."
    exit 0
    ;;
esac

# Scan candidate archives:
#   1. Prefer an exact semantic version match (e.g. 9.37 == 9.37.0).
#   2. If no exact match exists (such as after an Ellucian out-of-band patch
#      where Runner EDQ did not issue a new archive), fall back to the highest
#      available archive version <= the WAR version within the same major release.
BEST_EXACT_FILE=""
BEST_EXACT_VER=""
BEST_EXACT_SCORE=-1

BEST_PREV_FILE=""
BEST_PREV_VER=""
BEST_PREV_KEY=""
BEST_PREV_SCORE=-1

NEWER_FILES=()

while IFS= read -r -d '' cand_path; do
  base="$(basename "$cand_path")"
  base_lc="$(printf '%s' "$base" | tr '[:upper:]' '[:lower:]')"
  [[ "$base_lc" == "clnaddrd.ini" ]] && continue

  no_ext="$base_lc"
  if [[ "$no_ext" == *.zip ]]; then
    no_ext="${no_ext%.zip}"
  fi

  cand_ver=""
  rem=""
  p_idx=0
  matched_p_idx=0
  for prefix in "${PREFIXES[@]}"; do
    p_idx=$((p_idx + 1))
    if [[ "$no_ext" == "${prefix}"* ]]; then
      rem="${no_ext#${prefix}}"
      cand_ver="$(extract_leading_version "$rem")"
      matched_p_idx=$p_idx
      break
    fi
  done

  [[ -z "$cand_ver" ]] && continue
  cand_major="${cand_ver%%.*}"
  [[ "$cand_major" != "$WAR_MAJOR" ]] && continue

  cand_key="$(version_to_key "$cand_ver")"

  # Tie-breaker score when two files share the same semantic version:
  #   +100 if exact literal match to WAR_CLEAN_VER
  #   +50  if filename has no extra suffix (prefers clean .zip over " (1).zip")
  #   +1..9 for primary prefix order
  score=$((10 - matched_p_idx))
  [[ "$cand_ver" == "$WAR_CLEAN_VER" ]] && score=$((score + 100))
  [[ "$rem" == "$cand_ver" ]] && score=$((score + 50))

  if [[ "$cand_key" == "$WAR_KEY" ]]; then
    if (( score > BEST_EXACT_SCORE )); then
      BEST_EXACT_SCORE=$score
      BEST_EXACT_FILE="$cand_path"
      BEST_EXACT_VER="$cand_ver"
    fi
  elif key_lt "$cand_key" "$WAR_KEY"; then
    if [[ -z "$BEST_PREV_KEY" ]] \
       || key_lt "$BEST_PREV_KEY" "$cand_key" \
       || { [[ "$cand_key" == "$BEST_PREV_KEY" ]] && (( score > BEST_PREV_SCORE )); }; then
      BEST_PREV_KEY="$cand_key"
      BEST_PREV_FILE="$cand_path"
      BEST_PREV_VER="$cand_ver"
      BEST_PREV_SCORE=$score
    fi
  else
    NEWER_FILES+=("$base")
  fi
done < <(find "$ZIP_DIR" -maxdepth 1 -type f -print0 | LC_ALL=C sort -z)

ZIP_FILE=""
MATCHED_VER=""
if [[ -n "$BEST_EXACT_FILE" ]]; then
  ZIP_FILE="$BEST_EXACT_FILE"
  MATCHED_VER="$BEST_EXACT_VER"
  echo "[cleanaddress] Found exact matching archive: $(basename "$ZIP_FILE") (version $MATCHED_VER)"
elif [[ -n "$BEST_PREV_FILE" ]]; then
  ZIP_FILE="$BEST_PREV_FILE"
  MATCHED_VER="$BEST_PREV_VER"
  echo "[cleanaddress] WARNING: No exact CLEAN_Address archive found for $CONTEXT $RAW_VERSION; falling back to closest previous version: $(basename "$ZIP_FILE") (version $MATCHED_VER)" >&2
else
  echo "[cleanaddress] ERROR: No matching or previous CLEAN_Address archive found in volumes/cleanaddress/ for $CONTEXT version $RAW_VERSION." >&2
  if [[ "${#NEWER_FILES[@]}" -gt 0 ]]; then
    echo "[cleanaddress] Note: Found newer archive(s) (${NEWER_FILES[*]}), which were skipped because their version exceeds WAR version $RAW_VERSION." >&2
  fi
  echo "[cleanaddress] Expected ${PREFIXES[0]}${WAR_CLEAN_VER}.zip (or an earlier ${WAR_MAJOR}.x release) in volumes/cleanaddress/." >&2
  exit 1
fi

WORK_DIR="$(mktemp -d /tmp/cleanaddress_ssb.XXXXXX)"
trap 'rm -rf "$WORK_DIR"' EXIT

extract_zip "$ZIP_FILE" "$WORK_DIR" "$ZIP_PASS"
chmod -R u+rwX,go+rX "$WORK_DIR"

PATCH_SCRIPT="$(find "$WORK_DIR" -type f -name 'config_clnbanner_ssb*.sh' ! -path '*/__MACOSX/*' | head -n 1)"
if [[ -z "$PATCH_SCRIPT" ]]; then
  echo "[cleanaddress] ERROR: config_clnbanner_ssb.sh not found inside $(basename "$ZIP_FILE")" >&2
  exit 1
fi

PATCH_DIR="$(dirname "$PATCH_SCRIPT")"
if [[ ! -d "$PATCH_DIR/assets" ]]; then
  ASSETS_DIR="$(find "$WORK_DIR" -type d -name 'assets' ! -path '*/__MACOSX/*' | head -n 1)"
  if [[ -n "$ASSETS_DIR" ]]; then
    PATCH_DIR="$(dirname "$ASSETS_DIR")"
  fi
fi

sed -i 's/\r$//' "$PATCH_SCRIPT"
sed -i 's|</dev/tty||g' "$PATCH_SCRIPT"
chmod +x "$PATCH_SCRIPT"

(
  cd "$PATCH_DIR"
  bash "$PATCH_SCRIPT" "$WAR_FILE"
)

rm -f "${WAR_FILE}-"*

if ! { unzip -p "$WAR_FILE" assets/manifest.properties 2>/dev/null || true; } | grep -qF "$MARKER"; then
  echo "[cleanaddress] ERROR: CLEAN_Address marker missing from $WAR_FILE assets/manifest.properties after patching." >&2
  exit 1
fi

echo "[cleanaddress] Successfully integrated CLEAN_Address ($MATCHED_VER -> WAR $RAW_VERSION) into $WAR_FILE."

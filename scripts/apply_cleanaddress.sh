#!/usr/bin/env bash
set -euo pipefail

CONTEXT="${1:?Missing context name}"
TARGET_PATH="${2:?Missing target WAR or webapp path}"
ZIP_PASS="${3:-${CLEANADDRESS_PASSWORD:-}}"
ZIP_DIR="${CLEANADDRESS_ZIPS_DIR:-/tmp/cleanaddress_zips}"
MARKER="# CLEAN_Address STARTS HERE"

extract_zip() {
  local archive="$1" dest="$2" pass="${3:-}"
  mkdir -p "$dest"
  if command -v bsdtar >/dev/null 2>&1; then
    bsdtar --no-same-owner --no-same-permissions ${pass:+--passphrase "$pass"} -xf "$archive" -C "$dest"
  else
    unzip ${pass:+-P "$pass"} -o -q "$archive" -d "$dest"
  fi
}

# Normalize version string: extract leading numeric dot-separated version and
# strip trailing .0 segments (so 9.37 == 9.37.0 and 9.27.2.0 == 9.27.2).
norm_ver() {
  printf '%s\n' "$1" | sed -nE 's/^([0-9]+(\.[0-9]+)*).*/\1/p' | sed -E 's/(\.0)+$//'
}

# Extract canonical major.minor family (e.g. "9.27.2.1" -> "9.27", "9.37" -> "9.37")
# so out-of-band patches fall back within the same release train without
# crossing feature releases (such as applying 9.37 onto a 9.38 WAR).
major_minor() {
  awk -F. '{ printf "%d.%d\n", ($1 + 0), ($2 + 0) }' <<< "$1"
}

# Validate optional reference clnaddrd.ini in volumes/cleanaddress/ at build time
# without copying it into Stage 2 (Tomcat communicates via Oracle JDBC; only the
# external clnaddrd daemon host or CLEAN_ADDRESS_BANNER_UE reads clnaddrd.ini).
validate_clnaddrd_ini() {
  local ini_src
  ini_src="$(find "$ZIP_DIR" -maxdepth 1 -type f -iname 'clnaddrd.ini' | head -n 1)"
  [[ -z "$ini_src" ]] && return 0

  echo "[cleanaddress] Validating reference clnaddrd.ini from volumes/cleanaddress/ (ensure these settings are active on the clnaddrd daemon host or CLEAN_ADDRESS_BANNER_UE)..."

  check_ini_param() {
    local key="$1" expected="$2" val
    val=$(tr -d '\r' < "$ini_src" | awk -F'=' -v k="$key" '
      /^[[:space:]]*#/ { next }
      {
        lhs = $1; gsub(/^[[:space:]]+|[[:space:]]+$/, "", lhs)
        if (tolower(lhs) == tolower(k)) {
          rhs = $2; sub(/#.*/, "", rhs); gsub(/^[[:space:]]+|[[:space:]]+$/, "", rhs)
          val = rhs
        }
      }
      END { print val }
    ')

    if [[ "$expected" == "nonzero" && ( -z "$val" || "$val" == "0" ) ]]; then
      echo "[cleanaddress] WARNING: clnaddrd.ini '${key}' is '${val:-unset}' (Banner 9 guides recommend ErrorSuggestCount = 10)." >&2
    elif [[ "$expected" != "nonzero" && "$val" != "$expected" ]]; then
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

  validate_clnaddrd_ini

  # Select highest-version clnbannerpages* archive, preferring clean filenames over "(1)" copies
  ADMIN_CANDIDATES=()
  while IFS= read -r -d '' cand_path; do
    base="$(basename "$cand_path")"
    no_ext="${base,,}"
    no_ext="${no_ext%.zip}"
    rem="${no_ext#clnbannerpages}"
    rem="${rem#_}"
    rem="${rem#-}"
    c_raw="$(printf '%s\n' "$rem" | sed -nE 's/^([0-9]+(\.[0-9]+)*).*/\1/p')"
    c_norm="$(norm_ver "${c_raw:-0}")"
    clean_flag=0; [[ -n "$c_raw" && "$rem" == "$c_raw" ]] && clean_flag=1
    ADMIN_CANDIDATES+=("$(printf '%s\t%d\t%s' "${c_norm:-0}" "$clean_flag" "$cand_path")")
  done < <(find "$ZIP_DIR" -maxdepth 1 -type f -iname 'clnbannerpages*' -print0)

  if [[ "${#ADMIN_CANDIDATES[@]}" -eq 0 ]]; then
    echo "[cleanaddress] ERROR: No clnbannerpages*.zip found in volumes/cleanaddress/ for admincommon." >&2
    exit 1
  fi

  BEST_ADMIN="$(printf '%s\n' "${ADMIN_CANDIDATES[@]}" | LC_ALL=C sort -t$'\t' -k1,1V -k2,2n | tail -n 1)"
  IFS=$'\t' read -r _ _ ZIP_FILE <<< "$BEST_ADMIN"
  echo "[cleanaddress] Using Admin plugins archive: $(basename "$ZIP_FILE")"

  WORK_DIR="$(mktemp -d /tmp/cleanaddress_admin.XXXXXX)"
  trap 'rm -rf "$WORK_DIR"' EXIT

  extract_zip "$ZIP_FILE" "$WORK_DIR/outer" "$ZIP_PASS"
  rm -f "${LIB_DIR}/com.runnertech.ext."*.jar "${LIB_DIR}/clnaddr.ext."*.jar

  RAW_MODULES="clnaddr ${CLEANADDRESS_ADMIN_MODULES:-finaid finance general payroll student}"
  declare -A SEEN_MODS=()
  COPIED_COUNT=0

  for mod in ${RAW_MODULES//,/ }; do
    mod_lc="${mod,,}"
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
      *) echo "[cleanaddress] ERROR: Unknown module '${mod_lc}' in CLEANADDRESS_ADMIN_MODULES." >&2; exit 1 ;;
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
      sed -i -E 's|^([[:space:]]*plugins[[:space:]]*=[[:space:]]*)$|\1com.runnertech.ext|; t; s|^([[:space:]]*plugins[[:space:]]*=.*[^[:space:]])[[:space:]]*$|\1,com.runnertech.ext|' "$CONFIG_PROPS"
    fi
  else
    printf '\n# Plugins Definition\nplugins=com.runnertech.ext\n' >> "$CONFIG_PROPS"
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

validate_clnaddrd_ini

if { unzip -p "$WAR_FILE" assets/manifest.properties 2>/dev/null || true; } | grep -qF "$MARKER"; then
  echo "[cleanaddress] $WAR_FILE already contains CLEAN_Address integration; skipping."
  exit 0
fi

extract_war_version() {
  local war="$1" ver="" path
  for path in "WEB-INF/classes/META-INF/grails.build.info" "META-INF/grails.build.info"; do
    ver=$({ unzip -p "$war" "$path" 2>/dev/null || true; } | tr -d '\r' \
      | awk -F'=' '/^[[:space:]]*info\.app\.version[[:space:]]*=/ {gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit}')
    [[ -n "$ver" && "$ver" != "unspecified" ]] && { echo "$ver"; return 0; }
  done
  for path in "WEB-INF/application.properties" "WEB-INF/classes/application.properties"; do
    ver=$({ unzip -p "$war" "$path" 2>/dev/null || true; } | tr -d '\r' \
      | awk -F'=' '/^[[:space:]]*app\.version[[:space:]]*=/ {gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit}')
    [[ -n "$ver" && "$ver" != "unspecified" ]] && { echo "$ver"; return 0; }
  done
  ver=$({ unzip -p "$war" "META-INF/MANIFEST.MF" 2>/dev/null || true; } | tr -d '\r' \
    | awk -F':' '/^(Grails-App-Version|Banner-App-Version|Implementation-Version|Specification-Version):/ {gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit}')
  [[ -n "$ver" && "$ver" != "unspecified" ]] && { echo "$ver"; return 0; }
  return 1
}

RAW_VERSION="$(extract_war_version "$WAR_FILE" || true)"
WAR_NORM="$(norm_ver "$RAW_VERSION")"
if [[ -z "$RAW_VERSION" || -z "$WAR_NORM" ]]; then
  echo "[cleanaddress] ERROR: Unable to detect numeric Banner version inside $WAR_FILE (found: '${RAW_VERSION:-none}')" >&2
  exit 1
fi
WAR_FAMILY="$(major_minor "$WAR_NORM")"
echo "[cleanaddress] Detected $CONTEXT WAR version: $RAW_VERSION (release family ${WAR_FAMILY}.x)"

case "$CONTEXT" in
  general_ss) PREFIXES=("clnaddrssb_" "clnbannerssb_" "clnaddr_general_ssb_") ;;
  sss)        PREFIXES=("clnaddr_student_ssb_" "clnaddrstudentssb_") ;;
  *)          echo "[cleanaddress] Context '$CONTEXT' is not configured for CLEAN_Address; skipping."; exit 0 ;;
esac

# Select exact match or closest previous patch release (<= WAR_NORM within the
# same major.minor family, e.g. 9.27.* or 9.37.*) via GNU sort -V.
NEWER_FILES=()
OTHER_FAMILY_FILES=()
CANDIDATES=()

while IFS= read -r -d '' cand_path; do
  base="$(basename "$cand_path")"
  no_ext="${base,,}"
  no_ext="${no_ext%.zip}"
  [[ "$no_ext" == "clnaddrd.ini" ]] && continue

  cand_raw="" rem="" p_rank=0 idx=0
  for prefix in "${PREFIXES[@]}"; do
    idx=$((idx + 1))
    if [[ "$no_ext" == "${prefix}"* ]]; then
      rem="${no_ext#${prefix}}"
      cand_raw="$(printf '%s\n' "$rem" | sed -nE 's/^([0-9]+(\.[0-9]+)*).*/\1/p')"
      p_rank=$((10 - idx))
      break
    fi
  done

  cand_norm="$(norm_ver "$cand_raw")"
  [[ -z "$cand_norm" ]] && continue

  cand_family="$(major_minor "$cand_norm")"
  if [[ "$cand_family" != "$WAR_FAMILY" ]]; then
    OTHER_FAMILY_FILES+=("$base")
    continue
  fi

  if printf '%s\n%s\n' "$cand_norm" "$WAR_NORM" | LC_ALL=C sort -V -C; then
    clean_flag=0; [[ "$rem" == "$cand_raw" ]] && clean_flag=1
    exact_str=0; [[ "$cand_raw" == "$RAW_VERSION" ]] && exact_str=1
    CANDIDATES+=("$(printf '%s\t%d\t%d\t%d\t%s\t%s' "$cand_norm" "$exact_str" "$clean_flag" "$p_rank" "$cand_raw" "$cand_path")")
  else
    NEWER_FILES+=("$base")
  fi
done < <(find "$ZIP_DIR" -maxdepth 1 -type f -print0)

if [[ "${#CANDIDATES[@]}" -eq 0 ]]; then
  echo "[cleanaddress] ERROR: No matching ${WAR_FAMILY}.x CLEAN_Address archive found in volumes/cleanaddress/ for $CONTEXT version $RAW_VERSION." >&2
  [[ "${#NEWER_FILES[@]}" -gt 0 ]] && echo "[cleanaddress] Note: Skipped newer ${WAR_FAMILY}.x archive(s) (${NEWER_FILES[*]}) exceeding WAR version $RAW_VERSION." >&2
  [[ "${#OTHER_FAMILY_FILES[@]}" -gt 0 ]] && echo "[cleanaddress] Note: Skipped archive(s) from other major.minor feature releases (${OTHER_FAMILY_FILES[*]})." >&2
  echo "[cleanaddress] Expected ${PREFIXES[0]}${RAW_VERSION}.zip (or an earlier ${WAR_FAMILY}.x patch release) in volumes/cleanaddress/." >&2
  exit 1
fi

BEST_ROW="$(printf '%s\n' "${CANDIDATES[@]}" | LC_ALL=C sort -t$'\t' -k1,1V -k2,2n -k3,3n -k4,4n | tail -n 1)"
IFS=$'\t' read -r MATCHED_NORM _ _ _ MATCHED_VER ZIP_FILE <<< "$BEST_ROW"

if [[ "$MATCHED_NORM" == "$WAR_NORM" ]]; then
  echo "[cleanaddress] Found exact matching archive: $(basename "$ZIP_FILE") (version $MATCHED_VER)"
else
  echo "[cleanaddress] WARNING: No exact CLEAN_Address archive found for $CONTEXT $RAW_VERSION; falling back to closest ${WAR_FAMILY}.x version: $(basename "$ZIP_FILE") (version $MATCHED_VER)" >&2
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
  [[ -n "$ASSETS_DIR" ]] && PATCH_DIR="$(dirname "$ASSETS_DIR")"
fi

sed -i 's/\r$//; s|</dev/tty||g' "$PATCH_SCRIPT"
chmod +x "$PATCH_SCRIPT"

# Run config_clnbanner_ssb.sh as a black box while intercepting its redundant
# ~300 MB WAR backup copy inside the disposable builder stage.
REAL_CP="$(command -v cp)"
mkdir -p "$WORK_DIR/bin"
cat > "$WORK_DIR/bin/cp" <<EOF
#!/usr/bin/env bash
for arg in "\$@"; do
  if [[ "\$arg" == "\$CLEANADDRESS_TARGET_WAR" ]]; then
    echo "[cleanaddress] Skipping redundant WAR backup copy in builder stage."
    exit 0
  fi
done
exec "$REAL_CP" "\$@"
EOF
chmod +x "$WORK_DIR/bin/cp"

(
  cd "$PATCH_DIR"
  PATH="$WORK_DIR/bin:$PATH" CLEANADDRESS_TARGET_WAR="$WAR_FILE" bash "$PATCH_SCRIPT" "$WAR_FILE"
)

rm -f "${WAR_FILE}-"*

if ! { unzip -p "$WAR_FILE" assets/manifest.properties 2>/dev/null || true; } | grep -qF "$MARKER"; then
  echo "[cleanaddress] ERROR: CLEAN_Address marker missing from $WAR_FILE assets/manifest.properties after patching." >&2
  exit 1
fi

echo "[cleanaddress] Successfully integrated CLEAN_Address ($MATCHED_VER -> WAR $RAW_VERSION) into $WAR_FILE."

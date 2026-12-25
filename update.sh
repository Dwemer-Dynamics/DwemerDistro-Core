#!/bin/bash
# Enhanced update script with minimal output

# Drain the persistent Assistant before replacing any helper it attests. The root API
# owns a separate gate for the entire update, so auto-connect cannot restart it midway.
if [ "${DDISTRO_ASSISTANT_MAINTENANCE:-}" != 1 ] && [ -x /usr/local/bin/ddistro_api ] \
    && [ -d /var/lib/dwemerdistro/assistant/agent ]; then
    exec /usr/bin/python3 /home/dwemer/dwemerdistro/bin/ddistro_api maintenance /bin/bash "$0" "$@"
fi

# Simple color palette
GREEN='\033[0;32m'
RED='\033[1;31m'
BOLD='\033[1m'
NC='\033[0m' # No Color

CURRENT_STEP="starting the core update"
CORE_ERROR_REPORTED=0

# The Launcher passes DDISTRO_PRESERVE_LOCAL_CHANGES=1 when it updates an existing install: the
# locale selection, a site-specific Dashboard keys sudoers policy and unrelated /usr/local/bin files
# are then kept. Without it this update behaves as before.
PRESERVE_LOCAL_CHANGES=0
[ "${DDISTRO_PRESERVE_LOCAL_CHANGES:-}" != 1 ] || PRESERVE_LOCAL_CHANGES=1

# Print a compact section header; it also names the step reported if a command fails silently.
print_header() {
    CURRENT_STEP="$1"
    printf "${BOLD}== %s ==${NC}\n" "$1"
}

# Print one progress step.
print_step() {
    CURRENT_STEP="$1"
    printf ">> %s...\n" "$1"
}

print_error() {
    CORE_ERROR_REPORTED=1
    printf "${RED}[ERROR] %s${NC}\n" "$1"
}

# Any non-zero exit that did not already print an error names the step, so no failure is silent.
report_unexplained_failure() {
    local status="$1"
    if [ "$status" -ne 0 ] && [ "$CORE_ERROR_REPORTED" -ne 1 ]; then
        printf "${RED}[ERROR] Core update failed at step: %s (exit %s).${NC}\n" "$CURRENT_STEP" "$status"
    fi
}

# Main title
printf "${BOLD}Core system update${NC}\n"

print_header "CHECKING SYSTEM"

print_step "Checking source directories"
if [ ! -d "/home/dwemer/dwemerdistro/bin" ]; then
    print_error "Source directory /home/dwemer/dwemerdistro/bin not found!"
    exit 1
fi
if [ ! -d "/home/dwemer/dwemerdistro/etc" ]; then
    print_error "Source directory /home/dwemer/dwemerdistro/etc not found!"
    exit 1
fi

# A fenced or unfinished Debian 13 upgrade owns the system until ddistro_trixie_maintenance release
# lifts the fence after a successful verify. This update never starts, resumes or cancels that upgrade.
# Checked before anything is written, and again once the shared lock below is held.
refuse_if_trixie_fenced() {
    if [ -e /etc/dwemer/trixie-upgrade.fence ]; then
        print_error "A Debian 13 upgrade is in progress, so this update did not start. Continue it from the DwemerDistro Launcher."
        exit 75
    fi
}
refuse_if_trixie_fenced

# An abrupt stop during PostgreSQL 17 maintenance can leave both clusters stopped, and this update
# starts PostgreSQL and needs SQL below. Recover first: the helper takes the maintenance lock
# exclusively, so it runs before the shared lock, from the source because the installed copy may
# predate this action. It exits at once unless the journal records an unfinished phase.
print_step "Checking for interrupted PostgreSQL maintenance"
recover_status=0
/usr/bin/python3 /home/dwemer/dwemerdistro/bin/ddistro_pg17_maintenance recover || recover_status=$?
if [ "$recover_status" -eq 75 ]; then
    # Exit 75 means a lock was busy, so recovery did not start; nothing was changed or found broken.
    print_error "PostgreSQL or DwemerDistro maintenance is still running, so this update did not start. Retry the update after it finishes."
    exit 75
elif [ "$recover_status" -ne 0 ]; then
    print_error "Interrupted PostgreSQL maintenance could not be recovered automatically."
    exit 1
fi

MAINTENANCE_LOCK="/run/lock/dwemerdistro-maintenance.lock"

# Hold the common maintenance lock shared on fd 7. ddistro changes apply/rollback take it
# exclusively, so they never interleave with maintenance; shared holders (including nested
# helpers) still serialize through their own locks. Root creates the fixed root-owned file
# once; it is never replaced. Release with flock -u, which also covers services that
# inherited fd 7.
acquire_maintenance_lock() {
    local info=""
    if [ "$(id -u)" -eq 0 ] && [ ! -e "$MAINTENANCE_LOCK" ] && [ ! -L "$MAINTENANCE_LOCK" ]; then
        (umask 022; set -C; : > "$MAINTENANCE_LOCK") 2>/dev/null || true
    fi
    if [ -f "$MAINTENANCE_LOCK" ] && [ ! -L "$MAINTENANCE_LOCK" ] && exec 7<"$MAINTENANCE_LOCK"; then
        info="$(stat -L -c '%u %h %a' /proc/self/fd/7 2>/dev/null)"
    fi
    case "$info" in
        "0 1 644") ;;
        "0 1 "*) [ "$(id -u)" -eq 0 ] && chmod 0644 /proc/self/fd/7 || info="" ;;
        *) info="" ;;
    esac
    if [ -z "$info" ]; then
        exec 7<&-
        print_error "$MAINTENANCE_LOCK is not a root-owned plain file; it was not replaced."; exit 1
    fi
    if ! flock -s -w 30 7; then
        exec 7<&-
        print_error "Another DwemerDistro maintenance or ddistro changes operation is running."; exit 75
    fi
}

acquire_maintenance_lock
trap 'core_status=$?; flock -u 7 2>/dev/null || true; report_unexplained_failure "$core_status"' EXIT

# The Debian 13 helper fences and unfences only while it holds this lock exclusively, so a fence
# written after the first check is seen here and cannot appear or lift while the shared lock is held.
refuse_if_trixie_fenced

print_step "Checking Git credential helper configuration"
DWEMER_GIT_CONFIG="/home/dwemer/.gitconfig"
if [ -f "$DWEMER_GIT_CONFIG" ] && ! command -v git-credential-manager >/dev/null 2>&1; then
    if git config --file "$DWEMER_GIT_CONFIG" --get-all credential.helper 2>/dev/null | grep -Fxq "manager"; then
        if ! git config --file "$DWEMER_GIT_CONFIG" --unset-all credential.helper '^manager$'; then
            print_error "Could not remove the unavailable Git credential helper."
            exit 1
        fi
        chown dwemer:dwemer "$DWEMER_GIT_CONFIG" || exit 1
        printf "${GREEN}[SUCCESS] Removed unavailable Git credential helper.${NC}\n"
    fi
fi

print_header "UPDATING SYSTEM FILES"

install -d -o root -g root -m 755 /usr/local/lib/dwemerdistro || exit 1
# The official product registry. Installed tools read only this root-owned copy, so it goes in
# before the new tools are copied and before anything below runs ddistro_server or the Python helpers.
install -o root -g root -m 644 /home/dwemer/dwemerdistro/etc/dwemerdistro-products.json /usr/local/lib/dwemerdistro/products.json || exit 1
# Component source pins (repository commit and manifest hash); ddistro_component reads only this root-owned copy.
install -o root -g root -m 644 /home/dwemer/dwemerdistro/etc/dwemerdistro-component-sources.json /usr/local/lib/dwemerdistro/component-sources.json || exit 1
if ! runuser -u dwemer -- python3 -c 'import json, sys; sys.exit(not isinstance(json.load(open(sys.argv[1]))["products"], list))' /usr/local/lib/dwemerdistro/products.json; then
    print_error "Product registry is not readable by dwemer"
    exit 1
fi

print_step "Copying scripts to /usr/local/bin"
cp /home/dwemer/dwemerdistro/bin/* /usr/local/bin/ 2>/dev/null
if [ $? -eq 0 ]; then
    # Retire the stock Reign helpers when updating a previously prepared distro.
    while read -r digest path; do
        if [ -f "$path" ] && [ ! -L "$path" ] && printf '%s  %s\n' "$digest" "$path" | sha256sum --check --status; then
            rm -- "$path" || exit 1
        fi
    done <<'RETIRED_SCRIPTS'
dde3e8de44eb6a5b88ace25d1d7fd6ff459231756cc4f1a2d39f28e6fd05c78b  /usr/local/bin/ddistro_reign
3f5aa50e30563a68984bc8dc40d332db9cb3e51853b8b6be4f79a6d092c25ee9  /usr/local/bin/ddistro_reign_versions.py
RETIRED_SCRIPTS
    # Set executable permissions for all scripts; when preserving, only for the ones just copied.
    if [ "$PRESERVE_LOCAL_CHANGES" -eq 1 ]; then
        for script in /home/dwemer/dwemerdistro/bin/*; do
            target="/usr/local/bin/${script##*/}"
            if [ -f "$script" ] && [ -f "$target" ] && [ ! -L "$target" ]; then
                chmod +x "$target" 2>/dev/null
            fi
        done
    else
        chmod +x /usr/local/bin/* 2>/dev/null
    fi
    install -o root -g root -m 755 /home/dwemer/dwemerdistro/bin/ddistro_pg17_maintenance /usr/local/bin/ddistro_pg17_maintenance || exit 1
    install -o root -g root -m 755 /home/dwemer/dwemerdistro/bin/ddistro_stage_pg17 /usr/local/bin/ddistro_stage_pg17 || exit 1
    # Root-only Debian 13 upgrade helper. Installed here, run only by the Launcher's OS maintenance.
    install -o root -g root -m 700 /home/dwemer/dwemerdistro/bin/ddistro_trixie_maintenance /usr/local/bin/ddistro_trixie_maintenance || exit 1
    # LM Studio runs as dwemer, so do not inherit root-only modes or the updater's umask.
    install -o root -g root -m 755 /home/dwemer/dwemerdistro/bin/ddistro_lmstudio /usr/local/bin/ddistro_lmstudio || exit 1
    # The launcher reads custom mod status as dwemer, so the manager must stay world-readable.
    install -o root -g root -m 755 /home/dwemer/dwemerdistro/bin/ddistro_custom_mod /usr/local/bin/ddistro_custom_mod || exit 1
    # Component lifecycle manager and its pinned uv installer; the launcher reads component status as dwemer.
    install -o root -g root -m 755 /home/dwemer/dwemerdistro/bin/ddistro_component /usr/local/bin/ddistro_component || exit 1
    install -o root -g root -m 755 /home/dwemer/dwemerdistro/bin/ddistro_uv /usr/local/bin/ddistro_uv || exit 1
    # Startup runs the PocketTTS connector helper as dwemer, so it must not stay root-only.
    install -o root -g root -m 755 /home/dwemer/dwemerdistro/bin/sync_pockettts_connectors /usr/local/bin/sync_pockettts_connectors || exit 1
    # Every user runs the ddistro CLI for status and logs; only root may change it.
    install -o root -g root -m 755 /home/dwemer/dwemerdistro/bin/ddistro /usr/local/bin/ddistro || exit 1
    # Root-only file changes helper; ddistro checks it is root-owned before running it.
    install -o root -g root -m 755 /home/dwemer/dwemerdistro/bin/ddistro_changes /usr/local/bin/ddistro_changes || exit 1
    # Read-only access policy library; ddistro loads it only when it is root-owned and root-writable only.
    install -o root -g root -m 755 /home/dwemer/dwemerdistro/bin/ddistro_access /usr/local/bin/ddistro_access || exit 1
    # Sandboxed command helper for read-only file snapshots; ddistro runs it only when it is root-owned.
    install -o root -g root -m 755 /home/dwemer/dwemerdistro/bin/ddistro_exec /usr/local/bin/ddistro_exec || exit 1
    # Live command supervisor for the Assistant's approved runs; the broker starts it only while the probe attests it.
    install -o root -g root -m 755 /home/dwemer/dwemerdistro/bin/ddistro_run /usr/local/bin/ddistro_run || exit 1
    # Assistant runtime helpers. Only the scripts are installed here: the pinned Codex runtime,
    # bubblewrap, and the ddagent account come from an explicit install_assistant_runtime run.
    install -o root -g root -m 755 /home/dwemer/dwemerdistro/bin/ddistro_agent /usr/local/bin/ddistro_agent || exit 1
    install -o root -g root -m 755 /home/dwemer/dwemerdistro/bin/ddistro_api /usr/local/bin/ddistro_api || exit 1
    install -o root -g root -m 755 /home/dwemer/dwemerdistro/bin/install_shared_keys /usr/local/bin/install_shared_keys || exit 1
    install -o root -g root -m 755 /home/dwemer/dwemerdistro/bin/ddistro_keys /usr/local/bin/ddistro_keys || exit 1
    # Dashboard API Keys rail: masked status, existing-key edits, new catalog keys and saved-key tests, through one exact four-verb root rule.
    install -o root -g root -m 755 /home/dwemer/dwemerdistro/bin/ddistro_dashboard_keys /usr/local/bin/ddistro_dashboard_keys || exit 1
    # Global API Keys consumer socket (/mnt/wsl); ensure restarts a stale server only when a consumer is enrolled.
    install -o root -g root -m 755 /home/dwemer/dwemerdistro/bin/ddistro_keys_api /usr/local/bin/ddistro_keys_api || exit 1
    if /usr/local/bin/ddistro_keys_api clients; then
        /usr/local/bin/ddistro_keys_api ensure >/dev/null || echo "Global API Keys consumer socket did not restart; run ddistro_keys_api ensure."
    fi
    dashboard_keys_rule=$(mktemp) || exit 1
    printf '%s\n' 'www-data ALL=(root) NOPASSWD: /usr/local/bin/ddistro_dashboard_keys status, /usr/local/bin/ddistro_dashboard_keys edit, /usr/local/bin/ddistro_dashboard_keys create, /usr/local/bin/ddistro_dashboard_keys test' > "$dashboard_keys_rule"
    CURRENT_STEP="validating and installing the dashboard keys sudoers rule"
    DASHBOARD_KEYS_SUDOERS=/etc/sudoers.d/dwemerdistro-dashboard-keys
    if [ "$PRESERVE_LOCAL_CHANGES" -eq 1 ] && { [ -e "$DASHBOARD_KEYS_SUDOERS" ] || [ -L "$DASHBOARD_KEYS_SUDOERS" ]; } \
        && ! cmp -s "$dashboard_keys_rule" "$DASHBOARD_KEYS_SUDOERS"; then
        # Only one rule was ever shipped, so a different file is a site-specific policy. Keep it only
        # while sudo would trust and parse it; otherwise stop before anything replaces it.
        rm -f "$dashboard_keys_rule"
        if [ -L "$DASHBOARD_KEYS_SUDOERS" ] || [ ! -f "$DASHBOARD_KEYS_SUDOERS" ] \
            || [ "$(stat -c '%u' "$DASHBOARD_KEYS_SUDOERS")" != 0 ] \
            || [ $(( 0$(stat -c '%a' "$DASHBOARD_KEYS_SUDOERS") & 022 )) -ne 0 ] \
            || ! visudo -cqf "$DASHBOARD_KEYS_SUDOERS"; then
            print_error "$DASHBOARD_KEYS_SUDOERS is customized but is not a valid root-owned sudoers file that only root can change. It was not changed; fix or remove it, then retry the update."
            exit 1
        fi
        printf ">> Keeping site-specific %s (the Dashboard API Keys rail needs: status, edit, create, test)\n" "$DASHBOARD_KEYS_SUDOERS"
    else
        if ! visudo -cqf "$dashboard_keys_rule" || ! install -o root -g root -m 440 "$dashboard_keys_rule" "$DASHBOARD_KEYS_SUDOERS"; then
            rm -f "$dashboard_keys_rule"; exit 1
        fi
        rm -f "$dashboard_keys_rule"
    fi
    install -o root -g root -m 644 /home/dwemer/dwemerdistro/bin/ddistro_keys.php /usr/local/lib/dwemerdistro/keys.php || exit 1
    install -o root -g root -m 644 /home/dwemer/dwemerdistro/bin/ddistro_native_keys.php /usr/local/lib/dwemerdistro/native_keys.php || exit 1
    install -o root -g root -m 644 /home/dwemer/dwemerdistro/bin/ddistro_shared_keys.php /usr/local/lib/dwemerdistro/shared_keys.php || exit 1
    install -o root -g root -m 644 /home/dwemer/dwemerdistro/bin/ddistro_legacy_keys.php /usr/local/lib/dwemerdistro/legacy_keys.php || exit 1
    install -o root -g root -m 644 /home/dwemer/dwemerdistro/bin/ddistro_legacy_keys.sql /usr/local/lib/dwemerdistro/legacy_keys.sql || exit 1
    install -o root -g root -m 755 /home/dwemer/dwemerdistro/bin/install_assistant_runtime /usr/local/bin/install_assistant_runtime || exit 1
    install -o root -g root -m 755 /home/dwemer/dwemerdistro/bin/ddistro_mod_release.py /usr/local/bin/ddistro_mod_release.py || exit 1
    # App services: start_env starts each root-owned /etc/dwemerdistro/app-services.d/<id>.json. Both are in
    # place before /etc/start_env is replaced below, so the new start_env never runs without them.
    install -o root -g root -m 755 /home/dwemer/dwemerdistro/bin/ddistro_app_services /usr/local/bin/ddistro_app_services || exit 1
    install -d -o root -g root -m 755 /etc/dwemerdistro/app-services.d || exit 1
    # Compatibility for launchers older than the Echoes descriptor change: start_env used to start an
    # installed Mirthwood: Echoes itself, so an install without a descriptor gets the one the launcher now writes.
    echoes_service=/etc/dwemerdistro/app-services.d/mirthwood-echoes.json
    if [ -f /opt/mirthwood-echoes/current/echoes-runtime.py ] && [ ! -e "$echoes_service" ] && [ ! -L "$echoes_service" ]; then
        echoes_descriptor=$(mktemp) || exit 1
        printf '%s\n' '{"schema_version": 1, "id": "mirthwood-echoes", "name": "Mirthwood: Echoes", "user": "root", "runner": "/usr/bin/python3", "runner_args": ["-I", "-B"], "script": "/opt/mirthwood-echoes/current/echoes-runtime.py", "probe_args": ["capabilities"], "start_args": ["web", "start"], "stop_args": ["web", "stop"]}' > "$echoes_descriptor"
        install -o root -g root -m 644 "$echoes_descriptor" "$echoes_service" || { rm -f "$echoes_descriptor"; exit 1; }
        rm -f "$echoes_descriptor"
    fi
    printf "${GREEN}[SUCCESS] Scripts successfully copied to /usr/local/bin/${NC}\n"
else
    print_error "Error copying scripts to /usr/local/bin/"
    exit 1
fi

# Repair old image keyrings before any subsequent component installation uses APT.
CURRENT_STEP="repairing the GitHub CLI keyring"
/usr/local/bin/repair_github_cli_keyring || exit 1

# Patch the shared PHP runtime before any server, migration, or configuration step runs PHP.
print_step "Verifying the PHP security update"
if ! /usr/local/bin/ensure_php_security; then
    print_error "The PHP security update is incomplete. Server files were not updated."
    exit 1
fi

print_step "Checking installed server repository origins"
/usr/local/bin/ddistro_server migrate-remotes all || exit 1

# Classify /etc/default/locale: 0 a selection to keep (every LANG and LC_* value an installed UTF-8
# locale), 1 no selection, 2 a selection this update must neither keep nor replace.
LOCALE_ASSIGNMENT=$'^(LANG|LANGUAGE|LC_[A-Z]+)=("[^"]*"|\'[^\']*\'|[^"\'[:space:]]*)[[:space:]]*$'
check_locale_selection() {
    local file=/etc/default/locale line name value codeset found=0 installed
    [ -e "$file" ] || [ -L "$file" ] || return 1
    { [ -f "$file" ] && [ ! -L "$file" ]; } || return 2
    installed="$(locale -a 2>/dev/null)" || return 2
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line#"${line%%[![:space:]]*}"}"
        case "$line" in ''|'#'*) continue ;; esac
        [[ "$line" =~ $LOCALE_ASSIGNMENT ]] || return 2
        name="${BASH_REMATCH[1]}"
        value="${BASH_REMATCH[2]}"
        value="${value#[\"\']}"
        value="${value%[\"\']}"
        # LANGUAGE is a message-language list, not a locale.
        [ "$name" != LANGUAGE ] && [ -n "$value" ] || continue
        # locale -a lists codesets normalized (en_US.UTF-8 as en_US.utf8).
        [[ "$value" =~ ^([^.@]+)\.([^@]+)(@.*)?$ ]] || return 2
        codeset="${BASH_REMATCH[2],,}"
        codeset="${codeset//-/}"
        [ "$codeset" = utf8 ] || return 2
        grep -Fxq "${BASH_REMATCH[1]}.utf8${BASH_REMATCH[3]}" <<< "$installed" || return 2
        found=1
    done < "$file"
    [ "$found" -eq 1 ] || return 1
}

print_step "Ensuring UTF-8 is the PostgreSQL default"
locale_status=1
[ "$PRESERVE_LOCAL_CHANGES" -ne 1 ] || { check_locale_selection; locale_status=$?; }
if [ "$locale_status" -eq 2 ]; then
    print_error "/etc/default/locale selects a locale that is not an installed UTF-8 locale. It was not changed; select one (for example: update-locale LANG=C.UTF-8 LC_ALL=C.UTF-8), then retry the update."
    exit 1
elif [ "$locale_status" -eq 0 ]; then
    : # The existing UTF-8 locale selection is kept.
else
    update-locale LANG=C.UTF-8 LC_ALL=C.UTF-8
fi
CURRENT_STEP="starting PostgreSQL"
service postgresql start >/dev/null 7<&- || exit 1
CURRENT_STEP="ensuring UTF-8 is the PostgreSQL default"
/usr/local/bin/ensure_postgres_utf8 || exit 1

# Replace a shipped configuration file only while it still matches what an update installed.
# A file the user changed is kept; a missing file gets the shipped default. Updates from before
# the recorded baseline existed pass the SHA-256 of each earlier shipped copy, which counts as unchanged.
SHIPPED_CONFIG_STATE=/var/lib/dwemerdistro/shipped-config
install_shipped_config() {
    local source="$1" target="$2" mode="$3"
    local baseline="$SHIPPED_CONFIG_STATE/$(basename "$target").sha256"
    local shipped current recorded="" previous

    shipped="$(sha256sum < "$source" | cut -d ' ' -f 1)" || return 1
    if [ -L "$target" ] || { [ -e "$target" ] && [ ! -f "$target" ]; }; then
        print_error "$target is not a plain file. It was not changed."
        return 1
    fi
    if [ -f "$target" ]; then
        current="$(sha256sum < "$target" | cut -d ' ' -f 1)" || return 1
        if [ -f "$baseline" ]; then
            recorded="$(head -n 1 "$baseline")"
        else
            for previous in "${@:4}"; do
                [ "$current" != "$previous" ] || recorded="$previous"
            done
        fi
        if [ "$current" != "$shipped" ] && [ "$current" != "$recorded" ]; then
            printf ">> Keeping customized %s\n" "$target"
            return 0
        fi
    fi
    install -d -o root -g root -m 755 "$SHIPPED_CONFIG_STATE" \
        && install -o root -g root -m "$mode" "$source" "$target" \
        && printf '%s\n' "$shipped" > "$baseline"
}

print_step "Copying configuration files to /etc"
find /home/dwemer/dwemerdistro/etc/ -type f ! -name "php.ini" ! -name "dwemerdistro_services.conf" \
    ! -name "dwemerdistro-lmstudio.json" ! -name "cuda_config" ! -name "dwemerdistro-products.json" \
    ! -name "dwemerdistro-component-sources.json" -exec cp {} /etc/ \; 2>/dev/null
if [ $? -eq 0 ]; then
    # The LM Studio helper runs as dwemer and must read the public model catalog. The hash is the
    # catalog shipped before the recorded baseline (v1.0.7 and v1.0.8).
    install_shipped_config /home/dwemer/dwemerdistro/etc/dwemerdistro-lmstudio.json /etc/dwemerdistro-lmstudio.json 644 \
        77e1415be85be014231aa5eea3d29bfd08cbfa949b7d23fd55bfccff8b098dd9 || exit 1
    install_shipped_config /home/dwemer/dwemerdistro/etc/cuda_config /etc/cuda_config 644 || exit 1
    install -d -o root -g root -m 755 /etc/dwemer || exit 1
    install -o root -g root -m 644 /home/dwemer/dwemerdistro/etc/shared-key-runtime.json /etc/dwemer/shared-key-runtime.json || exit 1
    # The validated shared component catalog is shipped with the Assistant.
    install -o root -g root -m 644 /home/dwemer/dwemerdistro/etc/dwemerdistro-components.json /etc/dwemerdistro-components.json || exit 1
    # Keep the existing service ports, including CUSTOM_MODS_PORT; only a missing file gets the defaults.
    # start_env sources it as root, so an existing file must be a plain root-owned file only root can change.
    SERVICES_CONF=/etc/dwemerdistro_services.conf
    if [ ! -e "$SERVICES_CONF" ] && [ ! -L "$SERVICES_CONF" ]; then
        install -o root -g root -m 644 /home/dwemer/dwemerdistro/etc/dwemerdistro_services.conf "$SERVICES_CONF" || exit 1
    elif [ -L "$SERVICES_CONF" ] || [ ! -f "$SERVICES_CONF" ] || [ "$(stat -c '%u' "$SERVICES_CONF")" != 0 ] \
        || [ $(( 0$(stat -c '%a' "$SERVICES_CONF") & 022 )) -ne 0 ]; then
        print_error "$SERVICES_CONF must be a plain root-owned file that only root can change. It was not changed."
        exit 1
    fi
    if ! runuser -u dwemer -- python3 -c 'import json, sys; sys.exit(not isinstance(json.load(open(sys.argv[1]))["models"], list))' /etc/dwemerdistro-lmstudio.json; then
        print_error "LM Studio model catalog is not readable by dwemer"
        exit 1
    fi
    if ! runuser -u dwemer -- python3 -c 'import json, sys; sys.exit(not isinstance(json.load(open(sys.argv[1]))["components"], list))' /etc/dwemerdistro-components.json; then
        print_error "Component catalog is not readable by dwemer"
        exit 1
    fi
    printf "${GREEN}[SUCCESS] Configuration files successfully copied to /etc/${NC}\n"
else
    print_error "Error copying configuration files to /etc/"
    exit 1
fi

print_header "UPDATING PHP CONFIGURATION"

# Only a freshly prepared image has the marker that enables this initialization.
CURRENT_STEP="initializing a fresh distro"
/usr/local/bin/initialize_fresh_distro || exit 1

# Existing PHP settings belong to the user; only a missing Apache php.ini gets the distro default.
# The branch is the one ensure_php_security verified above: PHP 8.2 on Debian 12, 8.4 on Debian 13.
print_step "Checking PHP Apache configuration"
PHP_BRANCH="$(php -n -r 'echo PHP_MAJOR_VERSION, ".", PHP_MINOR_VERSION;')" || exit 1
PHP_APACHE_INI="/etc/php/$PHP_BRANCH/apache2/php.ini"
if [ -e "$PHP_APACHE_INI" ] || [ -L "$PHP_APACHE_INI" ]; then
    : # The user's existing PHP configuration is kept; nothing to report.
elif [ "$PHP_BRANCH" != 8.2 ]; then
    # The distro default is written for PHP 8.2 (later branches deprecate some of its settings).
    printf ">> No %s; the PHP 8.2 default was not installed for PHP %s.\n" "$PHP_APACHE_INI" "$PHP_BRANCH"
elif install -o root -g root -m 644 /home/dwemer/dwemerdistro/etc/php.ini "$PHP_APACHE_INI"; then
    printf "${GREEN}[SUCCESS] Default PHP configuration installed${NC}\n"
else
    print_error "Error installing the default PHP configuration"
    exit 1
fi

# The shared pgAdmin page is optional; a failed refresh only warns.
print_step "Updating pgAdmin"
if ! /usr/local/bin/ensure_pgadmin 7<&-; then
    printf "${YELLOW}[WARNING] pgAdmin was not fully updated. Database tools keep working; retry Update Distro.${NC}
"
fi

# Fresh and existing installs get the same rules; a rejected change keeps the previous Apache configuration.
print_step "Protecting private web files"
if ! /usr/local/bin/ensure_apache_private_files 7<&-; then
    printf "${YELLOW}[WARNING] Private web file protection was not applied. Run apache2ctl -t, fix the reported error, then retry Update Distro.${NC}\n"
fi

# Existing and fresh users receive the same hash-verified runtime, without account sign-in.
# An interrupted download can be retried; no user data or provider credentials are replaced.
CURRENT_STEP="installing the Assistant runtime"
/usr/local/bin/install_assistant_runtime --install-prerequisites 7<&- || exit 1
# Install the immutable credential library without provisioning operator keys into redistributable images.
CURRENT_STEP="installing the shared keys runtime"
/usr/local/bin/install_shared_keys --install-runtime 7<&- || exit 1
# Do not provision keys into images; verify configured stores without setup or exposing metadata.
# An unready store only affects API keys, so it warns rather than stopping unrelated server updates.
CURRENT_STEP="checking shared keys on the current database"
if ! KEYS_READY="$(/usr/local/bin/ddistro_keys check-ready 7<&-)"; then
    KEYS_REASON="$(printf '%s' "$KEYS_READY" | /usr/bin/python3 -c 'import json, sys
error = json.load(sys.stdin).get("error")
print(error if isinstance(error, str) else "")' 2>/dev/null)"
    printf "${YELLOW}[WARNING] Shared API Keys is not ready: %s Server updates continue and existing keys are preserved. After this update, run full setup from the launcher API Keys tab or sudo /usr/local/bin/install_shared_keys.${NC}\n" "${KEYS_REASON:-the readiness check failed.}"
fi
# Enable installed shared-key adapters only after their central deletion guard is ready; never import user keys here.
if [ "${DDISTRO_KEYS_IMAGE_BUILD:-}" != 1 ] && ! /usr/local/bin/ddistro_keys prepare-legacy >/dev/null; then
    printf "${YELLOW}[WARNING] Shared API Keys setup is not ready. Existing keys are preserved; update CHIM and the server adapters, then retry Update Distro.${NC}\n"
fi
# CHIM (chim) uses the local Assistant API as a web client (ASSISTANT_API.md "Web operations"). Provision its
# token once when chim is installed; an existing token file is never rotated here, and images never get one.
CHIM_ASSISTANT_TOKEN=/etc/dwemerdistro/assistant-clients/chim.token
CHIM_LEGACY_ASSISTANT_TOKEN=/etc/dwemerdistro/assistant-clients/chim4.token
if [ "${DDISTRO_KEYS_IMAGE_BUILD:-}" != 1 ] && [ -d /opt/chim ] && id -u www-data >/dev/null 2>&1 \
    && [ ! -e "$CHIM_ASSISTANT_TOKEN" ] && [ ! -L "$CHIM_ASSISTANT_TOKEN" ]; then
    CURRENT_STEP="provisioning the CHIM Assistant client"
    if ! /usr/local/bin/ddistro_api register chim --kind web --token-file "$CHIM_ASSISTANT_TOKEN" --group www-data >/dev/null 2>&1 7<&-; then
        printf "${YELLOW}[WARNING] CHIM could not be registered with the local Assistant API. Distro operations from CHIM stay unavailable; retry Update Distro.${NC}\n"
    fi
fi
# Before the chim product id, CHIM was registered as chim4. Once chim is registered, give it chim4's tool callback
# (unless chim already has one), then revoke chim4 and remove its token. Nothing changes while either client is missing.
if [ "${DDISTRO_KEYS_IMAGE_BUILD:-}" != 1 ] && [ -f "$CHIM_ASSISTANT_TOKEN" ] && [ ! -L "$CHIM_ASSISTANT_TOKEN" ] \
    && CHIM_LEGACY_CALLBACK="$(/usr/bin/python3 -I - 2>/dev/null <<'PY'
import json, sqlite3, sys
db = sqlite3.connect("file:/var/lib/dwemerdistro/assistant/api/state.sqlite3?mode=ro", uri=True)
rows = dict(db.execute("SELECT id, callback FROM clients WHERE id IN ('chim', 'chim4') AND kind = 'web'").fetchall())
if set(rows) != {"chim", "chim4"}:
    sys.exit(1)
callback = json.loads(rows["chim4"]) if rows["chim4"] and not rows["chim"] else None
print(f"{int(callback['port'])} {callback['path']}" if callback else "")
PY
)"; then
    CURRENT_STEP="moving the CHIM Assistant client from chim4 to chim"
    read -r CHIM_CALLBACK_PORT CHIM_CALLBACK_PATH <<< "$CHIM_LEGACY_CALLBACK"
    if { [ -z "${CHIM_CALLBACK_PORT:-}" ] || /usr/local/bin/ddistro_api callback chim --port "$CHIM_CALLBACK_PORT" \
            --path "$CHIM_CALLBACK_PATH" >/dev/null 2>&1 7<&-; } \
        && /usr/local/bin/ddistro_api revoke chim4 >/dev/null 2>&1 7<&-; then
        rm -f -- "$CHIM_LEGACY_ASSISTANT_TOKEN"
    else
        printf "${YELLOW}[WARNING] The CHIM Assistant client could not be moved from chim4 to chim. chim4 is kept; retry Update Distro.${NC}\n"
    fi
fi
# Shared key references resolve at request time; do not synchronize legacy copies.
# Do not report a successful Assistant upgrade with a skipped or failed isolation check.
if ! /usr/local/bin/ddistro --json agent probe 7<&- | /usr/bin/python3 -c '
import json, sys
result = json.load(sys.stdin)
sys.exit(0 if result.get("ok") is True and result.get("data", {}).get("passed") is True else 1)
'; then
    print_error "Assistant isolation did not pass. Check connectivity and retry Update Distro."
    exit 1
fi

printf "${GREEN}[SUCCESS] Core system updated.${NC}\n"

#DO NOT REMOVE Begin CHIM Server Update as this triggers the update_gws step in the CHIM launcher.
echo "Begin CHIM Server Update"

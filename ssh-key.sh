#!/bin/bash

#=================
# SSH KEY MANAGER
#=================

# Color constants
readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly BLUE='\033[0;34m'
readonly PURPLE='\033[0;35m'
readonly CYAN='\033[0;36m'
readonly WHITE='\033[1;37m'
readonly GRAY='\033[0;90m'
readonly NC='\033[0m'

# Status symbols
readonly CHECK="✓"
readonly CROSS="✗"
readonly WARNING="!"
readonly INFO="*"
readonly ARROW="→"

# Global variables
SSH_CONFIG="/etc/ssh/sshd_config"
TRANSACTION_DIR=""
REPLACEMENT_FILE=""
KEY_LINES=()
KEY_LABELS=()
ALL_KEY_LINES=()
ALL_KEY_FINGERPRINTS=()

#===================
# UTILITY FUNCTIONS
#===================

check_command() {
    local action="$1"
    shift
    if ! "$@"; then
        echo -e "${RED}${CROSS}${NC} Failed to $action" >&2
        echo >&2
        exit 1
    fi
}

read_input() {
    local variable_name="$1" prompt="$2" prompt_color="${3:-$CYAN}"
    local input_value
    local LC_ALL=C.UTF-8

    printf -v prompt '\001%b\002%s\001%b\002' "$prompt_color" "$prompt" "$NC"
    if ! IFS= read -r -e -p "$prompt" input_value; then
        echo
        echo -e "${RED}${CROSS}${NC} Failed to read input"
        echo
        exit 1
    fi

    input_value="${input_value#"${input_value%%[![:space:]]*}"}"
    input_value="${input_value%"${input_value##*[![:space:]]}"}"
    printf -v "$variable_name" '%s' "$input_value"
}

show_scenario_title() {
    local title="$1" rule
    printf -v rule '%*s' "${#title}" ''
    rule="${rule// /=}"
    echo -e "${PURPLE}${rule}${NC}"
    echo -e "${WHITE}${title}${NC}"
    echo -e "${PURPLE}${rule}${NC}"
    echo
}

show_phase_heading() {
    local title="$1" rule
    printf -v rule '%*s' "${#title}" ''
    echo -e "${GREEN}${title}${NC}"
    echo -e "${GREEN}${rule// /=}${NC}"
    echo
}

check_safe_path() {
    local path="$1" type="$2" owner mode
    if [[ ! -e "$path" && ! -L "$path" ]]; then
        return 0
    fi
    if [[ -L "$path" ]] ||
        { [[ "$type" = directory ]] && [[ ! -d "$path" ]]; } ||
        { [[ "$type" = file ]] && [[ ! -f "$path" ]]; } ||
        ! read -r owner mode < <(stat -c '%u %a' -- "$path") ||
        [[ "$owner" != 0 ]] || (( 8#$mode & 0022 )); then
        echo -e "${RED}${CROSS}${NC} Unsafe SSH path: ${BLUE}${path}${NC}"
        echo
        exit 1
    fi
}

initialize_ssh_paths() {
    local root_record uid
    if ! root_record=$(getent passwd root) ||
        ! IFS=: read -r _ _ uid _ _ ROOT_HOME _ <<< "$root_record" ||
        [[ "$uid" != 0 || "$ROOT_HOME" != /* || ! -d "$ROOT_HOME" ]]; then
        echo -e "${RED}${CROSS}${NC} Failed to determine the root home directory."
        echo
        exit 1
    fi
    SSH_DIR="${ROOT_HOME}/.ssh"
    AUTHORIZED_KEYS="${SSH_DIR}/authorized_keys"
    STATE_DIR="${SSH_DIR}/ssh-key-manager"
    BACKUP_CONFIG="${STATE_DIR}/sshd_config.bak"
    MANAGED_FINGERPRINTS="${STATE_DIR}/managed_fingerprints"
    LEGACY_KEY="${STATE_DIR}/public_key"

    check_safe_path "$ROOT_HOME" directory
    check_safe_path "$SSH_DIR" directory
    check_safe_path "$STATE_DIR" directory
    check_safe_path "${SSH_CONFIG%/*}" directory
    check_safe_path "$SSH_CONFIG" file
    check_safe_path "$AUTHORIZED_KEYS" file
    check_safe_path "$BACKUP_CONFIG" file
    check_safe_path "$MANAGED_FINGERPRINTS" file
    check_safe_path "$LEGACY_KEY" file
}

replace_file() {
    local source="$1" destination="$2" metadata="${3:-$2}"
    REPLACEMENT_FILE=$(mktemp "${destination}.ssh-key-manager.XXXXXX") || return 1
    if cp -- "$source" "$REPLACEMENT_FILE" &&
        { [[ ! -f "$metadata" ]] ||
            { chown --reference="$metadata" "$REPLACEMENT_FILE" &&
                chmod --reference="$metadata" "$REPLACEMENT_FILE"; }; } &&
        mv -fT -- "$REPLACEMENT_FILE" "$destination"; then
        REPLACEMENT_FILE=""
        return 0
    fi
    rm -f -- "$REPLACEMENT_FILE"
    REPLACEMENT_FILE=""
    return 1
}

restore_file() {
    local backup="$1" destination="$2"
    if [[ -f "$backup" ]]; then
        replace_file "$backup" "$destination" "$backup"
    else
        rm -f -- "$destination"
    fi
}

begin_transaction() {
    check_command "create the SSH key manager directory" mkdir -p "${STATE_DIR}"
    check_command "set SSH key manager directory permissions" chmod 700 "${STATE_DIR}"
    TRANSACTION_DIR=$(mktemp -d "${STATE_DIR}/operation.XXXXXX") || exit 1
    check_command "save the SSH configuration for rollback" cp -p "${SSH_CONFIG}" "${TRANSACTION_DIR}/sshd_config"
    if [[ -f "$AUTHORIZED_KEYS" ]]; then
        check_command "save authorized keys for rollback" cp -p "$AUTHORIZED_KEYS" "${TRANSACTION_DIR}/authorized_keys"
    fi
    if [[ -f "$MANAGED_FINGERPRINTS" ]]; then
        check_command "save managed fingerprints for rollback" cp -p "$MANAGED_FINGERPRINTS" "${TRANSACTION_DIR}/managed_fingerprints"
    fi
    if [[ -f "$LEGACY_KEY" ]]; then
        check_command "save the legacy key record for rollback" cp -p "$LEGACY_KEY" "${TRANSACTION_DIR}/public_key"
    fi
    SSH_DIR_MODE=$(stat -c '%a' -- "$SSH_DIR") || exit 1
    trap rollback_transaction EXIT
    trap 'exit 1' HUP INT TERM
}

finish_transaction() {
    trap '' HUP INT TERM
    trap - EXIT
    if ! rm -f -- "${TRANSACTION_DIR}/sshd_config" "${TRANSACTION_DIR}/authorized_keys" \
        "${TRANSACTION_DIR}/config.new" "${TRANSACTION_DIR}/key" "${TRANSACTION_DIR}/keys.new" \
        "${TRANSACTION_DIR}/managed_fingerprints" "${TRANSACTION_DIR}/managed.new" \
        "${TRANSACTION_DIR}/public_key" || ! rmdir "$TRANSACTION_DIR"; then
        echo -e "${YELLOW}${WARNING}${NC} Operation files remain in ${BLUE}${TRANSACTION_DIR}${NC}"
        echo
    fi
    TRANSACTION_DIR=""
    trap - HUP INT TERM
}

rollback_transaction() {
    local result=$?
    local restored=true config_restored=true file destination
    trap '' HUP INT TERM
    trap - EXIT
    if [[ -n "$REPLACEMENT_FILE" ]]; then
        rm -f -- "$REPLACEMENT_FILE"
        REPLACEMENT_FILE=""
    fi
    if [[ ! -f "${TRANSACTION_DIR}/sshd_config" ]] ||
        ! restore_file "${TRANSACTION_DIR}/sshd_config" "$SSH_CONFIG"; then
        echo -e "${RED}${CROSS}${NC} Failed to restore ${BLUE}${SSH_CONFIG}${NC}"
        config_restored=false
        restored=false
    fi
    for destination in "$AUTHORIZED_KEYS" "$MANAGED_FINGERPRINTS" "$LEGACY_KEY"; do
        file="${TRANSACTION_DIR}/${destination##*/}"
        if ! restore_file "$file" "$destination"; then
            echo -e "${RED}${CROSS}${NC} Failed to restore ${BLUE}${destination}${NC}"
            restored=false
        fi
    done
    if ! chmod "$SSH_DIR_MODE" "$SSH_DIR"; then
        echo -e "${RED}${CROSS}${NC} Failed to restore SSH directory permissions."
        restored=false
    fi
    if [[ "$config_restored" = true ]] &&
        { ! sshd -t -f "$SSH_CONFIG" || ! systemctl reload ssh || ! systemctl is-active --quiet ssh; }; then
        echo -e "${RED}${CROSS}${NC} SSH reload failed."
        restored=false
    fi
    if [[ "$restored" = false ]]; then
        echo -e "${RED}${CROSS}${NC} Restore incomplete. Backup saved in ${BLUE}${TRANSACTION_DIR}${NC}"
        echo
        exit 1
    fi
    finish_transaction
    echo -e "${YELLOW}${WARNING}${NC} Operation cancelled or failed. Previous SSH configuration and keys restored."
    echo
    [[ $result -ne 0 ]] || result=1
    exit "$result"
}

load_ssh_keys() {
    KEY_LINES=()
    KEY_LABELS=()
    ALL_KEY_LINES=()
    ALL_KEY_FINGERPRINTS=()
    LEGACY_FINGERPRINT=""
    [[ -f "$AUTHORIZED_KEYS" ]] || return 0
    local line label key_file fingerprint legacy_label
    local -A managed_seen=()
    if [[ -s "$LEGACY_KEY" ]] && legacy_label=$(ssh-keygen -lf "$LEGACY_KEY" 2>/dev/null); then
        LEGACY_FINGERPRINT=$(awk '{print $2}' <<< "$legacy_label")
    fi
    key_file=$(mktemp) || exit 1
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
        printf '%s\n' "$line" > "$key_file" || exit 1
        if label=$(ssh-keygen -lf "$key_file" 2>/dev/null); then
            fingerprint=$(awk '{print $2}' <<< "$label")
            ALL_KEY_LINES+=("$line")
            ALL_KEY_FINGERPRINTS+=("$fingerprint")
            if [[ "$fingerprint" = "$LEGACY_FINGERPRINT" ]] ||
                { [[ -f "$MANAGED_FINGERPRINTS" ]] && grep -Fxq -- "$fingerprint" "$MANAGED_FINGERPRINTS"; }; then
                if [[ -z "${managed_seen[$fingerprint]}" ]]; then
                    managed_seen[$fingerprint]=true
                    KEY_LINES+=("$line")
                    KEY_LABELS+=("$label")
                fi
            fi
        fi
    done < "$AUTHORIZED_KEYS" || exit 1
    check_command "remove the temporary public key file" rm -- "$key_file"
}

select_ssh_key() {
    local action="$1" i selection

    if [[ ${#KEY_LINES[@]} -eq 0 ]]; then
        echo -e "${RED}${CROSS}${NC} No SSH keys installed by this script were found."
        echo
        return 1
    fi
    echo -e "${CYAN}Select the key to $action:${NC}"
    echo
    for i in "${!KEY_LABELS[@]}"; do
        printf '%b%s.%b %s\n' "$WHITE" "$((i + 1))" "$NC" "${KEY_LABELS[$i]}"
    done
    echo
    read_input selection "Enter key number (1-${#KEY_LINES[@]}): "
    while [[ ! "$selection" =~ ^[1-9][0-9]*$ || ${#selection} -gt 6 ]] || (( selection > ${#KEY_LINES[@]} )); do
        echo
        echo -e "${RED}${CROSS}${NC} Invalid key number."
        echo
        read_input selection "Enter key number (1-${#KEY_LINES[@]}): "
    done
    SELECTED_KEY="${KEY_LINES[$((selection - 1))]}"
    SELECTED_FINGERPRINT=$(awk '{print $2}' <<< "${KEY_LABELS[$((selection - 1))]}")
    echo
}

remove_selected_key() {
    local i
    echo -e "${CYAN}${INFO}${NC} Removing the selected SSH key..."
    echo -e "${GRAY}  ${ARROW}${NC} Updating authorized keys"
    load_ssh_keys
    : > "${TRANSACTION_DIR}/key" || exit 1
    for i in "${!ALL_KEY_FINGERPRINTS[@]}"; do
        if [[ "${ALL_KEY_FINGERPRINTS[$i]}" = "$SELECTED_FINGERPRINT" ]]; then
            printf '%s\n' "${ALL_KEY_LINES[$i]}" >> "${TRANSACTION_DIR}/key" || exit 1
        fi
    done
    if [[ ! -s "${TRANSACTION_DIR}/key" ]]; then
        echo -e "${RED}${CROSS}${NC} Selected SSH key was not found."
        echo
        exit 1
    fi
    check_command "prepare the updated authorized keys file" awk 'NR == FNR { keys[$0] = 1; next } !($0 in keys)' \
        "${TRANSACTION_DIR}/key" "$AUTHORIZED_KEYS" > "${TRANSACTION_DIR}/keys.new" || exit 1
    check_command "update authorized keys" replace_file "${TRANSACTION_DIR}/keys.new" "$AUTHORIZED_KEYS"
    if [[ -f "$MANAGED_FINGERPRINTS" ]]; then
        check_command "prepare the updated fingerprint list" awk -v fingerprint="$SELECTED_FINGERPRINT" '$0 != fingerprint' \
            "$MANAGED_FINGERPRINTS" > "${TRANSACTION_DIR}/managed.new" || exit 1
        check_command "update managed fingerprints" replace_file "${TRANSACTION_DIR}/managed.new" "$MANAGED_FINGERPRINTS"
    fi
    if [[ "$SELECTED_FINGERPRINT" = "$LEGACY_FINGERPRINT" ]]; then
        check_command "remove the legacy key record" rm -f -- "$LEGACY_KEY"
    fi
    echo -e "${GREEN}${CHECK}${NC} Selected SSH key removed"
    echo
}

verify_ssh_connection_context() {
    local client_ip client_port server_ip server_port extra trace
    if [[ -n "$SSH_CONNECTION" ]]; then
        if [[ "$SSH_CONNECTION" != *$'\n'* ]] &&
            read -r client_ip client_port server_ip server_port extra <<< "$SSH_CONNECTION" &&
            [[ "$client_ip" =~ ^[0-9a-fA-F:.]+(%[[:alnum:]_.-]+)?$ &&
                "$server_ip" =~ ^[0-9a-fA-F:.]+(%[[:alnum:]_.-]+)?$ &&
                "$client_port" =~ ^[0-9]{1,5}$ && "$server_port" =~ ^[0-9]{1,5}$ && -z "$extra" ]] &&
            (( 10#$client_port > 0 && 10#$client_port <= 65535 &&
                10#$server_port > 0 && 10#$server_port <= 65535 )); then
            return 0
        fi
    elif trace=$(sshd -ddd -T -f "$SSH_CONFIG" -C user=root 2>&1 >/dev/null) &&
        awk -v quote="'" '
            /^debug2: parse_server_config_depth: config / { parsed = 1 }
            /^debug3: checking syntax for / {
                sub(/\r$/, "")
                prefix = "debug3: checking syntax for " quote "Match "
                if (index($0, prefix) != 1 || length($0) >= 900 ||
                    substr($0, length($0), 1) != quote) {
                    unsafe = 1
                    next
                }
                condition = tolower(substr($0, length(prefix) + 1, length($0) - length(prefix) - 1))
                if (condition ~ /^all([ \t]+#.*|[ \t]*)$/) next
                while (match(condition, /^[ \t]*(user|group)[ \t=]+("[^"]*"|[^" \t=]+)[ \t]*/)) {
                    condition = substr(condition, RLENGTH + 1)
                }
                if (condition !~ /^[ \t]*(#.*)?$/) unsafe = 1
            }
            END { exit !parsed || unsafe }
        ' <<< "$trace"; then
        return 0
    fi
    echo -e "${RED}${CROSS}${NC} Cannot verify SSH connection context. A complete SSH_CONNECTION is required for connection-dependent Match rules." >&2
    echo >&2
    return 1
}

effective_ssh_configuration() {
    verify_ssh_connection_context || return 1
    local client_ip client_port server_ip server_port client_host config resolved_host
    local context=(user=root)
    if [[ -n "$SSH_CONNECTION" ]]; then
        read -r client_ip client_port server_ip server_port <<< "$SSH_CONNECTION" || return 1
        client_host="$client_ip"
        config=$(sshd -T -f "$SSH_CONFIG") || return 1
        if grep -qx 'usedns yes' <<< "$config"; then
            resolved_host=$(getent hosts "$client_ip" | awk 'NR == 1 {print $2}')
            if [[ -n "$resolved_host" ]] && getent ahosts "$resolved_host" |
                awk -v ip="$client_ip" '$1 == ip {found = 1} END {exit !found}'; then
                client_host="${resolved_host,,}"
            fi
        fi
        context+=("addr=$client_ip" "host=$client_host" "laddr=$server_ip" "lport=$server_port")
    fi
    local args=() item
    for item in "${context[@]}"; do
        args+=(-C "$item")
    done
    sshd -T -f "$SSH_CONFIG" "${args[@]}"
}

verify_authorized_keys_path() {
    local config="$1" key_path resolved_path authorized_path
    local paths=()
    authorized_path=$(realpath -m -- "$AUTHORIZED_KEYS") || exit 1
    read -r -a paths <<< "$(awk '$1 == "authorizedkeysfile" {$1 = ""; print}' <<< "$config")"
    for key_path in "${paths[@]}"; do
        key_path="${key_path//%h/$ROOT_HOME}"
        key_path="${key_path//%u/root}"
        key_path="${key_path//%U/0}"
        key_path="${key_path//%%/%}"
        [[ "$key_path" = /* ]] || key_path="${ROOT_HOME}/${key_path}"
        if resolved_path=$(realpath -m -- "$key_path") && [[ "$resolved_path" = "$authorized_path" ]]; then
            return 0
        fi
    done
    echo -e "${RED}${CROSS}${NC} Failed to verify AuthorizedKeysFile. It does not include ${BLUE}${AUTHORIZED_KEYS}${NC}."
    echo
    exit 1
}

verify_authentication_settings() {
    local mode="$1" config method=publickey
    [[ "$mode" != yes ]] || method=password
    if ! config=$(effective_ssh_configuration); then
        echo -e "${RED}${CROSS}${NC} Failed to determine effective SSH settings. Check the connection context and Match rules."
        echo
        exit 1
    fi
    verify_authorized_keys_path "$config"
    if ! grep -qx 'pubkeyauthentication yes' <<< "$config" ||
        { [[ "$mode" != prepare ]] &&
            { ! grep -qx "passwordauthentication $mode" <<< "$config" ||
                ! grep -qx 'kbdinteractiveauthentication no' <<< "$config"; }; } ||
        { [[ "$mode" = yes ]] && ! grep -qx 'permitrootlogin yes' <<< "$config"; } ||
        { [[ "$mode" != yes ]] && ! grep -Eq '^permitrootlogin (yes|prohibit-password|without-password)$' <<< "$config"; } ||
        ! grep -Eq "^authenticationmethods (.* )?(any|$method)( .*|$)" <<< "$config"; then
        echo -e "${RED}${CROSS}${NC} Failed to verify the requested login method. Check Include and Match rules."
        echo
        exit 1
    fi
}

#======================
# SERVICE VERIFICATION
#======================

verify_ssh_service() {
    echo -e "${CYAN}${INFO}${NC} Checking SSH service status..."
    echo -e "${GRAY}  ${ARROW}${NC} Checking service availability"
    if ! systemctl is-active --quiet ssh; then
        echo -e "${RED}${CROSS}${NC} Failed to find a running SSH service"
        echo
        exit 1
    fi
    local listener_pid listener_title
    local listener_pattern='^sshd: /usr/sbin/sshd( -[46Deqr]+| -p ?[0-9]+)* \[listener\] [0-9]+ of [0-9]+-[0-9]+ startups$'
    if ! listener_pid=$(systemctl show -p MainPID --value ssh) ||
        [[ ! "$listener_pid" =~ ^[1-9][0-9]*$ ]] ||
        ! listener_title=$(ps -ww -p "$listener_pid" -o args=) ||
        [[ ! "$listener_title" =~ $listener_pattern ]]; then
        echo -e "${RED}${CROSS}${NC} Failed to verify SSH daemon launch options. A standard ssh.service without -f or -o overrides is required."
        echo
        exit 1
    fi
    verify_ssh_connection_context || exit 1
    echo -e "${GREEN}${CHECK}${NC} SSH service verified"
    echo
}

#=============================
# KEY GENERATION INSTRUCTIONS
#=============================

display_key_generation_instructions() {
    echo -e "${CYAN}Create for Windows:${NC}"
    echo -e "${WHITE}ssh-keygen -t ed25519 -C \"server_name\" -f \"C:\\Users\\your_username\\.ssh\\server_name\"${NC}"
    echo
    echo -e "${CYAN}Create for Linux/Mac:${NC}"
    echo -e "${WHITE}ssh-keygen -t ed25519 -C \"server_name\" -f \"\$HOME/.ssh/server_name\"${NC}"
    echo
}

#=====================
# SSH DIRECTORY SETUP
#=====================

setup_ssh_directory() {
    echo -e "${CYAN}${INFO}${NC} Setting up SSH directory structure..."
    echo -e "${GRAY}  ${ARROW}${NC} Creating SSH directory ${BLUE}${SSH_DIR}${NC}"
    check_command "prepare the SSH directory" mkdir -p "${SSH_DIR}"
    echo -e "${GREEN}${CHECK}${NC} SSH directory ready"
    echo
}

#==================
# PUBLIC KEY INPUT
#==================

get_public_key_fingerprint() {
    local public_key="$1" label
    [[ "$public_key" =~ ^(ssh-|ecdsa-|sk-) ]] || return 1
    label=$(ssh-keygen -lf - 2>/dev/null <<< "$public_key") || return 1
    awk '{print $2}' <<< "$label"
}

input_public_key() {
    local installed message

    if ! command -v ssh-keygen >/dev/null 2>&1; then
        echo -e "${RED}${CROSS}${NC} Failed to find ssh-keygen"
        echo
        exit 1
    fi
    display_key_generation_instructions
    read_input PUBLIC_KEY "Insert public key and press Enter: "

    while true; do
        if ! PUBLIC_KEY_FINGERPRINT=$(get_public_key_fingerprint "$PUBLIC_KEY"); then
            message="Invalid public key. Please enter a valid SSH public key."
        else
            message=""
            for installed in "${ALL_KEY_FINGERPRINTS[@]}"; do
                if [[ "$installed" = "$PUBLIC_KEY_FINGERPRINT" ]]; then
                    message="This public key is already installed. Use a new key."
                    break
                fi
            done
            [[ -n "$message" ]] || return 0
        fi

        echo
        echo -e "${RED}${CROSS}${NC} $message"
        echo
        read_input PUBLIC_KEY "Insert public key and press Enter: "
    done
}

#====================
# PUBLIC KEY ADDITION
#====================

add_public_key() {
    local public_key="$1" fingerprint="$2"
    echo -e "${CYAN}${INFO}${NC} Adding public key to authorized keys..."
    echo -e "${GRAY}  ${ARROW}${NC} Writing authorized_keys"
    if [[ -f "$AUTHORIZED_KEYS" ]]; then
        check_command "prepare the authorized keys file" cp -- "$AUTHORIZED_KEYS" "${TRANSACTION_DIR}/keys.new"
    fi
    if ! printf '\n%s\n' "$public_key" >> "${TRANSACTION_DIR}/keys.new" ||
        ! replace_file "${TRANSACTION_DIR}/keys.new" "$AUTHORIZED_KEYS"; then
        echo -e "${RED}${CROSS}${NC} Failed to add public key to ${BLUE}${AUTHORIZED_KEYS}${NC}"
        echo
        exit 1
    fi
    echo -e "${GRAY}  ${ARROW}${NC} Saving managed SSH key fingerprint"
    if [[ -f "$MANAGED_FINGERPRINTS" ]]; then
        check_command "prepare the managed fingerprint list" cp -- "$MANAGED_FINGERPRINTS" "${TRANSACTION_DIR}/managed.new"
        printf '\n' >> "${TRANSACTION_DIR}/managed.new" || exit 1
    fi
    if ! printf '%s\n' "$fingerprint" >> "${TRANSACTION_DIR}/managed.new" ||
        ! replace_file "${TRANSACTION_DIR}/managed.new" "$MANAGED_FINGERPRINTS"; then
        echo -e "${RED}${CROSS}${NC} Failed to save managed SSH key fingerprint"
        echo
        exit 1
    fi
    echo -e "${GREEN}${CHECK}${NC} Public key added"
    echo
}

#==================
# FILE PERMISSIONS
#==================

set_file_permissions() {
    echo -e "${CYAN}${INFO}${NC} Setting secure file permissions..."
    echo -e "${GRAY}  ${ARROW}${NC} Setting SSH directory permissions (700)"
    check_command "set SSH directory permissions" chmod 700 "${SSH_DIR}"
    echo -e "${GRAY}  ${ARROW}${NC} Securing authorized_keys file (600)"
    check_command "set authorized_keys permissions" chmod 600 "${AUTHORIZED_KEYS}"
    echo -e "${GREEN}${CHECK}${NC} File permissions configured"
    echo
}

#======================
# CONFIGURATION BACKUP
#======================

create_configuration_backup() {
    echo -e "${CYAN}${INFO}${NC} Checking SSH configuration backup..."
    echo -e "${GRAY}  ${ARROW}${NC} Checking ${BLUE}${BACKUP_CONFIG}${NC}"
    if [[ -f "$BACKUP_CONFIG" ]]; then
        echo -e "${GREEN}${CHECK}${NC} Existing SSH configuration backup kept"
    else
        echo -e "${GRAY}  ${ARROW}${NC} Saving the original SSH configuration"
        check_command "create the SSH configuration backup" replace_file "$SSH_CONFIG" "$BACKUP_CONFIG" "$SSH_CONFIG"
        echo -e "${GREEN}${CHECK}${NC} SSH configuration backup created"
    fi
    echo
}

#==========================
# SSH CONFIGURATION UPDATE
#==========================

update_ssh_configuration() {
    local mode="${1:-no}"

    echo -e "${CYAN}${INFO}${NC} Updating SSH configuration parameters..."
    echo -e "${GRAY}  ${ARROW}${NC} Enabling PubkeyAuthentication"
    echo -e "${GRAY}  ${ARROW}${NC} Preserving provider configuration and Include files"
    {
        echo '# BEGIN SSH KEY MANAGER' || exit 1
        echo 'PubkeyAuthentication yes' || exit 1
        if [[ "$mode" != prepare ]]; then
            echo "PasswordAuthentication $mode" || exit 1
            echo 'KbdInteractiveAuthentication no' || exit 1
            if [[ "$mode" = yes ]]; then
                echo 'PermitRootLogin yes' || exit 1
            fi
        fi
        awk -v mode="$mode" '/^# BEGIN SSH KEY MANAGER$/ { block = 1; next }
            /^# END SSH KEY MANAGER$/ { block = 0; next }
            block {
                parameter = tolower($1)
                if (parameter == "pubkeyauthentication") next
                if (mode != "prepare" && (parameter == "passwordauthentication" ||
                    parameter == "kbdinteractiveauthentication" || parameter == "challengeresponseauthentication")) next
                if (mode == "yes" && parameter == "permitrootlogin") next
                print
            }' "$SSH_CONFIG" || exit 1
        echo '# END SSH KEY MANAGER' || exit 1
        awk '/^# BEGIN SSH KEY MANAGER$/ { block = 1; next }
            /^# END SSH KEY MANAGER$/ { block = 0; next }
            !block' "$SSH_CONFIG"
    } > "${TRANSACTION_DIR}/config.new" || exit 1
    check_command "update the SSH configuration" replace_file "${TRANSACTION_DIR}/config.new" "$SSH_CONFIG"
    echo -e "${GREEN}${CHECK}${NC} SSH configuration updated"
    echo
}

#==========================
# CONFIGURATION VALIDATION
#==========================

validate_ssh_configuration() {
    local mode="$1" result

    echo -e "${CYAN}${INFO}${NC} Validating SSH configuration..."
    echo -e "${GRAY}  ${ARROW}${NC} Running syntax check"
    if ! result=$(sshd -t -f "$SSH_CONFIG" 2>&1); then
        echo -e "${RED}${CROSS}${NC} Failed to validate SSH configuration syntax"
        if [[ -n "$result" ]]; then
            printf '%s\n' "$result"
        fi
        echo
        exit 1
    fi
    echo -e "${GRAY}  ${ARROW}${NC} Checking effective SSH authentication settings"
    verify_authentication_settings "$mode"
    echo -e "${GREEN}${CHECK}${NC} SSH configuration validated"
    echo
}

#=================
# SERVICE RELOAD
#=================

reload_ssh_service() {
    echo -e "${CYAN}${INFO}${NC} Reloading SSH service..."
    echo -e "${GRAY}  ${ARROW}${NC} Applying new configuration"
    check_command "reload the SSH service" systemctl reload ssh
    echo -e "${GRAY}  ${ARROW}${NC} Checking service availability"
    check_command "verify the SSH service after reloading" systemctl is-active --quiet ssh
    echo -e "${GREEN}${CHECK}${NC} SSH service reloaded"
    echo
}

#====================
# CONNECTION TESTING
#====================

test_ssh_connection() {
    local method="${1:-key}" success
    echo -e "${YELLOW}${WARNING}${NC} Action required"
    echo

    echo -e "${CYAN}Keep the current session open and run the test in a new terminal.${NC}"
    if [[ "$method" = password ]]; then
        echo -e "${CYAN}Test password authentication without SSH keys.${NC}"
        echo
        echo -e "${WHITE}ssh -F none -o PreferredAuthentications=password -o PubkeyAuthentication=no -o ControlPath=none -p <port> root@<server>${NC}"
    else
        echo -e "${CYAN}Test authentication using only the new private key.${NC}"
        echo
        echo -e "${WHITE}ssh -F none -o IdentityFile=\"<private-key-path>\" -o CertificateFile=none -o IdentityAgent=none -o IdentitiesOnly=yes -o PreferredAuthentications=publickey -o ControlPath=none -p <port> root@<server>${NC}"
    fi
    echo

    while true; do
        read_input success "Connection successful? (y/n): " "$YELLOW"
        case "$success" in
            y|Y)
                break
                ;;
            n|N)
                echo
                echo -e "${RED}${CROSS}${NC} Failed to confirm SSH connection. Reverting changes..."
                echo
                exit 1
                ;;
            *)
                echo
                echo -e "${RED}${CROSS}${NC} Invalid answer. Enter y or n."
                echo
                ;;
        esac
    done

    echo
}

#====================
# COMPLETION DISPLAY
#====================

display_completion_info() {
    echo -e "${PURPLE}=========================${NC}"
    echo -e "${GREEN}${CHECK}${NC} Installation complete"
    echo -e "${PURPLE}=========================${NC}"
    echo
}

#======================
# SSH KEY INSTALLATION
#======================

install_ssh_key() {
    if [[ -z "$SELECTED_KEY" ]]; then
        show_scenario_title "SSH Key Installation"
    fi
    input_public_key
    echo

    show_phase_heading "Preparing SSH key setup"
    verify_ssh_service
    setup_ssh_directory
    begin_transaction
    add_public_key "$PUBLIC_KEY" "$PUBLIC_KEY_FINGERPRINT"
    set_file_permissions
    create_configuration_backup
    update_ssh_configuration prepare
    validate_ssh_configuration prepare
    reload_ssh_service
    test_ssh_connection

    show_phase_heading "Applying SSH key configuration"
    update_ssh_configuration
    validate_ssh_configuration no
    reload_ssh_service
    if [[ -n "$SELECTED_KEY" ]]; then
        remove_selected_key
    fi
    finish_transaction
    display_completion_info
}

#================
# SSH KEY UPDATE
#================

update_ssh_key() {
    show_scenario_title "SSH Key Update"
    select_ssh_key update || return 0
    install_ssh_key
}

#=================
# SSH KEY REMOVAL
#=================

remove_ssh_key() {
    local confirm
    show_scenario_title "SSH Key Removal"
    select_ssh_key remove || return 0
    read_input confirm "Enable root password login and remove key ${SELECTED_FINGERPRINT}? (y/n): " "$YELLOW"
    echo
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        echo -e "${YELLOW}${WARNING}${NC} Removal cancelled"
        echo
        return 0
    fi

    show_phase_heading "Preparing SSH key removal"
    verify_ssh_service
    begin_transaction
    create_configuration_backup

    update_ssh_configuration yes
    validate_ssh_configuration yes
    reload_ssh_service
    test_ssh_connection password

    show_phase_heading "Removing SSH key"
    remove_selected_key
    finish_transaction

    echo -e "${PURPLE}====================${NC}"
    echo -e "${GREEN}${CHECK}${NC} Removal complete"
    echo -e "${PURPLE}====================${NC}"
    echo
}

#=====================
# MAIN MENU FUNCTIONS
#=====================

show_main_menu() {
    load_ssh_keys
    echo
    echo -e "${PURPLE}================${NC}"
    echo -e "${WHITE}SSH KEY MANAGER${NC}"
    echo -e "${PURPLE}================${NC}"
    echo
    echo -e "${CYAN}Please select an option:${NC}"
    echo
    if [[ ${#KEY_LINES[@]} -gt 0 ]]; then
        echo -e "${GREEN}1.${NC} Add SSH key"
        echo -e "${GREEN}2.${NC} Update SSH key"
        echo -e "${RED}3.${NC} Remove SSH key"
        echo -e "${YELLOW}4.${NC} Exit"
    else
        echo -e "${GREEN}1.${NC} Setup SSH key"
        echo -e "${YELLOW}2.${NC} Exit"
    fi
    echo
}

#==================
# MAIN ENTRY POINT
#==================

main() {
    if ! exec < /dev/tty; then
        echo -e "${RED}${CROSS}${NC} An interactive terminal is required."
        echo
        exit 1
    fi
    if [[ $EUID -ne 0 ]]; then
        echo -e "${RED}${CROSS}${NC} Script must be run as root."
        echo
        exit 1
    fi

    exec 9>/run/ssh-key-manager.lock || exit 1
    if ! flock -n 9; then
        echo -e "${RED}${CROSS}${NC} Cannot acquire SSH key manager lock. Another instance may be running."
        echo
        exit 1
    fi
    initialize_ssh_paths

    show_main_menu
    local choice
    read_input choice "Enter your choice: "
    echo
    case "$choice" in
        1)
            SELECTED_KEY=""
            install_ssh_key
            ;;
        2)
            if [[ ${#KEY_LINES[@]} -gt 0 ]]; then
                update_ssh_key
                return
            fi
            echo -e "${YELLOW}${WARNING}${NC} Exiting..."
            echo
            return 0
            ;;
        3)
            if [[ ${#KEY_LINES[@]} -gt 0 ]]; then
                remove_ssh_key
                return
            fi
            echo -e "${RED}${CROSS}${NC} Invalid option. Please enter 1-2."
            echo
            exit 1
            ;;
        4)
            if [[ ${#KEY_LINES[@]} -gt 0 ]]; then
                echo -e "${YELLOW}${WARNING}${NC} Exiting..."
                echo
                return 0
            fi
            echo -e "${RED}${CROSS}${NC} Invalid option. Please enter 1-2."
            echo
            exit 1
            ;;
        *)
            echo -e "${RED}${CROSS}${NC} Invalid option. Please select one of the listed options."
            echo
            exit 1
            ;;
    esac
}

# Execute main function
main

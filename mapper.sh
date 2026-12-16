#!/usr/bin/env bash

set -o pipefail

SUBNET="192.168.1.0/24"
WARMUP_TIMEOUT_MS=300
BASELINE_TIMEOUT_MS=1000
BASELINE_RETRIES=2
MONITOR_TIMEOUT_MS=400
MISSES_REQUIRED=2
LOG_DIRECTORY="${HOME}/switch-port-tests"
STATE_DIRECTORY="${HOME}/.local/share/switch-port-mapper"
STATE_RESULTS="${STATE_DIRECTORY}/results.tsv"
STATE_SWITCHES="${STATE_DIRECTORY}/switches.txt"
STATE_IGNORED="${STATE_DIRECTORY}/ignored.txt"
STATE_LINKS="${STATE_DIRECTORY}/links.tsv"
STATE_COMMENTS="${STATE_DIRECTORY}/comments.tsv"
RAW_DIRECTORY="${STATE_DIRECTORY}/raw"
MAX_LISTED_IPS=14

BOLD='\033[1m'
DIM='\033[2m'
GREEN='\033[32m'
YELLOW='\033[33m'
RED='\033[31m'
CYAN='\033[36m'
MAGENTA='\033[35m'
RESET='\033[0m'

switches=()
test_switches=()
test_ports=()
test_times=()
test_baseline_counts=()
test_impacted_ips=()
test_flapped_ips=()

ignore_rules=()
link_parents=()
link_ports=()
link_children=()

comment_switches=()
comment_ports=()
comment_texts=()

declare -A mac_of=()
declare -A hostname_of=()
declare -A local_addresses=()
gateway_address=""
show_filtered_hosts=1

show_cursor() {
    printf '\033[?25h'
}

hide_cursor() {
    printf '\033[?25l'
}

cleanup() {
    show_cursor
}

trap cleanup EXIT
trap 'show_cursor; printf "\nInterrupted. Completed tests are already saved in %s\n" "$STATE_RESULTS"; exit 130' INT TERM

require_dependencies() {
    if (( BASH_VERSINFO[0] < 4 || ( BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 3 ) )); then
        echo "This script requires bash 4.3 or newer (uses namerefs)."
        exit 1
    fi

    if ! command -v fping >/dev/null 2>&1; then
        echo "This script requires fping."
        echo "Install it with: sudo apt install fping"
        exit 1
    fi
}

clear_screen() {
    printf '\033[2J\033[H'
}

home_cursor() {
    printf '\033[H'
}

clear_to_end_of_screen() {
    printf '\033[J'
}

terminal_rows() {
    local rows
    rows="$(stty size 2>/dev/null | cut -d' ' -f1)"
    printf '%s' "${rows:-24}"
}

# IFS=$'\t' read collapses consecutive tabs because tab is IFS whitespace,
# which shifts every field after an empty one. Split manually instead.
split_tsv() {
    local line="$1"
    local -n fields_reference="$2"

    fields_reference=()
    while [[ "$line" == *$'\t'* ]]; do
        fields_reference+=("${line%%$'\t'*}")
        line="${line#*$'\t'}"
    done
    fields_reference+=("$line")
}

sanitize_for_filename() {
    printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_'
}

# ---------------------------------------------------------------------------
# Persistent state
# ---------------------------------------------------------------------------

init_state() {
    mkdir -p "$STATE_DIRECTORY" "$RAW_DIRECTORY"

    if [[ ! -f "$STATE_RESULTS" ]]; then
        printf 'started\tswitch\tport\tbaseline\tdown_ips\tflapped_ips\n' > "$STATE_RESULTS"
    fi

    [[ -f "$STATE_SWITCHES" ]] || : > "$STATE_SWITCHES"
    [[ -f "$STATE_IGNORED" ]] || {
        {
            echo "# One rule per line. Rules only affect what is DISPLAYED and MAPPED."
            echo "# Every IP that drops is still recorded in results.tsv and raw/ forever."
            echo "# Formats (globs allowed):"
            echo "#   ip    192.168.1.77"
            echo "#   mac   aa:bb:cc:*"
            echo "#   host  *iphone*"
        } > "$STATE_IGNORED"
    }
    [[ -f "$STATE_LINKS" ]] || printf 'parent_switch\tparent_port\tchild_switch\n' > "$STATE_LINKS"
    [[ -f "$STATE_COMMENTS" ]] || printf 'switch\tport\tcomment\n' > "$STATE_COMMENTS"

    load_state
}

load_state() {
    local line
    local -a fields=()

    switches=()
    while IFS= read -r line; do
        [[ -n "$line" ]] && switches+=("$line")
    done < "$STATE_SWITCHES"

    test_switches=()
    test_ports=()
    test_times=()
    test_baseline_counts=()
    test_impacted_ips=()
    test_flapped_ips=()

    while IFS= read -r line; do
        split_tsv "$line" fields
        (( ${#fields[@]} < 3 )) && continue
        [[ "${fields[0]}" == "started" || -z "${fields[2]}" ]] && continue
        test_times+=("${fields[0]}")
        test_switches+=("${fields[1]}")
        test_ports+=("${fields[2]}")
        test_baseline_counts+=("${fields[3]:-0}")
        test_impacted_ips+=("${fields[4]:-}")
        test_flapped_ips+=("${fields[5]:-}")
    done < "$STATE_RESULTS"

    load_ignore_rules

    link_parents=()
    link_ports=()
    link_children=()
    while IFS= read -r line; do
        split_tsv "$line" fields
        (( ${#fields[@]} < 3 )) && continue
        [[ "${fields[0]}" == "parent_switch" || -z "${fields[2]}" ]] && continue
        link_parents+=("${fields[0]}")
        link_ports+=("${fields[1]}")
        link_children+=("${fields[2]}")
    done < "$STATE_LINKS"

    comment_switches=()
    comment_ports=()
    comment_texts=()
    while IFS= read -r line; do
        split_tsv "$line" fields
        (( ${#fields[@]} < 3 )) && continue
        [[ "${fields[0]}" == "switch" || -z "${fields[0]}" ]] && continue
        comment_switches+=("${fields[0]}")
        comment_ports+=("${fields[1]}")
        comment_texts+=("${fields[2]}")
    done < "$STATE_COMMENTS"
}

# ---------------------------------------------------------------------------
# Comments  (per switch, and per switch/port)
# ---------------------------------------------------------------------------

# comment_for <switch> [port]   - port omitted or empty means the switch itself
comment_for() {
    local switch="$1" port="${2:-}" index

    for index in "${!comment_switches[@]}"; do
        if [[ "${comment_switches[$index]}" == "$switch" && "${comment_ports[$index]}" == "$port" ]]; then
            printf '%s' "${comment_texts[$index]}"
            return
        fi
    done
}

set_comment() {
    local switch="$1" port="$2" text="$3" index

    text="${text//$'\t'/ }"
    text="${text//$'\n'/ }"

    for index in "${!comment_switches[@]}"; do
        if [[ "${comment_switches[$index]}" == "$switch" && "${comment_ports[$index]}" == "$port" ]]; then
            comment_texts[$index]="$text"
            rewrite_comments_file
            return 0
        fi
    done

    [[ -z "$text" ]] && return 0
    comment_switches+=("$switch")
    comment_ports+=("$port")
    comment_texts+=("$text")
    printf '%s\t%s\t%s\n' "$switch" "$port" "$text" >> "$STATE_COMMENTS"
}

rewrite_comments_file() {
    local index

    {
        printf 'switch\tport\tcomment\n'
        for index in "${!comment_switches[@]}"; do
            [[ -z "${comment_texts[$index]}" ]] && continue
            printf '%s\t%s\t%s\n' \
                "${comment_switches[$index]}" "${comment_ports[$index]}" "${comment_texts[$index]}"
        done
    } > "$STATE_COMMENTS"
}

# Prompt for and store one comment. Empty port means the switch itself.
edit_comment() {
    local switch="$1" port="$2" existing text

    existing="$(comment_for "$switch" "$port")"

    clear_screen
    if [[ -z "$port" ]]; then
        printf "${BOLD}Comment on switch ${CYAN}%s${RESET}\n\n" "$switch"
    else
        printf "${BOLD}Comment on ${CYAN}%s${RESET}${BOLD} port ${CYAN}%s${RESET}\n\n" "$switch" "$port"
    fi

    if [[ -n "$existing" ]]; then
        printf "Current: ${YELLOW}%s${RESET}\n\n" "$existing"
        printf "${DIM}Enter new text, press Enter alone to keep it, or type - to clear it.${RESET}\n"
    else
        printf "${DIM}No comment set yet. Press Enter alone to cancel.${RESET}\n"
    fi
    echo

    IFS= read -r -e -p "> " text

    case "$text" in
        "") return 0 ;;
        -)  set_comment "$switch" "$port" "" ;;
        *)  set_comment "$switch" "$port" "$text" ;;
    esac
}

# Menu that picks what to comment on for a given switch.
comment_menu() {
    local switch="$1" choice port

    while true; do
        clear_screen
        printf "${BOLD}Comments on ${CYAN}%s${RESET}\n\n" "$switch"
        printf "  ${BOLD}switch${RESET}  ${YELLOW}%s${RESET}\n" "$(comment_for "$switch")"

        while read -r port; do
            [[ -z "$port" ]] && continue
            printf "  ${BOLD}port %-8s${RESET} ${YELLOW}%s${RESET}\n" "$port" "$(comment_for "$switch" "$port")"
        done < <(ports_tested_on "$switch")

        echo
        printf "${BOLD}Commands${RESET}\n"
        printf "  S          Edit the comment on the switch itself\n"
        printf "  <port>     Edit the comment on that port (any port, tested or not)\n"
        printf "  B          Back\n\n"

        read -r -p "> " choice
        case "${choice^^}" in
            B|"") return 0 ;;
            S) edit_comment "$switch" "" ;;
            *) edit_comment "$switch" "${choice//$'\t'/ }" ;;
        esac
    done
}

load_ignore_rules() {
    local line

    ignore_rules=()
    while IFS= read -r line; do
        line="${line%%#*}"
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -n "$line" ]] && ignore_rules+=("$line")
    done < "$STATE_IGNORED"
}

append_result_to_disk() {
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" "$6" >> "$STATE_RESULTS"
}

switch_exists() {
    local requested_switch="$1" existing_switch

    for existing_switch in "${switches[@]}"; do
        [[ "$existing_switch" == "$requested_switch" ]] && return 0
    done

    return 1
}

add_switch() {
    local new_switch="$1"

    if [[ -n "$new_switch" ]] && ! switch_exists "$new_switch"; then
        switches+=("$new_switch")
        printf '%s\n' "$new_switch" >> "$STATE_SWITCHES"
    fi
}

# ---------------------------------------------------------------------------
# Ignore rules  (view filter only - raw data is never discarded)
# ---------------------------------------------------------------------------

is_ignored() {
    local address="$1" rule kind pattern value

    for rule in "${ignore_rules[@]}"; do
        kind="${rule%%[[:space:]]*}"
        pattern="${rule#*[[:space:]]}"
        pattern="${pattern#"${pattern%%[![:space:]]*}"}"

        case "${kind,,}" in
            ip)   value="$address" ;;
            mac)  value="${mac_of[$address]:-}" ;;
            host) value="${hostname_of[$address]:-}" ;;
            *)    value="$address"; pattern="$rule" ;;
        esac

        [[ -z "$value" || "$value" == "-" ]] && continue
        # shellcheck disable=SC2053
        [[ "${value,,}" == ${pattern,,} ]] && return 0
    done

    return 1
}

add_ignore_rule() {
    local rule="$1"

    printf '%s\n' "$rule" >> "$STATE_IGNORED"
    ignore_rules+=("$rule")
}

# Split a CSV of IPs into mapped (kept) and filtered (ignored) arrays.
partition_by_filter() {
    local csv="$1"
    local -n kept_reference="$2"
    local -n filtered_reference="$3"
    local -a all=()
    local ip

    kept_reference=()
    filtered_reference=()
    [[ -z "$csv" ]] && return 0

    IFS=',' read -r -a all <<< "$csv"
    for ip in "${all[@]}"; do
        if is_ignored "$ip"; then
            filtered_reference+=("$ip")
        else
            kept_reference+=("$ip")
        fi
    done
}

manage_ignore_list() {
    local choice rule kind pattern

    while true; do
        clear_screen
        printf "${BOLD}Ignore rules${RESET}   ${DIM}%s${RESET}\n\n" "$STATE_IGNORED"
        printf "${DIM}These hide flapping wireless clients from the map.\n"
        printf "Nothing is deleted - results.tsv and raw/ always keep every IP.${RESET}\n\n"

        if (( ${#ignore_rules[@]} == 0 )); then
            printf "  ${DIM}No rules yet.${RESET}\n\n"
        else
            for rule in "${ignore_rules[@]}"; do
                printf "  ${YELLOW}%s${RESET}\n" "$rule"
            done
            echo
        fi

        printf "${BOLD}Commands${RESET}\n"
        printf "  h <glob>   Ignore by hostname   e.g.  h *iphone*\n"
        printf "  m <glob>   Ignore by MAC/OUI    e.g.  m 3c:22:fb:*\n"
        printf "  i <ip>     Ignore one address   e.g.  i 192.168.1.77\n"
        printf "  e          Open the file in \$EDITOR\n"
        printf "  b          Back\n\n"

        read -r -p "> " choice
        kind="${choice%%[[:space:]]*}"
        pattern="${choice#*[[:space:]]}"

        case "${kind,,}" in
            h) [[ "$pattern" != "$choice" && -n "$pattern" ]] && add_ignore_rule "host $pattern" ;;
            m) [[ "$pattern" != "$choice" && -n "$pattern" ]] && add_ignore_rule "mac $pattern" ;;
            i) [[ "$pattern" != "$choice" && -n "$pattern" ]] && add_ignore_rule "ip $pattern" ;;
            e) "${EDITOR:-nano}" "$STATE_IGNORED"; load_ignore_rules ;;
            b|"") return 0 ;;
        esac
    done
}

# ---------------------------------------------------------------------------
# Switch-to-switch links
# ---------------------------------------------------------------------------

link_child_of() {
    local parent="$1" port="$2" index result=""

    for index in "${!link_parents[@]}"; do
        if [[ "${link_parents[$index]}" == "$parent" && "${link_ports[$index]}" == "$port" ]]; then
            result="${link_children[$index]}"
        fi
    done

    printf '%s' "$result"
}

set_port_link() {
    local parent="$1" port="$2" child="$3" index

    for index in "${!link_parents[@]}"; do
        if [[ "${link_parents[$index]}" == "$parent" && "${link_ports[$index]}" == "$port" ]]; then
            link_children[$index]="$child"
            rewrite_links_file
            return 0
        fi
    done

    link_parents+=("$parent")
    link_ports+=("$port")
    link_children+=("$child")
    printf '%s\t%s\t%s\n' "$parent" "$port" "$child" >> "$STATE_LINKS"
}

rewrite_links_file() {
    local index

    {
        printf 'parent_switch\tparent_port\tchild_switch\n'
        for index in "${!link_parents[@]}"; do
            [[ -z "${link_children[$index]}" ]] && continue
            printf '%s\t%s\t%s\n' \
                "${link_parents[$index]}" "${link_ports[$index]}" "${link_children[$index]}"
        done
    } > "$STATE_LINKS"
}

# Mapped (unfiltered-out) IP count for a switch/port, or -1 if never tested.
mapped_count_for() {
    local switch="$1" port="$2" latest
    local -a kept=() filtered=()

    latest="$(latest_test_index "$switch" "$port")"
    if [[ -z "$latest" ]]; then
        printf '%s' "-1"
        return
    fi

    partition_by_filter "${test_impacted_ips[$latest]}" kept filtered
    printf '%s' "${#kept[@]}"
}

# The tested port on a switch that lost the most hosts - almost always its uplink.
likely_uplink_port() {
    local switch="$1" port best_port="" best_count=-1 count

    while read -r port; do
        [[ -z "$port" ]] && continue
        count="$(mapped_count_for "$switch" "$port")"
        if (( count > best_count )); then
            best_count="$count"
            best_port="$port"
        fi
    done < <(ports_tested_on "$switch")

    (( best_count < 1 )) && return 0
    printf '%s' "$best_port"
}

# Show a switch's tested ports with loss counts, flagging the likely uplink.
show_port_hints() {
    local switch="$1" port count hint

    hint="$(likely_uplink_port "$switch")"
    printf "  ${DIM}Tested ports on %s:${RESET}\n" "$switch"

    local any=0
    while read -r port; do
        [[ -z "$port" ]] && continue
        any=1
        count="$(mapped_count_for "$switch" "$port")"
        printf "    port %-10s %3s host(s) lost" "$port" "$count"
        [[ "$port" == "$hint" ]] && printf "   ${YELLOW}<- likely the uplink${RESET}"
        printf "\n"
    done < <(ports_tested_on "$switch")

    (( any == 0 )) && printf "    ${DIM}(none tested yet)${RESET}\n"
}

# ---------------------------------------------------------------------------
# Link manager  (add / edit / reverse / delete switch-to-switch links)
# ---------------------------------------------------------------------------

delete_link() {
    local target="$1" index
    local -a parents=() ports=() children=()

    for index in "${!link_parents[@]}"; do
        (( index == target )) && continue
        parents+=("${link_parents[$index]}")
        ports+=("${link_ports[$index]}")
        children+=("${link_children[$index]}")
    done

    link_parents=(${parents+"${parents[@]}"})
    link_ports=(${ports+"${ports[@]}"})
    link_children=(${children+"${children[@]}"})
    rewrite_links_file
}

# Flip A[portA] -> B into B[portB] -> A.
reverse_link() {
    local index="$1"
    local old_parent="${link_parents[$index]}"
    local old_port="${link_ports[$index]}"
    local old_child="${link_children[$index]}"
    local suggestion new_port

    suggestion="$(likely_uplink_port "$old_child")"

    clear_screen
    printf "${BOLD}Reverse a link${RESET}\n\n"
    printf "  Currently: ${CYAN}%s${RESET} port ${CYAN}%s${RESET} ${MAGENTA}->${RESET} ${CYAN}%s${RESET}\n" \
        "$old_parent" "$old_port" "$old_child"
    printf "  Will become: ${CYAN}%s${RESET} port ${CYAN}?${RESET} ${MAGENTA}->${RESET} ${CYAN}%s${RESET}\n\n" \
        "$old_child" "$old_parent"
    printf "${DIM}It is the same cable either way. What changes is which switch is\n"
    printf "recorded as upstream. Give the port number on %s that the cable\n" "$old_child"
    printf "actually lands in.${RESET}\n\n"

    show_port_hints "$old_child"
    echo

    if [[ -n "$suggestion" ]]; then
        printf "Port on %s [Enter = %s, ? = unknown, B = cancel]: " "$old_child" "$suggestion"
    else
        printf "Port on %s [? = unknown, B = cancel]: " "$old_child"
    fi
    IFS= read -r new_port

    case "${new_port^^}" in
        B) return 0 ;;
        "") new_port="${suggestion:-?}" ;;
    esac

    link_parents[$index]="$old_child"
    link_ports[$index]="${new_port//$'\t'/ }"
    link_children[$index]="$old_parent"
    rewrite_links_file
}

manage_links() {
    local choice kind argument index switch_index parent port child

    while true; do
        clear_screen
        printf "${BOLD}Switch-to-switch links${RESET}\n\n"
        printf "${DIM}Each line reads: upstream switch [port] -> downstream switch.\n"
        printf "The port named is the one on the UPSTREAM switch.${RESET}\n\n"

        if (( ${#link_parents[@]} == 0 )); then
            printf "  ${DIM}No links recorded.${RESET}\n\n"
        else
            for index in "${!link_parents[@]}"; do
                printf "  ${BOLD}%d)${RESET} ${CYAN}%s${RESET} port ${CYAN}%s${RESET}  ${MAGENTA}->${RESET}  ${CYAN}%s${RESET}" \
                    "$((index + 1))" "${link_parents[$index]}" "${link_ports[$index]}" "${link_children[$index]}"
                child="$(comment_for "${link_parents[$index]}" "${link_ports[$index]}")"
                [[ -n "$child" ]] && printf "   ${YELLOW}%s${RESET}" "$child"
                printf "\n"
            done
            echo
        fi

        printf "${BOLD}Commands${RESET}\n"
        printf "  R <n>   Reverse a link (swap which switch is upstream)\n"
        printf "  P <n>   Change the port on the upstream switch\n"
        printf "  E <n>   Change the downstream switch\n"
        printf "  D <n>   Delete a link\n"
        printf "  A       Add a link\n"
        printf "  B       Back\n\n"

        read -r -p "> " choice
        kind="${choice%%[[:space:]]*}"
        argument="${choice#*[[:space:]]}"
        [[ "$argument" == "$choice" ]] && argument=""
        index=$(( argument - 1 ))

        case "${kind^^}" in
            B|"") return 0 ;;
            A)
                clear_screen
                printf "${BOLD}Add a link${RESET}\n\n"
                for switch_index in "${!switches[@]}"; do
                    printf "  ${BOLD}%d)${RESET} %s\n" "$((switch_index + 1))" "${switches[$switch_index]}"
                done
                echo
                read -r -p "Upstream switch (number): " parent
                [[ "$parent" =~ ^[0-9]+$ ]] || continue
                (( parent >= 1 && parent <= ${#switches[@]} )) || continue
                parent="${switches[$((parent - 1))]}"
                echo
                show_port_hints "$parent"
                echo
                read -r -p "Port on $parent: " port
                [[ -z "$port" ]] && continue
                assign_port_link "$parent" "${port//$'\t'/ }"
                ;;
            R|P|E|D)
                [[ "$argument" =~ ^[0-9]+$ ]] || continue
                (( index >= 0 && index < ${#link_parents[@]} )) || continue
                case "${kind^^}" in
                    R) reverse_link "$index" ;;
                    D) delete_link "$index" ;;
                    P)
                        clear_screen
                        printf "${BOLD}Change the upstream port${RESET}\n\n"
                        printf "  ${CYAN}%s${RESET} port ${CYAN}%s${RESET} -> ${CYAN}%s${RESET}\n\n" \
                            "${link_parents[$index]}" "${link_ports[$index]}" "${link_children[$index]}"
                        show_port_hints "${link_parents[$index]}"
                        echo
                        read -r -p "New port [Enter = cancel]: " port
                        if [[ -n "$port" ]]; then
                            link_ports[$index]="${port//$'\t'/ }"
                            rewrite_links_file
                        fi
                        ;;
                    E) assign_port_link "${link_parents[$index]}" "${link_ports[$index]}" ;;
                esac
                ;;
        esac
    done
}

assign_port_link() {
    local parent="$1" port="$2" choice child switch_index

    clear_screen
    printf "${BOLD}Assign %s port %s to a downstream switch${RESET}\n\n" "$parent" "$port"
    printf "${DIM}Use this when the cable on this port feeds another switch\n"
    printf "rather than a single device.${RESET}\n\n"

    for switch_index in "${!switches[@]}"; do
        [[ "${switches[$switch_index]}" == "$parent" ]] && continue
        printf "  ${BOLD}%d)${RESET} %s\n" "$((switch_index + 1))" "${switches[$switch_index]}"
    done
    echo
    printf "  ${BOLD}N)${RESET} Name a new switch\n"
    printf "  ${BOLD}X)${RESET} Clear any existing assignment\n"
    printf "  ${BOLD}B)${RESET} Back\n\n"

    read -r -p "> " choice

    case "${choice^^}" in
        B|"") return 0 ;;
        X) set_port_link "$parent" "$port" ""; return 0 ;;
        N)
            read -r -p "New switch name: " child
            child="${child//$'\t'/ }"
            if [[ -n "$child" ]]; then
                add_switch "$child"
                set_port_link "$parent" "$port" "$child"
            fi
            ;;
        *)
            if [[ "$choice" =~ ^[0-9]+$ ]]; then
                switch_index=$((choice - 1))
                if (( switch_index >= 0 && switch_index < ${#switches[@]} )); then
                    child="${switches[$switch_index]}"
                    [[ "$child" != "$parent" ]] && set_port_link "$parent" "$port" "$child"
                fi
            fi
            ;;
    esac
}

# ---------------------------------------------------------------------------
# Device identity
# ---------------------------------------------------------------------------

refresh_device_identity() {
    local line address lladdr

    command -v ip >/dev/null 2>&1 || return 0

    while read -r line; do
        address="$(awk '{print $1}' <<< "$line")"
        lladdr="$(awk '{for (i = 1; i <= NF; i++) if ($i == "lladdr") {print $(i + 1); exit}}' <<< "$line")"
        [[ -n "$address" && -n "$lladdr" ]] && mac_of["$address"]="$lladdr"
    done < <(ip neigh show 2>/dev/null)
}

resolve_hostname() {
    local address="$1" resolved

    if [[ -n "${hostname_of[$address]+x}" ]]; then
        printf '%s' "${hostname_of[$address]}"
        return
    fi

    resolved="$(timeout 1 getent hosts "$address" 2>/dev/null | awk '{print $2; exit}')"
    [[ -z "$resolved" ]] && resolved="-"
    hostname_of["$address"]="$resolved"
    printf '%s' "$resolved"
}

describe_address() {
    local address="$1"

    printf '%-16s %-18s %-24s' \
        "$address" "${mac_of[$address]:--}" "$(resolve_hostname "$address")"
}

detect_local_context() {
    local address

    local_addresses=()
    gateway_address=""

    if command -v ip >/dev/null 2>&1; then
        while read -r address; do
            [[ -n "$address" ]] && local_addresses["$address"]=1
        done < <(ip -4 -oneline addr show 2>/dev/null | awk '{split($4, a, "/"); print a[1]}')

        gateway_address="$(ip route show default 2>/dev/null | awk '{print $3; exit}')"
    fi
}

# ---------------------------------------------------------------------------
# Menus
# ---------------------------------------------------------------------------

format_impacted_summary() {
    local csv="$1"
    local -a kept=() filtered=()

    if [[ -z "$csv" ]]; then
        printf 'no IPs lost'
        return
    fi

    partition_by_filter "$csv" kept filtered

    if (( ${#filtered[@]} > 0 )); then
        printf '%d IP(s) lost (+%d filtered)' "${#kept[@]}" "${#filtered[@]}"
    else
        printf '%d IP(s) lost' "${#kept[@]}"
    fi
}

latest_test_index() {
    local switch="$1" port="$2" test_index found=""

    for test_index in "${!test_switches[@]}"; do
        if [[ "${test_switches[$test_index]}" == "$switch" && "${test_ports[$test_index]}" == "$port" ]]; then
            found="$test_index"
        fi
    done

    printf '%s' "$found"
}

ports_tested_on() {
    local switch="$1" test_index
    local -A seen=()
    local -a ordered=()

    for test_index in "${!test_switches[@]}"; do
        if [[ "${test_switches[$test_index]}" == "$switch" ]]; then
            if [[ -z "${seen[${test_ports[$test_index]}]+x}" ]]; then
                seen["${test_ports[$test_index]}"]=1
                ordered+=("${test_ports[$test_index]}")
            fi
        fi
    done

    (( ${#ordered[@]} == 0 )) && return 0
    printf '%s\n' "${ordered[@]}" | sort -V
}

draw_main_menu() {
    local switch_index port latest child comment

    clear_screen
    printf "${BOLD}Switch / Port Mapper${RESET}\n"
    printf "Subnet: ${CYAN}%s${RESET}   State: ${DIM}%s${RESET}\n\n" "$SUBNET" "$STATE_DIRECTORY"

    if (( ${#switches[@]} == 0 )); then
        printf "${DIM}No switches entered yet.${RESET}\n\n"
    else
        for switch_index in "${!switches[@]}"; do
            printf "${BOLD}%d) %s${RESET}" "$((switch_index + 1))" "${switches[$switch_index]}"
            comment="$(comment_for "${switches[$switch_index]}")"
            [[ -n "$comment" ]] && printf "   ${YELLOW}%s${RESET}" "$comment"
            printf "\n"

            local found_port=0
            while read -r port; do
                [[ -z "$port" ]] && continue
                found_port=1
                latest="$(latest_test_index "${switches[$switch_index]}" "$port")"
                child="$(link_child_of "${switches[$switch_index]}" "$port")"
                printf "    ${GREEN}[tested]${RESET} %-14s %s" \
                    "$port" "$(format_impacted_summary "${test_impacted_ips[$latest]}")"
                [[ -n "$child" ]] && printf "  ${MAGENTA}-> %s${RESET}" "$child"
                comment="$(comment_for "${switches[$switch_index]}" "$port")"
                [[ -n "$comment" ]] && printf "\n              ${YELLOW}%s${RESET}" "$comment"
                printf "\n"
            done < <(ports_tested_on "${switches[$switch_index]}")

            if (( found_port == 0 )); then
                printf "    ${DIM}No ports tested.${RESET}\n"
            fi
            echo
        done
    fi

    printf "${BOLD}Commands${RESET}\n"
    printf "  number  Select a switch and start testing its ports\n"
    printf "  N       Add a new switch\n"
    printf "  C       Edit comments on a switch or its ports\n"
    printf "  L       Manage switch-to-switch links (add, reverse, delete)\n"
    printf "  F       Manage ignore rules (filter flapping wireless clients)\n"
    printf "  W       Write results to a log file\n"
    printf "  Q       Write results and quit\n\n"
}

prompt_for_switch() {
    local choice new_switch switch_number

    while true; do
        draw_main_menu
        read -r -p "> " choice

        case "${choice^^}" in
            N)
                read -r -p "Switch name: " new_switch
                if [[ -n "$new_switch" ]]; then
                    new_switch="${new_switch//$'\t'/ }"
                    add_switch "$new_switch"
                    SELECTED_SWITCH="$new_switch"
                    return 0
                fi
                ;;
            C)
                read -r -p "Comment on which switch (number)? " choice
                if [[ "$choice" =~ ^[0-9]+$ ]]; then
                    switch_number=$((choice - 1))
                    (( switch_number >= 0 && switch_number < ${#switches[@]} )) \
                        && comment_menu "${switches[$switch_number]}"
                fi
                ;;
            L) manage_links ;;
            F) manage_ignore_list ;;
            W) save_results; read -r -p "Press Enter to continue..." ;;
            Q) save_results; return 1 ;;
            *)
                if [[ "$choice" =~ ^[0-9]+$ ]]; then
                    switch_number=$((choice - 1))
                    if (( switch_number >= 0 && switch_number < ${#switches[@]} )); then
                        SELECTED_SWITCH="${switches[$switch_number]}"
                        return 0
                    fi
                fi
                ;;
        esac
    done
}

draw_port_menu() {
    local selected_switch="$1"
    local port latest child comment found_port=0

    clear_screen
    printf "${BOLD}Switch:${RESET} ${CYAN}%s${RESET}\n" "$selected_switch"
    comment="$(comment_for "$selected_switch")"
    [[ -n "$comment" ]] && printf "${YELLOW}%s${RESET}\n" "$comment"
    printf "\nPorts tested on this switch:\n"

    while read -r port; do
        [[ -z "$port" ]] && continue
        found_port=1
        latest="$(latest_test_index "$selected_switch" "$port")"
        child="$(link_child_of "$selected_switch" "$port")"
        printf "  ${GREEN}[tested]${RESET} %-14s %s" \
            "$port" "$(format_impacted_summary "${test_impacted_ips[$latest]}")"
        [[ -n "$child" ]] && printf "  ${MAGENTA}-> uplink to %s${RESET}" "$child"
        comment="$(comment_for "$selected_switch" "$port")"
        [[ -n "$comment" ]] && printf "\n              ${YELLOW}%s${RESET}" "$comment"
        printf "\n"
    done < <(ports_tested_on "$selected_switch")

    if (( found_port == 0 )); then
        printf "  ${DIM}None yet.${RESET}\n"
    fi

    echo
    printf "${BOLD}Commands${RESET}\n"
    printf "  <port>  Test that port (you stay on this switch after each test)\n"
    printf "  L       Assign a tested port to a downstream switch\n"
    printf "  M       Manage all links (add, reverse, delete)\n"
    printf "  C       Edit comments on this switch or its ports\n"
    printf "  F       Manage ignore rules\n"
    printf "  W       Write results to a log file\n"
    printf "  B       Back to the switch list\n\n"
}

port_loop() {
    local selected_switch="$1" choice port

    while true; do
        draw_port_menu "$selected_switch"
        read -r -p "Port to test: " choice

        case "${choice^^}" in
            B|"") return 0 ;;
            C) comment_menu "$selected_switch"; continue ;;
            M) manage_links; continue ;;
            F) manage_ignore_list; continue ;;
            W) save_results; read -r -p "Press Enter to continue..."; continue ;;
            L)
                read -r -p "Which port is the uplink? " port
                [[ -n "$port" ]] && assign_port_link "$selected_switch" "${port//$'\t'/ }"
                continue
                ;;
        esac

        monitor_test "$selected_switch" "${choice//$'\t'/ }"
    done
}

# ---------------------------------------------------------------------------
# Scanning
# ---------------------------------------------------------------------------

warm_up_arp_cache() {
    fping -q -r 0 -t "$WARMUP_TIMEOUT_MS" -g "$SUBNET" >/dev/null 2>&1 || true
}

scan_baseline() {
    local -n baseline_reference="$1"

    mapfile -t baseline_reference < <(
        fping -a -r "$BASELINE_RETRIES" -t "$BASELINE_TIMEOUT_MS" -g "$SUBNET" 2>/dev/null || true
    )
}

sorted_associative_keys() {
    local -n associative_array="$1"

    if (( ${#associative_array[@]} == 0 )); then
        return
    fi

    printf '%s\n' "${!associative_array[@]}" | sort -V
}

draw_monitor_screen() {
    local selected_switch="$1"
    local selected_port="$2"
    local baseline_count="$3"
    local -n currently_down_reference="$4"
    local -n impacted_reference="$5"
    local -a impacted_sorted=() mapped=() filtered=()
    local ip status listed=0 rows budget

    mapfile -t impacted_sorted < <(sorted_associative_keys impacted_reference)

    for ip in ${impacted_sorted+"${impacted_sorted[@]}"}; do
        if is_ignored "$ip"; then filtered+=("$ip"); else mapped+=("$ip"); fi
    done

    rows="$(terminal_rows)"
    budget=$(( rows - 16 ))
    (( budget > MAX_LISTED_IPS )) && budget="$MAX_LISTED_IPS"
    (( budget < 3 )) && budget=3

    home_cursor
    printf "${BOLD}Monitoring ${CYAN}%s${RESET}${BOLD} / port ${CYAN}%s${RESET}\033[K\n" \
        "$selected_switch" "$selected_port"
    printf "Baseline: %d responsive   Down now: ${BOLD}%d${RESET}   Filtered: ${DIM}%d${RESET}\033[K\n" \
        "$baseline_count" "${#currently_down_reference[@]}" "${#filtered[@]}"
    printf "${YELLOW}Unplug the switch/port now.${RESET}   ${BOLD}S${RESET}=stop  ${BOLD}F${RESET}=toggle filtered\033[K\n\033[K\n"

    printf "${BOLD}%-16s %-18s %-24s %s${RESET}\033[K\n" "IP" "MAC" "HOSTNAME" "STATE"

    if (( ${#mapped[@]} == 0 )); then
        printf "  ${DIM}Waiting for a device to become unreachable...${RESET}\033[K\n"
    else
        for ip in "${mapped[@]}"; do
            if (( listed >= budget )); then
                printf "${DIM}... and %d more${RESET}\033[K\n" "$(( ${#mapped[@]} - listed ))"
                break
            fi
            if [[ -n "${currently_down_reference[$ip]+x}" ]]; then
                status="${RED}DOWN${RESET}"
            else
                status="${GREEN}up again${RESET}"
            fi
            printf "%s %b" "$(describe_address "$ip")" "$status"
            [[ -n "${local_addresses[$ip]+x}" ]] && printf " ${YELLOW}<- this laptop${RESET}"
            [[ "$ip" == "$gateway_address" ]] && printf " ${YELLOW}<- gateway${RESET}"
            printf "\033[K\n"
            listed=$(( listed + 1 ))
        done
    fi

    printf "\033[K\n"
    if (( ${#filtered[@]} > 0 )); then
        if (( show_filtered_hosts )); then
            printf "${DIM}${BOLD}Filtered by ignore rules (still recorded):${RESET}\033[K\n"
            listed=0
            for ip in "${filtered[@]}"; do
                if (( listed >= 5 )); then
                    printf "${DIM}  ... and %d more${RESET}\033[K\n" "$(( ${#filtered[@]} - listed ))"
                    break
                fi
                printf "${DIM}  %s${RESET}\033[K\n" "$(describe_address "$ip")"
                listed=$(( listed + 1 ))
            done
        else
            printf "${DIM}%d filtered host(s) hidden - press F to show${RESET}\033[K\n" "${#filtered[@]}"
        fi
        printf "\033[K\n"
    fi

    for ip in "${!local_addresses[@]}"; do
        if [[ -n "${currently_down_reference[$ip]+x}" ]]; then
            printf "${RED}${BOLD}WARNING:${RESET} this laptop's own address %s stopped responding.\033[K\n" "$ip"
            printf "You have probably unplugged your own uplink; these results are not usable.\033[K\n"
        fi
    done
    if [[ -n "$gateway_address" && -n "${currently_down_reference[$gateway_address]+x}" ]]; then
        printf "${RED}${BOLD}WARNING:${RESET} default gateway %s is unreachable.\033[K\n" "$gateway_address"
    fi

    clear_to_end_of_screen
}

write_raw_dump() {
    local switch="$1" port="$2" started="$3"
    local -n down_reference="$4"
    local -n flapped_reference="$5"
    local stamp file ip

    stamp="$(date '+%Y%m%d-%H%M%S')"
    file="$RAW_DIRECTORY/${stamp}_$(sanitize_for_filename "$switch")_$(sanitize_for_filename "$port").txt"

    {
        echo "switch:   $switch"
        echo "port:     $port"
        [[ -n "$(comment_for "$switch")" ]] && echo "sw note:  $(comment_for "$switch")"
        [[ -n "$(comment_for "$switch" "$port")" ]] && echo "note:     $(comment_for "$switch" "$port")"
        echo "started:  $started"
        echo "stopped:  $(date '+%Y-%m-%d %H:%M:%S')"
        echo "subnet:   $SUBNET"
        echo
        echo "# Complete unfiltered record. Ignore rules are NOT applied here."
        echo
        echo "[still down when the test was stopped]"
        if (( ${#down_reference[@]} == 0 )); then
            echo "  (none)"
        else
            for ip in "${down_reference[@]}"; do
                printf '  %s%s\n' "$(describe_address "$ip")" \
                    "$(is_ignored "$ip" && printf '  <filtered-in-map>')"
            done
        fi
        echo
        echo "[dropped but recovered before the test was stopped]"
        if (( ${#flapped_reference[@]} == 0 )); then
            echo "  (none)"
        else
            for ip in "${flapped_reference[@]}"; do
                printf '  %s%s\n' "$(describe_address "$ip")" \
                    "$(is_ignored "$ip" && printf '  <filtered-in-map>')"
            done
        fi
        echo
        echo "[plain IP list, every address that went unreachable at any point]"
        printf '%s\n' ${down_reference+"${down_reference[@]}"} ${flapped_reference+"${flapped_reference[@]}"} \
            | grep -v '^$' | sort -V | sed 's/^/  /'
    } > "$file"

    LAST_RAW_FILE="$file"
}

monitor_test() {
    local selected_switch="$1"
    local selected_port="$2"
    local test_started
    local -a baseline_hosts=() unreachable_hosts=() impacted_sorted=()
    local -a still_down=() flapped=()
    local -A miss_counts=() currently_down=() impacted=() unreachable_lookup=()
    local ip key down_csv="" flapped_csv=""

    clear_screen
    printf "Warming the ARP cache...\n"
    warm_up_arp_cache
    printf "Scanning %s for the pre-unplug baseline...\n" "$SUBNET"
    scan_baseline baseline_hosts

    if (( ${#baseline_hosts[@]} == 0 )); then
        echo
        echo "No ICMP-responsive devices were found."
        echo "Check that the laptop is connected to the LAN and that ICMP is allowed."
        read -r -p "Press Enter to return..."
        return
    fi

    refresh_device_identity
    detect_local_context
    for ip in "${baseline_hosts[@]}"; do
        resolve_hostname "$ip" >/dev/null
    done

    test_started="$(date '+%Y-%m-%d %H:%M:%S')"
    hide_cursor
    clear_screen

    while true; do
        unreachable_hosts=()
        unreachable_lookup=()

        mapfile -t unreachable_hosts < <(
            fping -u -r 0 -t "$MONITOR_TIMEOUT_MS" "${baseline_hosts[@]}" 2>/dev/null || true
        )

        for ip in "${unreachable_hosts[@]}"; do
            unreachable_lookup["$ip"]=1
        done

        for ip in "${baseline_hosts[@]}"; do
            if [[ -n "${unreachable_lookup[$ip]+x}" ]]; then
                miss_counts["$ip"]=$(( ${miss_counts[$ip]:-0} + 1 ))
                if (( miss_counts["$ip"] >= MISSES_REQUIRED )); then
                    currently_down["$ip"]=1
                    impacted["$ip"]=1
                fi
            else
                miss_counts["$ip"]=0
                unset 'currently_down[$ip]'
            fi
        done

        draw_monitor_screen \
            "$selected_switch" "$selected_port" "${#baseline_hosts[@]}" \
            currently_down impacted

        key=""
        read -rsn1 -t 0.15 key || true
        case "${key^^}" in
            S) break ;;
            F) show_filtered_hosts=$(( 1 - show_filtered_hosts )); clear_screen ;;
        esac
    done

    show_cursor

    mapfile -t impacted_sorted < <(sorted_associative_keys impacted)
    for ip in ${impacted_sorted+"${impacted_sorted[@]}"}; do
        if [[ -n "${currently_down[$ip]+x}" ]]; then
            still_down+=("$ip")
        else
            flapped+=("$ip")
        fi
    done

    (( ${#still_down[@]} > 0 )) && down_csv="$(IFS=,; echo "${still_down[*]}")"
    (( ${#flapped[@]} > 0 )) && flapped_csv="$(IFS=,; echo "${flapped[*]}")"

    test_switches+=("$selected_switch")
    test_ports+=("$selected_port")
    test_times+=("$test_started")
    test_baseline_counts+=("${#baseline_hosts[@]}")
    test_impacted_ips+=("$down_csv")
    test_flapped_ips+=("$flapped_csv")

    append_result_to_disk \
        "$test_started" "$selected_switch" "$selected_port" \
        "${#baseline_hosts[@]}" "$down_csv" "$flapped_csv"

    write_raw_dump "$selected_switch" "$selected_port" "$test_started" still_down flapped

    post_test_menu "$selected_switch" "$selected_port" still_down flapped
}

post_test_menu() {
    local selected_switch="$1" selected_port="$2"
    local -n down_reference="$3"
    local -n flapped_reference="$4"
    local -a numbered=()
    local choice index ip kind pattern child comment

    numbered=(${down_reference+"${down_reference[@]}"} ${flapped_reference+"${flapped_reference[@]}"})

    while true; do
        clear_screen
        printf "${BOLD}Saved:${RESET} ${CYAN}%s${RESET} / port ${CYAN}%s${RESET}\n" \
            "$selected_switch" "$selected_port"
        child="$(link_child_of "$selected_switch" "$selected_port")"
        [[ -n "$child" ]] && printf "${MAGENTA}This port is assigned as an uplink to %s${RESET}\n" "$child"
        comment="$(comment_for "$selected_switch" "$selected_port")"
        [[ -n "$comment" ]] && printf "${YELLOW}Comment: %s${RESET}\n" "$comment"
        printf "${DIM}Raw record: %s${RESET}\n\n" "${LAST_RAW_FILE:-}"

        printf "${BOLD}All addresses that went unreachable (%d total, unfiltered)${RESET}\n" \
            "${#numbered[@]}"

        if (( ${#numbered[@]} == 0 )); then
            printf "  ${DIM}None.${RESET}\n"
        else
            for index in "${!numbered[@]}"; do
                ip="${numbered[$index]}"
                printf "  ${BOLD}%2d)${RESET} %s" "$((index + 1))" "$(describe_address "$ip")"
                if (( index < ${#down_reference[@]} )); then
                    printf " ${RED}DOWN${RESET}"
                else
                    printf " ${GREEN}recovered${RESET}"
                fi
                is_ignored "$ip" && printf " ${DIM}[filtered]${RESET}"
                printf "\n"
            done
        fi

        echo
        printf "${BOLD}Commands${RESET}\n"
        printf "  <numbers>  Ignore those hosts by hostname if known, else by MAC   e.g.  3 7 9\n"
        printf "  h <glob>   Add a hostname ignore rule   e.g.  h *android*\n"
        printf "  m <glob>   Add a MAC/OUI ignore rule\n"
        printf "  L          Assign this port as an uplink to another switch\n"
        printf "  C          Add or edit the comment on this port\n"
        printf "  Enter      Next port on this switch\n\n"

        read -r -p "> " choice
        kind="${choice%%[[:space:]]*}"
        pattern="${choice#*[[:space:]]}"

        case "${kind^^}" in
            "") return 0 ;;
            L) assign_port_link "$selected_switch" "$selected_port"; continue ;;
            C) edit_comment "$selected_switch" "$selected_port"; continue ;;
        esac

        case "${kind,,}" in
            h) [[ "$pattern" != "$choice" && -n "$pattern" ]] && add_ignore_rule "host $pattern"; continue ;;
            m) [[ "$pattern" != "$choice" && -n "$pattern" ]] && add_ignore_rule "mac $pattern"; continue ;;
        esac

        for index in $choice; do
            [[ "$index" =~ ^[0-9]+$ ]] || continue
            (( index >= 1 && index <= ${#numbered[@]} )) || continue
            ip="${numbered[$((index - 1))]}"
            if [[ -n "${hostname_of[$ip]:-}" && "${hostname_of[$ip]}" != "-" ]]; then
                add_ignore_rule "host ${hostname_of[$ip]}"
            elif [[ -n "${mac_of[$ip]:-}" ]]; then
                add_ignore_rule "mac ${mac_of[$ip]}"
            else
                add_ignore_rule "ip $ip"
            fi
        done
    done
}

# ---------------------------------------------------------------------------
# Reporting
# ---------------------------------------------------------------------------

print_topology() {
    local index parent
    local -A is_child=()

    for index in "${!link_children[@]}"; do
        [[ -n "${link_children[$index]}" ]] && is_child["${link_children[$index]}"]=1
    done

    local printed_any=0
    for parent in "${switches[@]}"; do
        [[ -n "${is_child[$parent]+x}" ]] && continue
        print_topology_branch "$parent" "  " "|$parent|"
        printed_any=1
    done

    # Every switch is someone's child - the links form a loop.
    if (( printed_any == 0 && ${#switches[@]} > 0 )); then
        echo "  (no root switch found - the links form a loop, check them with L)"
        for parent in "${switches[@]}"; do
            print_topology_branch "$parent" "  " "|$parent|"
            break
        done
    fi
}

print_topology_branch() {
    local switch="$1" indent="$2" visited="${3:-}" index

    local note child_switch
    note="$(comment_for "$switch")"
    if [[ -n "$note" ]]; then
        printf '%s%s   (%s)\n' "$indent" "$switch" "$note"
    else
        printf '%s%s\n' "$indent" "$switch"
    fi
    for index in "${!link_parents[@]}"; do
        if [[ "${link_parents[$index]}" == "$switch" && -n "${link_children[$index]}" ]]; then
            child_switch="${link_children[$index]}"
            note="$(comment_for "$switch" "${link_ports[$index]}")"
            if [[ -n "$note" ]]; then
                printf '%s  port %s ->   (%s)\n' "$indent" "${link_ports[$index]}" "$note"
            else
                printf '%s  port %s ->\n' "$indent" "${link_ports[$index]}"
            fi
            if [[ "$visited" == *"|$child_switch|"* ]]; then
                printf '%s    %s   (loop - already shown above)\n' "$indent" "$child_switch"
            else
                print_topology_branch "$child_switch" "$indent    " "$visited|$child_switch|"
            fi
        fi
    done
}

save_results() {
    local timestamp log_file test_index ip child comment switch
    local -a kept=() filtered=() all=()

    mkdir -p "$LOG_DIRECTORY"
    timestamp="$(date '+%Y%m%d-%H%M%S')"
    log_file="$LOG_DIRECTORY/switch-port-map-$timestamp.log"

    {
        echo "Switch / Port Mapping Results"
        echo "Generated: $(date '+%Y-%m-%d %H:%M:%S %Z')"
        echo "Subnet: $SUBNET"
        echo "State:  $STATE_DIRECTORY"
        echo

        echo "=== SWITCHES ==="
        echo
        if (( ${#switches[@]} == 0 )); then
            echo "  (none)"
        else
            for switch in "${switches[@]}"; do
                printf '  %s\n' "$switch"
                comment="$(comment_for "$switch")"
                [[ -n "$comment" ]] && printf '    %s\n' "$comment"
            done
        fi
        echo

        echo "=== TOPOLOGY ==="
        echo
        if (( ${#link_parents[@]} == 0 )); then
            echo "  (no switch-to-switch links assigned)"
        else
            print_topology
        fi
        echo

        echo "=== MAP (ignore rules applied) ==="
        echo
        if (( ${#test_switches[@]} == 0 )); then
            echo "  No completed tests."
        fi

        for test_index in "${!test_switches[@]}"; do
            echo "Switch: ${test_switches[$test_index]}"
            echo "Port: ${test_ports[$test_index]}"
            child="$(link_child_of "${test_switches[$test_index]}" "${test_ports[$test_index]}")"
            [[ -n "$child" ]] && echo "Uplink to: $child"
            comment="$(comment_for "${test_switches[$test_index]}" "${test_ports[$test_index]}")"
            [[ -n "$comment" ]] && echo "Comment: $comment"
            echo "Test started: ${test_times[$test_index]}"
            echo "Baseline responsive IPs: ${test_baseline_counts[$test_index]}"

            partition_by_filter "${test_impacted_ips[$test_index]}" kept filtered
            echo "Mapped IPs:"
            if (( ${#kept[@]} == 0 )); then
                echo "  (none)"
            else
                for ip in "${kept[@]}"; do echo "  $(describe_address "$ip")"; done
            fi
            if (( ${#filtered[@]} > 0 )); then
                echo "Filtered by ignore rules:"
                for ip in "${filtered[@]}"; do echo "  $(describe_address "$ip")"; done
            fi

            partition_by_filter "${test_flapped_ips[$test_index]}" kept filtered
            if (( ${#kept[@]} + ${#filtered[@]} > 0 )); then
                echo "Flapped (dropped then recovered):"
                for ip in ${kept+"${kept[@]}"} ${filtered+"${filtered[@]}"}; do
                    echo "  $(describe_address "$ip")"
                done
            fi
            echo
        done

        echo
        echo "=== RAW (no filtering, every IP that dropped) ==="
        echo "Per-test files with full detail live in $RAW_DIRECTORY"
        echo
        for test_index in "${!test_switches[@]}"; do
            all=()
            [[ -n "${test_impacted_ips[$test_index]}" ]] && {
                IFS=',' read -r -a kept <<< "${test_impacted_ips[$test_index]}"
                all+=("${kept[@]}")
            }
            [[ -n "${test_flapped_ips[$test_index]}" ]] && {
                IFS=',' read -r -a kept <<< "${test_flapped_ips[$test_index]}"
                all+=("${kept[@]}")
            }
            printf '%s port %s (%d):\n' \
                "${test_switches[$test_index]}" "${test_ports[$test_index]}" "${#all[@]}"
            if (( ${#all[@]} == 0 )); then
                echo "  (none)"
            else
                printf '%s\n' "${all[@]}" | sort -V | sed 's/^/  /'
            fi
        done

        echo
        echo "=== BY IP (which ports take this host down) ==="
        echo "An IP under more than one port is normally behind a daisy-chained"
        echo "switch or a shared uplink."
        echo
        {
            for test_index in "${!test_switches[@]}"; do
                [[ -z "${test_impacted_ips[$test_index]}" ]] && continue
                IFS=',' read -r -a all <<< "${test_impacted_ips[$test_index]}"
                for ip in "${all[@]}"; do
                    printf '%s\t[%s port %s]\n' \
                        "$ip" "${test_switches[$test_index]}" "${test_ports[$test_index]}"
                done
            done
        } | sort -V | awk -F'\t' '
            { if ($1 != previous) { if (previous != "") printf "\n"; printf "  %-16s %s", $1, $2; previous = $1 }
              else printf " %s", $2 }
            END { if (previous != "") printf "\n" }'

        echo
        echo "=== ACTIVE IGNORE RULES ==="
        echo
        if (( ${#ignore_rules[@]} == 0 )); then
            echo "  (none)"
        else
            printf '  %s\n' "${ignore_rules[@]}"
        fi
    } > "$log_file"

    LAST_LOG_FILE="$log_file"
    echo
    printf "Saved: ${CYAN}%s${RESET}\n" "$log_file"
}

main() {
    require_dependencies
    init_state
    detect_local_context

    while prompt_for_switch; do
        port_loop "$SELECTED_SWITCH"
    done

    echo
    printf "Final log: ${CYAN}%s${RESET}\n" "${LAST_LOG_FILE:-not written}"
}

main "$@"

Displaying switch-port-mapper.sh.

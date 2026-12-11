#!/bin/bash

set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Record warning text for final report and print it immediately.
report_warning() {
    local message="$1"
    echo "WARNING $message"
    warning_count=$((warning_count + 1))
    warning_messages+="- $message"$'\n'
}

# Send one end-of-run Markdown notification through the standalone helper.
send_final_report() {
    local compose_count="$1"
    local ntfy_topic="$2"
    local report_title
    local report_priority
    local report_tags
    local report_status
    local report_body
    local host_name
    local finished_at

    if [[ -z "${NTFY_BASE_URL:-}" ]]; then
        return 0
    fi

    host_name="$(hostname 2>/dev/null || echo unknown-host)"
    finished_at="$(date -u '+%Y-%m-%d %H:%M UTC')"

    if [[ "$warning_count" -gt 0 ]]; then
        report_title="Docker update: $host_name needs attention"
        report_priority="default"
        report_tags="whale,warning"
        report_status="Warnings"
    else
        report_title="Docker update: $host_name completed"
        report_priority="low"
        report_tags="whale,white_check_mark"
        report_status="Success"
    fi

    report_body=$(cat <<EOF
## Docker update completed

- **Host:** \`$host_name\`
- **Status:** $report_status
- **Compose files:** $compose_count
- **Warnings:** $warning_count
- **Finished:** $finished_at
EOF
)

    if [[ "$warning_count" -gt 0 ]]; then
        report_body+=$'\n\n### Warnings\n'
        report_body+="$warning_messages"
    fi

    if ! printf '%s' "$report_body" | bash "$SCRIPT_DIR/ntfy_notify.sh" \
        --base-url "$NTFY_BASE_URL" \
        --topic "$ntfy_topic" \
        --title "$report_title" \
        --priority "$report_priority" \
        --tags "$report_tags"; then
        echo "WARNING Failed to send the ntfy notification."
    fi
}

# Pull and reconcile one compose stack without starting stopped services.
update_compose_stack() {
    local config_file="$1"
    local -a running_services
    local -a compose_cmd=(docker compose -f "$config_file")

    echo "=== Updating $config_file ==="

    if ! "${compose_cmd[@]}" config -q >/dev/null 2>&1; then
        report_warning "Invalid Docker Compose config: $config_file"
        return 0
    fi

    mapfile -t running_services < <("${compose_cmd[@]}" ps --services --status running)
    if [[ ${#running_services[@]} -eq 0 ]]; then
        echo "No running services found; skipping."
        return 0
    fi

    echo "Running services: ${running_services[*]}"

    if [[ "$dry_run" -eq 1 ]]; then
        echo "Dry run: would pull images and recreate changed services."
        return 0
    fi

    if ! "${compose_cmd[@]}" pull; then
        report_warning "Image pull failed for $config_file; leaving the stack unchanged."
        return 0
    fi

    if ! "${compose_cmd[@]}" up -d --no-deps "${running_services[@]}"; then
        report_warning "Compose update failed for $config_file."
        return 0
    fi

    echo "Stack updated successfully."
}

usage() {
    cat <<EOF
Usage: $0 [--ntfy-base-url URL] [--ntfy-topic TOPIC] [--dry-run] <compose-root-or-file>

If the argument is a directory, the script scans one level deep into immediate
subdirectories and finds docker-compose.yml, docker-compose.yaml, compose.yml,
or compose.yaml files. If the argument is a file, it is used directly.

Options:
  --ntfy-base-url URL  Ntfy base URL; enables final status notifications.
  --ntfy-topic TOPIC   Ntfy topic (default: docker_update).
  --dry-run, -n        Show planned actions without pulling, updating, or pruning.
  --help, -h           Show this help message.
EOF
}

find_compose_files() {
    local path="$1"
    local file
    local -a files=()

    if [[ -f "$path" ]]; then
        files+=("$path")
    elif [[ -d "$path" ]]; then
        shopt -s nullglob
        for dir in "$path"/*; do
            if [[ -d "$dir" ]]; then
                for file in "$dir"/docker-compose.{yml,yaml} "$dir"/compose.{yml,yaml}; do
                    if [[ -f "$file" ]]; then
                        files+=("$file")
                    fi
                done
            fi
        done
        shopt -u nullglob
    else
        echo "Compose root not found: $path"
        exit 1
    fi

    printf '%s\n' "${files[@]}"
}

# Update each compose stack as a single unit.
execute_docker_commands() {
    local root_path=""
    local ntfy_topic="docker_update"
    local dry_run=0
    local -a config_files
    local warning_messages=""
    local warning_count=0
    local overall_status
    local config_file

    # Parse command line arguments
    while [[ "$#" -gt 0 ]]; do
        case "$1" in
            --ntfy-base-url)
                if [[ -z "$2" ]]; then
                    echo "Missing value for --ntfy-base-url"
                    exit 1
                fi
                NTFY_BASE_URL="$2"
                shift
                ;;
            --ntfy-topic)
                if [[ -z "$2" ]]; then
                    echo "Missing value for --ntfy-topic"
                    exit 1
                fi
                ntfy_topic="$2"
                shift
                ;;
            --dry-run|-n)
                dry_run=1
                ;;
            --help|-h)
                usage
                exit 0
                ;;
            --*)
                echo "Unknown argument: $1"
                usage
                exit 1
                ;;
            *)
                if [[ -n "$root_path" ]]; then
                    echo "Only one compose root or file path is accepted."
                    usage
                    exit 1
                fi
                root_path="$1"
                ;;
        esac
        shift
    done

    if [[ -z "$root_path" ]]; then
        echo "Missing compose root directory or compose file path."
        usage
        exit 1
    fi

    mapfile -t config_files < <(find_compose_files "$root_path")

    if [[ ${#config_files[@]} -eq 0 ]]; then
        echo "No compose YAML files found under: $root_path"
        exit 1
    fi

    echo "Found compose files:"
    for file in "${config_files[@]}"; do
        echo "  $file"
    done

    if [[ "$dry_run" -eq 1 ]]; then
        echo "Dry run enabled: no pull, update, or prune actions will be executed."
    fi

    for config_file in "${config_files[@]}"; do
        update_compose_stack "$config_file"
    done

    if [[ "$dry_run" -eq 0 ]]; then
        if ! docker image prune -a -f >/dev/null; then
            report_warning "Failed to prune unused Docker images."
        fi
    fi

    if [[ "$warning_count" -gt 0 ]]; then
        overall_status="Finished with warnings."
        send_final_report "${#config_files[@]}" "$ntfy_topic"
        echo "$overall_status"
        exit 2
    fi

    overall_status="Finished successfully."
    send_final_report "${#config_files[@]}" "$ntfy_topic"
    echo "$overall_status"
}

execute_docker_commands "$@"
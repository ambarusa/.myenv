#!/bin/bash

set -o pipefail

# Trim the sha256: prefix and return the first 12 hex characters for readable output.
short_image_id() {
    local image_id="$1"
    image_id="${image_id#sha256:}"
    echo "${image_id:0:12}"
}

# Ntfy is opt-in. It sends only when NTFY_BASE_URL is set
# (via --ntfy-base-url or environment).
ntfy_is_enabled() {
    [[ -n "${NTFY_BASE_URL:-}" ]]
}

# Record warning text for final report and print it immediately.
report_warning() {
    local message="$1"
    echo "WARNING $message"
    warning_count=$((warning_count + 1))
    warning_messages+="- $message"$'\n'
}

# Record one updated service entry for final report.
report_updated() {
    local service="$1"
    local old_short="$2"
    local new_short="$3"
    updated_count=$((updated_count + 1))
    updated_messages+="- [$service] $old_short -> $new_short"$'\n'
}

# Send one end-of-run notification with either success or warning state.
send_final_report() {
    local overall_status="$1"
    local ntfy_topic="$2"
    local report_title
    local report_priority
    local report_body
    local host_name

    host_name="$(hostname 2>/dev/null || echo unknown-host)"

    if [[ "$warning_count" -gt 0 ]]; then
        report_title="Docker update on $host_name Finished (Warnings)"
        report_priority="default"
    else
        report_title="Docker update on $host_name Finished (Success)"
        report_priority="low"
    fi

    report_body="$overall_status"

    if [[ "$updated_count" -gt 0 ]]; then
        report_body+=$'\n\nUpdated containers:\n'
        report_body+="$updated_messages"
    fi

    if [[ "$warning_count" -gt 0 ]]; then
        report_body+=$'\nWarnings ('
        report_body+="$warning_count"
        report_body+='):\n'
        report_body+="$warning_messages"
    fi

    if ! ntfy_is_enabled; then
        return 0
    fi

    local ntfy_url="${NTFY_BASE_URL%/}/${ntfy_topic}"
    local -a curl_args
    curl_args=(-s -o /dev/null -H "Title: $report_title" -H "Priority: $report_priority" -d "$report_body")

    if [[ -n "${NTFY_TOKEN:-}" ]]; then
        curl_args+=(-H "Authorization: Bearer $NTFY_TOKEN")
    fi

    curl "${curl_args[@]}" "$ntfy_url"
}

# Process one running compose service: pull, compare image IDs, restart/rollback.
process_service_update() {
    local service="$1"
    local container_id
    local image_ref
    local old_image_id
    local new_image_id
    local old_short
    local new_short

    echo "--- [$service] checking for updates ---"

    # Get the container ID for this service, then fetch both the image name
    # (e.g. linuxserver/swag) and its SHA256 digest in a single inspect call.
    container_id=$("${compose_cmd[@]}" ps -q "$service")
    read -r image_ref old_image_id < <(
        docker inspect --format '{{.Config.Image}} {{.Image}}' "$container_id" 2>/dev/null
    )

    if [[ -z "$container_id" || -z "$image_ref" || -z "$old_image_id" ]]; then
        report_warning "[$service] unable to inspect container, skipping."
        return 0
    fi

    old_short=$(short_image_id "$old_image_id")

    if [[ "$dry_run" -eq 1 ]]; then
        echo "[$service] dry run: current image $image_ref ($old_short)"
        echo "[$service] dry run: would pull image and restart service if updated"
        return 0
    fi

    if "${compose_cmd[@]}" pull "$service"; then
        # Re-inspect the image name to get the SHA of the freshly pulled image.
        # If this fails something is seriously wrong — warn and skip rather
        # than misreporting the status or restarting with an unknown image.
        new_image_id=$(docker image inspect --format '{{.Id}}' "$image_ref" 2>/dev/null)
        if [[ -z "$new_image_id" ]]; then
            report_warning "[$service] could not inspect image after pull, skipping."
            return 0
        fi
        new_short=$(short_image_id "$new_image_id")

        if [[ "$new_image_id" == "$old_image_id" ]]; then
            echo "[$service] up-to-date ($old_short)"
        else
            echo "[$service] updated $old_short -> $new_short"
            report_updated "$service" "$old_short" "$new_short"
        fi

        # Start the service with the new image.
        if "${compose_cmd[@]}" up -d --no-deps "$service"; then
            echo "[$service] started successfully"
        else
            # Start failed after a successful pull — point the image name back
            # to the previous image ID and retry with that image.
            report_warning "[$service] failed to start updated container. Attempting rollback."
            docker image tag "$old_image_id" "$image_ref" >/dev/null 2>&1 || true
            if "${compose_cmd[@]}" up -d --no-deps "$service"; then
                report_warning "[$service] rollback applied and restarted with previous image."
            else
                report_warning "[$service] rollback attempt failed. Manual intervention required."
            fi
        fi
    else
        # Pull failed — the original tag still points to the old image so a
        # plain restart is enough to keep the service running.
        report_warning "[$service] pull failed. Keeping old container and restarting it."
        if "${compose_cmd[@]}" restart "$service"; then
            echo "[$service] restarted with previous image ($old_short)"
        else
            report_warning "[$service] restart failed after pull failure."
        fi
    fi

    # Old images are cleaned up by docker image prune at the end when unused.
}

usage() {
    cat <<EOF
Usage: $0 [--ntfy-base-url URL] [--ntfy-topic TOPIC] [--dry-run] <compose-root-or-file>

If the argument is a directory, the script scans one level deep into immediate
subdirectories and finds compose YAML files such as docker-compose.yml,
/docker-compose.yaml, compose.yml or compose.yaml.
If the argument is a file, it is used directly as the compose config.

Options:
  --dry-run, -n    Show planned actions without pulling, restarting, or pruning.
EOF
    exit 1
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

# Update only running services for a compose file, one-by-one.
execute_docker_commands() {
    local root_path=""
    local ntfy_topic="docker_update"
    local dry_run=0
    local -a compose_cmd
    local -a config_files
    local service
    local warning_messages=""
    local warning_count=0
    local updated_messages=""
    local updated_count=0
    local overall_status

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
                ;;
            --*)
                echo "Unknown argument: $1"
                usage
                ;;
            *)
                if [[ -n "$root_path" ]]; then
                    echo "Only one compose root or file path is accepted."
                    usage
                fi
                root_path="$1"
                ;;
        esac
        shift
    done

    if [[ -z "$root_path" ]]; then
        echo "Missing compose root directory or compose file path."
        usage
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
        echo "Dry run enabled: no pull, restart, or prune actions will be executed."
    fi

    for config_file in "${config_files[@]}"; do
        compose_cmd=(docker compose -f "$config_file")

        if ! "${compose_cmd[@]}" config -q >/dev/null 2>&1; then
            echo "Invalid Docker Compose config: $config_file"
            exit 1
        fi

        mapfile -t running_services < <("${compose_cmd[@]}" ps --services --status running)

        if [[ ${#running_services[@]} -eq 0 ]]; then
            echo "No running services found for config: $config_file"
            continue
        fi

        for service in "${running_services[@]}"; do
            process_service_update "$service"
        done
    done

    if [[ "$dry_run" -eq 0 ]]; then
        docker image prune -f >/dev/null
    fi

    if [[ "$warning_count" -gt 0 ]]; then
        overall_status="Finished with warnings. Updated containers: $updated_count"
        send_final_report "$overall_status" "$ntfy_topic"
        echo "Update finished with warnings."
        exit 2
    fi

    overall_status="Finished successfully. Updated containers: $updated_count"
    send_final_report "$overall_status" "$ntfy_topic"
    echo "Update finished successfully."
}

execute_docker_commands "$@"
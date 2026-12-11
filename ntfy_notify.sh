#!/bin/bash

set -o pipefail

usage() {
    cat <<EOF
Usage: $0 [options] [message]

Sends a Markdown notification. The message is read from standard input when no
message argument is provided.

Options:
  --base-url URL   Ntfy base URL (default: \$NTFY_BASE_URL).
  --topic TOPIC    Ntfy topic (default: \$NTFY_TOPIC or notifications).
  --title TITLE    Notification title (default: Notification).
  --priority NAME  Priority, such as min, low, default, high, or max.
  --tags TAGS      Comma-separated ntfy tags.
  --token TOKEN    Access token (default: \$NTFY_TOKEN).
  --help, -h       Show this help message.
EOF
}

base_url="${NTFY_BASE_URL:-}"
topic="${NTFY_TOPIC:-}"
title="Notification"
priority="default"
tags=""
token="${NTFY_TOKEN:-}"
message=""

while [[ "$#" -gt 0 ]]; do
    case "$1" in
        --base-url|--topic|--title|--priority|--tags|--token)
            if [[ -z "${2:-}" ]]; then
                echo "Missing value for $1" >&2
                exit 1
            fi
            case "$1" in
                --base-url) base_url="$2" ;;
                --topic) topic="$2" ;;
                --title) title="$2" ;;
                --priority) priority="$2" ;;
                --tags) tags="$2" ;;
                --token) token="$2" ;;
            esac
            shift
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        --*)
            echo "Unknown argument: $1" >&2
            usage >&2
            exit 1
            ;;
        *)
            if [[ -n "$message" ]]; then
                echo "Only one message argument is accepted; use standard input for multi-line text." >&2
                exit 1
            fi
            message="$1"
            ;;
    esac
    shift
done

if [[ -z "$base_url" ]]; then
    echo "Ntfy base URL is required via --base-url or NTFY_BASE_URL." >&2
    exit 1
fi

if [[ -z "$topic" ]]; then
    echo "Ntfy topic cannot be empty." >&2
    exit 1
fi

curl_args=(
    --fail
    --silent
    --show-error
    --request POST
    --header "Markdown: yes"
    --header "Title: $title"
    --header "Priority: $priority"
    --data-binary @-
)

if [[ -n "$tags" ]]; then
    curl_args+=(--header "Tags: $tags")
fi

if [[ -n "$token" ]]; then
    curl_args+=(--header "Authorization: Bearer $token")
fi

if [[ -n "$message" ]]; then
    printf '%s' "$message" | curl "${curl_args[@]}" "${base_url%/}/$topic"
else
    curl "${curl_args[@]}" "${base_url%/}/$topic"
fi

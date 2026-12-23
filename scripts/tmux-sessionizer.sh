#!/usr/bin/env bash

collect_project_paths() {
    local entry
    local child
    local -a parent_dirs
    local -a project_dirs
    local -a collected_paths

    if [[ -n ${CODE_PROJECTS_PARENT_DIRS:-} ]]; then
        IFS=: read -r -a parent_dirs <<< "$CODE_PROJECTS_PARENT_DIRS"
        for entry in "${parent_dirs[@]}"; do
            [[ -d $entry ]] || continue
            while IFS= read -r -d '' child; do
                collected_paths+=("$child")
            done < <(find "$entry" -mindepth 1 -maxdepth 1 -type d -print0)
        done
    fi

    if [[ -n ${CODE_PROJECTS:-} ]]; then
        IFS=: read -r -a project_dirs <<< "$CODE_PROJECTS"
        for entry in "${project_dirs[@]}"; do
            [[ -d $entry ]] || continue
            collected_paths+=("$entry")
        done
    fi

    printf '%s\n' "${collected_paths[@]}" | sort -u
}

# Rows are type, target, label and, for droner threads, id and wakeable.
collect_candidates() {
    local path
    local rows
    local id
    local name
    local label
    local wakeable
    local droner_id
    local droner_available=0
    local -A droner_sessions=()

    if rows=$(droner rows 2> /dev/null); then
        droner_available=1
        while IFS=$'\t' read -r id name label wakeable; do
            [[ -n $id ]] || continue
            droner_sessions[$name]=1
            printf 'droner\t%s\t%s\t%s\t%s\n' "$name" "$label" "$id" "$wakeable"
        done <<< "$rows"
    fi

    while IFS=$'\t' read -r name droner_id; do
        [[ -z ${droner_sessions[$name]:-} ]] || continue
        label=$name
        if [[ -n $droner_id ]]; then
            # Droner leaves out threads it does not want listed, such as children.
            [[ $droner_available -eq 0 ]] || continue
            label="$name · Droner unavailable"
        fi
        printf 'session\t%s\t%s\n' "$name" "$label"
    done < <(tmux list-sessions -F $'#S\t#{@droner_id}' 2> /dev/null)

    while IFS= read -r path; do
        [[ -n $path ]] || continue
        printf 'path\t%s\t%s\n' "$path" "$path"
    done < <(collect_project_paths)
}

create_project_session() {
    local session_name=$1
    local project_path=$2
    local third_window_id

    tmux new-session -d -s "$session_name" -c "$project_path"
    tmux new-window -t "$session_name" -c "$project_path" > /dev/null
    third_window_id=$(tmux new-window -P -F '#{window_id}' -t "$session_name" -c "$project_path")
    tmux split-window -h -t "$third_window_id" -c "$project_path"
    tmux select-window -t "$session_name":1
}

if [[ ${1:-} == --list ]]; then
    collect_candidates
    exit 0
fi

if [[ $# -eq 1 ]]; then
    selected_type=path
    selected=$1
else
    # Ctrl-X then s wakes the highlighted snoozed thread and keeps the query and focus.
    wake="[[ {5} == 1 ]] && droner wake {4} > /dev/null && echo 'track-current+reload:$(printf '%q' "$0") --list'"
    selection=$(collect_candidates | fzf --ansi --delimiter=$'\t' --with-nth=3 --id-nth=4 --tiebreak=length,index \
        --bind 'start:unbind(s)' --bind 'ctrl-x:rebind(s)' \
        --bind 'change:unbind(s)' --bind 'focus:unbind(s)' \
        --bind "s:unbind(s)+transform:$wake")
    selected_type=${selection%%$'\t'*}
    selected=${selection#*$'\t'}
    selected=${selected%%$'\t'*}
fi

if [[ -z $selected ]]; then
    exit 0
fi

if [[ $selected_type == droner ]]; then
    IFS=$'\t' read -r _ _ _ droner_id _ <<< "$selection"
    exec droner open "$droner_id" --attach
fi

if [[ $selected_type == session ]]; then
    if [[ -z $TMUX ]]; then
        tmux attach-session -t "$selected"
    else
        tmux switch-client -t "$selected"
    fi
    exit 0
fi

selected_name=$(basename "$selected" | tr ' .' '__')

if ! tmux has-session -t="$selected_name" 2> /dev/null; then
    create_project_session "$selected_name" "$selected"
fi

if [[ -z $TMUX ]]; then
    tmux attach-session -t "$selected_name"
else
    tmux switch-client -t "$selected_name"
fi

#!/usr/bin/env bash
# ==============================================================================
# scripts/wallhaven.sh — Gerenciador e sincronizador de coleções do Wallhaven
# ==============================================================================

set -eo pipefail

CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/wallhaven"
CONFIG_FILE="$CONFIG_DIR/config"
COLLECTIONS_FILE="$CONFIG_DIR/collections"
API_KEY_FILE="$CONFIG_DIR/api-key"

DEFAULT_OUT_DIR="$(xdg-user-dir PICTURES 2>/dev/null || echo "$HOME/Pictures")/Wallpapers"
TRASH_SUBDIR=".trash"
EXCLUDED_SUBDIR=".excluded"

WALLHAVEN_USER="${WALLHAVEN_USER:-}"
WALLHAVEN_OUT_DIR="${WALLHAVEN_OUT_DIR:-$DEFAULT_OUT_DIR}"
WALLHAVEN_SKETCHY_DIR="${WALLHAVEN_SKETCHY_DIR:-}"
WALLHAVEN_NSFW_DIR="${WALLHAVEN_NSFW_DIR:-}"
WALLHAVEN_TRASH_DIR="${WALLHAVEN_TRASH_DIR:-}"
WALLHAVEN_TRASH_SUBDIR="${WALLHAVEN_TRASH_SUBDIR:-$TRASH_SUBDIR}"
WALLHAVEN_EXCLUDED_SUBDIR="${WALLHAVEN_EXCLUDED_SUBDIR:-$EXCLUDED_SUBDIR}"
WALLHAVEN_API_KEY="${WALLHAVEN_API_KEY:-}"

if [[ -r "$CONFIG_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$CONFIG_FILE"
    WALLHAVEN_OUT_DIR="${WALLHAVEN_OUT_DIR:-$DEFAULT_OUT_DIR}"
    WALLHAVEN_TRASH_SUBDIR="${WALLHAVEN_TRASH_SUBDIR:-$TRASH_SUBDIR}"
    WALLHAVEN_EXCLUDED_SUBDIR="${WALLHAVEN_EXCLUDED_SUBDIR:-$EXCLUDED_SUBDIR}"
fi

show_help() {
    cat <<'EOF'
Uso: wallhaven [opções de config] [subcomando]

Subcomandos:
  sync [opções]                    Sincroniza coleções salvas para os diretórios locais
  list                             Lista as coleções salvas (ID e apelido) e config atual
  add <id|url> [apelido]           Adiciona uma coleção (apelido opcional)
  remove <id|url|apelido>          Remove uma coleção pelo ID/URL ou apelido

Configuração persistente (pode ser usada sozinha ou combinada):
  -u, --user <usuario>             Define o usuário padrão do Wallhaven
  -k, --api-key <chave>            Salva a API key em ~/.config/wallhaven/api-key
  -o, --out <[destino:]dir>        Define a pasta de destino (padrão sem prefixo: 100/sfw)
                                   Prefixos: 100:|sfw:, 010:|sketchy:, 001:|nsfw:, trash:
      --sfw-dir <dir>              Define a pasta de destino para 100 (sfw)
      --sketchy-dir <dir>          Define a pasta para 010 (vazio = <sfw>/.excluded)
      --nsfw-dir <dir>             Define a pasta para 001 (vazio = <sfw>/.excluded)
      --trash-dir <dir>            Define a pasta para removidos (vazio = <sfw>/.trash)

Opções do subcomando `sync`:
  -c, --collection <id|url|nome>   Sincroniza coleção(ões) específicas (repetível/vírgula)
      --prune                      Move removidos das coleções para .trash/
      --no-prune                   Não move arquivos locais para .trash/
      --skip-offline               Sai com código 0 se estiver sem internet (uso p/ timer)
      --dry-run                    Simula sem baixar ou mover arquivos
  -h, --help                       Exibe esta ajuda

Exemplos:
  wallhaven -u ythmxz -k "SUA_API_KEY"
  wallhaven -o "~/Pictures/Wallpapers"
  wallhaven -o "010:~/Pictures/Wallpapers-Sketchy" -o "001:~/Pictures/Wallpapers-NSFW"
  wallhaven --trash-dir "~/Pictures/Wallpapers-Removed"
  wallhaven --sketchy-dir ""       # volta 010 para <sfw>/.excluded
  wallhaven add "https://wallhaven.cc/favorites/2298024" "Favoritos"
  wallhaven list
  wallhaven remove "Favoritos"
  wallhaven sync
EOF
}

trim_ws() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

extract_collection_id() {
    local raw
    raw="$(trim_ws "$1")"
    raw="${raw%/}"
    raw="${raw##*/}"
    printf '%s' "$raw"
}

normalize_path() {
    local p
    p="$(trim_ws "$1")"
    if [[ "$p" == "~" ]]; then
        p="$HOME"
    elif [[ "$p" == "~/"* ]]; then
        p="$HOME/${p:2}"
    fi
    if command -v realpath &>/dev/null; then
        realpath -m "$p"
    else
        printf '%s' "$p"
    fi
}

write_config_file() {
    mkdir -p "$CONFIG_DIR"
    {
        printf 'WALLHAVEN_USER=%q\n' "$WALLHAVEN_USER"
        printf 'WALLHAVEN_OUT_DIR=%q\n' "$WALLHAVEN_OUT_DIR"
        printf 'WALLHAVEN_SKETCHY_DIR=%q\n' "$WALLHAVEN_SKETCHY_DIR"
        printf 'WALLHAVEN_NSFW_DIR=%q\n' "$WALLHAVEN_NSFW_DIR"
        printf 'WALLHAVEN_TRASH_DIR=%q\n' "$WALLHAVEN_TRASH_DIR"
        printf 'WALLHAVEN_TRASH_SUBDIR=%q\n' "$WALLHAVEN_TRASH_SUBDIR"
        printf 'WALLHAVEN_EXCLUDED_SUBDIR=%q\n' "$WALLHAVEN_EXCLUDED_SUBDIR"
    } > "$CONFIG_FILE"
}

read_collections() {
    # Retorna linhas normalizadas no formato "ID<TAB>APELIDO"
    [[ -r "$COLLECTIONS_FILE" ]] || return 0
    local line cid label
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="$(trim_ws "$line")"
        [[ -z "$line" || "$line" == \#* ]] && continue
        if [[ "$line" =~ ^([^[:space:]]+)[[:space:]]+(.+)$ ]]; then
            cid="$(extract_collection_id "${BASH_REMATCH[1]}")"
            label="$(trim_ws "${BASH_REMATCH[2]}")"
        else
            cid="$(extract_collection_id "$line")"
            label=""
        fi
        [[ -n "$cid" ]] && printf '%s\t%s\n' "$cid" "$label"
    done < "$COLLECTIONS_FILE"
}

write_collections_entries() {
    mkdir -p "$CONFIG_DIR"
    local tmp
    tmp="$(mktemp)"
    {
        printf '# Coleções do Wallhaven (formato: ID ou ID<TAB>Apelido)\n'
        local entry cid label
        for entry in "$@"; do
            cid="${entry%%$'\t'*}"
            label="${entry#*$'\t'}"
            if [[ -n "$label" ]]; then
                printf '%s\t%s\n' "$cid" "$label"
            else
                printf '%s\n' "$cid"
            fi
        done
    } > "$tmp"
    mv "$tmp" "$COLLECTIONS_FILE"
}

cmd_list() {
    local key_status="não configurada"
    if [[ -n "$WALLHAVEN_API_KEY" ]]; then
        key_status="variável de ambiente"
    elif [[ -s "$API_KEY_FILE" ]]; then
        local raw_key
        raw_key="$(tr -d '[:space:]' < "$API_KEY_FILE")"
        if (( ${#raw_key} > 8 )); then
            key_status="${raw_key:0:4}...${raw_key: -4}"
        else
            key_status="configurada"
        fi
    fi

    local default_excl="$WALLHAVEN_OUT_DIR/$WALLHAVEN_EXCLUDED_SUBDIR"
    local default_trash="$WALLHAVEN_OUT_DIR/$WALLHAVEN_TRASH_SUBDIR"
    printf 'Usuário  : %s\n' "${WALLHAVEN_USER:-não definido}"
    printf 'Destinos :\n'
    printf '  100 (sfw)     : %s\n' "$WALLHAVEN_OUT_DIR"
    if [[ -n "$WALLHAVEN_SKETCHY_DIR" ]]; then
        printf '  010 (sketchy) : %s\n' "$WALLHAVEN_SKETCHY_DIR"
    else
        printf '  010 (sketchy) : %s (padrão)\n' "$default_excl"
    fi
    if [[ -n "$WALLHAVEN_NSFW_DIR" ]]; then
        printf '  001 (nsfw)    : %s\n' "$WALLHAVEN_NSFW_DIR"
    else
        printf '  001 (nsfw)    : %s (padrão)\n' "$default_excl"
    fi
    if [[ -n "$WALLHAVEN_TRASH_DIR" ]]; then
        printf '  trash         : %s\n' "$WALLHAVEN_TRASH_DIR"
    else
        printf '  trash         : %s (padrão)\n' "$default_trash"
    fi
    printf 'API Key  : %s\n' "$key_status"
    printf 'Coleções :\n'

    local entries=()
    local line
    while IFS= read -r line; do
        [[ -n "$line" ]] && entries+=("$line")
    done < <(read_collections)

    if (( ${#entries[@]} == 0 )); then
        printf '  (nenhuma — adicione com: wallhaven add <id_ou_url> [apelido])\n'
        return 0
    fi

    local cid label
    for line in "${entries[@]}"; do
        cid="${line%%$'\t'*}"
        label="${line#*$'\t'}"
        if [[ -n "$label" ]]; then
            printf '  - %s (%s)\n' "$cid" "$label"
        else
            printf '  - %s\n' "$cid"
        fi
    done
}

cmd_add() {
    local raw_target="${1:-}"
    local new_label
    new_label="$(trim_ws "${2:-}")"

    if [[ -z "$raw_target" ]]; then
        echo "Uso: wallhaven add <numero_ou_url_colecao> [apelido_opcional]" >&2
        exit 1
    fi

    local new_id
    new_id="$(extract_collection_id "$raw_target")"
    if [[ ! "$new_id" =~ ^[0-9]+$ ]]; then
        echo "Erro: ID de coleção inválido: '$raw_target'" >&2
        exit 1
    fi

    local entries=()
    local updated=0
    local line cid label
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        cid="${line%%$'\t'*}"
        label="${line#*$'\t'}"

        if [[ -n "$new_label" && "$cid" != "$new_id" && "${label,,}" == "${new_label,,}" ]]; then
            echo "Erro: o apelido '$new_label' já está em uso pela coleção $cid." >&2
            exit 1
        fi

        if [[ "$cid" == "$new_id" ]]; then
            if [[ -n "$new_label" ]]; then
                entries+=("${cid}"$'\t'"${new_label}")
            else
                entries+=("${cid}"$'\t'"${label}")
            fi
            updated=1
        else
            entries+=("$line")
        fi
    done < <(read_collections)

    if [[ "$updated" -eq 0 ]]; then
        entries+=("${new_id}"$'\t'"${new_label}")
    fi

    write_collections_entries "${entries[@]}"

    if [[ "$updated" -eq 1 ]]; then
        if [[ -n "$new_label" ]]; then
            echo "Coleção $new_id atualizada com apelido '$new_label'."
        else
            echo "Coleção $new_id já estava salva."
        fi
    else
        if [[ -n "$new_label" ]]; then
            echo "Coleção $new_id ('$new_label') adicionada."
        else
            echo "Coleção $new_id adicionada."
        fi
    fi
}

cmd_remove() {
    local target
    target="$(trim_ws "${1:-}")"
    if [[ -z "$target" ]]; then
        echo "Uso: wallhaven remove <numero_ou_url_ou_apelido>" >&2
        exit 1
    fi

    local target_id
    target_id="$(extract_collection_id "$target")"

    local entries=()
    local removed_desc=""
    local line cid label
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        cid="${line%%$'\t'*}"
        label="${line#*$'\t'}"

        if [[ "$cid" == "$target_id" ]] || [[ -n "$label" && "${label,,}" == "${target,,}" ]]; then
            removed_desc="$cid${label:+ ($label)}"
            continue
        fi
        entries+=("$line")
    done < <(read_collections)

    if [[ -z "$removed_desc" ]]; then
        echo "Erro: coleção '$target' não encontrada na lista." >&2
        exit 1
    fi

    write_collections_entries "${entries[@]}"
    echo "Coleção removida: $removed_desc"
}

cmd_sync() {
    local dry_run=0
    local skip_offline=0
    local prune_override=""
    local cli_collections=()

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -c|--collection)
                if [[ -z "${2:-}" ]]; then
                    echo "Erro: -c requer ID, URL ou apelido da coleção." >&2
                    exit 1
                fi
                IFS=',' read -r -a _items <<< "$2"
                for _item in "${_items[@]}"; do
                    _item="$(trim_ws "$_item")"
                    [[ -n "$_item" ]] && cli_collections+=("$_item")
                done
                shift 2
                ;;
            --prune) prune_override=1; shift ;;
            --no-prune) prune_override=0; shift ;;
            --skip-offline) skip_offline=1; shift ;;
            --dry-run) dry_run=1; shift ;;
            -h|--help) show_help; exit 0 ;;
            *) echo "Erro: opção desconhecida em sync: '$1'" >&2; exit 1 ;;
        esac
    done

    local user="$WALLHAVEN_USER"
    local sfw_dir="$WALLHAVEN_OUT_DIR"
    local trash_subdir="$WALLHAVEN_TRASH_SUBDIR"
    local excluded_subdir="$WALLHAVEN_EXCLUDED_SUBDIR"
    local default_excluded_dir="$sfw_dir/$excluded_subdir"
    local default_trash_dir="$sfw_dir/$trash_subdir"
    local sketchy_dir="${WALLHAVEN_SKETCHY_DIR:-$default_excluded_dir}"
    local nsfw_dir="${WALLHAVEN_NSFW_DIR:-$default_excluded_dir}"
    local trash_dir="${WALLHAVEN_TRASH_DIR:-$default_trash_dir}"
    local trash_tag
    trash_tag="$([[ "$trash_dir" == "$default_trash_dir" ]] && echo "$trash_subdir" || echo "$trash_dir")"
    local api_key="$WALLHAVEN_API_KEY"

    if [[ -z "$api_key" && -r "$API_KEY_FILE" ]]; then
        api_key="$(tr -d '[:space:]' < "$API_KEY_FILE")"
    fi

    # Purity sempre tudo ativo (111) quando há API key; sem API key a API exige 100
    local purity="100"
    [[ -n "$api_key" ]] && purity="111"

    if [[ -z "$user" ]]; then
        echo "Erro: usuário não definido. Rode: wallhaven -u \"seu_usuario\"" >&2
        exit 1
    fi

    local saved_entries=()
    local line
    while IFS= read -r line; do
        [[ -n "$line" ]] && saved_entries+=("$line")
    done < <(read_collections)

    local collections=()
    local used_saved_list=0
    if (( ${#cli_collections[@]} > 0 )); then
        local token matched cid label
        for token in "${cli_collections[@]}"; do
            matched=""
            for line in "${saved_entries[@]}"; do
                cid="${line%%$'\t'*}"
                label="${line#*$'\t'}"
                if [[ "$cid" == "$(extract_collection_id "$token")" ]] || [[ -n "$label" && "${label,,}" == "${token,,}" ]]; then
                    matched="$cid"
                    break
                fi
            done
            if [[ -n "$matched" ]]; then
                collections+=("$matched")
            else
                collections+=("$(extract_collection_id "$token")")
            fi
        done
    else
        used_saved_list=1
        for line in "${saved_entries[@]}"; do
            collections+=("${line%%$'\t'*}")
        done
    fi

    if (( ${#collections[@]} == 0 )); then
        echo "Erro: nenhuma coleção configurada. Use: wallhaven add <id_ou_url> [apelido]" >&2
        exit 1
    fi

    local cid
    for cid in "${collections[@]}"; do
        if [[ ! "$cid" =~ ^[0-9]+$ ]]; then
            echo "Erro: ID de coleção inválido: '$cid'" >&2
            exit 1
        fi
    done

    local move_removed="$used_saved_list"
    [[ -n "$prune_override" ]] && move_removed="$prune_override"

    local cmd
    for cmd in curl jq flock; do
        if ! command -v "$cmd" &>/dev/null; then
            echo "Erro: comando obrigatório '$cmd' não encontrado." >&2
            exit 1
        fi
    done

    local lock_file="${XDG_RUNTIME_DIR:-/tmp}/wallhaven-sync.lock"
    exec 9>"$lock_file"
    if ! flock -n 9; then
        echo "Já existe uma sincronização do Wallhaven em execução." >&2
        exit 0
    fi

    mkdir -p "$sfw_dir"

    # Conjunto deduplicado de diretórios gerenciados (inclui .excluded padrão para migração automática)
    local managed_dirs=()
    declare -A _seen_dirs=()
    local _d
    for _d in "$sfw_dir" "$sketchy_dir" "$nsfw_dir" "$default_excluded_dir"; do
        if [[ -n "$_d" && -z "${_seen_dirs[$_d]:-}" ]]; then
            _seen_dirs["$_d"]=1
            managed_dirs+=("$_d")
        fi
    done

    local curl_headers=(-A "wallhaven-sync/2.0")
    [[ -n "$api_key" ]] && curl_headers+=(-H "X-API-Key: $api_key")

    fetch_page() {
        local p_cid="$1"
        local page="$2"
        local url="https://wallhaven.cc/api/v1/collections/${user}/${p_cid}?page=${page}&purity=${purity}"
        local resp status body attempt

        for attempt in 1 2; do
            resp="$(curl -sS -w '\n%{http_code}' "${curl_headers[@]}" "$url" || true)"
            status="${resp##*$'\n'}"
            body="${resp%$'\n'*}"

            if [[ "$status" == "200" ]]; then
                printf '%s\n' "$body"
                return 0
            fi
            if [[ "$status" == "429" && "$attempt" -eq 1 ]]; then
                sleep 5
                continue
            fi
            if [[ -z "$status" || "$status" == "000" ]]; then
                return 2
            fi
            echo "Erro HTTP ${status} ao consultar coleção ${p_cid} página ${page}." >&2
            return 1
        done
    }

    declare -A active_urls=()
    declare -A active_purity=()
    declare -a active_order=()
    local api_errors=0
    local first_req=1

    for cid in "${collections[@]}"; do
        [[ "$first_req" -eq 0 ]] && sleep 1.5
        first_req=0

        echo "==> Consultando coleção ${user}/${cid}..."
        local local_rc=0 first_json=""
        first_json="$(fetch_page "$cid" 1)" || local_rc=$?
        if [[ "$local_rc" -eq 2 ]]; then
            if [[ "$skip_offline" -eq 1 ]]; then
                echo "Sem conexão com wallhaven.cc no momento; sync adiado."
                exit 0
            fi
            echo "Erro de conexão ao consultar coleção ${cid} página 1." >&2
            api_errors=$((api_errors + 1))
            continue
        elif [[ "$local_rc" -ne 0 ]]; then
            api_errors=$((api_errors + 1))
            continue
        fi

        if echo "$first_json" | jq -e '.error' &>/dev/null; then
            echo "Erro da API Wallhaven (${cid}): $(echo "$first_json" | jq -r '.error')" >&2
            api_errors=$((api_errors + 1))
            continue
        fi

        local col_total last_page
        col_total="$(echo "$first_json" | jq -r '.meta.total // 0')"
        last_page="$(echo "$first_json" | jq -r '.meta.last_page // 1')"
        echo "    ${col_total} item(ns) em ${last_page} página(s)."

        collect_page_urls() {
            local json="$1"
            local item_purity img_url fname
            while IFS=$'\t' read -r item_purity img_url; do
                [[ -z "$img_url" ]] && continue
                fname="$(basename "$img_url")"
                if [[ -z "${active_urls[$fname]:-}" ]]; then
                    active_urls["$fname"]="$img_url"
                    active_purity["$fname"]="${item_purity:-sfw}"
                    active_order+=("$fname")
                fi
            done < <(printf '%s' "$json" | jq -r '.data[]? | select(.path) | "\(.purity // "sfw")\t\(.path)"')
        }

        collect_page_urls "$first_json"

        local page page_json
        for ((page = 2; page <= last_page; page++)); do
            sleep 1.5
            if ! page_json="$(fetch_page "$cid" "$page")"; then
                api_errors=$((api_errors + 1))
                break
            fi
            collect_page_urls "$page_json"
        done
    done

    local total="${#active_order[@]}"
    echo ""
    echo "==> Total único nas coleções: ${total} wallpaper(s) (100: ${sfw_dir})"

    local downloaded=0 moved_dir=0 restored=0 skipped=0 moved_trash=0 failed=0 index=0
    local fname item_purity dest_dir dest cand_dir found_src trash_src img_url dest_tag

    for fname in "${active_order[@]}"; do
        index=$((index + 1))
        item_purity="${active_purity[$fname]:-sfw}"
        case "$item_purity" in
            sketchy)
                dest_dir="$sketchy_dir"
                dest_tag="$([[ "$dest_dir" == "$default_excluded_dir" ]] && echo "$excluded_subdir/" || echo "$dest_dir")"
                ;;
            nsfw)
                dest_dir="$nsfw_dir"
                dest_tag="$([[ "$dest_dir" == "$default_excluded_dir" ]] && echo "$excluded_subdir/" || echo "$dest_dir")"
                ;;
            *)
                dest_dir="$sfw_dir"
                dest_tag="100"
                ;;
        esac

        dest="$dest_dir/$fname"
        trash_src="$trash_dir/$fname"
        img_url="${active_urls[$fname]}"

        if [[ -s "$dest" ]]; then
            skipped=$((skipped + 1))
            continue
        fi

        found_src=""
        for cand_dir in "${managed_dirs[@]}"; do
            [[ "$cand_dir" == "$dest_dir" ]] && continue
            if [[ -s "$cand_dir/$fname" ]]; then
                found_src="$cand_dir/$fname"
                break
            fi
        done

        if [[ -n "$found_src" ]]; then
            if [[ "$dry_run" -eq 1 ]]; then
                printf '  [%d/%d] ⇄ %s (moveria p/ %s [%s])\n' "$index" "$total" "$fname" "$dest_tag" "$item_purity"
            else
                mkdir -p "$dest_dir"
                mv -f "$found_src" "$dest"
                printf '  [%d/%d] ⇄ %s -> %s [%s]\n' "$index" "$total" "$fname" "$dest_tag" "$item_purity"
            fi
            moved_dir=$((moved_dir + 1))
            continue
        fi

        if [[ ! -f "$trash_src" && "$trash_dir" != "$default_trash_dir" && -f "$default_trash_dir/$fname" ]]; then
            trash_src="$default_trash_dir/$fname"
        fi

        if [[ -f "$trash_src" ]]; then
            if [[ "$dry_run" -eq 1 ]]; then
                printf '  [%d/%d] ↩ %s (restauraria de %s p/ %s)\n' "$index" "$total" "$fname" "$trash_tag" "$dest_tag"
            else
                mkdir -p "$dest_dir"
                mv -f "$trash_src" "$dest"
                printf '  [%d/%d] ↩ %s (restaurado de %s -> %s)\n' "$index" "$total" "$fname" "$trash_tag" "$dest_tag"
            fi
            restored=$((restored + 1))
            continue
        fi

        if [[ "$dry_run" -eq 1 ]]; then
            printf '  [%d/%d] ➜ %s (baixaria p/ %s [%s])\n' "$index" "$total" "$fname" "$dest_tag" "$item_purity"
            downloaded=$((downloaded + 1))
            continue
        fi

        mkdir -p "$dest_dir"
        if curl -fsSL -A "wallhaven-sync/2.0" "$img_url" -o "${dest}.part"; then
            mv "${dest}.part" "$dest"
            downloaded=$((downloaded + 1))
            printf '  [%d/%d] ✓ %s -> %s [%s]\n' "$index" "$total" "$fname" "$dest_tag" "$item_purity"
        else
            rm -f "${dest}.part"
            failed=$((failed + 1))
            printf '  [%d/%d] ✗ %s (falhou)\n' "$index" "$total" "$fname" >&2
        fi
        sleep 0.2
    done

    if [[ "$move_removed" -eq 1 ]]; then
        if [[ "$api_errors" -gt 0 || "$total" -eq 0 ]]; then
            echo "Aviso: remoção para ${trash_tag} ignorada por falha parcial ou resposta vazia da API." >&2
        else
            local scan_dir local_file
            for scan_dir in "${managed_dirs[@]}"; do
                [[ -d "$scan_dir" ]] || continue
                while IFS= read -r -d '' local_file; do
                    fname="$(basename "$local_file")"
                    if [[ -z "${active_urls[$fname]:-}" ]]; then
                        if [[ "$dry_run" -eq 1 ]]; then
                            printf '  [trash] ➜ %s -> %s\n' "$fname" "$trash_tag"
                        else
                            mkdir -p "$trash_dir"
                            mv -f "$local_file" "$trash_dir/$fname"
                            printf '  [trash] ⇄ %s -> %s\n' "$fname" "$trash_tag"
                        fi
                        moved_trash=$((moved_trash + 1))
                    fi
                done < <(find "$scan_dir" -maxdepth 1 -type f -name 'wallhaven-*.*' -print0 | sort -z)
            done
        fi
    fi

    echo ""
    echo "==> Concluído! Baixados: ${downloaded} | Reclassificados: ${moved_dir} | Restaurados: ${restored} | Pulados: ${skipped} | Removidos (${trash_tag}): ${moved_trash} | Falhas: ${failed}"
    if [[ "$failed" -gt 0 || "$api_errors" -gt 0 ]]; then
        exit 1
    fi
}

# Parsing principal: trata flags persistentes (-u, -k, -o, --*-dir) antes do subcomando
config_changed=0
out_changed=0
sketchy_changed=0
nsfw_changed=0
trash_changed=0
user_changed=0
key_changed=0

apply_purity_dir() {
    local target_purity="$1"
    local raw_dir
    raw_dir="$(trim_ws "$2")"

    case "$target_purity" in
        100|sfw)
            [[ -z "$raw_dir" ]] && { echo "Erro: informe um diretório válido para 100 (sfw)." >&2; exit 1; }
            WALLHAVEN_OUT_DIR="$(normalize_path "$raw_dir")"
            out_changed=1
            ;;
        010|sketchy)
            if [[ -z "$raw_dir" ]]; then
                WALLHAVEN_SKETCHY_DIR=""
            else
                WALLHAVEN_SKETCHY_DIR="$(normalize_path "$raw_dir")"
            fi
            sketchy_changed=1
            ;;
        001|nsfw)
            if [[ -z "$raw_dir" ]]; then
                WALLHAVEN_NSFW_DIR=""
            else
                WALLHAVEN_NSFW_DIR="$(normalize_path "$raw_dir")"
            fi
            nsfw_changed=1
            ;;
        trash)
            if [[ -z "$raw_dir" ]]; then
                WALLHAVEN_TRASH_DIR=""
            else
                WALLHAVEN_TRASH_DIR="$(normalize_path "$raw_dir")"
            fi
            trash_changed=1
            ;;
    esac
    config_changed=1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -u|--user)
            [[ -z "${2:-}" ]] && { echo "Erro: -u requer um nome de usuário." >&2; exit 1; }
            WALLHAVEN_USER="$(trim_ws "$2")"
            config_changed=1
            user_changed=1
            shift 2
            ;;
        -k|--api-key)
            [[ -z "${2:-}" ]] && { echo "Erro: -k requer uma API key." >&2; exit 1; }
            mkdir -p "$CONFIG_DIR"
            printf '%s\n' "$(trim_ws "$2")" > "$API_KEY_FILE"
            chmod 600 "$API_KEY_FILE"
            WALLHAVEN_API_KEY="$(trim_ws "$2")"
            key_changed=1
            shift 2
            ;;
        -o|--out)
            [[ $# -lt 2 ]] && { echo "Erro: -o requer um diretório (ou destino:diretório)." >&2; exit 1; }
            _raw_out="$2"
            if [[ "$_raw_out" =~ ^(100|010|001|sfw|sketchy|nsfw|trash):(.*)$ ]]; then
                apply_purity_dir "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
            else
                apply_purity_dir "100" "$_raw_out"
            fi
            shift 2
            ;;
        --sfw-dir)
            [[ $# -lt 2 ]] && { echo "Erro: --sfw-dir requer um diretório." >&2; exit 1; }
            apply_purity_dir "100" "$2"
            shift 2
            ;;
        --sketchy-dir)
            [[ $# -lt 2 ]] && { echo "Erro: --sketchy-dir requer um diretório (ou \"\" para padrão)." >&2; exit 1; }
            apply_purity_dir "010" "$2"
            shift 2
            ;;
        --nsfw-dir)
            [[ $# -lt 2 ]] && { echo "Erro: --nsfw-dir requer um diretório (ou \"\" para padrão)." >&2; exit 1; }
            apply_purity_dir "001" "$2"
            shift 2
            ;;
        --trash-dir)
            [[ $# -lt 2 ]] && { echo "Erro: --trash-dir requer um diretório (ou \"\" para padrão)." >&2; exit 1; }
            apply_purity_dir "trash" "$2"
            shift 2
            ;;
        -h|--help)
            show_help
            exit 0
            ;;
        sync|list|ls|add|remove|rm)
            break
            ;;
        *)
            echo "Erro: comando ou opção desconhecida '$1'. Use 'wallhaven --help'." >&2
            exit 1
            ;;
    esac
done

if [[ "$config_changed" -eq 1 ]]; then
    write_config_file
    [[ "$user_changed" -eq 1 ]] && echo "Usuário salvo: $WALLHAVEN_USER"
    [[ "$out_changed" -eq 1 ]] && echo "Destino 100 (sfw) salvo: $WALLHAVEN_OUT_DIR"
    if [[ "$sketchy_changed" -eq 1 ]]; then
        if [[ -n "$WALLHAVEN_SKETCHY_DIR" ]]; then
            echo "Destino 010 (sketchy) salvo: $WALLHAVEN_SKETCHY_DIR"
        else
            echo "Destino 010 (sketchy) restaurado para o padrão: $WALLHAVEN_OUT_DIR/$WALLHAVEN_EXCLUDED_SUBDIR"
        fi
    fi
    if [[ "$nsfw_changed" -eq 1 ]]; then
        if [[ -n "$WALLHAVEN_NSFW_DIR" ]]; then
            echo "Destino 001 (nsfw) salvo: $WALLHAVEN_NSFW_DIR"
        else
            echo "Destino 001 (nsfw) restaurado para o padrão: $WALLHAVEN_OUT_DIR/$WALLHAVEN_EXCLUDED_SUBDIR"
        fi
    fi
    if [[ "$trash_changed" -eq 1 ]]; then
        if [[ -n "$WALLHAVEN_TRASH_DIR" ]]; then
            echo "Destino trash (removidos) salvo: $WALLHAVEN_TRASH_DIR"
        else
            echo "Destino trash (removidos) restaurado para o padrão: $WALLHAVEN_OUT_DIR/$WALLHAVEN_TRASH_SUBDIR"
        fi
    fi
fi
if [[ "$key_changed" -eq 1 ]]; then
    echo "API key salva em $API_KEY_FILE."
fi

if [[ $# -eq 0 ]]; then
    if [[ "$config_changed" -eq 1 || "$key_changed" -eq 1 ]]; then
        exit 0
    fi
    show_help
    exit 0
fi

subcmd="$1"
shift

case "$subcmd" in
    sync) cmd_sync "$@" ;;
    list|ls) cmd_list "$@" ;;
    add) cmd_add "$@" ;;
    remove|rm) cmd_remove "$@" ;;
esac

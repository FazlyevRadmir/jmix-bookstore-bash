#!/usr/bin/env bash
# Управляет ресурсами Jmix Bookstore в каталоге текущего профиля yc.
set -euo pipefail

fail() {
    printf 'Ошибка: %s\n' "$*" >&2
    exit 1
}

if [[ $# != 1 || ( ${1:-} != create && ${1:-} != delete ) ]]; then
    printf 'Использование: %s create|delete\n' "$0" >&2
    printf '  create   создать ресурсы и вывести адреса SSH и HTTP\n' >&2
    printf '  delete   удалить ВМ, диск, подсеть и сеть\n' >&2
    exit 2
fi
mode=$1
for tool in yc jq; do
    command -v "$tool" >/dev/null || fail "Установите $tool."
done

folder_id=$(yc config get folder-id) || fail 'Проверьте текущий профиль с помощью yc init.'
[[ -n $folder_id ]] || fail 'В профиле yc не задан folder-id.'
folder=$(yc resource-manager folder get --id "$folder_id" --format json |
    jq -er '.name | select(type == "string" and length > 0)') ||
    fail 'Не удалось определить имя каталога в текущем профиле yc.'
[[ $folder =~ ^[a-z][a-z0-9-]*$ ]] || fail "Неподходящее имя каталога: $folder"

zone=ru-central1-d
network="${folder}-network"
subnet="${folder}-subnet"
vm="${folder}-docker-engine"
disk="${vm}-boot-disk"
key="$HOME/.ssh/$vm"
compose="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/docker-compose.yaml"
summary=()

check_files() {
    local file missing=0
    for file in "$key" "$key.pub"; do
        if [[ ! -f $file ]]; then
            printf 'Ошибка: отсутствует файл SSH-ключа %s\n' "$file" >&2
            missing=1
        fi
    done
    (( missing == 0 )) || exit 1
    [[ -s $compose && -r $compose ]] || fail "Не удаётся прочитать $compose."
}

# Поиск по точному имени. Ошибка API не означает, что ресурс отсутствует.
exists() {
    local service=$1 type=$2 name=$3 answer
    answer=$(yc "$service" "$type" list --format json --limit 1000 |
        jq -er --arg n "$name" '
          if type != "array" then error("ожидался список ресурсов")
          elif any(.[]; .name == $n) then "yes"
          elif length >= 1000 then error("неполный список ресурсов")
          else "no" end') || fail "Не удалось проверить ресурс $name."
    [[ $answer == yes ]]
}

# Команды yc синхронные. К следующему шагу переходим после успешного ответа.
ensure() {
    local service=$1 type=$2 name=$3
    shift 3
    if exists "$service" "$type" "$name"; then
        summary+=("$name — уже существует")
    else
        printf 'Создаю %s…\n' "$name"
        yc "$service" "$type" create --name "$name" "$@" >/dev/null ||
            fail "Не удалось создать $name."
        summary+=("$name — создано")
    fi
}

create_resources() {
    check_files
    ensure vpc network "$network"
    ensure vpc subnet "$subnet" --zone "$zone" --network-name "$network" --range 192.168.10.0/24

    # Если создание ВМ прервалось, на следующем запуске можно подключить готовый диск.
    if exists compute instance "$vm"; then
        exists compute disk "$disk" || fail "ВМ существует, но диск $disk отсутствует. Проверьте конфигурацию."
        summary+=("$disk — уже существует" "$vm — уже существует")
    else
        ensure compute disk "$disk" --zone "$zone" --type network-ssd --size 25 \
            --source-image-folder-id standard-images --source-image-family container-optimized-image
        ensure compute instance "$vm" --hostname "$vm" --zone "$zone" \
            --platform standard-v3 --cores 2 --core-fraction 20 --memory 8 --preemptible \
            --use-boot-disk "disk-name=$disk,auto-delete=true" \
            --network-interface "subnet-name=$subnet,nat-ip-version=ipv4" \
            --ssh-key "$key.pub" --metadata-from-file "docker-compose=$compose"
    fi
}

show_access() {
    local ip
    ip=$(yc compute instance get --name "$vm" --format json |
        jq -er '.network_interfaces[0].primary_v4_address.one_to_one_nat.address
            | select(type == "string" and length > 0)') ||
        fail "Не получен публичный IP. Проверьте состояние $vm и повторите create."
    printf 'ssh -i ~/.ssh/%s yc-user@%s\n' "$vm" "$ip"
    printf 'http://%s:8080\n' "$ip"
    printf 'Первый запуск приложения может занять несколько минут.\n'
}

remove_resource() {
    local service=$1 type=$2 name=$3
    if exists "$service" "$type" "$name"; then
        printf 'Удаляю %s…\n' "$name"
        yc "$service" "$type" delete --name "$name" </dev/null >/dev/null ||
            fail "Не удалось удалить $name."
        summary+=("$name — удалено")
    else
        summary+=("$name — отсутствует")
    fi
}

printf 'Каталог Yandex Cloud — %s\n' "$folder"
if [[ $mode == create ]]; then
    create_resources
else
    remove_resource compute instance "$vm"
    # Диск мог удалиться вместе с ВМ. Запрашиваем его заново.
    remove_resource compute disk "$disk"
    remove_resource vpc subnet "$subnet"
    remove_resource vpc network "$network"
fi
printf '\nРезультат выполнения %s\n' "$mode"
printf '  %s\n' "${summary[@]}"
if [[ $mode == create ]]; then
    show_access
fi

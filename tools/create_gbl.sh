#!/usr/bin/env bash

set -Eeuo pipefail

die() {
    echo "error: $*" >&2
    exit 1
}

[[ ${1:-} == "postbuild" ]] || die "only the postbuild command is supported"

shift

[[ $# -ge 1 ]] || die "missing .slpb file"

slpb_file="$1"

shift

build_dir=""
sdk_dir=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --parameter)
            [[ $# -ge 2 ]] || die "--parameter requires key:value"

            parameter="$2"

            shift 2

            key="${parameter%%:*}"
            value="${parameter#*:}"

            [[ "$parameter" == *:* ]] || die "parameter must use key:value syntax"

            case "$key" in
                build_dir) build_dir="$value" ;;
                sdk_dir) sdk_dir="$value" ;;
                *) die "unknown parameter: $key" ;;
            esac
            ;;
        *) die "unknown argument: $1" ;;
    esac
done

[[ -n "$build_dir" ]] || die "missing build_dir parameter"
[[ -n "$sdk_dir" ]] || die "missing sdk_dir parameter"

project_name="$(basename "$slpb_file" .slpb)"
out_file="${build_dir}/${project_name}.out"
artifact_root="$(dirname "$out_file")"

search_dir="$artifact_root"
slcp_path=""

while true; do
    if [[ -f "${search_dir}/${project_name}.slcp" ]]; then
        slcp_path="${search_dir}/${project_name}.slcp"
        break
    fi

    [[ "$search_dir" != "/" ]] || die "could not find ${project_name}.slcp"

    search_dir="$(dirname "$search_dir")"
done

project_root="$(dirname "$slcp_path")"
gbl_config="${project_root}/gbl_metadata.yaml"

[[ -f "$gbl_config" ]] || die "GBL metadata config does not exist: $gbl_config"

mapfile -t sdk_files < <(find "$sdk_dir" -maxdepth 1 -type f -name '*_sdk.slcs')

[[ ${#sdk_files[@]} -eq 1 ]] || die "expected exactly one SDK metadata file"

sdk_file="${sdk_files[0]}"
sdk_version="$(yq -r '.sdk_version' "$sdk_file")"
fw_type="$(yq -r '.fw_type' "$gbl_config")"
fw_variant="$(yq -r '.fw_variant' "$gbl_config")"
baudrate="$(yq -r '.baudrate' "$gbl_config")"

case "$fw_type" in
    zigbee_ncp|zigbee_router)
        component="zigbee"
        application_flag="--app"
        ;;
    openthread_rcp)
        component="openthread"
        application_flag="--app"
        ;;
    gecko-bootloader)
        component=""
        application_flag="--bootloader"
        ;;
    *) die "unsupported firmware type: $fw_type" ;;
esac

if [[ -n "$component" ]]; then
    fw_version="$(yq -r ".documentation[] | select(.docset == \"$component\") | .version" "$sdk_file")"
else
    btl_config="${sdk_dir}/bootloader/platform/bootloader/config/btl_config.h"

    [[ -f "$btl_config" ]] || die "bootloader config header does not exist: $btl_config"

    fw_version="$(
        awk '
            /^#define BOOTLOADER_VERSION_MAIN_MAJOR / { major = $3 }
            /^#define BOOTLOADER_VERSION_MAIN_MINOR / { minor = $3 }
            /^#define BOOTLOADER_VERSION_MAIN_CUSTOMER / { customer = $3 }
            END {
                if (major == "" || minor == "" || customer == "") {
                    exit 1
                }
                print major "." minor "." customer
            }
        ' "$btl_config"
    )"
fi

[[ -n "$fw_version" ]] || die "could not determine firmware version"

metadata_file="${artifact_root}/gbl_metadata.json"

jq -n \
    --arg sdk_version "$sdk_version" \
    --arg fw_type "$fw_type" \
    --arg fw_variant "$fw_variant" \
    --arg fw_version "$fw_version" \
    --argjson baudrate "$baudrate" \
    '{
        metadata_version: 3,
        sdk_version: $sdk_version,
        fw_type: $fw_type,
        fw_variant: $fw_variant,
        fw_version: $fw_version,
        baudrate: $baudrate
    }' > "$metadata_file"

echo "Generated GBL metadata: $(jq -cS . "$metadata_file")"
commander gbl create \
    "${out_file%.out}.gbl" \
    "$application_flag" \
    "$out_file" \
    --metadata \
    "$metadata_file"

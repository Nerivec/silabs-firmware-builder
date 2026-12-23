#!/usr/bin/env bash

set -Eeuo pipefail

die() {
    echo "error: $*" >&2
    exit 1
}

if [[ $# -ne 1 ]]; then
    echo "usage: $0 MANIFEST" >&2
    exit 2
fi

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
manifest="$(realpath "$1")"
build_dir="${repo_root}/build"
output_dir="${repo_root}/outputs"

[[ -f "$manifest" ]] || die "manifest does not exist: $manifest"
[[ "$manifest" == "${repo_root}/manifests/"* ]] || die "manifest must be inside ${repo_root}/manifests"

required_tools=(awk commander cmake find git jq ninja realpath slc yq)

for tool in "${required_tools[@]}"; do
    command -v "$tool" >/dev/null || die "required tool not found: $tool"
done

manifest_sdk="$(yq -r '.sdk' "$manifest")"
sdk=""
sdk_file=""

for candidate in /root/.silabs/slt/installs/conan/p/simpl*/p/*_sdk.slcs; do
    [[ -f "$candidate" ]] || continue

    if [[ "$(yq -r '.id + ":" + (.sdk_version | tostring)' "$candidate")" == "$manifest_sdk" ]]; then
        sdk="$(dirname "$candidate")"
        sdk_file="$candidate"

        break
    fi
done

[[ -n "$sdk" ]] || die "SDK '$manifest_sdk' is not installed"

sdk_name="$(yq -r '.id' "$sdk_file")"
sdk_version="$(yq -r '.sdk_version' "$sdk_file")"
manifest_toolchain="$(yq -r '.toolchain' "$manifest")"
toolchain=""

for candidate in /root/.silabs/slt/installs/conan/p/gcc-*/p; do
    [[ -d "$candidate" ]] || continue

    version_file="$(find "$candidate/lib/gcc/arm-none-eabi" -path '*/plugin/include/plugin-version.h' -print -quit 2>/dev/null)"

    [[ -n "$version_file" ]] || continue

    version="$(awk '/^static char basever/ { split($0, fields, "\""); print fields[2] }' "$version_file")"

    if [[ "$manifest_toolchain" == "gcc:$version" || "$manifest_toolchain" == "$version" ]]; then
        toolchain="$candidate"
        break
    fi
done

[[ -n "$toolchain" ]] || die "GCC toolchain '$manifest_toolchain' is not installed"

base_project="$(yq -r '.base_project' "$manifest")"
base_project_dir="${repo_root}/${base_project}"

[[ "$base_project_dir" == "${repo_root}/"* && -d "$base_project_dir" ]] || die "invalid base project: $base_project"

template_dir="${build_dir}/template"

mkdir -p "$build_dir" "$output_dir"
rm -rf "${build_dir:?}"/*
mkdir -p "$template_dir"
cp -a "${base_project_dir}/." "$template_dir/"
rm -rf \
    "$template_dir/autogen" \
    "$template_dir/.git" \
    "$template_dir/.settings" \
    "$template_dir/.projectlinkstore" \
    "$template_dir/.project" \
    "$template_dir/.pdm" \
    "$template_dir/.cproject" \
    "$template_dir/.uceditor"

mapfile -t slcp_files < <(find "$template_dir" -maxdepth 1 -type f -name '*.slcp')

[[ ${#slcp_files[@]} -eq 1 ]] || die "base project must contain exactly one .slcp file"

project_slcp="${slcp_files[0]}"
project_name="$(basename "$project_slcp" .slcp)"

manifest_json="$(mktemp)"

trap 'rm -f "$manifest_json"' EXIT
yq -r '. | @json' "$manifest" > "$manifest_json"

slcp_tmp="$(mktemp)"

yq -r '. | @json' "$project_slcp" |
    jq --slurpfile manifest "$manifest_json" '
        . as $project
        | .component = ((.component // []) + ($manifest[0].add_components // []))
        | if (($manifest[0].configuration // {}) | length) > 0 then
            .configuration =
              (reduce (($manifest[0].configuration | to_entries)[]) as $config
                ((.configuration // []);
                  if any(.name == $config.key) then
                    map(if .name == $config.key
                        then .value = ($config.value | tostring)
                        else .
                        end)
                  else
                    . + [{name: $config.key, value: ($config.value | tostring)}]
                  end)
              )
          else
            .
          end
    ' > "$slcp_tmp"
mv "$slcp_tmp" "$project_slcp"

fw_type="${base_project##*/}"

if [[ "$fw_type" == "bootloader" ]]; then
    fw_type="gecko-bootloader"
    baudrate=115200
    flow_control="$(yq -r '.configuration.SL_SERIAL_UART_FLOW_CONTROL // ""' "$manifest")"

    case "$flow_control" in
        0) fw_variant="no_flow" ;;
        1) fw_variant="hw_flow" ;;
        *) die "unsupported SL_SERIAL_UART_FLOW_CONTROL: $flow_control" ;;
    esac
else
    baudrate="$(yq -r '
        .configuration.SL_IOSTREAM_EUSART_VCOM_BAUDRATE
        // .configuration.SL_IOSTREAM_USART_VCOM_BAUDRATE
        // empty
    ' "$manifest")"
    flow_control="$(yq -r '
        .configuration.SL_IOSTREAM_EUSART_VCOM_FLOW_CONTROL_TYPE
        // .configuration.SL_IOSTREAM_USART_VCOM_FLOW_CONTROL_TYPE
        // empty
    ' "$manifest")"

    [[ -n "$baudrate" ]] || die "manifest does not define an IOStream baudrate"

    case "$flow_control" in
        SL_IOSTREAM_EUSART_UART_FLOW_CTRL_CTS_RTS|usartHwFlowControlCtsAndRts)
            fw_variant="hw_flow"
            ;;
        SL_IOSTREAM_EUSART_UART_FLOW_CTRL_SOFT|uartFlowControlSoftware)
            fw_variant="sw_flow"
            ;;
        SL_IOSTREAM_EUSART_UART_FLOW_CTRL_NONE|usartHwFlowControlNone)
            fw_variant="no_flow"
            ;;
        *) die "unsupported IOStream flow control: $flow_control" ;;
    esac
fi

jq -n \
    --arg fw_type "$fw_type" \
    --arg fw_variant "$fw_variant" \
    --argjson baudrate "$baudrate" \
    '{fw_type: $fw_type, fw_variant: $fw_variant, baudrate: $baudrate}' \
    > "${build_dir}/gbl_metadata.yaml"

patch_file="${project_slcp}"
zap_file="${template_dir}/config/zcl/zcl_config.zap"

if [[ -f "$zap_file" ]]; then
    manufacturer="$(yq -r '.name' "$manifest" | cut -d' ' -f1)"
    model_id="$(yq -r '.name' "$manifest" | cut -d' ' -f2)"
    date_code="$(date -u +%Y%m%d)$(git -C "$repo_root" rev-parse --short=8 HEAD)"

    jq \
        --arg manufacturer "${manufacturer:0:32}" \
        --arg model_id "${model_id:0:32}" \
        --arg date_code "${date_code:0:16}" \
        --arg sw_build_id "${sdk_version}_${GITHUB_REPOSITORY_OWNER:-unknown}" \
        --arg sdk "$sdk" \
        '
        (.. | objects | select(.name? == "manufacturer name")).defaultValue = $manufacturer
        | (.. | objects | select(.name? == "model identifier")).defaultValue = $model_id
        | (.. | objects | select(.name? == "date code")).defaultValue = $date_code
        | (.. | objects | select(.name? == "sw build id")).defaultValue = $sw_build_id[:16]
        | (.package[] | select(.type == "zcl-properties")).path =
            ($sdk + "/zigbee/app/zcl/zcl-zap.json")
        | (.package[] | select(.type == "gen-templates-json")).path =
            ($sdk + "/zigbee/app/framework/gen-template/gen-templates.json")
        ' "$zap_file" > "${zap_file}.tmp"
    mv "${zap_file}.tmp" "$zap_file"
fi

echo "Generating $project_name for $(yq -r '.device' "$manifest")"
slc generate \
    --verbose DEBUG \
    --trust-totality \
    --with "$(yq -r '.device' "$manifest")" \
    --project-file "$(realpath "$patch_file")" \
    --export-destination "$build_dir" \
    --copy-proj-sources \
    --copy-sdk-sources \
    --new-project \
    --toolchain toolchain_gcc \
    --sdk "$sdk" \
    --output-type vscode

mapfile -t copied_sdks < <(find "$build_dir" -maxdepth 1 -type d -name "${sdk_name}_*")

[[ ${#copied_sdks[@]} -eq 1 ]] || die "expected one copied SDK, found ${#copied_sdks[@]}"

while IFS= read -r patch; do
    patch_path="${base_project_dir}/sdk_patches/${patch}"

    [[ -f "$patch_path" ]] || die "SDK patch does not exist: $patch_path"

    echo "Patching ${copied_sdks[0]} with ${patch_path}"
    git -C "${copied_sdks[0]}" apply "$patch_path"
done < <(yq -r '.sdk_patches[]?' "$manifest")

echo "Removing config warnings"
find "${build_dir}/config" -type f -name '*.h' -exec sed -i -E \
    's|^([[:space:]]*)#warning (.*not configured.*)$|\1// #warning \2|' \
    {} +

cmake_dir="${build_dir}/cmake_gcc"
build_timestamp="$(date -u +%s)"
c_flags="-Wall -Wextra -Werror -Wno-error=maybe-uninitialized -Wno-error=uninitialized -Wno-error=unused-function"

echo "Adding -D flags"

while IFS=$'\t' read -r name value; do
    if grep -rqE \
        "^[[:space:]]*#define[[:space:]]+${name}([[:space:]]|$)" \
        "${build_dir}/autogen" "${build_dir}/config" \
        --include='*.h' 2>/dev/null; then
        continue
    fi

    value="${value// /}"
    c_flags+=" -D${name}=${value}"
done < <(yq -r '.configuration | to_entries[] | [.key, (.value | tostring)] | @tsv' "$manifest")

post_build_command="${repo_root}/tools/create_gbl.sh;postbuild;${build_dir}/${project_name}.slpb;--parameter;build_dir:${cmake_dir};--parameter;sdk_dir:${sdk}"

echo "Making with '${c_flags}'"

(
    cd "$cmake_dir"
    ARM_GCC_DIR="$toolchain" \
    NINJA_EXE_PATH="$(command -v ninja)" \
    SOURCE_DATE_EPOCH="$build_timestamp" \
        cmake \
            -G Ninja \
            -D CMAKE_TOOLCHAIN_FILE=toolchain.cmake \
            -D "CMAKE_C_FLAGS=$c_flags" \
            -D "CMAKE_CXX_FLAGS=$c_flags" \
            -D CMAKE_EXE_LINKER_FLAGS=-Wl,--sort-section=name \
            -D "post_build_command=$post_build_command" \
            .
    SOURCE_DATE_EPOCH="$build_timestamp" cmake --build .
)

output_gbl="${cmake_dir}/${project_name}.gbl"

[[ -f "$output_gbl" ]] || die "GBL was not generated: $output_gbl"

echo "Checking for empty stub wrapping"

map_file="${cmake_dir}/${project_name}.map"

awk '
    $1 ~ /^0x[0-9a-f]+$/ && $2 ~ /^[A-Za-z0-9_]+$/ {
        symbol_address[$2] = $1
        symbols_at_address[$1]++
    }
    {
        line = $0
        while (match(line, /__wrap_[A-Za-z0-9_]+/)) {
            wrapped = substr(line, RSTART + 7, RLENGTH - 7)
            checked[wrapped] = 1
            line = substr(line, RSTART + RLENGTH)
        }
    }
    END {
        for (symbol in checked) {
            address = symbol_address[symbol]
            if (address != "" && symbols_at_address[address] > 1) {
                print "error: linker --wrap=" symbol " wraps an empty stub" > "/dev/stderr"
                failed = 1
            }
        }
        exit failed
    }
' "$map_file"

fw_version="$(jq -r '.fw_version' "${cmake_dir}/gbl_metadata.json")"
manifest_name="$(basename "$manifest" .yaml)"
base_filename="${manifest_name}_${sdk_version}_${fw_version}_${baudrate}_${fw_variant}"

for extension in gbl hex out; do
    source_file="${cmake_dir}/${project_name}.${extension}"

    [[ -f "$source_file" ]] || die "expected build artifact does not exist: $source_file"

    cp "$source_file" "${output_dir}/${base_filename}.${extension}"
done

rm -rf "$build_dir"
echo "Built ${output_dir}/${base_filename}.gbl"

# Shared by the fnOS install and upgrade callbacks.

hermes_python_matches() {
    [ -x "${VENV_DIR}/bin/python3" ] &&
        env -u PYTHONPATH "${VENV_DIR}/bin/python3" -c \
            'import sys; sys.exit(".".join(map(str, sys.version_info[:2])) != sys.argv[1])' \
            "${HERMES_PYTHON_VERSION}" >>"${LOG_FILE}" 2>&1
}

hermes_runtime_matches() {
    hermes_python_matches && [ -x "${HERMES}" ] &&
        env -u PYTHONPATH "${VENV_DIR}/bin/python3" -c \
            'import sys, fastapi, hermes_yaml, openai; from importlib.metadata import version; sys.exit(version("hermes-agent") != sys.argv[1])' \
            "${HERMES_VERSION}" >>"${LOG_FILE}" 2>&1
}

install_hermes_runtime() (
    local work_dir
    local replace_venv=false
    local index
    local -a package
    work_dir="$(mktemp -d "${DATA_DIR}/hermes-runtime.XXXXXX")" || return 1

    # venv entry points use absolute shebangs, so build at the final path.
    trap 'result=$?
        if [ "$result" -ne 0 ] && [ "$replace_venv" = true ]; then
            rm -rf -- "${VENV_DIR}"
            if [ -e "${work_dir}/venv" ] || [ -L "${work_dir}/venv" ]; then
                if ! mv "${work_dir}/venv" "${VENV_DIR}"; then
                    log_msg "Could not restore previous venv from ${work_dir}/venv"
                    exit "$result"
                fi
            fi
        fi
        rm -rf -- "${work_dir}"' EXIT

    if ! hermes_python_matches; then
        log_msg "Preparing Python ${HERMES_PYTHON_VERSION} for Hermes"
        if [ -e "${VENV_DIR}" ] || [ -L "${VENV_DIR}" ]; then
            mv "${VENV_DIR}" "${work_dir}/venv" || return 1
        fi
        replace_venv=true
        UV_PYTHON_INSTALL_DIR="${DATA_DIR}/python" env -u PYTHONPATH \
            "${UV}" venv --python "${HERMES_PYTHON_VERSION}" "${VENV_DIR}" \
            >>"${LOG_FILE}" 2>&1 || return 1
    fi

    if [ -f "${HERMES_SRC}/pyproject.toml" ]; then
        # uv pip install does not apply the source project's [tool.uv] overrides.
        env -u PYTHONPATH "${VENV_DIR}/bin/python3" -c '
import sys
import tomllib

with open(sys.argv[1], "rb") as file:
    config = tomllib.load(file)
for requirement in config.get("tool", {}).get("uv", {}).get("override-dependencies", []):
    print(requirement)
' "${HERMES_SRC}/pyproject.toml" >"${work_dir}/overrides.txt" 2>>"${LOG_FILE}" || return 1
        package=( --overrides "${work_dir}/overrides.txt" -e "${HERMES_SRC}[all,voice]" )
    else
        package=( "hermes-agent[all,voice]==${HERMES_VERSION}" )
    fi

    # v1.0.1.2 速度优化①：offline 优先——同版本重装/包内重建（依赖未变）时 uv 缓存全命中，
    # 秒级完成、零网络请求；未命中立即失败（uv --offline 不发起任何网络请求）再走在线镜像。
    # 此前包内重建版（如 1.0.8 → 1.0.8.1）也要全量访问镜像索引校验元数据，弱网下非常慢。
    log_msg "Installing Hermes ${HERMES_VERSION} (offline cache first)"
    if UV_HTTP_TIMEOUT=120 env -u PYTHONPATH "${UV}" pip install --offline \
        --python "${VENV_DIR}/bin/python3" "${package[@]}" >>"${LOG_FILE}" 2>&1 &&
            hermes_runtime_matches; then
        log_msg "Hermes ${HERMES_VERSION} runtime verified (offline cache hit)"
        return 0
    fi
    log_msg "offline install not satisfied, trying wheels delta"

    # v1.0.1.2 速度优化③：差分 wheel 包——从 GitHub Release 拉「上一核心版本 → 本版本」的
    # 新增/变更 wheel，本地 --find-links + --offline 安装（单文件下载走 CDN/加速镜像通道，
    # 远快于逐包访问 PyPI 镜像）。基准不匹配（设备跳版本/资产缺失/缺 wheel）时安装或校验
    # 失败，自动回退在线镜像（全量始终走阿里云/清华源）。依赖未变更时 CI 不产出差分包，
    # 此处 404 直接跳过。
    delta_dir=""
    _gh_repo="${GITHUB_REPO:-HanYunChenLuo/fnos-hermes-agent}"
    _asset="wheels-delta-v${HERMES_VERSION}.tar.gz"

    # v1.0.1.2 速度优化④：带失速检测的分段并行下载。
    # 实测 ghproxy/ghfast 等公共加速镜像时常假死（连接成功但 0 B/s）——此前 --max-time 600
    # 意味着最坏在死镜像上挂满 10 分钟才回退。--speed-limit/--speed-time：低于 25KB/s 持续
    # 15s 立即中断；≥10MB 的文件用 8 连接 Range 分段并行（GitHub release 资产支持 206）。
    _fetch_file() {  # $1=url $2=输出文件
        _f_url="$1"; _f_out="$2"
        _f_size="$(curl -fsIL --max-time 20 "${_f_url}" 2>>"${LOG_FILE}" | tr -d '\r' | grep -i '^content-length:' | tail -1 | awk '{print $2}')"
        if [ -z "${_f_size}" ] || [ "${_f_size}" -lt 10485760 ] 2>/dev/null; then
            curl -fL --retry 2 --connect-timeout 15 --speed-limit 25600 --speed-time 15 --max-time 600 \
                -o "${_f_out}" "${_f_url}" >>"${LOG_FILE}" 2>&1
            return $?
        fi
        _f_n=8
        _f_chunk=$(( (_f_size + _f_n - 1) / _f_n ))
        rm -f "${_f_out}".part.*
        _f_i=0
        while [ $(( _f_i * _f_chunk )) -lt "${_f_size}" ]; do
            _f_start=$(( _f_i * _f_chunk ))
            _f_end=$(( _f_start + _f_chunk - 1 ))
            [ "${_f_end}" -ge "${_f_size}" ] && _f_end=$(( _f_size - 1 ))
            curl -fsL --connect-timeout 15 --speed-limit 25600 --speed-time 20 --max-time 420 \
                -r "${_f_start}-${_f_end}" -o "${_f_out}.part.${_f_i}" "${_f_url}" >>"${LOG_FILE}" 2>&1 &
            _f_i=$(( _f_i + 1 ))
        done
        wait
        cat "${_f_out}".part.* >"${_f_out}" 2>>"${LOG_FILE}" || true
        rm -f "${_f_out}".part.*
        [ "$(wc -c <"${_f_out}" 2>/dev/null || echo 0)" = "${_f_size}" ]
    }

    for _dl in \
        "https://ghproxy.net/https://github.com/${_gh_repo}/releases/latest/download/${_asset}" \
        "https://github.com/${_gh_repo}/releases/latest/download/${_asset}"
    do
        _tmp_delta="$(mktemp -d "${DATA_DIR}/wheels-delta.XXXXXX")" || break
        log_msg "downloading wheels delta: ${_dl}"
        if _fetch_file "${_dl}" "${_tmp_delta}/delta.tar.gz" \
            && tar tzf "${_tmp_delta}/delta.tar.gz" >/dev/null 2>&1 \
            && mkdir -p "${_tmp_delta}/wheels" \
            && tar xzf "${_tmp_delta}/delta.tar.gz" -C "${_tmp_delta}/wheels" >>"${LOG_FILE}" 2>&1; then
            delta_dir="${_tmp_delta}/wheels"
            break
        fi
        rm -rf "${_tmp_delta}"
    done
    unset -f _fetch_file 2>/dev/null || true
    if [ -n "${delta_dir}" ]; then
        log_msg "Installing Hermes ${HERMES_VERSION} from wheels delta ($(ls "${delta_dir}" | wc -l) wheels)"
        if env -u PYTHONPATH "${UV}" pip install --offline --find-links "${delta_dir}" \
            --python "${VENV_DIR}/bin/python3" "${package[@]}" >>"${LOG_FILE}" 2>&1 \
            && hermes_runtime_matches; then
            log_msg "Hermes ${HERMES_VERSION} runtime verified (wheels delta)"
            rm -rf "${delta_dir%/wheels}" 2>/dev/null
            return 0
        fi
        log_msg "wheels delta not sufficient (base mismatch or missing wheels), falling back to mirrors"
        rm -rf "${delta_dir%/wheels}" 2>/dev/null
    else
        log_msg "wheels delta unavailable (404 or network), falling back to mirrors"
    fi

    # v1.0.1.2 速度优化②：镜像顺序调整——阿里云/清华提前（国内实测快），pypi.org 兜底；
    # UV_HTTP_TIMEOUT=120：弱网/大 wheel 下默认 30s 超时易中断重来
    for index in \
        https://mirrors.aliyun.com/pypi/simple/ \
        https://pypi.tuna.tsinghua.edu.cn/simple \
        https://pypi.org/simple
    do
        log_msg "Installing Hermes ${HERMES_VERSION} via ${index}"
        if UV_INDEX_URL="${index}" UV_HTTP_TIMEOUT=120 env -u PYTHONPATH "${UV}" pip install \
            --python "${VENV_DIR}/bin/python3" "${package[@]}" >>"${LOG_FILE}" 2>&1 &&
            hermes_runtime_matches; then
            log_msg "Hermes ${HERMES_VERSION} runtime verified"
            return 0
        fi
    done
    return 1
)
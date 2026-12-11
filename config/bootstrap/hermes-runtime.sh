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

    for index in \
        https://pypi.org/simple \
        https://mirrors.aliyun.com/pypi/simple/ \
        https://pypi.tuna.tsinghua.edu.cn/simple
    do
        log_msg "Installing Hermes ${HERMES_VERSION} via ${index}"
        if UV_INDEX_URL="${index}" env -u PYTHONPATH "${UV}" pip install \
            --python "${VENV_DIR}/bin/python3" "${package[@]}" >>"${LOG_FILE}" 2>&1 &&
            hermes_runtime_matches; then
            log_msg "Hermes ${HERMES_VERSION} runtime verified"
            return 0
        fi
    done
    return 1
)
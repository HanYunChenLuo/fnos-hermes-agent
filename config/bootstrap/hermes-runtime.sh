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
    local backup_dir=""
    local index
    local -a package=( -e "${HERMES_SRC}[all,voice]" )

    if [ ! -f "${HERMES_SRC}/pyproject.toml" ]; then
        package=( "hermes-agent[all,voice]==${HERMES_VERSION}" )
    fi

    if ! hermes_python_matches; then
        log_msg "Preparing Python ${HERMES_PYTHON_VERSION} for Hermes"
        if [ -e "${VENV_DIR}" ] || [ -L "${VENV_DIR}" ]; then
            backup_dir="$(mktemp -d "${DATA_DIR}/venv-backup.XXXXXX")" || return 1
            mv "${VENV_DIR}" "${backup_dir}/venv" || return 1
        fi
        # venv entry points use absolute shebangs. Build at the final path and
        # restore the old directory there if the new runtime fails verification.
        trap 'result=$?
            if [ "$result" -ne 0 ]; then
                rm -rf -- "${VENV_DIR}"
                if [ -n "${backup_dir}" ]; then
                    mv "${backup_dir}/venv" "${VENV_DIR}" && rmdir "${backup_dir}"
                fi
            elif [ -n "${backup_dir}" ]; then
                rm -rf -- "${backup_dir}"
            fi' EXIT
        UV_PYTHON_INSTALL_DIR="${DATA_DIR}/python" env -u PYTHONPATH \
            "${UV}" venv --python "${HERMES_PYTHON_VERSION}" "${VENV_DIR}" \
            >>"${LOG_FILE}" 2>&1 || return 1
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
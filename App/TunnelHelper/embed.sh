#!/bin/bash
set -euo pipefail

contents="${BUILT_PRODUCTS_DIR}/${CONTENTS_FOLDER_PATH}"
bundle="${BUILT_PRODUCTS_DIR}/${WRAPPER_NAME}"
helper="${contents}/MacOS/parrot-tunnel-helper"
daemon_dir="${contents}/Library/LaunchDaemons"
plist="${daemon_dir}/app.parrot.tunneld.plist"
python="${PROJECT_DIR}/engine/.venv/bin/python"

mkdir -p "${contents}/MacOS" "${daemon_dir}"
/usr/bin/install -m 0755 "${BUILT_PRODUCTS_DIR}/parrot-tunnel-helper" "${helper}"
/usr/bin/install -m 0644 "${PROJECT_DIR}/App/TunnelHelper/app.parrot.tunneld.plist" "${plist}"
/usr/bin/plutil -insert ProgramArguments.1 -string "${python}" "${plist}"

/usr/bin/codesign --verify "${helper}" 2>/dev/null || /usr/bin/codesign --force --sign - "${helper}"

# Xcode signs the app and its debug dylibs after this build phase.
# Refresh an existing seal when embedding outside that signing pipeline.
if [[ "${CODE_SIGNING_ALLOWED:-NO}" != YES && -f "${contents}/_CodeSignature/CodeResources" ]] &&
    ! /usr/bin/codesign --verify "${bundle}" 2>/dev/null; then
    /usr/bin/codesign --force --sign - "${bundle}"
fi

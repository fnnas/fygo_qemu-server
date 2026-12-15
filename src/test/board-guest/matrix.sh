#!/bin/bash
# Only run in the disposable test container described in README.md.
set -euo pipefail
here=$(dirname "$(realpath "$0")")
cd /fygo_qemu-server/src
mkdir -p /res /cfg /run/qemu-server
cp usr/pve-fygo.cfg /usr/share/qemu-server/
perl -I. -MPVE::QemuServer::ScriptDisk -e 'PVE::QemuServer::ScriptDisk::prepare(8006,{})'
bash "$here/build.sh"
for profile in usr/boards/*.json; do
    name=$(basename "$profile" .json)
    printf '# TEST: %s\n# QEMU_VERSION: 11.0.3\nmachine: %s\nmemory: 512\nostype: l26\ncpu: host\nmeta: creation-qemu=11.0.3,ctime=1797330860\n' "$name" "$name" >"/cfg/$name.conf"
done
cd test
# The first pass only records commands. Test::More reports 255 for an empty TAP plan.
perl -I.. run_config2command_tests.pl /cfg >/cfg-first.log || {
    [[ $? == 255 ]] && grep -qx '1\.\.0' /cfg-first.log || exit 1
}
for file in /cfg/*.conf;do test -s "$file.cmd";done
perl -I.. run_config2command_tests.pl /cfg
export here
for mode in full partial empty runtime pve hotplug;do
    suffix=$mode
    if [[ $mode == hotplug ]];then suffix=hot;fi
    export mode suffix
    printf '%s\n' /cfg/*.conf | xargs -P "${JOBS:-4}" -n1 bash -ec '
        n=$(basename "$0" .conf)
        python3 "$here/run.py" "$n" "$mode" >"/res/$n.$suffix" 2>&1
    '
done
python3 "$here/restore.py"
python3 "$here/verify.py"
python3 "$here/runtime.py"
python3 "$here/crosscheck.py" /src/machine /matrix.json /runtime.json

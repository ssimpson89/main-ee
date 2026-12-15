#!/bin/bash
# Runs as root in a copy of the published image. Changes contents, then sorts the
# filesystem into /stage/<layer>/ so the final stage can lay them down by churn.
set -euo pipefail
shopt -s nullglob
SP=/usr/local/lib/python3.12/site-packages
SP64=/usr/local/lib64/python3.12/site-packages

# 1. Mitogen, opt-in: available as a strategy, not the default.
PIP_CERT=/tmp/ca.crt pip install -q --no-cache-dir --no-compile mitogen==0.3.55
python3 -m compileall -q "$(python3 -c 'import ansible_mitogen,os;print(os.path.dirname(ansible_mitogen.__file__))')" "$SP/mitogen"

# 2. Azure SDK family into two zips (source + unchecked-hash bytecode), imported through a
#    finder that opens them only when azure/msgraph/msal/kiota is imported. See mkzip.py and
#    lazyzip.py for why it is two zips and why the finder.
cd "$SP"
DEPS="msgraph msgraph_core msal msal_extensions kiota_abstractions kiota_authentication_azure kiota_http kiota_serialization_form kiota_serialization_json kiota_serialization_multipart kiota_serialization_text"
mkdir -p /opt/azure-sdk
python3 -W ignore /tmp/mkzip.py /opt/azure-sdk/azure.zip deflate pyc azure
python3 -W ignore /tmp/mkzip.py /opt/azure-sdk/azure-deps.zip deflate pyc $DEPS
rm -rf azure $DEPS
# dist-info stays in site-packages so pip and importlib.metadata still see the packages
cp /tmp/lazyzip.py "$SP/_azure_zip_finder.py"
python3 -m compileall -q "$SP/_azure_zip_finder.py"
echo "import _azure_zip_finder" > "$SP/zz-azure-sdk.pth"
python3 -W ignore -c "import azure.mgmt.compute, azure.identity, msgraph"

# 3. gcloud on the system interpreter: drop the bundled 3.14 and its bytecode,
#    compile for 3.12 instead so a non-root job still starts fast.
G=/usr/lib64/google-cloud-sdk
rm -rf $G/platform/bundledpythonunix
find $G -name __pycache__ -type d -prune -exec rm -rf {} +
python3 -m compileall -q -j0 $G/lib $G/platform/gsutil $G/platform/bq >/dev/null 2>&1 || true

# 4. Things never needed at job time.
rm -rf "$SP/ansible_test" /root/.cache /usr/share/doc/* /usr/share/man/*

# 5. Sort into layers, least-churning first.
mkdir -p /stage/{os,core,coll,bins,gcloud,azure,py}
mv_into() { local layer=$1; shift; for p in "$@"; do [ -e "$p" ] || continue; mkdir -p "/stage/$layer$(dirname "$p")"; mv "$p" "/stage/$layer$p"; done; }
mv_into bins   /usr/bin/terraform /usr/bin/receptor /usr/bin/podman-remote
mv_into gcloud $G
mv_into azure  /opt/azure-sdk $SP64/pandas $SP64/numpy $SP64/numpy.libs $SP64/uamqp
mv_into coll   /usr/share/ansible
mv_into core   $SP/ansible $SP/ansible_runner $SP/ansible_mitogen $SP/mitogen
mv_into py     /usr/local/lib/python3.12 /usr/local/lib64/python3.12
# whatever is left is the OS + system python: copy it, moving /usr would pull it out
# from under this shell.
tar -C / --exclude=./stage --exclude=./proc --exclude=./sys --exclude=./dev --exclude=./tmp/reshape.sh --exclude=./tmp/ca.crt --exclude=./tmp/mkzip.py --exclude=./tmp/lazyzip.py -cf - . | tar -C /stage/os -xf -
mkdir -p /stage/os/proc /stage/os/sys /stage/os/dev
for l in os bins gcloud azure py core coll; do printf "%-7s %5s\n" $l "$(du -sm /stage/$l | cut -f1)"; done

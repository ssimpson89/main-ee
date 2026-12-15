"""Build the Azure SDK zip: source plus unchecked-hash bytecode, so imports skip compiling and
tracebacks still show source lines. Usage: mkzip.py OUT.zip deflate|stored [pyc|nopyc] TOP..."""
import importlib.util, marshal, os, sys, zipfile
out, method, pyc_mode, tops = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4:]
comp = zipfile.ZIP_STORED if method == 'stored' else zipfile.ZIP_DEFLATED
with zipfile.ZipFile(out, 'w', comp, allowZip64=False, compresslevel=None if method == 'stored' else 6) as z:
    for top in tops:
        for r, ds, fs in os.walk(top):
            ds[:] = sorted(d for d in ds if d != '__pycache__')
            # zipimport needs a directory entry only to find a PEP 420 namespace package
            # (azure/, azure/mgmt/ have no __init__.py). Writing one for every directory pushes
            # the zip past 65,535 entries, into ZIP64, which zipimport reads only from 3.13 on.
            if '__init__.py' not in fs:
                z.writestr(zipfile.ZipInfo(r.rstrip('/') + '/'), '')
            for f in sorted(fs):
                if f.endswith(('.pyc', '.pyo')) or f == 'kiota-dom-export.txt':
                    continue
                p = os.path.join(r, f)
                data = open(p, 'rb').read()
                info = zipfile.ZipInfo(p, (2020, 1, 1, 0, 0, 0)); info.compress_type = comp
                z.writestr(info, data)
                if f.endswith('.py') and pyc_mode == 'pyc':
                    code = compile(data, os.path.join(out, p), 'exec', dont_inherit=True)
                    blob = importlib.util.MAGIC_NUMBER + (1).to_bytes(4, 'little') + importlib.util.source_hash(data) + marshal.dumps(code)
                    ci = zipfile.ZipInfo(p + 'c', (2020, 1, 1, 0, 0, 0)); ci.compress_type = comp
                    z.writestr(ci, blob)

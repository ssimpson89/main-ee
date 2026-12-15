"""Import the Azure SDK family from one zip, opening it only when one of its packages is imported.

A zip on sys.path is read by every interpreter whose import misses the entries before it, and
reading a 40,000-entry directory costs ~0.2 s. This finder answers only for its own top-level
names, so a process that never imports Azure never touches the zip.
"""
import sys
from importlib.machinery import PathFinder

# Two zips: source plus bytecode for the whole family is over 65,535 entries, which needs
# ZIP64, and zipimport reads ZIP64 only from Python 3.13 on.
ZIPS = ('/opt/azure-sdk/azure.zip', '/opt/azure-sdk/azure-deps.zip')
TOPS = frozenset(('azure', 'msgraph', 'msgraph_core', 'msal', 'msal_extensions', 'kiota_abstractions',
                  'kiota_authentication_azure', 'kiota_http', 'kiota_serialization_form',
                  'kiota_serialization_json', 'kiota_serialization_multipart', 'kiota_serialization_text'))


class _AzureZipFinder:
    @classmethod
    def find_spec(cls, name, path=None, target=None):
        if path is not None or name not in TOPS:
            return None
        # First import of one of ours: put the zip on the path for good, step aside, and let the
        # normal path finder resolve it (namespace packages included).
        sys.meta_path.remove(cls)
        for z in ZIPS:
            if z not in sys.path:
                sys.path.append(z)
        return PathFinder.find_spec(name)


if not any(isinstance(f, type) and f.__name__ == '_AzureZipFinder' for f in sys.meta_path):
    sys.meta_path.append(_AzureZipFinder)

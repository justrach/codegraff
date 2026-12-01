#!/usr/bin/env python3
"""Build the reproducible, stdlib-only roster grid zipapp."""
import pathlib
import sys
import zipfile

output = pathlib.Path(sys.argv[1])
inputs = [pathlib.Path(p) for p in sys.argv[2:]]
with zipfile.ZipFile(output, 'w', compression=zipfile.ZIP_STORED) as archive:
    members = {p.name: p.read_bytes() for p in inputs}
    members['__main__.py'] = b'from roster_grid import main\nimport sys\nsys.exit(main())\n'
    for name, data in sorted(members.items()):
        info = zipfile.ZipInfo(name, (1980, 1, 1, 0, 0, 0))
        info.create_system = 3
        info.external_attr = 0o100644 << 16
        archive.writestr(info, data)

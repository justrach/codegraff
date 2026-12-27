#!/usr/bin/env python3
"""Build a reproducible stdlib zipapp; the first module supplies main()."""
import pathlib
import sys
import zipfile

output = pathlib.Path(sys.argv[1])
inputs = [pathlib.Path(p) for p in sys.argv[2:]]
with zipfile.ZipFile(output, 'w', compression=zipfile.ZIP_STORED) as archive:
    members = {p.name: p.read_bytes() for p in inputs}
    members['__main__.py'] = f'from {inputs[0].stem} import main\nimport sys\nsys.exit(main())\n'.encode()
    for name, data in sorted(members.items()):
        info = zipfile.ZipInfo(name, (1980, 1, 1, 0, 0, 0))
        info.create_system = 3
        info.external_attr = 0o100644 << 16
        archive.writestr(info, data)

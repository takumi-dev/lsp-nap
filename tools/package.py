"""Build a dependency-free VSIX with an explicit allowlist."""
import json
import zipfile
from pathlib import Path

root = Path(__file__).resolve().parents[1]
meta = json.loads((root / 'package.json').read_text())
version = meta['version']
out = root / 'dist' / f'lsp-nap-{version}.vsix'
out.parent.mkdir(exist_ok=True)
manifest = f'''<?xml version="1.0" encoding="utf-8"?>
<PackageManifest Version="2.0.0" xmlns="http://schemas.microsoft.com/developer/vsx-schema/2011">
<Metadata>
<Identity Language="en-US" Id="lsp-nap" Version="{version}" Publisher="lsp-nap"/>
<DisplayName>LSP Nap</DisplayName>
<Description xml:space="preserve">{meta['description']}</Description>
<Categories>Other</Categories>
<License>extension/LICENSE</License>
<Properties>
<Property Id="Microsoft.VisualStudio.Code.Engine" Value="{meta['engines']['vscode']}"/>
<Property Id="Microsoft.VisualStudio.Code.ExtensionKind" Value="workspace"/>
</Properties>
</Metadata>
<Installation><InstallationTarget Id="Microsoft.VisualStudio.Code"/></Installation>
<Dependencies/>
<Assets>
<Asset Type="Microsoft.VisualStudio.Code.Manifest" Path="extension/package.json" Addressable="true"/>
<Asset Type="Microsoft.VisualStudio.Services.Content.Details" Path="extension/README.md" Addressable="true"/>
<Asset Type="Microsoft.VisualStudio.Services.Content.License" Path="extension/LICENSE" Addressable="true"/>
</Assets>
</PackageManifest>'''
types = '''<?xml version="1.0" encoding="utf-8"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
<Default Extension="vsixmanifest" ContentType="text/xml"/>
<Default Extension="js" ContentType="application/javascript"/>
<Default Extension="json" ContentType="application/json"/>
<Default Extension="md" ContentType="text/markdown"/>
<Default Extension="dart" ContentType="text/plain"/>
<Override PartName="/extension/LICENSE" ContentType="text/plain"/>
</Types>'''
files = {'extension.vsixmanifest': manifest.encode(), '[Content_Types].xml': types.encode()}
for name in ['package.json', 'README.md', 'README.ja.md', 'LICENSE',
             'src/extension.js', 'src/policy.js', 'src/nap.dart']:
    files['extension/' + name] = (root / name).read_bytes()
with zipfile.ZipFile(out, 'w') as z:
    for name, data in files.items():
        z.writestr(zipfile.ZipInfo(name), data, compress_type=zipfile.ZIP_DEFLATED)
with zipfile.ZipFile(out) as z:
    assert z.testzip() is None and set(z.namelist()) == set(files)
print(out.name)

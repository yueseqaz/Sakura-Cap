# Lucide 0.468.0

Native interface icons come from the official `lucide-static` 0.468.0 package,
matching the website's `lucide-react` version. The original SVG files and ISC
license are included in this directory. `icons.json` records the package URL,
integrity digest, selected SVG hashes, and native variants.

`Scripts/generate_lucide_icons.py` converts the SVGs to 24-point vector PDFs and
embeds them in `Sources/SakuraCap/UI/LucideIconData.swift`. The application needs
no runtime downloads, SVG parser, or resource lookup. `LucideIcon.swift` supplies
template images to AppKit and SwiftUI, and tinted vectors to custom drawing.
The filled circle and rectangle variants use the original geometry with black
fill for the annotation fill controls. Other icons retain Lucide's 2-point
round stroke and outline style.

To regenerate after changing the selected icons:

```sh
python3 -m venv /tmp/sakura-lucide-generator
/tmp/sakura-lucide-generator/bin/pip install -r Scripts/lucide-requirements.txt
/tmp/sakura-lucide-generator/bin/python Scripts/generate_lucide_icons.py
python3 Scripts/verify_lucide_icons.py
bash Scripts/verify_window_presentation.sh
```

The generated Swift file is checked in. Regular builds use the system Swift
toolchain and Python standard library without installing the generator packages.

Upstream: <https://github.com/lucide-icons/lucide>

Catalog: <https://lucide.dev/icons/>

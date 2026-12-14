**Title:** feat: add AnimeVideo-v3 and Anime4K models

---

Hi! This adds two small upscaling models made for anime and manga line art, and they plug into the existing `multiarray` config with no app changes.

**Short version:** AnimeVideo-v3 matches or beats the 33 MB Real-ESRGAN model on manga pages at 1.3 MB (about 1/25 the size), and it does noticeably better on screentone. Anime4K gets close to waifu2x at just 52 KB. Comparison shots are below.

### Why
The current Real-ESRGAN x2plus model is trained on photos and is about 33 MB. Manga pages are mostly clean lines and flat tones, and smaller models built for that kind of art do well on them while running a lot faster on older devices.

| Model | Size | Trained on |
|---|---|---|
| Real-ESRGAN x2plus (existing) | ~33 MB | photos |
| waifu2x (existing) | ~1.1 MB | anime art |
| **Real-ESRGAN AnimeVideo-v3 (new)** | ~1.3 MB | anime |
| **Anime4K CNN x2 L (new)** | ~52 KB | anime |

### Comparison
Same page with each model, captured in Aidoku on an iPad Air (M4). Crops are zoomed in with nearest-neighbor scaling, so nothing gets extra smoothing. Full-res screenshots are available on request.

<!-- drag 1-screentone-zoom.png here -->
Screentone: the photo Real-ESRGAN model turns the tone into noisy texture. AnimeVideo-v3 keeps the lines crisp without that.

<!-- drag 2-girl-zoom.png here -->
Fine line art (ear and hair strands): AnimeVideo-v3 sharpens the lines without the halos and noise the photo model adds.

<!-- drag 4-split-realesrgan-vs-animevideov3.png here -->
Real-ESRGAN x2plus (33 MB) vs AnimeVideo-v3 (1.3 MB).

### What's in it
- `models/AnimeVideoV3_x2.mlpackage` + `.json`
- `models/Anime4K_x2_L.mlpackage` + `.json`
- Both are Core ML ML Program packages targeting iOS 15. They use the same `multiarray` type and config keys (`blockSize`, `shrinkSize`, `scale`) that `MultiArrayModel` already reads.
- `scripts/anime_convert.py` rebuilds both from the original sources. It downloads the upstream weights and checks their SHA-256 first, so the packages can be reproduced instead of taken on trust.
- `LICENSES.md` with the full license texts. Real-ESRGAN is BSD-3-Clause (© 2021 Xintao Wang), Anime4K is MIT (© 2019 bloc97), and waifu2x/nunif is MIT (© 2019-2023 nagadomi). I added waifu2x's notice too because the repo didn't have one yet. Happy to drop that part if you'd rather handle it yourself.
- Short README notes about the new models and the script.

### Testing
- Ran `.github/workflows/supporting/generate.py` locally. `models.json` lists all four models with the right configs, and both packages zip correctly.
- <!-- Add a line here ONLY if you really tested both models in the app on your phone, e.g. "Tested both in Aidoku on an iPhone 13 (A15)". Otherwise delete this line. -->

Written with AI assistance; I reviewed the changes. Thanks for Aidoku!

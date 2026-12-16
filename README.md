# praisepdf-omr-scan

The scanned-score reader of the PraisePDF app: a page image in, staffs, notes, parts and lyrics out.
It is a Dart port of [homr](https://github.com/liebharc/homr), changed and extended for choir scores.

This repository publishes the source of that modified homr code, as homr's license asks. It is updated
when the app ships a changed version.

## What was changed

Ported from homr 0.7.0 (Python) to Dart and modified by the PraisePDF developer, November and December 2026.

- `lib/src/front/`: homr's page preprocessing, staff detection, staff cropping and token vocabularies, in Dart.
  `navigation*.dart` (repeat signs, codas and page text) is new.
- `lib/src/back/`: from staff symbols to measures, parts, ties, octave marks and lyrics. Mostly new code for
  choir scores, built on homr's symbols.
- `lib/src/convert.dart`, `speed_policy.dart`, `pdf_pages.dart`: running the conversion on a phone. New.

## What is not here

The package does not build on its own. It calls two parts of the app that contain no homr code:

- `omr_core`: song data, playback order and PDF pages
- `omr_native`: a bridge to ONNX Runtime and the system's text recognition

The model weights are not here either. The app ships homr's own files unchanged: `segnet_308` (fp16), and the
encoder and decoder of `pytorch_model_617`, from [homr's releases](https://github.com/liebharc/homr/releases).

> homr model weights by the homr contributors, https://github.com/liebharc/homr,
> licensed under [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/)

## License

[AGPL-3.0](LICENSE) with the [homr app permission](LICENSE_EXCEPTION.md), the same terms as homr's `homr/` directory.
There is no warranty.

Copyright (C) the homr contributors. Changes copyright (C) 2026 the PraisePDF developer.

homr builds on [oemer](https://github.com/BreezeWhite/oemer) and
[Polyphonic-TrOMR](https://github.com/NetEase/Polyphonic-TrOMR). `lib/src/front/cv.dart` and
`lib/src/back/cv_lite.dart` reproduce operations of [OpenCV](https://github.com/opencv/opencv) (Apache-2.0),
[NumPy](https://github.com/numpy/numpy) (BSD-3-Clause) and [Pillow](https://github.com/python-pillow/Pillow) (MIT-CMU).
The sign shapes in `navigation_masks.dart` were drawn from the fonts Bravura and Leland (SIL Open Font License 1.1).

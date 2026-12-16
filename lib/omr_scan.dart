/// Scanned score recognition on the device: a PDF in, the playable song JSON out.
library;

export 'src/back/back.dart' show StaffLabelOcr, LabelBox, LabelStrip;
export 'src/convert.dart'
    show
        Converter,
        ConvertModels,
        ConvertProgress,
        ConvertResult,
        ConvertStats,
        CancelToken,
        ConvertCancelled,
        SignalSource,
        DeviceSignals,
        VisionLabels,
        SavedLabels,
        staffThreads;
export 'src/front/navigation.dart' show PageTextOcr, VisionTexts, SavedTexts, InkMask;
export 'src/pdf_pages.dart' show PageSource, PdfPages, RgbPage;
export 'src/speed_policy.dart';

export 'src/front/vocab.dart' show OmrModel;

# Flywheel on-device photo recognition

Select OCR above Process Photos to use Apple's Vision text recognition locally
on iOS. OCR does not require network access, an API key, an operator account or
a server, and does not contact Cloudflare. AI is the default selection; the
last choice is remembered. AI failures do not fall back automatically.
Saved photos can be processed again with either method. Existing manual fields
and manually corrected readings are not replaced. The operator must review all
readings and enter missing values. Use the scanner icon on an individual photo
to reprocess it. Confirm the well and reading period before applying results;
the display alone cannot establish when a photo was taken.

The parser uses recognized text, confidence and normalized bounding boxes. It
only accepts explicit pressure and meter labels and unambiguous numeric values
on the same line or immediately to the right. Flowline maps to static pressure;
flow-rate rows are ignored, and cumulative, today and yesterday meter totals
remain separate. Low-confidence, conflicting or ambiguous matches are omitted
and flagged. Some screen layouts, units, labels, decimal separators, rotations,
poor lighting or photo quality may not be recognized. OCR can still misread a
high-confidence digit or label, so no extracted value is guaranteed correct.
Operators must inspect photos and correct the readings before using the report.

Android and desktop currently offer manual entry only. Google ML Kit's bundled
on-device text recognition is a potential Android implementation, but it has not
been added or validated; no download or remote model is silently required.

The iOS implementation is in the existing Runner app delegate and uses the
system Vision and ImageIO frameworks. Camera and photo-library permission text
already exists in the app's Info.plist. A Mac with Xcode and the Flutter iOS
toolchain is required to build, sign and test on an iPhone. Verify the app's
deployment target supports Vision text recognition (the project targets iOS 15), camera and
photo-library access, image orientation, and actual equipment screens offline.
No iOS build or real-device recognition has been verified on Windows.
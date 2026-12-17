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

Manual report inputs are saved per job and well and carried into new reports.
Entry User defaults to the saved operator name and Final Report defaults to No;
explicit saved edits are retained. A previously selected production choke is
imported only when the active job and a unique well name match. Other fields
without saved values stay blank. Normal app updates retain app data; deleting
the app can remove locally stored values. Build 320 keeps the entire photo for
AI processing: automatic cropping and perspective correction have not been
validated to preserve every meter label and pressure reading.

For each well, set the injection meter's actual local daily reset time using
Well settings. Until it is set, the injection rate requires review. Injection
uses Today readings; when the selected reading times cross one scheduled reset,
review the Yesterday reading and confirm that the reset occurred. Changing the readings,
times or reset setting requires a new confirmation. Unexpected decreases,
missing readings, ambiguous times and multiple resets do not produce an
injection rate.

The existing per-well Injection Gas Accum Source setting controls only the
reported INJ accumulator, not the injection rate. Review and, if necessary,
correct the reported value with a nonnegative number; restore returns to the
selected source. Invalid saved corrections are removed and flagged for review.
Starting a new report clears that correction and previous readings, resets
Final Report to No, and retains the other saved manual inputs and well settings.
Copying is unavailable while photos are being selected or processed.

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
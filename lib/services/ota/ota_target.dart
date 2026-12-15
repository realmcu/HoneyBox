enum OtaTarget { rtl8762d, rtl87x3g }

/// The 8762D wristband advertises as `WB-8762D`. Keep the family check in one
/// place so the Watch scanner and the Watch OTA entry agree on the target.
bool isWristband8762dDevice(String name) =>
    name.trim().toUpperCase().contains('8762');

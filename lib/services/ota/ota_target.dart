enum OtaTarget { rtl8762d, rtl87x3g }

/// The 8762D wristband advertises as `WB-8762D` in this project, while the
/// C18 reference firmware advertises as `C18`. Keep the family check in one
/// place so the Watch scanner and the Watch OTA entry agree on the target.
bool isWristband8762dDevice(String name) {
  final upper = name.trim().toUpperCase();
  return upper.contains('8762') || upper == 'C18' || upper.startsWith('C18_');
}

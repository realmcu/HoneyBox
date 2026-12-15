import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/ota/ota_target.dart';
import '../scan/scan_page.dart';
import 'realtek_ota_page.dart';

/// Device picker for the generic RTL8762D normal-OTA flow.
///
/// The RTL8773G Watch entry keeps its own hand-off page; this page only feeds
/// the same [RealtekOtaPage] with a scanned 8762D device and the 8762D target.
class Rtl8762dOtaScanPage extends ConsumerWidget {
  const Rtl8762dOtaScanPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return ScanPage(
      defaultDeviceFilter: '',
      appTitle: 'RTL8762D OTA',
      showBackButton: true,
      defaultOnlyNamed: false,
      onDeviceSelected: (device) {
        Navigator.of(context).pushReplacement(
          MaterialPageRoute<void>(
            builder: (_) => RealtekOtaPage(
              device: device,
              target: OtaTarget.rtl8762d,
            ),
          ),
        );
      },
    );
  }
}

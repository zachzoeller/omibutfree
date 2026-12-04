import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:omi_local/services/ble_service.dart';
import 'package:omi_local/services/ring_protocol.dart';

/// flutter_blue_plus prints standard UUIDs in short form ("180a"), so every
/// comparison must use Guid.str128. This is what hid the firmware version.
void main() {
  test('standard and custom UUIDs match our long-form constants via str128', () {
    expect(Guid('180A').str128, deviceInformationServiceUuid);
    expect(Guid('2A26').str128, firmwareRevisionCharacteristicUuid);
    expect(Guid('180F').str128, batteryServiceUuid);
    expect(Guid('2A19').str128, batteryLevelCharacteristicUuid);
    expect(Guid('30295780-4301-EABD-2904-2849ADFEAE43').str128, RingProtocol.storageServiceUuid);
    expect(Guid('19B10031-E8F2-537E-4F6C-D104768A1214').str128, RingProtocol.timeSyncWriteCharUuid);
    // The bug: toString() of a standard UUID is the short form.
    expect(Guid('180A').toString(), isNot(deviceInformationServiceUuid));
  });
}

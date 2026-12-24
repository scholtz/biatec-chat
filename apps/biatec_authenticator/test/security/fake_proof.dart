import 'package:biatec_authenticator/security/device_proof.dart';

/// The proof of tests whose server does not check it.
class FakeDeviceProof implements DeviceProofSigner {
  const FakeDeviceProof();
  @override
  Future<Map<String, String>> headers(
          String method, Uri url, String deviceToken) async =>
      {deviceProofHeader: 'test-proof'};
}

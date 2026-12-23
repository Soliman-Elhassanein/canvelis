import '../src/rust/api.dart' as core;

const appVersion = String.fromEnvironment('CANVELIS_VERSION');

bool get isDevelopmentBuild => appVersion.isEmpty;

const _testBuild = String.fromEnvironment('CANVELIS_UPDATE_TEST') == '1';
const failUpdateTestStart =
    _testBuild && String.fromEnvironment('CANVELIS_UPDATE_TEST_FAIL_START') == '1';
const _testUrl = String.fromEnvironment('CANVELIS_UPDATE_URL');
const _testPublicKey = String.fromEnvironment('CANVELIS_UPDATE_PUBKEY');

const isTestUpdateSource = _testBuild && _testUrl != '';

Uri get releaseListUrl => isTestUpdateSource
    ? Uri.parse(_testUrl)
    : Uri.parse('https://github.com/Soliman-Elhassanein/canvelis/releases/latest/download/latest.json');

Uri get releaseSignatureUrl => releaseListUrl.replace(path: '${releaseListUrl.path}.minisig');

String? get testDownloadBase => isTestUpdateSource ? releaseListUrl.resolve('.').toString() : null;

bool verifyReleaseSignature(List<int> data, String signature) => _testBuild && _testPublicKey != ''
    ? core.updateVerifySignatureWithKey(publicKey: _testPublicKey, data: data, signature: signature)
    : core.updateVerifySignature(data: data, signature: signature);

import '../src/rust/api.dart' as core;

/// The version this build was released as; empty for a development build.
const appVersion = String.fromEnvironment('CANVELIS_VERSION');

bool get isDevelopmentBuild => appVersion.isEmpty;

const _testBuild = String.fromEnvironment('CANVELIS_UPDATE_TEST') == '1';
const failUpdateTestStart =
    _testBuild && String.fromEnvironment('CANVELIS_UPDATE_TEST_FAIL_START') == '1';
const _testUrl = String.fromEnvironment('CANVELIS_UPDATE_URL');
const _testPublicKey = String.fromEnvironment('CANVELIS_UPDATE_PUBKEY');

/// True in a build made for update tests; Settings then says "Test update source".
const isTestUpdateSource = _testBuild && _testUrl != '';

/// Where the newest release list lives. GitHub's "latest" link only ever points at a published,
/// non-draft release.
Uri get releaseListUrl => isTestUpdateSource
    ? Uri.parse(_testUrl)
    : Uri.parse('https://github.com/Soliman-Elhassanein/canvelis/releases/latest/download/latest.json');

Uri get releaseSignatureUrl => releaseListUrl.replace(path: '${releaseListUrl.path}.minisig');

/// In a test build, downloads may come from the test source's folder instead of GitHub.
String? get testDownloadBase => isTestUpdateSource ? releaseListUrl.resolve('.').toString() : null;

/// True when [signature] signs exactly [data] with the release key (or, in a test build, the test key).
bool verifyReleaseSignature(List<int> data, String signature) => _testBuild && _testPublicKey != ''
    ? core.updateVerifySignatureWithKey(publicKey: _testPublicKey, data: data, signature: signature)
    : core.updateVerifySignature(data: data, signature: signature);

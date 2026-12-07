import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createHash } from 'node:crypto';

// Chrome's extension ID: the first 16 bytes of the SHA-256 of the manifest
// key's DER bytes, written in hex with the digits 0-f mapped to a-p.
const extensionIdFromKey = (key) =>
  createHash('sha256')
    .update(Buffer.from(key, 'base64'))
    .digest('hex')
    .slice(0, 32)
    .replace(/./g, (digit) => String.fromCharCode(97 + parseInt(digit, 16)));

const launcher = readFileSync('Mando Chrome.app/Contents/Resources/launcher.sh', 'utf8');
const key = launcher.match(/readonly EXPECTED_MANIFEST_KEY="([^"]+)"/)[1];
const id = extensionIdFromKey(key);

test('the launcher names the extension ID its pinned key produces', () => {
  assert.equal(launcher.match(/readonly EXPECTED_EXTENSION_ID="([^"]+)"/)[1], id);
});

test('the native host and its registration allow exactly that extension', () => {
  const origin = 'chrome-extension://' + id + '/';
  for (const file of [
    'Mando Chrome.app/Contents/Resources/native-host.js',
    'scripts/install-native-host.js',
  ]) {
    const origins = readFileSync(file, 'utf8').match(/chrome-extension:\/\/[a-p]{32}\//g);
    assert.deepEqual(origins, [origin], file);
  }
});

test('the staging folder is named after the extension ID everywhere it is written down', () => {
  const folder = 'Mando/StagingExtension-' + id.slice(0, 8);
  assert.ok(
    launcher.includes(
      'readonly EXTENSION_DIR="$HOME/Mando/StagingExtension-${EXPECTED_EXTENSION_ID:0:8}"',
    ),
  );
  for (const file of [
    'install-mando-chrome.sh',
    'uninstall-mando-chrome.sh',
    'README.md',
    'docs/TROUBLESHOOTING.md',
    'docs/DEVELOPMENT.md',
  ]) {
    assert.ok(readFileSync(file, 'utf8').includes(folder), file + ' names ' + folder);
  }
});

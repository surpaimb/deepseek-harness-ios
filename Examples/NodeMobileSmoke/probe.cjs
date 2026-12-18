const fs = require('node:fs');
const report = process.argv[2];
const result = {passed: false, node: process.versions.node, openssl: process.versions.openssl};
(async function run() {
  const crypto = require('node:crypto');
  const tls = require('node:tls');
  const expected = 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad';
  result.sha256 = crypto.createHash('sha256').update('abc').digest('hex') === expected;
  result.webCrypto = Buffer.from(await crypto.webcrypto.subtle.digest('SHA-256', Buffer.from('abc'))).toString('hex') === expected;
  result.randomBytes = crypto.randomBytes(32).length === 32;
  result.tlsContext = !!tls.createSecureContext({minVersion: 'TLSv1.2', maxVersion: 'TLSv1.3'}).context;
  const {DatabaseSync} = require('node:sqlite');
  const db = new DatabaseSync(':memory:');
  result.sqlite = db.prepare('SELECT 1 as value').get().value === 1;
  db.close();
  result.passed = result.node === '24.23.0' && result.sha256 && result.webCrypto && result.randomBytes && result.tlsContext && result.sqlite;
})().catch(e => {result.errorCode = e.code ?? e.name;}).finally(() => {
  fs.writeFileSync(report + '.tmp', JSON.stringify(result, null, 2)+'\n');
  fs.renameSync(report + '.tmp', report);
});

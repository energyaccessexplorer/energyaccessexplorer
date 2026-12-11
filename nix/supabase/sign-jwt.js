const fs = require('fs');
const crypto = require('crypto');
const jwk = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'));
const role = process.argv[3];
const kid = process.argv[4] || 'eae-dev';
const key = crypto.createPrivateKey({ key: jwk, format: 'jwk' });
const b64u = (b) => Buffer.from(b).toString('base64url');
const now = Math.floor(Date.now() / 1000);
const input = b64u(JSON.stringify({ alg: 'RS256', kid, typ: 'JWT' })) + '.' +
  b64u(JSON.stringify({ role, iss: 'supabase-local', iat: now, exp: now + 10 * 365 * 86400 }));
process.stdout.write(input + '.' + b64u(crypto.sign('RSA-SHA256', Buffer.from(input), key)));

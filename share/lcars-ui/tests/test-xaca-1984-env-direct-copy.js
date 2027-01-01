#!/usr/bin/env node
//
//  test-xaca-1984-env-direct-copy.js
//  DoubleNode Dev-Team Infrastructure (AITeamForge)
//
// XACA-1984: credential copy in lcars-ui/js/lcars-team-account.js must not
// say "no restart needed" when the server resolved through env-direct (its
// frozen startup environment). Extracts the credential-copy block from the
// REAL source, so the test cannot drift from the shipped code.
// Run: node lcars-ui/tests/test-xaca-1984-env-direct-copy.js

const fs = require('fs');
const path = require('path');
const assert = require('assert');
const vm = require('vm');

const src = fs.readFileSync(path.join(__dirname, '..', 'js', 'lcars-team-account.js'), 'utf8');
const start = src.indexOf('    function _credentialModeLabel(mode)');
const end = src.indexOf('    /** Fill the modal input fields', start);
assert(start > 0 && end > start, 'credential copy block not found in lcars-team-account.js');
const block = src.slice(start, end);

const ctx = {};
vm.createContext(ctx);
vm.runInContext(block + '\nthis.api = { _credentialUnresolvedLabel, _credentialAssignLabel, _missingCredentialTooltip };', ctx);
const { _credentialUnresolvedLabel, _credentialAssignLabel, _missingCredentialTooltip } = ctx.api;

let passed = 0;
let failed = 0;
function test(name, fn) {
    try { fn(); passed++; console.log('ok - ' + name); }
    catch (e) { failed++; console.log('FAIL: ' + name + ' :: ' + e.message); }
}

const VAR = 'CLAUDE_ACCT_X1984_TOKEN';
const declared = extra => Object.assign({ config_source: 'ai', env_var_name: VAR, credential_fault: null }, extra);

console.log('XACA-1984 env-direct credential copy');

test('env-direct unresolved toast: no "no restart needed", names restart + upgrade + var', () => {
    const msg = _credentialUnresolvedLabel({ has_credentials: false, credential_resolver: 'env-direct', env_var_name: VAR });
    assert(!/no restart needed/i.test(msg), msg);
    assert(!/Re-checked/.test(msg), msg);
    assert(/restart LCARS/.test(msg), msg);
    assert(/upgrade AITeamForge/.test(msg), msg);
    assert(msg.includes(VAR), msg);
});

test('env-direct assign toast reads the var name from `mirrored`', () => {
    const msg = _credentialAssignLabel({ has_credentials: false, credential_resolver: 'env-direct', mirrored: { env_var_name: VAR } });
    assert(msg.includes(VAR), msg);
    assert(!/no restart needed/i.test(msg), msg);
});

test('env-direct toast with a fault: fault copy, no restart hint (XACA-1984-012)', () => {
    const msg = _credentialUnresolvedLabel({ credential_resolver: 'env-direct', credential_fault: 'team-paths.json unreadable: x', env_var_name: VAR });
    assert(msg.includes('team-paths.json unreadable'), msg);
    assert(!/restart LCARS/.test(msg), msg);
});

test('chain unresolved toast still says re-checked / no restart needed', () => {
    const msg = _credentialUnresolvedLabel({ credential_resolver: 'chain', env_var_name: VAR });
    assert(/no restart needed/.test(msg), msg);
    assert(!/restart LCARS/.test(msg), msg);
});

test('older server without credential_resolver keeps the chain copy', () => {
    const msg = _credentialUnresolvedLabel({ credential_fault: null });
    assert(/no restart needed/.test(msg), msg);
});

test('env-direct missing tooltip: restart advice, no "no restart needed"', () => {
    const msg = _missingCredentialTooltip(declared({ credential_resolver: 'env-direct' }));
    assert(!/no restart needed/i.test(msg), msg);
    assert(!/Re-checked/.test(msg), msg);
    assert(/restart LCARS/.test(msg), msg);
    assert(msg.includes(VAR), msg);
});

test('env-direct tooltip with a fault: fault copy, no restart hint (XACA-1984-012)', () => {
    const msg = _missingCredentialTooltip(declared({ credential_resolver: 'env-direct', credential_fault: 'invalid team identity' }));
    assert(msg.includes('invalid team identity'), msg);
    assert(!/restart LCARS/.test(msg), msg);
    assert(!msg.includes('()'), msg);
});

test('chain missing tooltip with fault unchanged', () => {
    const msg = _missingCredentialTooltip(declared({ credential_resolver: 'chain', credential_fault: 'boom' }));
    assert(/no restart needed once fixed/.test(msg), msg);
});

test('undeclared team stays quiet even on env-direct', () => {
    const msg = _missingCredentialTooltip({ config_source: 'legacy', env_var_name: '', credential_resolver: 'env-direct' });
    assert.strictEqual(msg, 'No team account assigned — this team uses the CLI’s default login.');
});

console.log(passed + ' passed, ' + failed + ' failed');
process.exit(failed ? 1 : 0);

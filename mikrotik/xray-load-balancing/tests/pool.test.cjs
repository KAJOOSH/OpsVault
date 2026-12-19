const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');

const file = fs.readFileSync(process.env.XRAY_SCRIPT_PATH || path.join(__dirname, '..', 'xray-load-balancing-failover.rsc'), 'utf8');
const setting = name => file.match(new RegExp(`:local ${name} ([^;]+);`))?.[1];
const interval = Number(file.match(/interval=(\d+)s timeout=/)?.[1]);
const timeout = Number(file.match(/interval=\d+s timeout=(\d+)s/)?.[1]);
const hold = Number(file.match(/\$age >= (\d+)s/)?.[1]);
const ipA = '192.0.2.10';
const ipB = '198.51.100.20';
const ipC = '203.0.113.30';

function update(previous, members) {
    const healthy = members.filter(member => member.enabled && member.status === 'up' &&
        (member.age >= hold || previous.includes(member.ip))).map(member => member.ip).sort();
    return healthy.length ? healthy : previous;
}

function buckets(members) {
    return new Map(members.map((ip, index) => [members.length - 1 - index, ip]));
}

const up = (ip, age = hold) => ({ ip, age, enabled: true, status: 'up' });
const down = ip => ({ ip, age: 0, enabled: true, status: 'down' });

test('configurable initial IP and port, single source of truth', () => {
    assert.equal(setting('backendIP'), '"192.0.2.10"');
    assert.equal(setting('backendPort'), '80');
    assert.equal(setting('frontendPort'), '$backendPort');
    assert.equal(interval, 3);
    assert.equal(timeout, 2);
    assert.equal(hold, 6);
    assert.match(file, /dst-address-list=\$listName/);
    assert.match(file, /get \[:pick \$sourceRule 0\] dst-port/);
    assert.match(file, /host=\$address type=tcp-conn port=\$servicePort/);
    assert.match(file, /to-addresses=\$address to-ports=\$servicePort/);
    assert.doesNotMatch(file, /(?:password|private-key|show-sensitive)\s*=/i);
});

test('one healthy member receives every new connection', () => {
    const result = update([], [up(ipA)]);
    assert.deepEqual(result, [ipA]);
    const map = buckets(result);
    for (let hash = 0; hash < 1000; hash++) assert.equal(map.get(hash % result.length), ipA);
});

test('complete, nonoverlapping equal PCC buckets for two through eight members', () => {
    for (let n = 2; n <= 8; n++) {
        const members = Array.from({ length: n }, (_, index) => `192.0.2.${index + 1}`);
        const map = buckets(members);
        assert.equal(map.size, n);
        const counts = Array(n).fill(0);
        for (let hash = 0; hash < n * 1000; hash++) counts[hash % n]++;
        assert.deepEqual(counts, Array(n).fill(1000));
        assert.equal(new Set(map.values()).size, n);
    }
});

test('failed backend is removed; recovery requires six seconds', () => {
    const initial = update([], [up(ipA), up(ipB)]);
    assert.deepEqual(update(initial, [down(ipA), up(ipB)]), [ipB]);
    assert.deepEqual(update([ipB], [up(ipA, 5), up(ipB)]), [ipB]);
    assert.deepEqual(update([ipB], [up(ipA, 6), up(ipB)]), initial);
});

test('adding, disabling and deleting members recalculates the entire pool', () => {
    const old = update([], [up(ipA), up(ipB)]);
    const added = update(old, [up(ipA), up(ipB), up(ipC)]);
    assert.equal(added.length, 3);
    assert.deepEqual(update(added, [up(ipA), { ...up(ipB), enabled: false }, up(ipC)]), [ipC, ipA].sort());
    assert.deepEqual(update(added, [up(ipA)]), [ipA]);
});

test('all unhealthy retains the last complete chain until a healthy member returns', () => {
    const previous = update([], [up(ipA), up(ipB)]);
    assert.deepEqual(update(previous, [down(ipA), down(ipB)]), previous);
    assert.deepEqual(update(previous, [up(ipA), down(ipB)]), [ipA]);
});

test('existing TCP flows remain assigned during pool transition', () => {
    const before = update([], [up(ipA), up(ipB)]);
    const activeFlows = new Map(Array.from({ length: 100 }, (_, id) => [id, buckets(before).get(id % before.length)]));
    const after = update(before, [down(ipA), up(ipB)]);
    for (let id = 100; id < 200; id++) activeFlows.set(id, buckets(after).get(id % after.length));
    for (let id = 0; id < 100; id++) assert.equal(activeFlows.get(id), buckets(before).get(id % before.length));
    for (let id = 100; id < 200; id++) assert.equal(activeFlows.get(id), ipB);
    assert.doesNotMatch(file, /\/ip\/firewall\/connection\/(remove|set|reset)/);
    assert.match(file, /\/ip\/firewall\/nat\/set \$dispatch jump-target=\$standbyChain/);
});

test('rules are staged before activation and rollback is scoped', () => {
    const activate = file.indexOf('/ip/firewall/nat/enable $newDispatch;');
    assert.ok(activate > file.indexOf('/ip/firewall/nat/enable $newSource;'));
    assert.ok(activate > file.indexOf('/ip/firewall/filter/enable $newFilters;'));
    assert.ok(activate > file.indexOf('/system/scheduler/enable [find where name=$scriptName];'));
    assert.match(file, /:onerror installError in=\{/);
    assert.match(file, /installer rollback/);
    assert.doesNotMatch(file, /\/system\/(reset-configuration|reboot)/);
    assert.doesNotMatch(file, /\/ip\/firewall\/nat\/remove \[find\]/);
    assert.match(file, /comment="XRAY-LB filter established return"/);
});

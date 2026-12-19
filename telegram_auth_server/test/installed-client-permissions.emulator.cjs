const {test, before, after} = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const {initializeTestEnvironment, assertFails, assertSucceeds} = require('@firebase/rules-unit-testing');
const {arrayUnion, doc, getDoc, runTransaction, serverTimestamp, setDoc, setLogLevel, updateDoc} = require('firebase/firestore');

if (process.env.FIRESTORE_EMULATOR_HOST !== '127.0.0.1:18080') throw Error('Local emulator required');
setLogLevel('silent');
let env;
const client = uid => env.authenticatedContext(uid).firestore();
const seed = (key, data) => env.withSecurityRulesDisabled(c => setDoc(doc(c.firestore(), key), data));
before(async () => {
  env = await initializeTestEnvironment({
    projectId: 'demo-ccs-installed',
    firestore: {host: '127.0.0.1', port: 18080,
      rules: fs.readFileSync(path.resolve(__dirname, '../../firestore.rules'), 'utf8')},
  });
  await env.clearFirestore();
  for (const uid of ['owner', 'member', 'helper', 'other', 'admin', 'mod', 'foreign', 'banned']) {
    const role = uid === 'admin' ? 'admin' : ['mod', 'foreign', 'banned'].includes(uid) ? 'moderator' : 'user';
    await seed('users/' + uid, {uid, role, username: uid, country: 'Latvia', banned: uid === 'banned',
      moderatorCountryCodes: role !== 'moderator' ? [] : uid === 'foreign' ? ['EE'] : ['LV', 'RU', 'US']});
  }
});
after(async () => env?.cleanup());

// 1.1.0 and 1.1.1 both read the group in a transaction and rewrite the parallel arrays.
const group = {isGroup: true, isPrivate: true, countryCode: 'LV', ownerUid: 'owner',
  memberIds: ['owner', 'member', 'helper'], moderatorIds: ['helper'],
  memberUsernames: ['Owner', 'Member', 'Helper'], memberPhotoUrls: ['', '', ''],
  hiddenForUserIds: ['previous']};
function leave(uid, id, overrides = {}) {
  const db = client(uid);
  const ref = doc(db, 'chats/' + id);
  return runTransaction(db, async tx => {
    const data = (await tx.get(ref)).data();
    const remaining = data.memberIds.filter(user => user !== uid);
    tx.update(ref, {
      memberIds: remaining, memberUsernames: data.memberUsernames.filter((_, i) => data.memberIds[i] !== uid),
      memberPhotoUrls: [], moderatorIds: (data.moderatorIds || []).filter(user => user !== uid),
      ownerUid: uid === 'owner' ? 'helper' : 'owner',
      hiddenForUserIds: arrayUnion(uid), updatedAt: serverTimestamp(), ...overrides,
    });
  });
}
test('ordinary members, group moderators and owners can leave and lose private access', async () => {
  for (const uid of group.memberIds) {
    await seed('chats/' + uid, group);
    await assertSucceeds(leave(uid, uid));
    const reader = client(uid === 'owner' ? 'helper' : 'owner');
    const data = (await getDoc(doc(reader, 'chats/' + uid))).data();
    assert.deepEqual(data.memberIds, group.memberIds.filter(id => id !== uid));
    assert.deepEqual(data.hiddenForUserIds, ['previous', uid]);
    assert.equal(data.ownerUid, uid === 'owner' ? 'helper' : 'owner');
    await assertFails(getDoc(doc(client(uid), 'chats/' + uid)));
  }
});
test('legacy groups use the first member for a blank owner and accept missing optional arrays', async () => {
  const {moderatorIds, hiddenForUserIds, ...legacy} = group;
  await seed('chats/legacy', {...legacy, ownerUid: ''});
  await assertSucceeds(leave('member', 'legacy'));
});
test('leaving cannot evict other members, promote someone, change owner or write unrelated fields', async () => {
  await seed('chats/guard', group);
  for (const patch of [{memberIds: ['owner']}, {memberIds: ['owner', 'helper', 'other']},
    {ownerUid: 'helper'}, {moderatorIds: ['owner']}, {hiddenForUserIds: ['member']}, {name: 'renamed'}]) {
    await assertFails(leave('member', 'guard', patch));
  }
  await assertFails(leave('other', 'guard'));
  await seed('chats/last', {...group, memberIds: ['owner'], moderatorIds: []});
  await assertFails(leave('owner', 'last'));
});

function verify(uid, target, verified, patch = {}) {
  return setDoc(doc(client(uid), 'users/' + target), {
    verified, verifiedUpdatedByUid: uid, verifiedUpdatedBy: uid,
    verifiedUpdatedAt: serverTimestamp(), updatedAt: serverTimestamp(), ...patch,
  }, {merge: true});
}
test('regional verification and revocation work on current and legacy profiles', async () => {
  for (const country of ['Latvia', 'Латвия', 'Latvija', 'LV', 'Россия', 'United States']) {
    await seed('users/legacy', {country, email: 'legacy@example.invalid', fcmTokens: ['synthetic']});
    await assertSucceeds(verify('mod', 'legacy', true));
    await assertSucceeds(verify('mod', 'legacy', false));
  }
  await assertSucceeds(verify('mod', 'member', true));
  assert.equal((await getDoc(doc(client('member'), 'users/member'))).data().verified, true);
  await assertSucceeds(verify('mod', 'member', false));
});
test('verification requires assigned staff, a regular target, and genuine audit fields', async () => {
  for (const uid of ['foreign', 'banned', 'other', 'member']) await assertFails(verify(uid, 'member', true));
  for (const uid of ['mod', 'admin', 'foreign']) await assertFails(verify('mod', uid, true));
  for (const patch of [{verifiedUpdatedByUid: 'other'}, {verifiedUpdatedAt: new Date(0)},
    {uid: 'other'}, {role: 'admin'}, {deleted: true}, {country: 'Estonia'}, {email: 'forged'}]) {
    await assertFails(verify('mod', 'member', true, patch));
  }
  await seed('users/unknown', {uid: 'unknown', country: ''});
  await assertFails(verify('mod', 'unknown', true));
});

const service = {ownerUid: 'owner', addedByUid: 'other', countryCode: 'LV',
  categories: ['Service'], status: 'approved', reviewSessionId: 'finished-review'};
function save(uid, id, patch = {}) {
  return updateDoc(doc(client(uid), 'spots/' + id), {
    contactPhone: '123', contactInstagram: '', contactEmail: '',
    openingHours: {'6': {isOpen: true, opensAt: '08:00', closesAt: '19:30'}},
    businessEditedByUid: uid, businessEditedBy: uid, businessEditedAt: serverTimestamp(),
    updatedAt: serverTimestamp(), ...patch,
  });
}
test('assigned owner and authorized staff can save hours after a review ends', async () => {
  await seed('spots/service', service);
  await assertSucceeds(save('owner', 'service'));
  await assertSucceeds(save('mod', 'service'));
  await seed('spot_review_locks/service', {reviewerUid: 'other', expiresAt: new Date(0)});
  await assertSucceeds(save('admin', 'service'));
  const {status, ...legacy} = service;
  await seed('spots/legacy', legacy);
  await assertSucceeds(save('mod', 'legacy'));
});
test('service writes preserve ownership, regional restrictions and active locks', async () => {
  await seed('spots/guard', service);
  for (const uid of ['foreign', 'banned', 'member', 'other']) await assertFails(save(uid, 'guard'));
  for (const patch of [{ownerUid: 'member'}, {status: 'pending'}, {businessEditedByUid: 'member'},
    {reviewSessionId: ''}, {countryCode: 'EE'}]) await assertFails(save('owner', 'guard', patch));
  const lock = {reviewerUid: 'other', sessionId: 'active', expiresAt: new Date(Date.now() + 600000)};
  await seed('spot_review_locks/guard', lock);
  for (const uid of ['owner', 'mod', 'admin']) await assertFails(save(uid, 'guard'));
  await seed('spots/country', service);
  await seed('country_review_locks/LV', lock);
  await assertFails(save('mod', 'country'));
});

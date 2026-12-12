import { DynamoDBClient } from '@aws-sdk/client-dynamodb';
import {
  DynamoDBDocumentClient, GetCommand, PutCommand, UpdateCommand,
  DeleteCommand, QueryCommand, TransactWriteCommand,
} from '@aws-sdk/lib-dynamodb';
import { randomInt, randomUUID } from 'crypto';

const ddb = DynamoDBDocumentClient.from(new DynamoDBClient({}));
const FAMILIES = process.env.FAMILIES_TABLE;
const MEMBERS = process.env.MEMBERS_TABLE;
const CONTACTS = process.env.CONTACTS_TABLE;
const BANS = process.env.BANS_TABLE;
const DEVICES = process.env.DEVICES_TABLE;

const ALPHABET = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'; // no 0/O/1/I
const E164 = /^\+[1-9]\d{7,14}$/;
const MAX_CONTACTS = 10;

const makeCode = () =>
  Array.from({ length: 8 }, () => ALPHABET[randomInt(ALPHABET.length)]).join('');
const norm = (c) => String(c).trim().toUpperCase();
const now = () => new Date().toISOString();
const isAdmin = (m) => m.role === 'CREATOR' || m.role === 'ADMIN';

async function getMember(groupCode, userID) {
  const { Item } = await ddb.send(
    new GetCommand({ TableName: MEMBERS, Key: { groupCode, userID } })
  );
  return Item;
}

async function requireMember(groupCode, userID) {
  const m = await getMember(groupCode, userID);
  if (!m) throw new Error('Not a member of this family');
  return m;
}

async function deleteContactsOf(groupCode, ownerID) {
  const { Items = [] } = await ddb.send(new QueryCommand({
    TableName: CONTACTS,
    KeyConditionExpression: 'groupCode = :g',
    FilterExpression: 'ownerID = :o',
    ExpressionAttributeValues: { ':g': groupCode, ':o': ownerID },
  }));
  await Promise.all(Items.map((c) =>
    ddb.send(new DeleteCommand({
      TableName: CONTACTS,
      Key: { groupCode, contactID: c.contactID },
    }))
  ));
}

async function deleteDevicesOf(groupCode, ownerID) {
  const { Items = [] } = await ddb.send(new QueryCommand({
    TableName: DEVICES,
    KeyConditionExpression: 'groupCode = :g',
    FilterExpression: 'ownerID = :o',
    ExpressionAttributeValues: { ':g': groupCode, ':o': ownerID },
  }));
  await Promise.all(Items.map((d) =>
    ddb.send(new DeleteCommand({
      TableName: DEVICES,
      Key: { groupCode, deviceID: d.deviceID },
    }))
  ));
}

// ---------- Family ----------

async function createFamily({ displayName }, userID) {
  for (let attempt = 0; attempt < 5; attempt++) {
    const groupCode = makeCode();
    const createdAt = now();
    try {
      await ddb.send(new TransactWriteCommand({
        TransactItems: [
          { Put: {
              TableName: FAMILIES,
              Item: { groupCode, creatorID: userID, createdAt },
              ConditionExpression: 'attribute_not_exists(groupCode)',
          } },
          { Put: {
              TableName: MEMBERS,
              Item: { groupCode, userID, displayName: displayName.trim(), role: 'CREATOR', joinedAt: createdAt },
          } },
        ],
      }));
      return { groupCode, createdAt };
    } catch (e) {
      if (e.name !== 'TransactionCanceledException') throw e; // code collision: try a new one
    }
  }
  throw new Error('Could not generate a unique code, please try again');
}

async function joinFamily({ groupCode, displayName }, userID) {
  const code = norm(groupCode);
  const { Item: family } = await ddb.send(
    new GetCommand({ TableName: FAMILIES, Key: { groupCode: code } })
  );
  if (!family) throw new Error('Invalid family code');

  const { Item: ban } = await ddb.send(
    new GetCommand({ TableName: BANS, Key: { groupCode: code, userID } })
  );
  if (ban) throw new Error('You cannot join this family');

  try {
    await ddb.send(new PutCommand({
      TableName: MEMBERS,
      Item: { groupCode: code, userID, displayName: displayName.trim(), role: 'MEMBER', joinedAt: now() },
      ConditionExpression: 'attribute_not_exists(userID)',
    }));
  } catch (e) {
    if (e.name !== 'ConditionalCheckFailedException') throw e; // already a member: fine
  }
  return { groupCode: code, createdAt: family.createdAt };
}

async function leaveFamily({ groupCode }, userID) {
  const code = norm(groupCode);
  const me = await requireMember(code, userID);
  if (me.role === 'CREATOR') throw new Error('The creator cannot leave the family');
  await ddb.send(new DeleteCommand({ TableName: MEMBERS, Key: { groupCode: code, userID } }));
  await deleteContactsOf(code, userID);
  await deleteDevicesOf(code, userID);
  return { success: true };
}

async function removeMember({ groupCode, userID: targetID }, userID) {
  const code = norm(groupCode);
  const caller = await requireMember(code, userID);
  if (!isAdmin(caller)) throw new Error('Admins only');
  if (targetID === userID) throw new Error('Use leaveFamily to leave');

  const target = await getMember(code, targetID);
  if (!target) throw new Error('Member not found');
  if (target.role === 'CREATOR') throw new Error('The main admin cannot be removed');
  if (caller.role === 'ADMIN' && target.role !== 'MEMBER') {
    throw new Error('Only the main admin can remove other admins');
  }

  await ddb.send(new DeleteCommand({ TableName: MEMBERS, Key: { groupCode: code, userID: targetID } }));
  await deleteContactsOf(code, targetID);
  await deleteDevicesOf(code, targetID);
  await ddb.send(new PutCommand({
    TableName: BANS,
    Item: {
      groupCode: code,
      userID: targetID,
      displayName: target.displayName,
      bannedBy: userID,
      bannedAt: now(),
    },
  }));
  return { success: true };
}

async function setMemberRole({ groupCode, userID: targetID, role }, userID) {
  const code = norm(groupCode);
  const caller = await requireMember(code, userID);
  if (caller.role !== 'CREATOR') throw new Error('Only the main admin can change roles');
  if (!['ADMIN', 'MEMBER'].includes(role)) throw new Error('Invalid role');

  const target = await getMember(code, targetID);
  if (!target) throw new Error('Member not found');
  if (target.role === 'CREATOR') throw new Error("The main admin's role cannot change");

  const { Attributes } = await ddb.send(new UpdateCommand({
    TableName: MEMBERS,
    Key: { groupCode: code, userID: targetID },
    UpdateExpression: 'SET #r = :r',
    ExpressionAttributeNames: { '#r': 'role' },
    ExpressionAttributeValues: { ':r': role },
    ReturnValues: 'ALL_NEW',
  }));
  return Attributes;
}

async function myFamilies(_args, userID) {
  const { Items = [] } = await ddb.send(new QueryCommand({
    TableName: MEMBERS,
    IndexName: 'byUser',
    KeyConditionExpression: 'userID = :u',
    ExpressionAttributeValues: { ':u': userID },
  }));
  return Items;
}

async function familyMembers({ groupCode }, userID) {
  const code = norm(groupCode);
  await requireMember(code, userID);
  const { Items = [] } = await ddb.send(new QueryCommand({
    TableName: MEMBERS,
    KeyConditionExpression: 'groupCode = :g',
    ExpressionAttributeValues: { ':g': code },
  }));
  return Items;
}

async function blockedMembers({ groupCode }, userID) {
  const code = norm(groupCode);
  const me = await requireMember(code, userID);
  if (!isAdmin(me)) throw new Error('Admins only');
  const { Items = [] } = await ddb.send(new QueryCommand({
    TableName: BANS,
    KeyConditionExpression: 'groupCode = :g',
    ExpressionAttributeValues: { ':g': code },
  }));
  return Items.map((b) => ({
    groupCode: code, userID: b.userID, displayName: b.displayName, bannedAt: b.bannedAt,
  }));
}

async function unblockMember({ groupCode, userID: targetID }, userID) {
  const code = norm(groupCode);
  const me = await requireMember(code, userID);
  if (!isAdmin(me)) throw new Error('Admins only');
  await ddb.send(new DeleteCommand({ TableName: BANS, Key: { groupCode: code, userID: targetID } }));
  return { success: true };
}

// ---------- Contacts ----------

async function addContact({ groupCode, name, phoneNumber }, userID) {
  const code = norm(groupCode);
  await requireMember(code, userID);
  if (!E164.test(phoneNumber)) throw new Error('Phone must be in +1XXXXXXXXXX format');

  const { Count = 0 } = await ddb.send(new QueryCommand({
    TableName: CONTACTS,
    KeyConditionExpression: 'groupCode = :g',
    ExpressionAttributeValues: { ':g': code },
    Select: 'COUNT',
  }));
  if (Count >= MAX_CONTACTS) throw new Error('Contact limit reached for this family');

  const item = {
    groupCode: code,
    contactID: randomUUID(),
    ownerID: userID,
    name: name.trim().slice(0, 60),
    phoneNumber,
  };
  await ddb.send(new PutCommand({ TableName: CONTACTS, Item: item }));
  return item;
}

async function getContactForEdit(code, contactID, userID) {
  const me = await requireMember(code, userID);
  const { Item } = await ddb.send(
    new GetCommand({ TableName: CONTACTS, Key: { groupCode: code, contactID } })
  );
  if (!Item) throw new Error('Contact not found');
  if (Item.ownerID !== userID && !isAdmin(me)) throw new Error('Not allowed');
  return Item;
}

async function updateContact({ groupCode, contactID, name, phoneNumber }, userID) {
  const code = norm(groupCode);
  await getContactForEdit(code, contactID, userID);
  if (!E164.test(phoneNumber)) throw new Error('Phone must be in +1XXXXXXXXXX format');

  const { Attributes } = await ddb.send(new UpdateCommand({
    TableName: CONTACTS,
    Key: { groupCode: code, contactID },
    UpdateExpression: 'SET #n = :n, phoneNumber = :p',
    ExpressionAttributeNames: { '#n': 'name' },
    ExpressionAttributeValues: { ':n': name.trim().slice(0, 60), ':p': phoneNumber },
    ReturnValues: 'ALL_NEW',
  }));
  return Attributes;
}

async function deleteContact({ groupCode, contactID }, userID) {
  const code = norm(groupCode);
  await getContactForEdit(code, contactID, userID);
  await ddb.send(new DeleteCommand({ TableName: CONTACTS, Key: { groupCode: code, contactID } }));
  return { success: true };
}

async function familyContacts({ groupCode }, userID) {
  const code = norm(groupCode);
  const me = await requireMember(code, userID);
  const { Items = [] } = await ddb.send(new QueryCommand({
    TableName: CONTACTS,
    KeyConditionExpression: 'groupCode = :g',
    ExpressionAttributeValues: { ':g': code },
  }));
  return isAdmin(me) ? Items : Items.filter((c) => c.ownerID === userID);
}

// ---------- Router ----------

const handlers = {
  createFamily, joinFamily, leaveFamily, removeMember, setMemberRole,
  unblockMember, blockedMembers, myFamilies, familyMembers,
  addContact, updateContact, deleteContact, familyContacts,
};

export const handler = async (event) => {
  const userID = event.identity?.sub;
  if (!userID) throw new Error('Not signed in');
  const fn = handlers[event.field];
  if (!fn) throw new Error(`Unknown field: ${event.field}`);
  return fn(event.arguments, userID);
};
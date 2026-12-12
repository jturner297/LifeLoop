import { DynamoDBClient } from '@aws-sdk/client-dynamodb';
import { DynamoDBDocumentClient, PutCommand, GetCommand, UpdateCommand } from '@aws-sdk/lib-dynamodb';
import { randomUUID } from 'crypto';

const ddb = DynamoDBDocumentClient.from(new DynamoDBClient({}), {
  marshallOptions: { removeUndefinedValues: true },
});

const CHECKINS = process.env.CHECKINS_TABLE;
const MEMBERS = process.env.MEMBERS_TABLE;
const DEVICES = process.env.DEVICES_TABLE;

const norm = (c) => String(c).trim().toUpperCase();

async function requireMember(groupCode, userID) {
  const { Item } = await ddb.send(
    new GetCommand({ TableName: MEMBERS, Key: { groupCode, userID } })
  );
  if (!Item) throw new Error('Not a member of this family');
  return Item;
}

// ---------- Send ping ----------

async function sendPing({ groupCode, targetDeviceID }, userID) {
  if (!groupCode) throw new Error('groupCode is required.');
  if (!targetDeviceID) throw new Error('targetDeviceID is required.');

  const code = norm(groupCode);
  const me = await requireMember(code, userID); // name comes from the family profile

  const { Item: device } = await ddb.send(new GetCommand({
    TableName: DEVICES,
    Key: { groupCode: code, deviceID: targetDeviceID },
  }));
  if (!device) throw new Error('Device not found in this family');
  if (!device.ownerID) throw new Error('That device is not linked to an account yet');
  if (device.ownerID === userID) throw new Error('You cannot ping your own device');

  const now = new Date();
  const checkIn = {
    checkInID: randomUUID(),
    groupCode: code,
    targetDeviceID,
    targetUserID: device.ownerID,
    initiatorID: userID,
    initiatorName: me.displayName,
    status: 'PENDING',
    createdAt: now.toISOString(),
    expiresAt: Math.floor(now.getTime() / 1000) + 7 * 86400, // TTL cleanup
  };

  await ddb.send(new PutCommand({
    TableName: CHECKINS,
    Item: checkIn,
    ConditionExpression: 'attribute_not_exists(checkInID)',
  }));
  return checkIn;
}

// ---------- Acknowledge ping ----------

async function acknowledgePing({ checkInID }, userID) {
  if (!checkInID) throw new Error('checkInID is required.');

  const { Item: checkIn } = await ddb.send(
    new GetCommand({ TableName: CHECKINS, Key: { checkInID } })
  );
  if (!checkIn) throw new Error('Check-in not found.');

  await requireMember(checkIn.groupCode, userID);
  if (checkIn.targetUserID !== userID) {
    throw new Error('Only the person who was pinged can respond');
  }

  try {
    const { Attributes } = await ddb.send(new UpdateCommand({
      TableName: CHECKINS,
      Key: { checkInID },
      UpdateExpression: 'SET #s = :safe, resolvedAt = :at',
      ConditionExpression: '#s = :pending',
      ExpressionAttributeNames: { '#s': 'status' },
      ExpressionAttributeValues: {
        ':safe': 'SAFE',
        ':pending': 'PENDING',
        ':at': new Date().toISOString(),
      },
      ReturnValues: 'ALL_NEW',
    }));
    return Attributes;
  } catch (e) {
    if (e.name === 'ConditionalCheckFailedException') {
      throw new Error(`Check-in is already ${checkIn.status}.`);
    }
    throw e;
  }
}

// ---------- Router ----------

const handlers = { sendPing, acknowledgePing };

export const handler = async (event) => {
  const userID = event.identity?.sub;
  if (!userID) throw new Error('Not signed in');
  const fn = handlers[event.field];
  if (!fn) throw new Error(`Unknown operation: ${event.field}`);
  return fn(event.arguments ?? {}, userID);
};
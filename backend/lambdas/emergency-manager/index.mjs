import { DynamoDBClient } from '@aws-sdk/client-dynamodb';
import { DynamoDBDocumentClient, GetCommand, PutCommand, UpdateCommand, QueryCommand } from '@aws-sdk/lib-dynamodb';
import { SFNClient, StartExecutionCommand } from '@aws-sdk/client-sfn';

const ddb = DynamoDBDocumentClient.from(new DynamoDBClient({}));
const sfn = new SFNClient({});
const ALERTS = process.env.ALERTS_TABLE;
const MEMBERS = process.env.MEMBERS_TABLE;
const GRACE_SECONDS = Number(process.env.GRACE_SECONDS ?? 30);

const KEEP_ALERTS = 10; // newest alerts per family that never expire
const TTL_DAYS = 7;    // every older alert expires this long after it was created

const isAdmin = (m) => m.role === 'CREATOR' || m.role === 'ADMIN';
const iso = (d) => d.toISOString().replace(/\.\d{3}Z$/, 'Z'); // Step Functions-friendly

async function requireMember(groupCode, userID) {
  const { Item } = await ddb.send(
    new GetCommand({ TableName: MEMBERS, Key: { groupCode, userID } })
  );
  if (!Item) throw new Error('Not a member of this family');
  return Item;
}

// Keeps the newest KEEP_ALERTS alerts forever (no expiresAt) and gives every
// older alert an expiresAt of createdAt + TTL_DAYS so DynamoDB TTL removes it.
async function pruneAlerts(groupCode) {
  const { Items = [] } = await ddb.send(new QueryCommand({
    TableName: ALERTS,
    IndexName: 'byGroup',
    KeyConditionExpression: 'groupCode = :g',
    ExpressionAttributeValues: { ':g': groupCode },
    ProjectionExpression: 'alertID, createdAt, expiresAt, #s',
    ExpressionAttributeNames: { '#s': 'status' },
    ScanIndexForward: false, // newest first
  }));

  const updates = Items.map((a, i) => {
    if (a.status === 'PENDING') return null; // never touch a live countdown

    if (i < KEEP_ALERTS) {
      // Newest ones: make sure TTL can never delete them
      if (a.expiresAt === undefined) return null;
      return ddb.send(new UpdateCommand({
        TableName: ALERTS,
        Key: { alertID: a.alertID },
        UpdateExpression: 'REMOVE expiresAt',
      }));
    }

    // Older ones: expire TTL_DAYS after creation
    const target = Math.floor(new Date(a.createdAt).getTime() / 1000) + TTL_DAYS * 86400;
    if (a.expiresAt === target) return null;
    return ddb.send(new UpdateCommand({
      TableName: ALERTS,
      Key: { alertID: a.alertID },
      UpdateExpression: 'SET expiresAt = :e',
      ExpressionAttributeValues: { ':e': target },
    }));
  }).filter(Boolean);

  await Promise.all(updates);
}

async function startEmergency({ input }, userID) {
  if (!/^[A-Za-z0-9-]{8,64}$/.test(input.alertID)) throw new Error('Invalid alertID');
  const groupCode = String(input.groupCode).trim().toUpperCase();
  await requireMember(groupCode, userID);

  const now = new Date();
  let alert = {
    alertID: input.alertID,
    groupCode,
    userID,
    deviceID: input.deviceID ?? null,
    displayName: input.displayName.slice(0, 60),
    latitude: input.latitude,
    longitude: input.longitude,
    reason: input.reason.slice(0, 200),
    status: 'PENDING',
    callAt: iso(new Date(now.getTime() + GRACE_SECONDS * 1000)),
    createdAt: iso(now),
    // no expiresAt: new alerts are among the newest, so they are kept
  };

  try {
    await ddb.send(new PutCommand({
      TableName: ALERTS,
      Item: alert,
      ConditionExpression: 'attribute_not_exists(alertID)',
    }));
  } catch (e) {
    if (e.name !== 'ConditionalCheckFailedException') throw e;
    // Retry of the same alert: reuse it instead of creating a duplicate
    const { Item } = await ddb.send(new GetCommand({ TableName: ALERTS, Key: { alertID: input.alertID } }));
    if (!Item || Item.userID !== userID) throw new Error('Alert ID already used');
    alert = Item;
  }

  if (alert.status === 'PENDING') {
    try {
      await sfn.send(new StartExecutionCommand({
        stateMachineArn: process.env.STATE_MACHINE_ARN,
        name: alert.alertID, // same name = no duplicate timer on retries
        input: JSON.stringify({ alertID: alert.alertID, callAt: alert.callAt }),
      }));
    } catch (e) {
      if (e.name !== 'ExecutionAlreadyExists') throw e;
    }
  }

  // Cleanup runs after the timer is started, and can never block an emergency
  try {
    await pruneAlerts(groupCode);
  } catch (e) {
    console.error('Prune failed:', e);
  }

  return alert;
}

async function cancelEmergency({ alertID }, userID) {
  const { Item: alert } = await ddb.send(new GetCommand({ TableName: ALERTS, Key: { alertID } }));
  if (!alert) throw new Error('Alert not found');

  const me = await requireMember(alert.groupCode, userID);
  if (alert.userID !== userID && !isAdmin(me)) {
    throw new Error('Only the person in the emergency or an admin can cancel');
  }

  try {
    const { Attributes } = await ddb.send(new UpdateCommand({
      TableName: ALERTS,
      Key: { alertID },
      UpdateExpression: 'SET #s = :c, canceledBy = :by, canceledByName = :nm, canceledAt = :at',
      ConditionExpression: '#s = :p',
      ExpressionAttributeNames: { '#s': 'status' },
      ExpressionAttributeValues: {
        ':c': 'CANCELED', ':p': 'PENDING',
        ':by': userID, ':nm': me.displayName, ':at': iso(new Date()),
      },
      ReturnValues: 'ALL_NEW',
    }));
    return Attributes;
  } catch (e) {
    if (e.name === 'ConditionalCheckFailedException') {
      throw new Error('Cannot cancel: already canceled, or the calls were already placed');
    }
    throw e;
  }
}

async function alertsForGroup({ groupCode, limit }, userID) {
  const code = String(groupCode).trim().toUpperCase();
  await requireMember(code, userID);

  const { Items = [] } = await ddb.send(new QueryCommand({
    TableName: ALERTS,
    IndexName: 'byGroup',
    KeyConditionExpression: 'groupCode = :g',
    ExpressionAttributeValues: { ':g': code },
    ScanIndexForward: false, // newest first
    Limit: Math.min(Math.max(limit ?? KEEP_ALERTS, 1), KEEP_ALERTS),
  }));
  return Items;
}

const handlers = { startEmergency, cancelEmergency, alertsForGroup };

export const handler = async (event) => {
  const userID = event.identity?.sub;
  if (!userID) throw new Error('Not signed in');
  const fn = handlers[event.field];
  if (!fn) throw new Error(`Unknown field: ${event.field}`);
  return fn(event.arguments, userID);
};